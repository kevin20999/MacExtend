import Darwin
import Foundation
import Network

// 169.254/16 can be shared by several adapters. Bind both the address and
// interface before connecting, so a route change can never move this socket.
private func endpoint(_ ip: IPv4Address, port: UInt16) -> sockaddr_in {
    var value = sockaddr_in()
    value.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    value.sin_family = sa_family_t(AF_INET)
    value.sin_port = port.bigEndian
    value.sin_addr.s_addr = ip.rawValue.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
    return value
}

private func withAddress<T>(_ value: inout sockaddr_in, _ block: (UnsafeMutablePointer<sockaddr>, socklen_t) -> T) -> T {
    withUnsafeMutablePointer(to: &value) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { block($0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
    }
}

private func boundSocket(_ local: LocalAddress) throws -> Int32 {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { throw ConnectionProblem("无法创建 USB-C 连接。") }
    var index = if_nametoindex(local.interface)
    var addr = endpoint(local.ip, port: 0)
    guard index > 0, LocalAddress.macUSB(local.interface),
          setsockopt(fd, IPPROTO_IP, IP_BOUND_IF, &index, 4) == 0,
          withAddress(&addr, { Darwin.bind(fd, $0, $1) }) == 0 else {
        Darwin.close(fd)
        throw ConnectionProblem("USB-C 网卡已变化，请重新连接。")
    }
    return fd
}

private final class Descriptor {
    let fd: Int32
    init(_ fd: Int32) { self.fd = fd }
    deinit { Darwin.close(fd) }
}

final class USBStream: StreamSocket {
    var ready: (() -> Void)?
    var failure: ((String) -> Void)?
    private let descriptor: Descriptor
    private let reader = DispatchQueue(label: "MacExtend.usb.read", qos: .userInteractive)
    private let writer = DispatchQueue(label: "MacExtend.usb.write", qos: .userInteractive)
    private var target: sockaddr_in?
    private var cancelled = false
    private var pending = 0

    convenience init(local: LocalAddress, ip: IPv4Address, port: NWEndpoint.Port) throws {
        self.init(try boundSocket(local))
        target = endpoint(ip, port: port.rawValue)
    }

    fileprivate init(_ fd: Int32) {
        descriptor = Descriptor(fd)
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, 4)
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, 4)
        setsockopt(fd, SOL_SOCKET, SO_KEEPALIVE, &one, 4)
        var wait: Int32 = 4
        setsockopt(fd, IPPROTO_TCP, TCP_CONNECTIONTIMEOUT, &wait, 4)
        setsockopt(fd, IPPROTO_TCP, TCP_KEEPALIVE, &wait, 4)
    }

    func start() {
        guard let target else { ready?(); return }
        writer.async { [weak self, descriptor] in
            var addr = target
            let connected = withAddress(&addr) { Darwin.connect(descriptor.fd, $0, $1) } == 0
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.cancelled else { return }
                if connected { self.ready?() } else { self.failure?("无法连接 USB-C 接收端。") }
            }
        }
    }

    func cancel() {
        guard !cancelled else { return }
        cancelled = true
        shutdown(descriptor.fd, SHUT_RDWR)
    }

    func write(_ data: Data, processed: (() -> Void)?) {
        guard !cancelled else { return }
        pending += data.count
        guard pending <= 24 * 1024 * 1024 else { failure?("USB-C 传输积压。"); return }
        writer.async { [weak self, descriptor] in
            let ok = data.withUnsafeBytes { bytes -> Bool in
                var offset = 0
                while offset < data.count {
                    let n = Darwin.send(descriptor.fd, bytes.baseAddress! + offset, data.count - offset, 0)
                    if n < 0 && errno == EINTR { continue }
                    guard n > 0 else { return false }
                    offset += n
                }
                return true
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.cancelled else { return }
                self.pending -= data.count
                if ok { processed?() } else { self.failure?("USB-C 连接中断。") }
            }
        }
    }

    func receive(minimum: Int, maximum: Int, completion: @escaping (Data?) -> Void) {
        reader.async { [weak self, descriptor] in
            var data = Data(count: maximum)
            let count = data.withUnsafeMutableBytes { bytes -> Int in
                var offset = 0
                while offset < minimum {
                    let n = recv(descriptor.fd, bytes.baseAddress! + offset, maximum - offset, 0)
                    if n < 0 && errno == EINTR { continue }
                    guard n > 0 else { return 0 }
                    offset += n
                }
                return offset
            }
            let result = count == 0 ? nil : Data(data.prefix(count))
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.cancelled else { return }
                completion(result)
            }
        }
    }
}

final class USBListener {
    let port: NWEndpoint.Port
    private let source: DispatchSourceRead
    private let service: NetService
    init(local: LocalAddress, accept: @escaping (FrameWire) -> Void) throws {
        let fd = try boundSocket(local)
        var addr = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        guard listen(fd, 3) == 0, withAddress(&addr, { p, _ in getsockname(fd, p, &length) }) == 0,
              let port = NWEndpoint.Port(rawValue: UInt16(bigEndian: addr.sin_port)),
              fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else {
            Darwin.close(fd)
            throw ConnectionProblem("无法监听 USB-C 网卡。")
        }
        self.port = port
        source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
        source.setCancelHandler { Darwin.close(fd) }
        source.setEventHandler {
            var remote = sockaddr_in()
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            let client = withAddress(&remote) { p, _ in Darwin.accept(fd, p, &len) }
            guard client >= 0 else { return }
            guard let ip = IPv4Address(withUnsafeBytes(of: &remote.sin_addr) { Data($0) }),
                  local.sharesSubnet(with: ip), ip != local.ip,
                  fcntl(client, F_SETFL, 0) == 0 else { Darwin.close(client); return }
            accept(FrameWire(socket: USBStream(client)))
        }
        source.resume()
        let label = String((Host.current().localizedName ?? "Mac").prefix(15)) + " USB-C"
        service = NetService(domain: "local.", type: NearbyReceiver.serviceType + ".", name: label, port: Int32(port.rawValue))
        updateRecord(local)
        service.publish()
    }
    func updateRecord(_ local: LocalAddress) {
        let txt = NearbyReceiver.record(address: local, port: port, mode: .usb).mapValues { Data($0.utf8) }
        service.setTXTRecord(NetService.data(fromTXTRecord: txt))
    }
    deinit { service.stop(); source.cancel() }
}
