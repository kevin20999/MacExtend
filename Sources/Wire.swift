import CryptoKit
import Darwin
import Foundation
import Network
import SystemConfiguration

struct ConnectionProblem: LocalizedError {
    let errorDescription: String?

    init(_ message: String) {
        errorDescription = message
    }
}

enum LinkMode: String {
    case thunderbolt = "T"
    case localNetwork = "L"
}

struct LocalAddress: Equatable {
    let interface: String
    let ip: IPv4Address
    var netmask: IPv4Address? = nil

    func sharesSubnet(with other: IPv4Address) -> Bool {
        guard let netmask else { return false }
        return zip(zip(ip.rawValue, other.rawValue), netmask.rawValue).allSatisfy {
            ($0.0.0 & $0.1) == ($0.0.1 & $0.1)
        }
    }

    static func available(for mode: LinkMode) -> [LocalAddress] {
        let bridgeNames = thunderboltInterfaces()
        var interfaces: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfaces) == 0, let interfaces else { return [] }
        defer { freeifaddrs(interfaces) }
        var addresses = [LocalAddress]()
        for item in sequence(first: interfaces, next: { $0.pointee.ifa_next }) {
            let entry = item.pointee
            let name = String(cString: entry.ifa_name)
            guard let address = entry.ifa_addr, address.pointee.sa_family == AF_INET,
                  entry.ifa_flags & UInt32(IFF_UP | IFF_RUNNING) == UInt32(IFF_UP | IFF_RUNNING)
            else { continue }
            switch mode {
            case .thunderbolt:
                guard bridgeNames.contains(name) else { continue }
            case .localNetwork:
                guard name.hasPrefix("en"), !bridgeNames.contains(name) else { continue }
            }
            var numeric = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(address, socklen_t(address.pointee.sa_len), &numeric,
                              socklen_t(numeric.count), nil, 0, NI_NUMERICHOST) == 0,
                  let ip = IPv4Address(String(cString: numeric)) else { continue }
            var netmask: IPv4Address?
            if let mask = entry.ifa_netmask,
               getnameinfo(mask, socklen_t(mask.pointee.sa_len), &numeric,
                           socklen_t(numeric.count), nil, 0, NI_NUMERICHOST) == 0 {
                netmask = IPv4Address(String(cString: numeric))
            }
            addresses.append(LocalAddress(interface: name, ip: ip, netmask: netmask))
        }
        return addresses.sorted { $0.interface < $1.interface }
    }

    private static func thunderboltInterfaces() -> Set<String> {
        var names: Set<String> = ["bridge0"]
        guard let prefs = SCPreferencesCreate(nil, "MacExtend" as CFString, nil),
              let services = SCNetworkServiceCopyAll(prefs) as? [SCNetworkService] else { return names }
        for service in services {
            guard let interface = SCNetworkServiceGetInterface(service),
                  let bsdName = SCNetworkInterfaceGetBSDName(interface) as String?,
                  let serviceName = SCNetworkServiceGetName(service) as String? else { continue }
            if serviceName.localizedCaseInsensitiveContains("Thunderbolt Bridge")
                || serviceName.contains("雷雳网桥") || serviceName.contains("雷靂橋接器") {
                names.insert(bsdName)
            }
        }
        return names
    }
}

struct PairingCode {
    let version: Int
    let mode: LinkMode
    let address: IPv4Address
    let port: NWEndpoint.Port
    let secret: Data

    var text: String {
        "MX\(version)\(mode.rawValue) \(address):\(port.rawValue) \(secret.base64EncodedString())"
    }

    init(mode: LinkMode, address: IPv4Address, port: NWEndpoint.Port, secret: Data, version: Int = 3) {
        self.version = version
        self.mode = mode
        self.address = address
        self.port = port
        self.secret = secret
    }

