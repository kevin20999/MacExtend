import CoreMedia
import CoreImage
import Foundation
import ImageIO
import VideoToolbox

// Exercise the capture-to-decoder path without opening a display, reading the
// user's screen, starting Bonjour, or touching the user's pairing records.
@main
enum FrameDelivery {
    static func main() throws {
        for size in [65535, 65536, 262144] {
            let block = try autoreleasepool {
                var packet = Data([2, 1, 0, 1, 42])
                packet.append(Data(repeating: 0x73, count: size))
                packet[packet.endIndex - 1] = 0x56
                let block = try VideoSampleBuilder.makeBlock(packet.dropFirst(), offset: 4)
                packet.resetBytes(in: 0..<packet.count)
                return block
            }
            precondition(CMBlockBufferGetDataLength(block) == size)
            var result = [UInt8](repeating: 0, count: size)
            let status = CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: size, destination: &result)
            precondition(status == noErr && result.last == 0x56 && result.dropLast().allSatisfy { $0 == 0x73 })
        }
        print("PASS sliced frame storage and lifetime across copy threshold")
        let main = CGRect(x: 0, y: 0, width: 1512, height: 982)
        let old = CGRect(x: 582, y: 982, width: 930, height: 1240)
        precondition(HostedDisplay.rotatedInkOrigin(previous: old, screens: [main]) == CGPoint(x: 272, y: 982))
        let left = CGRect(x: -930, y: 0, width: 930, height: 1240)
        precondition(HostedDisplay.rotatedInkOrigin(previous: left, screens: [main]) == CGPoint(x: -1240, y: 0))
        precondition(HostedDisplay.rotatedInkOrigin(previous: old, screens: [main,
            CGRect(x: 0, y: 982, width: 500, height: 500)]) == nil)
        try checkColors()
        try checkTenBit()
        try checkInk(landscape: false)
        try checkInk(landscape: true)
        let codecs: [VideoCodec] = VideoCodec.preferredForReceiving == .hevc ? [.hevc, .h264] : [.h264]
        for codec in codecs {
            try checkRapidSwitch(codec)
            try checkStillFrames(codec, wired: true)
            try checkStillFrames(codec, wired: false)
            for limit in [1, 2, 3, 4] {
                try check(codec, limit: limit)
            }
        }
    }

    private static func checkTenBit() throws {
        let size = VideoSize(width: 640, height: 400)!
        let format = StreamFormat(size: size, codec: .hevc)
        for right in [false, true] {
            var pixel: CVPixelBuffer?
            precondition(CVPixelBufferCreate(nil, size.width, size.height,
                kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, nil, &pixel) == 0)
            let b = pixel!
            CVPixelBufferLockBaseAddress(b, [])
            for y in 0..<size.height {
                let offset = y * CVPixelBufferGetBytesPerRowOfPlane(b, 0)
                let row = (CVPixelBufferGetBaseAddressOfPlane(b, 0)! + offset).assumingMemoryBound(to: UInt16.self)
                let marker: UInt16 = [42, 90, 42, 90, 90, 42, 90, 42][y * 8 / size.height]
                for x in 0..<size.width { row[x] = ((x >= 320) == right ? marker : 180) << 8 }
            }
            CVPixelBufferUnlockBaseAddress(b, [])
            let slide = DesktopSlideSurface.fraction(in: b, previous: 0)
            precondition(abs(slide - (right ? 0.5 : -0.5)) < 0.01)
        }
        print("PASS x420 swipe progress, both directions")
        guard VideoCodec.preferredForReceiving == .hevc else { return }
        let fallback = try HostedDisplay(format: format, maxOutstandingFrames: 2, showsCursor: true,
                                         wired: false, preferMain10: true)
        precondition(!fallback.usesMain10)
        fallback.stop()
        #if arch(arm64)
        if #available(macOS 15, *), Main10Video.canDecode {
            let display = try HostedDisplay(format: format, maxOutstandingFrames: 3, showsCursor: false,
                                            wired: true, preferMain10: true)
            defer { display.stop() }
            precondition(display.usesMain10)
            print("PASS Main10 capability and host selection")
        }
        #endif
    }

    private static func checkColors() throws {
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let context = CIContext(options: [.workingColorSpace: space])
        let swatch = CIImage(color: CIColor(red: 0.65, green: 0.35, blue: 0.28))
            .cropped(to: CGRect(x: 0, y: 0, width: 16, height: 16))
        func sample(_ quality: InkQuality, _ input: CIImage) -> [UInt8] {
            guard let output = quality.render(input) else { fatalError("Ink kernel unavailable") }
            var bytes = [UInt8](repeating: 0, count: 4)
            context.render(output, toBitmap: &bytes, rowBytes: 4, bounds: CGRect(x: 4, y: 4, width: 1, height: 1),
                           format: .RGBA8, colorSpace: space)
            return bytes
        }
        var quality = InkQuality()
        let color = sample(quality, swatch)
        precondition(Int(color[0]) - Int(color[2]) > 95)
        quality.tuning.text = 72
        quality.mode = .reading
        let gray = sample(quality, swatch)
        precondition(gray[0] == gray[1] && gray[1] == gray[2])
        quality.mode = .office
        precondition(quality.tuning.text == 72)
        let encoded = try JSONEncoder().encode(quality)
        let restored = try JSONDecoder().decode(InkQuality.self, from: encoded)
        precondition(restored == quality)
        precondition(InkScale.medium.dimensions(landscape: true) == CGSize(width: 1100, height: 825))
        precondition(InkScale.large.dimensions(landscape: false) == CGSize(width: 744, height: 992))
        print("PASS ink office", color, "reading", gray, "profiles and sizes")
    }

    private static func checkInk(landscape: Bool) throws {
        let size = landscape ? VideoSize(width: 2480, height: 1860)! : VideoSize(width: 1860, height: 2480)!
        let display = try HostedDisplay(format: StreamFormat(size: size, highDPI: true),
                                        maxOutstandingFrames: 1, showsCursor: true, wired: true, ink: true)
        defer { display.stop() }
        var frames = [Data]()
        display.onFrame = { frames.append($0) }
        display.onError = { fatalError($0) }
        for i in 1...3 {
            let pixel = image(UInt8(40 * i), size: size)
            CVPixelBufferLockBaseAddress(pixel, [])
            let plane = CVPixelBufferGetBaseAddressOfPlane(pixel, 0)!
            let stride = CVPixelBufferGetBytesPerRowOfPlane(pixel, 0)
            // Mark the top left; clockwise must move it to the top right.
            for y in 0..<240 { memset(plane.advanced(by: y * stride), 230, 240) }
            CVPixelBufferUnlockBaseAddress(pixel, [])
            display.offer(pixel, at: CMTime(value: Int64(i), timescale: 10))
        }
        for count in 1...2 {
            let deadline = Date().addingTimeInterval(5)
            while frames.count < count && Date() < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            }
            precondition(frames.count == count)
            let source = CGImageSourceCreateWithData(frames.last! as CFData, nil)!
            let picture = CGImageSourceCreateImageAtIndex(source, 0, nil)!
            precondition(picture.width == 1860 && picture.height == 2480)
            func isWhite(_ x: Int, _ y: Int) -> Bool {
                let crop = picture.cropping(to: CGRect(x: x, y: y, width: 16, height: 16))!
                let gray = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 1,
                                     space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0)!
                gray.draw(crop, in: CGRect(x: 0, y: 0, width: 1, height: 1))
                return gray.data!.load(as: UInt8.self) > 190
            }
            precondition(isWhite(80, 80) == !landscape && isWhite(1760, 80) == landscape)
            precondition(!isWhite(80, 2380) && !isWhite(1760, 2380))
            display.allowNextFrame()
        }
        precondition(frames[0] != frames[1])
        if landscape {
            var quality = InkQuality()
            quality.mode = .fast
            let before = frames.count
            precondition(display.applyInk(quality))
            let deadline = Date().addingTimeInterval(3)
            var released = false
            while frames.count < before + 2 && Date() < deadline {
                if frames.count == before + 1 && !released {
                    display.allowNextFrame()
                    released = true
                }
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            }
            precondition(frames.count == before + 2 && frames[before] != frames[before + 1])
            display.allowNextFrame()
            quality.refine = false
            precondition(display.applyInk(quality))
            RunLoop.main.run(until: Date().addingTimeInterval(0.6))
            precondition(frames.count == before + 3)
            print("PASS static redraw, automatic refinement and disabling refinement")
        }
        print("PASS BOOX", landscape ? "clockwise" : "portrait", "1860x2480 JPEG corners and backpressure")
    }

    private static func image(_ luma: UInt8, size: VideoSize) -> CVPixelBuffer {
        var pixel: CVPixelBuffer?
        let options = [kCVPixelBufferIOSurfacePropertiesKey as String: [:]] as CFDictionary
        precondition(CVPixelBufferCreate(nil, size.width, size.height,
            kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, options, &pixel) == kCVReturnSuccess)
        let buffer = pixel!
        CVPixelBufferLockBaseAddress(buffer, [])
        for plane in 0...1 {
            let length = CVPixelBufferGetBytesPerRowOfPlane(buffer, plane) * CVPixelBufferGetHeightOfPlane(buffer, plane)
            memset(CVPixelBufferGetBaseAddressOfPlane(buffer, plane)!, plane == 0 ? Int32(luma) : 128, length)
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        return buffer
    }

    private static func checkRapidSwitch(_ codec: VideoCodec) throws {
        let size = VideoSize(width: 640, height: 400)!
        let display = try HostedDisplay(format: StreamFormat(size: size, codec: codec),
                                        maxOutstandingFrames: 3, showsCursor: false, wired: true)
        defer { display.stop() }
        var frames = [Data]()
        display.onDesktopSlide = { _ in }
        display.onFrame = { frames.append($0) }
        display.onError = { fatalError($0) }
        display.offer(image(110, size: size), at: CMTime(value: 1, timescale: 60))
        // Encoder callbacks cannot run on main until this burst finishes.
        for _ in 0..<5 {
            display.setVideoOutputPaused(true)
            display.setVideoOutputPaused(false)
        }
        let end = Date().addingTimeInterval(3)
        while frames.isEmpty && Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        precondition(frames.count == 1 && frames[0][1] > 0)
        let sample = try VideoSampleBuilder(codec: codec).sample(for: frames[0].dropFirst())
        precondition(sample != nil)
        print("PASS", codec, "rapid reversal, delayed callbacks, static desktop sync")
    }

    private static func checkStillFrames(_ codec: VideoCodec, wired: Bool) throws {
        let size = VideoSize(width: 640, height: 400)!
        let display = try HostedDisplay(format: StreamFormat(size: size, codec: codec),
                                        maxOutstandingFrames: 3, showsCursor: false, wired: wired)
        defer { display.stop() }
        let buffer = image(110, size: size)
        var frames = 0
        var hold = false
        display.onError = { fatalError($0) }
        display.onFrame = { [weak display] _ in
            frames += 1
            if !hold { display?.allowNextFrame() }
        }
        func offer(_ tick: Int64) {
            display.offer(buffer, at: CMTime(value: tick, timescale: 60))
        }
        func settle() {
            RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        }
        offer(1)
        offer(2)
        settle()
        let expected = wired && codec == .hevc ? 4 : 2
        precondition(frames == expected, "Unexpected number of detail frames: \(frames)")
        // Real input with a timestamp earlier than a synthetic refresh still wins.
        offer(3)
        display.setVideoOutputPaused(true)
        settle()
        precondition(frames == expected + 1)
        display.setVideoOutputPaused(false)
        hold = true
        offer(40)
        offer(41)
        settle()
        precondition(frames == expected + 3, "Refinement while waiting for a receiver")
        print("PASS \(codec) wired=\(wired) bounded refinement, pause and pressure")
    }

    private static func check(_ codec: VideoCodec, limit: Int) throws {
        let size = VideoSize(width: 640, height: 400)!
        let display = try HostedDisplay(format: StreamFormat(size: size, codec: codec),
                                        maxOutstandingFrames: limit, showsCursor: false, wired: limit < 4)
        defer { display.stop() }
        let builder = VideoSampleBuilder(codec: codec)
        var packets = [Data]()
        display.onError = { fatalError($0) }
        display.onFrame = { packets.append($0) }
        func waitFor(_ count: Int) {
            let deadline = Date().addingTimeInterval(3)
            while packets.count < count && Date() < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.005))
            }
            precondition(packets.count == count, "Expected \(count) frames, got \(packets.count)")
        }
        func send(_ value: UInt8) {
            display.offer(image(value, size: size), at: CMTime(value: Int64(value), timescale: 60))
        }
        // Saturate both the encoder and the receiver. Stop changing the
        // screen before the first ACK. The very last image must still arrive.
        [30, 60, 90, 120, 150, 180].forEach(send)
        send(100) // An older capture must not replace the pending image.
        let expected: [Int] = limit == 1 ? [30, 180] : [30, 60, 180]
        waitFor(min(limit, expected.count))
        for _ in 0..<min(limit, expected.count) { display.allowNextFrame() }
        waitFor(expected.count)
        if limit < expected.count { display.allowNextFrame() }

        // A Space transition must discard the queued desktop image.
        for i in 1...limit {
            send(180 + UInt8(i))
            waitFor(expected.count + i)
        }
        send(200)
        display.setVideoOutputPaused(true)
        for _ in 0..<limit { display.allowNextFrame() }
        send(210)
        display.setVideoOutputPaused(false)
        send(220)
        waitFor(expected.count + limit + 1)
        let values = expected + (1...limit).map { 180 + $0 } + [220]
        var decoder: VTDecompressionSession?
        defer { if let decoder { VTDecompressionSessionInvalidate(decoder) } }
        for (index, packet) in packets.enumerated() {
            precondition(packet.first == 2)
            if index == packets.count - 1 {
                precondition(packet[1] > 0)
                if let old = decoder { VTDecompressionSessionInvalidate(old); decoder = nil }
            }
            guard let sample = try builder.sample(for: packet.dropFirst()) else { fatalError("Missing format") }
            if decoder == nil {
                let attrs = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
                precondition(VTDecompressionSessionCreate(allocator: nil, formatDescription: sample.formatDescription!,
                    decoderSpecification: nil, imageBufferAttributes: attrs as CFDictionary,
                    outputCallback: nil, decompressionSessionOut: &decoder) == noErr)
            }
            var decoded = false
            let status = VTDecompressionSessionDecodeFrame(decoder!, sampleBuffer: sample, flags: [],
                                                            infoFlagsOut: nil) { status, _, pixel, _, _ in
                guard status == noErr, let pixel else { fatalError("Decode failed") }
                CVPixelBufferLockBaseAddress(pixel, .readOnly)
                let y = CVPixelBufferGetBaseAddressOfPlane(pixel, 0)!.load(as: UInt8.self)
                CVPixelBufferUnlockBaseAddress(pixel, .readOnly)
                precondition(abs(Int(y) - values[index]) <= 4, "Unexpected frame \(index): \(y)")
                decoded = true
            }
            precondition(status == noErr && decoded)
        }
        print("PASS \(codec) limit=\(limit) latest frame, ordering, pause and resume")
    }
}
