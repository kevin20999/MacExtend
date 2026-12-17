import AppKit
import CoreImage
import CoreGraphics
import CoreMedia
import Foundation
import ScreenCaptureKit

struct CaptureCounts {
    var captured = 0
    var waitingForEncoder = 0
    var waitingForReceiver = 0
    var encoded = 0
}

protocol DisplaySource: AnyObject {
    var captureCounts: CaptureCounts { get }
    func allowNextFrame()
    func setVideoOutputPaused(_ paused: Bool)
    var onDesktopSlide: ((CGFloat) -> Void)? { get set }
    func stop()
}

@available(macOS 12.3, *)
final class HostedDisplay: NSObject, DisplaySource, SCStreamOutput, SCStreamDelegate {
    private let pad: Bool
    private let format: StreamFormat
    private let maxOutstandingFrames: Int
    private let showsCursor: Bool
    private var encoder: VideoEncoder?
    var usesMain10: Bool { encoder?.main10 == true }
    private let inkContext: CIContext?
    private var inkQuality = InkQuality()
    private var inkStill = false
    private var inkStreamSettings: SCStreamConfiguration?
    private var inkSize: CGSize {
        inkQuality.scale.dimensions(landscape: format.size.width > format.size.height)
    }
    private let encodeQueue = DispatchQueue(label: "local.macextend.encode", qos: .userInteractive)
    private var virtualDisplay: NSObject?
    private var stream: SCStream?
    private var displayID: CGDirectDisplayID = 0
    private var arrangementObserver: NSObjectProtocol?
    private var observedPosition: CGPoint?
    #if MAC_EXTEND_CHECK
    private static let arrangementDefaults = UserDefaults(suiteName: "local.macextend.check")!
    #else
    private static let arrangementDefaults = UserDefaults.standard
    #endif
    private var outstandingFrames = 0
    private var encodingFrames = 0
    private var whitePointTimer: Timer?
    private var whitePointRenderer: WhitePointRenderer?
    private var whitePointGains: WhitePointGains = .neutral
    private var needsColorRefresh = false
    private var latestImage: CVPixelBuffer?
    private var pendingTimestamp: CMTime?
    private var lastTimestamp = CMTime.invalid
    private var lastEncodedTime = CMTime.invalid
    private let refinesStillFrames: Bool
    private var refinementTimer: Timer?
    private var refinementsRemaining = 0
    private var submittedFrame = 0
    private var nextFrameToSend = 0
    private var readyFrames: [Int: Result<Data?, Error>] = [:]
    private var stopped = false
    private var videoOutputPaused = false
    private var resumeFrame: Int?
    private var forceKeyframe = false
    private var slideFraction: CGFloat = 0
    var onDesktopSlide: ((CGFloat) -> Void)? {
        didSet { slideFraction = 0 }
    }
    private(set) var captureCounts = CaptureCounts()
    var onInkWarning: ((String) -> Void)?
    var onDisplay: ((CGDirectDisplayID) -> Void)?
    var onFrame: ((Data) -> Void)?
    var onError: ((String) -> Void)?