    init(text: String) throws {
        let parts = text.split(whereSeparator: \.isWhitespace)
        guard parts.count == 3, parts[0].hasPrefix("MX"), parts[0].count == 4,
              let version = Int(parts[0].dropFirst(2).prefix(1)), (1...3).contains(version),
              let mode = LinkMode(rawValue: String(parts[0].suffix(1))),
              let secret = Data(base64Encoded: String(parts[2])), secret.count == 16 else {
            throw ConnectionProblem("连接码无效。请从接收端复制完整的一行。")
        }
        let endpoint = parts[1].split(separator: ":")
        guard endpoint.count == 2, let address = IPv4Address(String(endpoint[0])),
              let number = UInt16(endpoint[1]), number > 0,
              let port = NWEndpoint.Port(rawValue: number) else {
            throw ConnectionProblem("连接码里的接收端地址无效。")
        }
        self.init(mode: mode, address: address, port: port, secret: secret, version: version)
    }
}

func randomBytes(count: Int) -> Data {
    var randomness = SystemRandomNumberGenerator()
    return Data((0..<count).map { _ in UInt8.random(in: .min ... .max, using: &randomness) })
}

func linkParameters(address: LocalAddress) -> NWParameters {
    let tcp = NWProtocolTCP.Options()
    tcp.noDelay = true
    tcp.enableKeepalive = true
    tcp.keepaliveIdle = 8
    tcp.keepaliveInterval = 2
    tcp.keepaliveCount = 3
    let parameters = NWParameters(tls: nil, tcp: tcp)
    parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(address.ip), port: .any)
    return parameters
}

struct SessionCipher {
    private let sendingKey: SymmetricKey
    private let receivingKey: SymmetricKey
    private var sent: UInt64 = 0
    private var received: UInt64 = 0

    init(secret: Data, clientNonce: Data, serverNonce: Data, isHost: Bool) {
        let salt = clientNonce + serverNonce
        let key = SymmetricKey(data: secret)
        let hostKey = HKDF<SHA256>.deriveKey(inputKeyMaterial: key, salt: salt,
            info: Data("MacExtend v1 host to receiver".utf8), outputByteCount: 32)
        let receiverKey = HKDF<SHA256>.deriveKey(inputKeyMaterial: key, salt: salt,
            info: Data("MacExtend v1 receiver to host".utf8), outputByteCount: 32)
        sendingKey = isHost ? hostKey : receiverKey
        receivingKey = isHost ? receiverKey : hostKey
    }

    mutating func seal(_ plaintext: Data) throws -> Data {
        var sequence = sent.bigEndian
        let index = withUnsafeBytes(of: &sequence) { Data($0) }
        let sealed = try ChaChaPoly.seal(plaintext, using: sendingKey, authenticating: index)
        sent += 1
        return sealed.combined
    }

    mutating func open(_ ciphertext: Data) throws -> Data {
        var sequence = received.bigEndian
        let index = withUnsafeBytes(of: &sequence) { Data($0) }
        let plaintext = try ChaChaPoly.open(ChaChaPoly.SealedBox(combined: ciphertext),
                                          using: receivingKey, authenticating: index)
        received += 1
        return plaintext
    }
}

// All socket callbacks and state transitions run on the main queue.
final class FrameWire {
    private let connection: NWConnection
    private var closed = false
    private static let maxPacketSize = 4 * 1024 * 1024
    // Only the receiver opts in, after approval of a shared input session.
    var readingInput = false
    var onInputBatchEnd: (() -> Void)?
    private var partial = Data()
    private var flushPending = false
    private var outstanding = 0
    private static let inputChunk = 2048
    var onReady: (() -> Void)?
    var onPacket: ((Data) -> Void)?
    var onClose: ((String) -> Void)?

