import AppKit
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
    private let format: StreamFormat
    private let maxOutstandingFrames: Int
    private let showsCursor: Bool
    private let encoder: VideoEncoder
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
    private var lastTimestamp = CMTime.invalid
    private var submittedFrame = 0
    private var nextFrameToSend = 0
    private var readyFrames: [Int: Result<Data?, Error>] = [:]
    private var stopped = false
    private var videoOutputPaused = false
    private var slideFraction: CGFloat = 0
    var onDesktopSlide: ((CGFloat) -> Void)? {
        didSet { slideFraction = 0 }
    }
    private(set) var captureCounts = CaptureCounts()
    var onDisplay: ((CGDirectDisplayID) -> Void)?
    var onFrame: ((Data) -> Void)?
    var onError: ((String) -> Void)?

    init(format: StreamFormat, maxOutstandingFrames: Int, showsCursor: Bool) throws {
        self.format = format
        self.maxOutstandingFrames = maxOutstandingFrames
        self.showsCursor = showsCursor
        self.encoder = try VideoEncoder(format: format)
    }

    func start() throws {
        let size = format.size
        virtualDisplay = CreateExtensionDisplay(UInt32(size.width), UInt32(size.height), format.highDPI, &displayID)
        guard virtualDisplay != nil else {
            throw ConnectionProblem("macOS 没有创建扩展显示器。")
        }
        findDisplay(attempt: 0)
    }

    func allowNextFrame() {
        outstandingFrames = max(0, outstandingFrames - 1)
    }

    func setVideoOutputPaused(_ paused: Bool) {
        videoOutputPaused = paused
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
        let entries = others.map { id -> String in
            let bounds = CGDisplayBounds(id)
            let uuid = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue()
            let identifier = uuid.map { CFUUIDCreateString(nil, $0) as String } ?? String(id)
            return [identifier, String(Int(bounds.minX)), String(Int(bounds.minY)),
                    String(Int(bounds.width)), String(Int(bounds.height))].joined(separator: ":")
        }
        let key = "DisplayArrangement.\(format.size.width)x\(format.size.height).\(entries.sorted().joined(separator: ","))"
        return (key, others.map(CGDisplayBounds))
    }

    private func arrange() {
        guard let layout = displayLayout() else { return }
        let fallback = CGPoint(x: layout.bounds.map(\.maxX).max() ?? 0, y: 0)
        let saved = Self.arrangementDefaults.array(forKey: layout.key) as? [Int]
        let position = saved.flatMap { $0.count == 2 ? CGPoint(x: $0[0], y: $0[1]) : nil }
        if !placeDisplay(at: position ?? fallback), position != nil {
            _ = placeDisplay(at: fallback)
        }
        observedPosition = CGDisplayBounds(displayID).origin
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
        settings.minimumFrameInterval = CMTime(value: 1, timescale: VideoSize.fps * 2)
        settings.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        settings.queueDepth = 4
        settings.showsCursor = showsCursor
        let stream = SCStream(filter: filter, configuration: settings, delegate: self)
        do {
            try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: .main)
        } catch {
            onError?("无法准备画面输出（\(error.localizedDescription)）。")
            return
        }
        self.stream = stream
        stream.startCapture { [weak self] error in
            DispatchQueue.main.async {
                guard let self, !self.stopped else { return }
                if let error {
                    self.onError?("无法开启画面捕获（\(error.localizedDescription)）。")
                } else if self.format.highDPI && !self.isRequestedRetinaMode(CGDisplayCopyDisplayMode(self.displayID)) {
                    self.onError?("扩展桌面恢复了低分辨率模式。")
                } else {
                    self.startFollowingWhitePoint()
                    self.onDisplay?(self.displayID)
                }
            }
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.stopped else { return }
            self.onError?("画面捕获已停止（\(error.localizedDescription)）。")
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
                of outputType: SCStreamOutputType) {
        guard !stopped, outputType == .screen,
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
                onDesktopSlide(fraction)
            }
            guard fraction == 0 else { return }
        }
        guard !videoOutputPaused else { return }
        captureCounts.captured += 1
        latestImage = image
        submit(image, at: sampleBuffer.presentationTimeStamp)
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
                whitePointRenderer = WhitePointRenderer(size: format.size)
                guard whitePointRenderer != nil else { return }
            }
            whitePointGains = gains
            needsColorRefresh = true
        }
        // A static ScreenCaptureKit source might not submit a new frame when
        // the ambient light changes, so resend the last unadjusted image.
        if needsColorRefresh, let latestImage {
            let now = CMClockGetTime(CMClockGetHostTimeClock())
            submit(latestImage, at: now)
        }
    }

    private func submit(_ image: CVPixelBuffer, at timestamp: CMTime) {
        guard !videoOutputPaused, slideFraction == 0, !lastTimestamp.isValid || timestamp > lastTimestamp else { return }
        guard outstandingFrames < maxOutstandingFrames else {
            captureCounts.waitingForReceiver += 1
            return
        }
        guard encodingFrames < 2 else {
            captureCounts.waitingForEncoder += 1
            return
        }
        lastTimestamp = timestamp
        needsColorRefresh = false
        let frame = submittedFrame
        submittedFrame += 1
        encodingFrames += 1
        outstandingFrames += 1
        let encode: (CVPixelBuffer) -> Void = { [weak self] prepared in
            guard let self, !self.stopped else { return }
            self.encoder.encode(prepared, at: timestamp) { [weak self] result in
                guard let self, !self.stopped else { return }
                self.encodingFrames -= 1
                self.readyFrames[frame] = result
                self.sendEncodedFrames()
            }
        }
        if let whitePointRenderer {
            whitePointRenderer.prepare(image, gains: whitePointGains, completion: encode)
        } else {
            encode(image)
        }
    }

    private func sendEncodedFrames() {
        while !stopped, let result = readyFrames.removeValue(forKey: nextFrameToSend) {
            nextFrameToSend += 1
            switch result {
            case .success(let packet):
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
