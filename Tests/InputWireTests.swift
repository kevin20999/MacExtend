import Foundation
import Network

// Test only the loopback interface. No input events are posted to macOS.
@main final class InputWireTest {
    static func main() throws {
        let saved = Data(repeating: 7, count: 32)
        let wireless = LinkMode.wifi.pairedSecret(saved)!
        precondition(wireless.count == 32 && wireless != saved)
        precondition(LinkMode.thunderbolt.pairedSecret(saved) == saved)
        precondition(LinkMode.localNetwork.pairedSecret(saved) == nil)
        precondition(LinkMode.wifi.pairedSecret(nil) == nil)
        precondition(LinkMode.wifi.pairedSecret(Data()) == nil)
        let code = PairingCode(mode: .wifi, address: .loopback, port: 1234, secret: saved.prefix(16))
        precondition((try? PairingCode(text: code.text)) == nil)
        func session(_ key: Data, host: Bool) -> SessionCipher {
            SessionCipher(secret: key, clientNonce: saved.prefix(16), serverNonce: saved.suffix(16), isHost: host)
        }
        var sender = session(wireless, host: true)
        var receiver = session(LinkMode.wifi.pairedSecret(saved)!, host: false)
        var wrong = session(saved, host: false)
        let packet = try sender.seal(Data([1, 2]))
        precondition((try? wrong.open(packet)) == nil)
        precondition((try? receiver.open(packet)) == Data([1, 2]))
        precondition((try? receiver.open(packet)) == nil)
        print("PASS paired wireless keys and replay rejection")
        let test = try InputWireTest()
        try test.start()
        dispatchMain()
    }

    let listener: NWListener
    let address = LocalAddress(interface: "lo0", ip: .loopback)
    var receiver: FrameWire?
    var client: NWConnection?
    var packets: [Data] = []
    var delivered = 0
    var batches = 0
    var cycleSize = 0

    init() throws {
        listener = try NWListener(using: linkParameters(address: address))
    }

    func start() throws {
        listener.newConnectionHandler = { [self] connection in
            let wire = FrameWire(connection)
            receiver = wire
            wire.readingInput = true
            wire.onInputBatchEnd = { self.batches += 1 }
            wire.onClose = { [self] failure in
                precondition(delivered == packets.count && batches > 0, failure)
                precondition(failure == "收到无效的数据包。")
                print("PASS", delivered, "packets with partial headers, split bodies, bursts, video resumption and oversize rejection")
                client?.cancel()
                listener.cancel()
                exit(0)
            }
            wire.onPacket = { [self] packet in
                precondition(packet == packets[delivered], "Unexpected packet at \\(delivered)")
                delivered += 1
                if delivered % cycleSize == cycleSize - 2 { wire.readingInput = false }
                if delivered % cycleSize == 0 { wire.readingInput = true }
            }
            wire.start()
        }
        listener.stateUpdateHandler = { [self] state in
            switch state {
            case .ready:
                let socket = NWConnection(host: .ipv4(.loopback), port: listener.port!,
                                          using: linkParameters(address: address))
                client = socket
                socket.stateUpdateHandler = { state in
                    if case .ready = state { self.writeTestData() }
                }
                socket.start(queue: .main)
            case .failed(let error): fatalError(error.localizedDescription)
            default: break
            }
        }
        listener.start(queue: .main)
        DispatchQueue.main.asyncAfter(deadline: .now() + 7) { fatalError("Receive timeout") }
    }

    func writeTestData() {
        var stream = Data()
        let sizes = [42, 42, 67, 11, 2000, 42] + Array(repeating: 42, count: 120) + [30, 231251, 37]
        cycleSize = sizes.count
        for index in 0..<(cycleSize * 4) {
            let size = sizes[index % cycleSize]
            let message = Data(repeating: UInt8(truncatingIfNeeded: index), count: size)
            packets.append(message)
            withUnsafeBytes(of: UInt32(size).bigEndian) { stream.append(contentsOf: $0) }
            stream.append(message)
        }
        stream.append(contentsOf: [0, 0x40, 0, 1]) // 4 MiB + 1
        let chunks = [2, 4, 41, 3, 12, 53, 51, 1, 2, 1, 5, 6000, stream.count]
        for (index, length) in chunks.enumerated() {
            let part = Data(stream.prefix(length))
            stream.removeFirst(part.count)
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(index * 9)) {
                self.client?.send(content: part, completion: .contentProcessed { error in
                    precondition(error == nil)
                })
            }
        }
    }
}
