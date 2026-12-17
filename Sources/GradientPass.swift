import AVFoundation
import VideoToolbox
import os

// Confined to the window's serial video queue. Keep the decoded x420 surface
// read-only: VideoToolbox may reuse it as a reference for later frames.
final class GradientPass {
    private static let format = kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
    private var decoder: VTDecompressionSession?
    private var pipeline: GradientKernel?
    private var attempted = false
    private var costs = [Double]()
    private var lastFrame = 0.0
    private var lastReport = 0.0
    private var frames = 0
    private var filteredCount = 0
    private var logged = false
    private var overloaded = false
    private var bypass = false

    static func accepts(_ sample: CMSampleBuffer) -> Bool {
        guard let format = sample.formatDescription, CMFormatDescriptionGetMediaSubType(format) == kCMVideoCodecType_HEVC,
              let atoms = CMFormatDescriptionGetExtension(format, extensionKey:
                kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms) as? [String: Any],
              let config = atoms["hvcC"] as? Data, config.count >= 19 else { return false }
        return config[17] & 7 == 2 && config[18] & 7 == 2
    }

    deinit { if let decoder { VTDecompressionSessionInvalidate(decoder) } }

    func process(_ sample: CMSampleBuffer) -> CMSampleBuffer {
        guard !bypass, Self.accepts(sample), let description = sample.formatDescription else { return sample }
        if !attempted {
            attempted = true
            pipeline = GradientKernel(size: CMVideoFormatDescriptionGetDimensions(description))
            let attrs: [String: Any] = [kCVPixelBufferPixelFormatTypeKey as String: Self.format,
                                        kCVPixelBufferMetalCompatibilityKey as String: true,
                                        kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String:Any]]
            let spec = [kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder as String: true]
            guard pipeline != nil, VTDecompressionSessionCreate(allocator: nil, formatDescription: description,
                decoderSpecification: spec as CFDictionary, imageBufferAttributes: attrs as CFDictionary,
                outputCallback: nil, decompressionSessionOut: &decoder) == noErr else {
                bypass = true
                return sample
            }
        }
        guard let decoder else { return sample }
        var image: CVPixelBuffer?
        let status = VTDecompressionSessionDecodeFrame(decoder, sampleBuffer: sample, flags: [],
            infoFlagsOut: nil) { _, _, buffer, _, _ in image = buffer }
        guard status == noErr, let image else {
            bypass = true
            return sample
        }
        // Under sustained load, leave motion unfiltered and retry after a pause.
        let start = CACurrentMediaTime()
        let gap = start - lastFrame
        lastFrame = start
        if gap > 0.10 { overloaded = false; costs.removeAll(keepingCapacity: true) }
        let filtered = overloaded ? nil : pipeline?.render(image)
        let cost = (CACurrentMediaTime() - start) * 1000
        if filtered != nil {
            costs.append(cost)
            if costs.count == 30 {
                overloaded = costs.sorted()[15] > 7
                costs.removeAll(keepingCapacity: true)
            }
        }
        if !logged {
            if gap > 0.1 { lastReport = start; frames = 0; filteredCount = 0 }
            frames += 1
            if filtered != nil { filteredCount += 1 }
            if frames == 180 {
                let rate = 179 / (start - lastReport)
                Logger(subsystem: "local.macextend.MacExtend", category: "Video").notice(
                    "Gradient processed=\(self.filteredCount, privacy: .public)/180 input fps=\(rate, privacy: .public)")
                logged = true
            }
        }
        let output = filtered ?? image
        var format: CMVideoFormatDescription?
        var ready: CMSampleBuffer?
        var timing = CMSampleTimingInfo(duration: sample.duration,
            presentationTimeStamp: sample.presentationTimeStamp, decodeTimeStamp: .invalid)
        guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: output,
                formatDescriptionOut: &format) == noErr, let format,
              CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: output,
                formatDescription: format, sampleTiming: &timing, sampleBufferOut: &ready) == noErr,
              let ready else { bypass = true; return sample }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(ready, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0,
           let first = CFArrayGetValueAtIndex(attachments, 0) {
            CFDictionarySetValue(unsafeBitCast(first, to: CFMutableDictionary.self),
                Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }

        return ready
    }
}

final class GradientKernel {
    private let pool: CVPixelBufferPool
    private let width: Int
    private let height: Int

    init?(size: CMVideoDimensions) {
        width = Int(size.width)
        height = Int(size.height)
        var buffers: CVPixelBufferPool?
        let attrs: [String:Any] = [kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height, kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String:Any]]
        guard CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &buffers) == 0, let buffers else { return nil }
        pool = buffers
    }

    func render(_ image: CVPixelBuffer) -> CVPixelBuffer? {
        var buffer: CVPixelBuffer?
        guard CVPixelBufferGetPixelFormatType(image) == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
              CVPixelBufferGetWidth(image) == width, CVPixelBufferGetHeight(image) == height,
              width >= 16, CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == 0, let buffer,
              CVPixelBufferLockBaseAddress(image, .readOnly) == 0 else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
        guard CVPixelBufferLockBaseAddress(buffer, []) == 0 else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        CVBufferPropagateAttachments(image, buffer)
        for plane in 0...1 {
            guard let src = CVPixelBufferGetBaseAddressOfPlane(image, plane),
                  let dst = CVPixelBufferGetBaseAddressOfPlane(buffer, plane) else { return nil }
            let pitch = CVPixelBufferGetBytesPerRowOfPlane(image, plane)
            let outputPitch = CVPixelBufferGetBytesPerRowOfPlane(buffer, plane)
            let rows = CVPixelBufferGetHeightOfPlane(image, plane)
            DispatchQueue.concurrentPerform(iterations: 4) { [width] part in
                for y in (rows*part/4)..<(rows*(part+1)/4) {
                    let a = src + pitch*y, b = dst + outputPitch*y
                    if plane == 0 {
                        MEGradientRow(a.assumingMemoryBound(to: UInt16.self), b.assumingMemoryBound(to: UInt16.self),
                                      Int32(width), Int32(y))
                    } else {
                        memcpy(b, a, width*2)
                    }
                }
            }
        }
        return buffer
    }
}
