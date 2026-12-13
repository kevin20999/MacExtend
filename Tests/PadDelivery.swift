import Foundation
import VideoToolbox

@main enum PadDelivery {
    static func main() throws {
        let host = NumericExchange(isHost: true)
        let pad = PadProtocol()
        precondition((try? pad.receive(Data([1]))) == nil)
        let commitment = try pad.receive(NumericMessage.hostCommitment.packet(host.commitment))
        precondition(commitment.count == 33 && commitment.first == 11)
        let reply = try pad.receive(NumericMessage.hostReveal.packet(host.reveal))
        precondition(reply.count == 100 && reply.first == 13)
        let result = try host.finish(peerReveal: Data(reply[1...64]), commitment: Data(commitment.dropFirst()))
        precondition(result.code == pad.code && result.code.count == 6)
        var cipher = result.cipher
        let config = try cipher.open(Data(reply.dropFirst(65)))
        precondition(config == pad.format.message)
        let ack = try cipher.open(pad.receive(cipher.seal(Data([1]))))
        precondition(ack == Data([14]) && pad.code == nil)
        let encoder = try VideoEncoder(format: pad.format, fps: 30)
        let buffer = image(110, size: pad.format.size)
        var decoded = false
        pad.onFrame = { sample in
            guard let desc = sample.formatDescription else { fatalError() }
            var session: VTDecompressionSession?
            precondition(VTDecompressionSessionCreate(allocator: nil, formatDescription: desc,
                decoderSpecification: nil, imageBufferAttributes: nil, outputCallback: nil, decompressionSessionOut: &session) == 0)
            let status = VTDecompressionSessionDecodeFrame(session!, sampleBuffer: sample, flags: [], infoFlagsOut: nil) {
                status, _, output, _, _ in
                guard status == 0, let output else { fatalError() }
                decoded = CVPixelBufferGetWidth(output) == 2048 && CVPixelBufferGetHeight(output) == 1536
            }
            precondition(status == 0)
            VTDecompressionSessionWaitForAsynchronousFrames(session!)
            VTDecompressionSessionInvalidate(session!)
        }
        var done = false
        encoder.encode(buffer, at: .zero, forceKeyframe: true) { frame in
            let body = try! cipher.seal(frame.get()!)
            let receipt = try! cipher.open(pad.receive(body))
            precondition(receipt == Data([3]) && decoded)
            precondition((try? pad.receive(body)) == nil)
            let tap = try! cipher.open(pad.tap(x: 0, y: 65535)!)
            precondition(tap == Data([20,0,0,255,255]))
            done = true
        }
        let deadline = Date().addingTimeInterval(6)
        while !done && Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
        precondition(done)
        print("PASS iPad numeric pairing, encrypted 2048x1536 H.264 encode/decode, acknowledgment, replay rejection and tap")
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
}