    init(format: StreamFormat, maxOutstandingFrames: Int, showsCursor: Bool, wired: Bool, ink: Bool = false, pad: Bool = false,
         preferMain10: Bool = false) throws {
        self.pad = pad
        self.format = format
        self.maxOutstandingFrames = maxOutstandingFrames
        self.showsCursor = showsCursor
        self.refinesStillFrames = !ink && wired && format.codec == .hevc && maxOutstandingFrames > 1
        self.inkContext = ink ? CIContext(options: [.cacheIntermediates: false, .workingColorSpace: CGColorSpace(name: CGColorSpace.sRGB)!]) : nil
        if !ink {
            #if arch(arm64)
            if #available(macOS 15, *), preferMain10, wired, !pad, format.codec == .hevc {
                encoder = try? VideoEncoder(format: format, wired: true, main10: true)
            }
            #endif
            if encoder == nil {
                encoder = try VideoEncoder(format: format, wired: wired, fps: pad ? 30 : VideoSize.fps)
            }
        }
    }

    func start() throws {
        let size = format.size
        virtualDisplay = CreateExtensionDisplay(UInt32(size.width), UInt32(size.height), format.highDPI, inkContext != nil, pad, &displayID)
        guard virtualDisplay != nil else {
            throw ConnectionProblem("macOS 没有创建扩展显示器。")
        }
        findDisplay(attempt: 0)
    }

    func allowNextFrame() {
        outstandingFrames = max(0, outstandingFrames - 1)
        submitPendingFrame()
    }

    func setVideoOutputPaused(_ paused: Bool) {
        guard videoOutputPaused != paused else { return }
        videoOutputPaused = paused
        if paused {
            discardPendingFrames()
        } else {
            // Retire old encoder callbacks before resuming the visible Space.
            resumeFrame = submittedFrame
            forceKeyframe = true
            // A static desktop may have completed its slide before AppKit
            // reported the new Space. Do not wait for another desktop change.
            if onDesktopSlide != nil, slideFraction == 0, latestImage != nil {
                pendingTimestamp = CMClockGetTime(CMClockGetHostTimeClock())
                submitPendingFrame()
            }
        }
    }

    func stop() {
        guard !stopped else { return }
        rememberArrangement()
        if let arrangementObserver {
            NotificationCenter.default.removeObserver(arrangementObserver)
        }
        arrangementObserver = nil
        stopped = true
        whitePointTimer?.invalidate()
        whitePointTimer = nil
        latestImage = nil
        discardPendingFrames()
        if let stream {
            try? stream.removeStreamOutput(self, type: .screen)
            stream.stopCapture { _ in }
        }
        stream = nil
        virtualDisplay = nil
    }

    private func findDisplay(attempt: Int) {
        guard !stopped else { return }
        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: true) { [weak self] content, error in
            DispatchQueue.main.async {
                guard let self, !self.stopped else { return }
                if let error {
                    self.onError?("无法捕获扩展桌面（\(error.localizedDescription)）。")
                    return
                }
                if let content, let target = content.displays.first(where: { $0.displayID == self.displayID }) {
                    guard self.selectNativeMode() else {
                        self.onError?("macOS 未能将扩展桌面切到 Retina 模式。")
                        return
                    }
                    self.arrange()
                    self.startCapture(display: target)
                } else if attempt < 12 {
                    DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(200)) { [weak self] in
                        self?.findDisplay(attempt: attempt + 1)
                    }
                } else {
                    self.onError?("系统未提供刚创建的扩展显示器。")
                }
            }
        }
    }

    private func displayLayout() -> (key: String, bounds: [CGRect])? {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 1 else { return nil }
        var displays = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &displays, &count) == .success else { return nil }
        let others = displays.prefix(Int(count)).filter { $0 != displayID }
        let screens = others.map {
            InputDisplay(id: InputDisplay.identifier($0), name: "", frame: CGDisplayBounds($0))
        }
        var key = "DisplayArrangement.\(format.size.width)x\(format.size.height).\(InputDisplay.signature(screens))"
        if inkContext != nil && inkQuality.scale != .native { key += ".scale-\(inkQuality.scale.rawValue)" }
        return (pad ? "Pad." + key : inkContext == nil ? key : "Ink." + key, screens.map(\.frame))
    }

    // Use the same adjoining edge when this orientation has no saved layout.
    static func rotatedInkOrigin(previous: CGRect, screens: [CGRect], newSize: CGSize? = nil) -> CGPoint? {
        let size = newSize ?? CGSize(width: previous.height, height: previous.width)
        for screen in screens {
            var point = previous.origin
            if (previous.minY == screen.maxY || previous.maxY == screen.minY),
               previous.maxX > screen.minX, previous.minX < screen.maxX {
                if previous.maxX == screen.maxX { point.x = screen.maxX - size.width }
                if previous.maxY == screen.minY { point.y = screen.minY - size.height }
            } else if (previous.minX == screen.maxX || previous.maxX == screen.minX),
                      previous.maxY > screen.minY, previous.minY < screen.maxY {
                if previous.maxY == screen.maxY { point.y = screen.maxY - size.height }
                if previous.maxX == screen.minX { point.x = screen.minX - size.width }
            } else { continue }
            let rect = CGRect(origin: point, size: size)
            if !screens.contains(where: { !$0.intersection(rect).isEmpty }) { return point }
        }
        return nil
    }

    private func arrange(previous: CGRect? = nil) {
        guard let layout = displayLayout() else { return }
        let fallback = inkContext != nil ? CGPoint(x: (layout.bounds.map(\.minX).min() ?? 0) - inkSize.width, y: 0)
            : CGPoint(x: layout.bounds.map(\.maxX).max() ?? 0, y: 0)
        let saved = Self.arrangementDefaults.array(forKey: layout.key) as? [Int]
        var position = saved.flatMap { $0.count == 2 ? CGPoint(x: $0[0], y: $0[1]) : nil }
        if let previous, position == nil {
            position = Self.rotatedInkOrigin(previous: previous, screens: layout.bounds, newSize: inkSize)
        }
        if inkContext != nil, position == nil, inkQuality.scale != .native,
           let nativeKey = layout.key.components(separatedBy: ".scale-").first,
           let old = Self.arrangementDefaults.array(forKey: nativeKey) as? [Int], old.count == 2 {
            let oldFrame = CGRect(x: old[0], y: old[1], width: format.size.width / 2, height: format.size.height / 2)
            position = Self.rotatedInkOrigin(previous: oldFrame, screens: layout.bounds, newSize: inkSize)
        }
        if inkContext != nil, position == nil {
            let size = format.size
            let otherKey = layout.key.replacingOccurrences(of: "Ink.DisplayArrangement.\(size.width)x\(size.height).",
                with: "Ink.DisplayArrangement.\(size.height)x\(size.width).", options: .anchored)
            if let old = Self.arrangementDefaults.array(forKey: otherKey) as? [Int], old.count == 2 {
                let previous = CGRect(x: CGFloat(old[0]), y: CGFloat(old[1]), width: inkSize.height, height: inkSize.width)
                position = Self.rotatedInkOrigin(previous: previous, screens: layout.bounds)
            }
        }
        if !placeDisplay(at: position ?? fallback), position != nil {
            _ = placeDisplay(at: fallback)
        }
        observedPosition = CGDisplayBounds(displayID).origin
        guard arrangementObserver == nil else { return }
        arrangementObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.rememberArrangement() }
    }

    private func placeDisplay(at position: CGPoint) -> Bool {
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success, let config else { return false }
        if CGDisplayIsInMirrorSet(displayID) != 0,
           CGConfigureDisplayMirrorOfDisplay(config, displayID, kCGNullDirectDisplay) != .success {
            CGCancelDisplayConfiguration(config)
            return false
        }
        guard CGConfigureDisplayOrigin(config, displayID, Int32(position.x), Int32(position.y)) == .success else {
            CGCancelDisplayConfiguration(config)
            return false
        }
        return CGCompleteDisplayConfiguration(config, .forSession) == .success
    }

    private func rememberArrangement() {
        guard let observedPosition, CGDisplayIsActive(displayID) != 0,
              CGDisplayIsInMirrorSet(displayID) == 0 else { return }
        let position = CGDisplayBounds(displayID).origin
        guard position != observedPosition, let layout = displayLayout() else { return }
        self.observedPosition = position
        Self.arrangementDefaults.set([Int(position.x), Int(position.y)], forKey: layout.key)
    }

    private func isRequestedRetinaMode(_ mode: CGDisplayMode?) -> Bool {
        guard let mode else { return false }
        if inkContext != nil {
            return mode.width == Int(inkSize.width) && mode.height == Int(inkSize.height)
                && mode.pixelWidth == mode.width * 2 && mode.pixelHeight == mode.height * 2
        }
        let size = format.size
        return mode.pixelWidth == size.width && mode.pixelHeight == size.height
            && mode.width * 2 == size.width && mode.height * 2 == size.height
    }

    private func selectNativeMode() -> Bool {
        guard format.highDPI else { return true }
        if isRequestedRetinaMode(CGDisplayCopyDisplayMode(displayID)) { return true }
        let options = [kCGDisplayShowDuplicateLowResolutionModes as String: true] as CFDictionary
        guard let modes = CGDisplayCopyAllDisplayModes(displayID, options) as? [CGDisplayMode],
              let matchingMode = modes.first(where: { isRequestedRetinaMode($0) }),
              CGDisplaySetDisplayMode(displayID, matchingMode, nil) == .success
        else { return false }
        return isRequestedRetinaMode(CGDisplayCopyDisplayMode(displayID))
    }

    @discardableResult
    func applyInk(_ quality: InkQuality) -> Bool {
        guard inkContext != nil, !stopped else { return false }
        let old = inkQuality
        let resized = old.scale != quality.scale && stream != nil
        let previous = resized ? CGDisplayBounds(displayID) : .zero
        if resized { rememberArrangement() }
        inkQuality = quality
        if resized {
            guard selectNativeMode() else {
                inkQuality = old
                _ = selectNativeMode()
                return false
            }
            arrange(previous: previous)
        }
        if old.fps != quality.fps, let settings = inkStreamSettings {
            settings.minimumFrameInterval = CMTime(value: 1, timescale: quality.fps)
            stream?.updateConfiguration(settings) { [weak self] error in
                guard error != nil else { return }
                DispatchQueue.main.async { self?.onInkWarning?("采集速度未能调整，已保留当前画质。") }
            }
        }
        refinementTimer?.invalidate()
        refinementTimer = nil
        inkStill = false
        if latestImage != nil {
            pendingTimestamp = CMClockGetTime(CMClockGetHostTimeClock())
            submitPendingFrame()
            scheduleInkRefinement()
        }
        return true
    }

    private func scheduleInkRefinement() {
        guard inkQuality.refine else { return }
        let deadline = Date().addingTimeInterval(0.38)
        if let timer = refinementTimer { timer.fireDate = deadline; return }
        let timer = Timer(fire: deadline, interval: 0, repeats: false) { [weak self] _ in
            guard let self else { return }
            self.refinementTimer = nil
            guard !self.stopped, self.latestImage != nil, !self.videoOutputPaused else { return }
            self.inkStill = true
            self.pendingTimestamp = CMClockGetTime(CMClockGetHostTimeClock())
            self.submitPendingFrame()
        }
        refinementTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func startCapture(display: SCDisplay) {
        guard CGDisplayIsActive(displayID) != 0, CGDisplayIsInMirrorSet(displayID) == 0 else {
            onError?("新显示器没有进入扩展模式。")
            return
        }
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let settings = SCStreamConfiguration()
        settings.width = format.size.width
        settings.height = format.size.height
        if format.highDPI, #available(macOS 14.0, *) {
            settings.captureResolution = .best
        }
        // The virtual mode already paces display updates at 60 Hz. A shorter
        // capture interval avoids dropping a refresh that arrives just early.
        settings.minimumFrameInterval = CMTime(value: 1, timescale: pad ? 30 : inkContext == nil ? VideoSize.fps * 2 : inkQuality.fps)
        settings.pixelFormat = usesMain10 ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
                                          : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        if inkContext != nil {
            settings.scalesToFit = true
            inkStreamSettings = settings
        }
        settings.queueDepth = 4
        settings.showsCursor = showsCursor
        // If ScreenCaptureKit rejects x420, retry on the same virtual display.
        func captureFailed(_ error: Error) {
            if usesMain10, captureCounts.captured == 0,
               let fallback = try? VideoEncoder(format: format, wired: true) {
                self.stream = nil
                encoder = fallback
                startCapture(display: display)
            } else {
                onError?("无法开启画面捕获（\(error.localizedDescription)）。")
            }
        }
        let stream = SCStream(filter: filter, configuration: settings, delegate: self)
        do {
            try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: .main)
        } catch {
            captureFailed(error)
            return
        }
        self.stream = stream
        stream.startCapture { [weak self] error in
            DispatchQueue.main.async {
                guard let self, !self.stopped, self.stream === stream else { return }
                if let error {
                    captureFailed(error)
                } else if self.format.highDPI && !self.isRequestedRetinaMode(CGDisplayCopyDisplayMode(self.displayID)) {
                    self.onError?("扩展桌面恢复了低分辨率模式。")
                } else {
                    if self.inkContext == nil { self.startFollowingWhitePoint() }
                    self.onDisplay?(self.displayID)
                }
            }
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.stopped, self.stream === stream else { return }
            self.onError?("画面捕获已停止（\(error.localizedDescription)）。")
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
                of outputType: SCStreamOutputType) {
        guard !stopped, self.stream === stream, outputType == .screen,
              let image = sampleBuffer.imageBuffer, sampleBuffer.presentationTimeStamp.isValid else { return }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
           let status = attachments.first?[.status] as? Int,
           status != SCFrameStatus.complete.rawValue && status != SCFrameStatus.started.rawValue {
            return
        }
        // Keep observing the compositor during control so a swipe back can
        // move the last complete desktop frame before video resumes.
        if let onDesktopSlide {
            let fraction = DesktopSlideSurface.fraction(in: image, previous: slideFraction)
            if fraction != slideFraction {
                slideFraction = fraction
                if fraction != 0 { discardPendingFrames() }
                onDesktopSlide(fraction)
            }
            guard fraction == 0 else { return }
        }
        guard !videoOutputPaused else {
            if onDesktopSlide != nil { latestImage = image }
            return
        }
        captureCounts.captured += 1
        offer(image, at: sampleBuffer.presentationTimeStamp)
    }

    private func startFollowingWhitePoint() {
        #if !MAC_EXTEND_CHECK
        refreshWhitePoint()
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.refreshWhitePoint() }
        whitePointTimer = timer
        RunLoop.main.add(timer, forMode: .common)
        #endif
    }

    private func refreshWhitePoint() {
        let main = CGMainDisplayID()
        var reference = main
        if main == displayID {
            let otherDisplays = NSScreen.screens.compactMap {
                ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
            }.filter { $0 != displayID }
            reference = otherDisplays.first(where: { CGDisplayIsBuiltin($0) != 0 }) ?? otherDisplays.first ?? 0
        }
        let point = reference == 0 ? .zero : ExtensionDisplayWhitePoint(reference)
        let gains = WhitePointGains(chromaticity: point)
        if gains != whitePointGains {
            if gains != .neutral, whitePointRenderer == nil {
                whitePointRenderer = WhitePointRenderer(size: format.size, main10: usesMain10)
                guard whitePointRenderer != nil else { return }
            }
            whitePointGains = gains
            needsColorRefresh = true
        }
        // A static ScreenCaptureKit source might not submit a new frame when
        // the ambient light changes, so resend the last unadjusted image.
        if needsColorRefresh, pendingTimestamp == nil, latestImage != nil,
           !videoOutputPaused, slideFraction == 0 {
            pendingTimestamp = CMClockGetTime(CMClockGetHostTimeClock())
            submitPendingFrame()
        }
    }

    private func discardPendingFrames() {
        pendingTimestamp = nil
        refinementTimer?.invalidate()
        refinementTimer = nil
        lastTimestamp = .invalid
    }

    // Two inexpensive inter frames after motion let HEVC refine small text.
    // Never queue them behind real work or keep sending on a static desktop.
    private func scheduleRefinement() {
        let deadline = Date().addingTimeInterval(0.09)
        if let refinementTimer {
            refinementTimer.fireDate = deadline
            return
        }
        let timer = Timer(fire: deadline, interval: 0, repeats: false) { [weak self] _ in
            guard let self else { return }
            self.refinementTimer = nil
            guard !self.stopped, !self.videoOutputPaused, self.slideFraction == 0,
                  self.pendingTimestamp == nil, self.outstandingFrames == 0,
                  self.refinementsRemaining > 0 else { return }
            self.refinementsRemaining -= 1
            self.pendingTimestamp = self.lastEncodedTime + CMTime(value: 1, timescale: VideoSize.fps)
            self.submitPendingFrame()
            if self.refinementsRemaining > 0 { self.scheduleRefinement() }
        }
        refinementTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    // Coalesce only before compression. Once encoded, every frame may be
    // referenced by a later one and must reach the receiver in order.
    func offer(_ image: CVPixelBuffer, at timestamp: CMTime) {
        guard !stopped, !videoOutputPaused, slideFraction == 0,
              !lastTimestamp.isValid || timestamp > lastTimestamp else { return }
        if inkContext != nil {
            inkStill = false
            scheduleInkRefinement()
        }
        if refinesStillFrames {
            if lastTimestamp.isValid, (timestamp - lastTimestamp).seconds < 0.08 {
                refinementsRemaining = 2
                scheduleRefinement()
            } else {
                refinementTimer?.invalidate()
                refinementTimer = nil
            }
        }
        lastTimestamp = timestamp
        latestImage = image
        pendingTimestamp = timestamp
        if outstandingFrames >= maxOutstandingFrames {
            captureCounts.waitingForReceiver += 1
        } else if encodingFrames >= 2 {
            captureCounts.waitingForEncoder += 1
        }
        submitPendingFrame()
    }

    // A still desktop may never produce another sample. Drain the newest
    // pending image as soon as either an encoder slot or an ACK arrives.
    private func submitPendingFrame() {
        guard !stopped, !videoOutputPaused, slideFraction == 0,
              outstandingFrames < maxOutstandingFrames, encodingFrames < 2,
              let image = latestImage, let requestedTime = pendingTimestamp else { return }
        // Color and detail refreshes must never suppress a real capture.
        let timestamp = lastEncodedTime.isValid && requestedTime <= lastEncodedTime
            ? lastEncodedTime + CMTime(value: 1, timescale: 60_000) : requestedTime
        lastEncodedTime = timestamp
        pendingTimestamp = nil
        needsColorRefresh = false
        let frame = submittedFrame
        submittedFrame += 1
        encodingFrames += 1
        outstandingFrames += 1
        let sync = forceKeyframe
        forceKeyframe = false
        encodeQueue.async { [weak self, encoder, inkContext, inkQuality, inkStill, whitePointRenderer, whitePointGains] in
            let prepared = whitePointRenderer?.render(image, gains: whitePointGains) ?? image
            let complete: (Result<Data?, Error>) -> Void = { [weak self] result in
                guard let self, !self.stopped else { return }
                self.encodingFrames -= 1
                self.readyFrames[frame] = result
                self.sendEncodedFrames()
                self.submitPendingFrame()
            }
            if let encoder {
                encoder.encode(prepared, at: timestamp, forceKeyframe: sync, completion: complete)
            } else if let inkContext {
                // One independent image per update. No second hardware video session.
                // The BOOX receiver always draws a portrait raster. Rotate the entire
                // landscape desktop (including its cursor) before JPEG encoding.
                let source = CIImage(cvPixelBuffer: prepared)
                let panel = source.extent.width > source.extent.height ? source.oriented(.right) : source
                let filtered = inkQuality.render(panel)
                if filtered == nil && frame == 0 {
                    DispatchQueue.main.async { self?.onInkWarning?("无法载入滤镜，当前显示原图。") }
                }
                let adjusted = filtered ?? panel
                let data = inkContext.jpegRepresentation(of: adjusted,
                    colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
                    options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: inkQuality.jpegQuality(still: inkStill)])
                DispatchQueue.main.async {
                    if let data { complete(.success(data)) }
                    else { complete(.failure(ConnectionProblem("文石画面编码失败。"))) }
                }
            }
        }
    }

    private func sendEncodedFrames() {
        while !stopped, let result = readyFrames.removeValue(forKey: nextFrameToSend) {
            nextFrameToSend += 1
            switch result {
            case .success(let packet):
                if let first = resumeFrame {
                    guard nextFrameToSend - 1 >= first else { allowNextFrame(); continue }
                    guard let packet, packet.count > 1, packet[1] > 0 else {
                        forceKeyframe = true
                        if !videoOutputPaused && slideFraction == 0 && pendingTimestamp == nil {
                            pendingTimestamp = CMClockGetTime(CMClockGetHostTimeClock())
                        }
                        allowNextFrame()
                        continue
                    }
                    resumeFrame = nil
                }
                if let packet {
                    captureCounts.encoded += 1
                    onFrame?(packet)
                } else {
                    allowNextFrame()
                }
            case .failure(let error):
                onError?(error.localizedDescription)
                return
            }
        }
    }
}