    init(_ connection: NWConnection) {
        self.connection = connection
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.onReady?()
                self.readHeader()
            case .failed(let error):
                self.fail("连接中断（\(error.localizedDescription)）。")
            default:
                break
            }
        }
        connection.start(queue: .main)
    }

    func send(_ body: Data, processed: (() -> Void)? = nil) {
        guard !closed else { return }
        guard !body.isEmpty, body.count <= Self.maxPacketSize else {
            fail("要发送的数据大小超出限制。")
            return
        }
        var count = UInt32(body.count).bigEndian
        var packet = withUnsafeBytes(of: &count) { Data($0) }
        packet.append(body)
        connection.send(content: packet, completion: .contentProcessed { [weak self] error in
            if let error { self?.fail("发送中断（\(error.localizedDescription)）。") }
            else { processed?() }
        })
    }

    func close() {
        guard !closed else { return }
        closed = true
        connection.stateUpdateHandler = nil
        connection.cancel()
    }

    private func fail(_ message: String) {
        guard !closed else { return }
        close()
        onClose?(message)
    }

    private func readHeader() {
        if readingInput || !partial.isEmpty {
            readInput()
            return
        }
        read(count: 4) { [weak self] header in
            guard let self else { return }
            let count = header.reduce(0) { ($0 << 8) | Int($1) }
            guard count > 0, count <= Self.maxPacketSize else {
                self.fail("收到无效的数据包。")
                return
            }
            self.read(count: count) { [weak self] body in
                guard let self else { return }
                self.onPacket?(body)
                // Permission may have been granted during this ordinary read.
                if self.readingInput { self.onInputBatchEnd?() }
                self.readHeader()
            }
        }
    }

    // Keep a small bounded number of short reads ready. If the main queue
    // is busy, multiple completions can be drained in the same turn.
    private func readInput() {
        guard !closed else { return }
        let depth = readingInput ? 4 : 1
        while outstanding < depth {
            outstanding += 1
            connection.receive(minimumIncompleteLength: 1, maximumLength: Self.inputChunk) {
                [weak self] data, _, _, error in
                guard let self, !self.closed else { return }
                self.outstanding -= 1
                if let error {
                    self.fail("连接中断（\(error.localizedDescription)）。")
                } else if let data, !data.isEmpty {
                    self.consume(data)
                } else {
                    self.fail("另一台 Mac 已断开。")
                }
            }
        }
    }

    // A single queued flush covers completions already waiting on the main
    // queue. There is no timer and no wait for another packet to arrive.
    private func scheduleFlush() {
        guard !flushPending else { return }
        flushPending = true
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.closed else { return }
            self.flushPending = false
            self.onInputBatchEnd?()
        }
    }

    private func consume(_ data: Data) {
        partial.append(data)
        while partial.count >= 4 {
            let count = partial.prefix(4).reduce(0) { ($0 << 8) | Int($1) }
            guard count > 0, count <= Self.maxPacketSize else {
                fail("收到无效的数据包。")
                return
            }
            guard partial.count >= 4 + count else {
                // On return to video, drain already requested reads before
                // switching back to an exact-size read for a large frame.
                if outstanding == 0 && (!readingInput || count > Self.inputChunk) {
                    let remaining = 4 + count - partial.count
                    read(count: remaining) { [weak self] rest in self?.consume(rest) }
                } else if readingInput && count <= Self.inputChunk {
                    readInput()
                }
                return
            }
            let body = Data(partial.dropFirst(4).prefix(count))
            partial.removeFirst(count + 4)
            onPacket?(body)
            if closed { return }
            if readingInput { scheduleFlush() }
        }
        if readingInput || outstanding == 0 { readHeader() }
    }

    private func read(count: Int, completion: @escaping (Data) -> Void) {
        guard !closed else { return }
        connection.receive(minimumIncompleteLength: count, maximumLength: count) {
            [weak self] data, _, _, error in
            guard let self, !self.closed else { return }
            if let error {
                self.fail("连接中断（\(error.localizedDescription)）。")
            } else if let data, data.count == count {
                completion(data)
            } else {
                self.fail("另一台 Mac 已断开。")
            }
        }
    }
}
