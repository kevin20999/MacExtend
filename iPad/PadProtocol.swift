import Foundation
import CoreMedia

// One fresh exchange per foreground session. The Mac checks the six digits;
// the iPad confirms the same digits before accepting any video.
final class PadProtocol {
    private enum State { case hello, reveal(Data), approval, streaming }
    private var state = State.hello
    private let exchange = NumericExchange(isHost: false)
    private var cipher: SessionCipher?
    private let builder = VideoSampleBuilder(codec: .h264)
    let format = StreamFormat(size: VideoSize(width: 2048, height: 1536)!, highDPI: true)
    var code: String?
    var onFrame: ((CMSampleBuffer) throws -> Void)?
    var streaming: Bool { if case .streaming = state { return true }; return false }

    func receive(_ packet: Data) throws -> Data {
        let invalid = ConnectionProblem("配对或画面数据无效，请重新连接。")
        switch state {
        case .hello:
            guard packet.count == 33, packet.first == NumericMessage.hostCommitment.rawValue else { throw invalid }
            state = .reveal(Data(packet.dropFirst()))
            return NumericMessage.receiverCommitment.packet(exchange.commitment)
        case .reveal(let commitment):
            guard packet.count == 65, packet.first == NumericMessage.hostReveal.rawValue else { throw invalid }
            let result = try exchange.finish(peerReveal: Data(packet.dropFirst()), commitment: commitment)
            cipher = result.cipher
            code = result.code
            state = .approval
            return try NumericMessage.receiverReveal.packet(exchange.reveal + cipher!.seal(format.message))
        case .approval:
            guard try cipher?.open(packet) == Data([1]) else { throw invalid }
            state = .streaming
            code = nil
            return try cipher!.seal(Data([NumericMessage.receiverApproved.rawValue]))
        case .streaming:
            guard let bytes = try cipher?.open(packet), bytes.first == 2,
                  let sample = try builder.sample(for: bytes.dropFirst()),
                  let desc = CMSampleBufferGetFormatDescription(sample) else { throw invalid }
            let size = CMVideoFormatDescriptionGetDimensions(desc)
            guard size.width == format.size.width, size.height == format.size.height else { throw invalid }
            try onFrame?(sample)
            return try cipher!.seal(Data([3]))
        }
    }

    func tap(x: UInt16, y: UInt16) throws -> Data? {
        guard streaming else { return nil }
        return try cipher?.seal(Data([20, UInt8(x >> 8), UInt8(x & 255), UInt8(y >> 8), UInt8(y & 255)]))
    }
}
