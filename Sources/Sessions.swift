import CoreGraphics
import CoreMedia
import Foundation
import Network

private let startMessage = Data([1])
private let startMessageWithPointer = Data([1, 1])
private let rememberWiredPairing: UInt8 = 2
private let frameTag: UInt8 = 2
private let acknowledgment = Data([3])
private let pointerTag: UInt8 = 4

final class HostSession {
    private enum NumericStage {
        case commitment
        case reveal(Data)
        case enterCode(String, StreamFormat)
        case approval(StreamFormat)
    }

    private let code: PairingCode?
    private let wiredTarget: UUID?
    private let wiredSecret: Data?
    private var proposedTrustKey: Data?
    private let version: Int
    private let numericExchange: NumericExchange?
    private var numericStage: NumericStage?
    private var badCodes = 0
    private let wire: FrameWire
    private let nonce = randomBytes(count: 16)
    private var cipher: SessionCipher?
    private var source: DisplaySource?
    private var pointer: PointerPublisher?
    private var stopped = false
    private var timer: Timer?
    private var deadline: Date?
    private var pendingFrames = 0
    private var deliveredFirstFrame = false
    private var size: VideoSize?
    private var useSeparatePointer = false
    var onDisplay: ((CGDirectDisplayID, VideoSize) -> Void)?
    var onVideo: ((VideoSize) -> Void)?
    var onStatus: ((String) -> Void)?
    var onStop: ((String) -> Void)?
    var onCaptureCounts: ((CaptureCounts) -> Void)?
    var onEnterNumericCode: (() -> Void)?
    var onAwaitingApproval: (() -> Void)?

    init(code: PairingCode, local: LocalAddress) {
        self.code = code
        self.wiredTarget = nil
        self.wiredSecret = nil
        self.version = code.version
        self.numericExchange = nil
        wire = FrameWire(NWConnection(host: .ipv4(code.address), port: code.port,
                                     using: linkParameters(address: local)))
    }

    init(nearby: NearbyReceiver, local: LocalAddress) {
        self.code = nil
        self.version = 3
        self.wiredTarget = nearby.wiredID
        self.wiredSecret = nearby.wiredID.flatMap { WiredTrust.read($0.uuidString) }
        self.numericExchange = wiredSecret == nil ? NumericExchange(isHost: true) : nil
        self.numericStage = wiredSecret == nil ? .commitment : nil
        wire = FrameWire(NWConnection(host: .ipv4(nearby.address), port: nearby.port,
                                     using: linkParameters(address: local)))
    }

    func start() {
        onStatus?("正在连接接收端…")
        deadline = Date().addingTimeInterval(9)
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            guard let self else { return }
            if let counts = self.source?.captureCounts { self.onCaptureCounts?(counts) }
            guard let limit = self.deadline, limit <= Date() else { return }
            if self.numericStage != nil {
                self.stop("数字配对超时，请重新连接。")
            } else {
                self.stop(self.cipher == nil
                    ? "接收端未应答。请检查连接码和两台 Mac 的网络连接。"
                    : "接收端等待画面超时，请重新连接。")
            }
        }
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
        wire.onReady = { [weak self] in
            guard let self else { return }
            if let exchange = self.numericExchange {
                self.wire.send(NumericMessage.hostCommitment.packet(exchange.commitment))
            } else if self.wiredSecret != nil {
                self.wire.send(NumericMessage.trustedHello.packet(self.nonce))
            } else {
                self.wire.send(self.nonce)
            }
        }
        wire.onPacket = { [weak self] in self?.receive($0) }
        wire.onClose = { [weak self] in self?.stop($0) }
        wire.start()
    }

    func stop(_ reason: String = "扩展屏已断开。") {
        guard !stopped else { return }
        stopped = true
        timer?.invalidate()
        pointer?.stop()
        pointer = nil
        wire.close()
        source?.stop()
        source = nil
        onStop?(reason)
    }

    func submitNumericCode(_ digits: String) {
        guard case .enterCode(let expected, let format) = numericStage else { return }
        guard digits.utf8.count == 6, digits.utf8.allSatisfy({ (48...57).contains($0) }) else {
            onStatus?("请输入接收端显示的 6 位数字。")
            return
        }
        guard digits == expected else {
            badCodes += 1
            if badCodes >= 3 {
                stop("连接数字多次不匹配，请重新发起配对。")
            } else {
                onStatus?("数字不匹配，请检查接收端显示的连接数字。")
            }
            return
        }
        do {
            numericStage = .approval(format)
            try sendStart()
            onAwaitingApproval?()
            onStatus?("等待接收端点「允许连接」。")
        } catch {
            stop(error.localizedDescription)
        }
    }

    private func receive(_ data: Data) {
        do {
            if let numericStage {
                try receiveNumeric(data, stage: numericStage)
            } else if cipher == nil {
                try authenticate(data)
            } else {
                guard try cipher?.open(data) == acknowledgment, pendingFrames > 0 else {
                    throw ConnectionProblem("收到了意外的接收端应答。")
                }
                pendingFrames -= 1
                deadline = pendingFrames == 0 ? nil : Date().addingTimeInterval(6)
                source?.allowNextFrame()
                if !deliveredFirstFrame, let size {
                    deliveredFirstFrame = true
                    onVideo?(size)
                }
            }
        } catch {
            stop(error.localizedDescription)
        }
    }

    private func receiveNumeric(_ data: Data, stage: NumericStage) throws {
        guard let exchange = numericExchange else { return }
        switch stage {
        case .commitment:
            guard data.count == 33, data.first == NumericMessage.receiverCommitment.rawValue else {
                throw ConnectionProblem("接收端不支持数字配对。")
            }
            numericStage = .reveal(Data(data.dropFirst()))
            wire.send(NumericMessage.hostReveal.packet(exchange.reveal))
        case .reveal(let commitment):
            guard data.count == 100, data.first == NumericMessage.receiverReveal.rawValue else {
                throw ConnectionProblem("数字配对的回应无效。")
            }
            let result = try exchange.finish(peerReveal: Data(data.dropFirst().prefix(64)), commitment: commitment)
            var cipher = result.cipher
            guard let format = StreamFormat(message: try cipher.open(Data(data.dropFirst(65))), version: 2) else {
                throw ConnectionProblem("接收端的视频设置无效。")
            }
            self.cipher = cipher
            proposedTrustKey = wiredTarget == nil ? nil : result.trustKey
            numericStage = .enterCode(result.code, format)
            deadline = Date().addingTimeInterval(60)
            onEnterNumericCode?()
            onStatus?("输入接收端显示的 6 位数字。")
        case .enterCode:
            throw ConnectionProblem("接收端在数字校验完成前发来了数据。")
        case .approval(let format):
            let accepted = Data([NumericMessage.receiverApproved.rawValue])
            let remembered = accepted + Data([rememberWiredPairing])
            let response = try cipher?.open(data)
            guard response == accepted || response == remembered else {
                throw ConnectionProblem("接收端未确认配对。")
            }
            if response == remembered, let wiredTarget, let proposedTrustKey {
                _ = WiredTrust.save(proposedTrustKey, as: wiredTarget.uuidString)
            }
            proposedTrustKey = nil
            numericStage = nil
            try startDisplay(format)
        }
    }

    private func authenticate(_ data: Data) throws {
        guard let secret = wiredSecret ?? code?.secret else { return }
        if wiredSecret != nil, data == Data([0]) {
            throw ConnectionProblem("接收端已忘记雷雳配对。请在菜单选择「忘记雷雳配对」后重新连接。")
        }
        guard data.count == (version == 1 ? 49 : 51) else {
            throw ConnectionProblem("接收端的握手消息无效。")
        }
        var cipher = SessionCipher(secret: secret, clientNonce: nonce,
                                  serverNonce: Data(data.prefix(16)), isHost: true)
        guard let config = try? cipher.open(Data(data.dropFirst(16))),
              let format = StreamFormat(message: config, version: min(version, 2)) else {
            if wiredTarget != nil {
                throw ConnectionProblem("雷雳配对已失效。请在菜单选择「忘记雷雳配对」后重新连接。")
            }
            throw ConnectionProblem("连接码与接收端不匹配。")
        }
        self.cipher = cipher
        try sendStart()
        try startDisplay(format)
    }

    private func sendStart() throws {
        useSeparatePointer = version >= 3 && PointerPublisher.supported
        var start = useSeparatePointer ? startMessageWithPointer : startMessage
        if proposedTrustKey != nil {
            start = Data([1, useSeparatePointer ? 1 : 0, rememberWiredPairing])
        }
        guard let packet = try cipher?.seal(start) else {
            throw ConnectionProblem("配对加密尚未就绪。")
        }
        wire.send(packet)
    }

    private func startDisplay(_ format: StreamFormat) throws {
        let size = format.size
        self.size = size
        deadline = Date().addingTimeInterval(16)
        guard #available(macOS 12.3, *) else {
            throw ConnectionProblem("主机需要 macOS 12.3 或更新版本。")
        }
        let source = try HostedDisplay(format: format, maxOutstandingFrames: version == 1 ? 1 : 4,
                                       showsCursor: !useSeparatePointer)
        self.source = source
        source.onDisplay = { [weak self] displayID in
            guard let self else { return }
            self.onDisplay?(displayID, size)
            if self.useSeparatePointer {
                let pointer = PointerPublisher(displayID: displayID) { [weak self] update, processed in
                    self?.sendPointer(update, processed: processed)
                }
                self.pointer = pointer
                pointer.start()
            }
        }
        source.onFrame = { [weak self] data in self?.sendFrame(data) }
        source.onError = { [weak self] in self?.stop($0) }
        onStatus?("正在创建扩展桌面…")
        try source.start()
    }

    private func sendFrame(_ data: Data) {
        do {
            guard let packet = try cipher?.seal(Data([frameTag]) + data) else { return }
            if pendingFrames == 0 { deadline = Date().addingTimeInterval(6) }
            pendingFrames += 1
            wire.send(packet)
        } catch {
            stop(error.localizedDescription)
        }
    }

    private func sendPointer(_ update: PointerUpdate, processed: @escaping () -> Void) {
        do {
            guard let packet = try cipher?.seal(Data([pointerTag]) + update.message) else { return }
            wire.send(packet, processed: processed)
        } catch {
            stop(error.localizedDescription)
        }
    }
}

final class ReceiverSession {
    private enum NumericStage {
        case reveal(NumericExchange, Data)
        case waitingForHost
        case approval
    }

    private let address: LocalAddress
    private let mode: LinkMode
    private let format: StreamFormat
    private let secret = randomBytes(count: 16)
    private var listener: NWListener?
    private var peer: FrameWire?
    private var cipher: SessionCipher?
    private var numericStage: NumericStage?
    private var numericPeer = false
    private var proposedTrustKey: Data?
    private let advertise: Bool
    private var builder: VideoSampleBuilder
    private var authenticated = false
    private var separatePointer = false
    private var receivedFirstFrame = false
    private var stopped = false
    var onCode: ((PairingCode) -> Void)?
    var onNumericCode: ((String) -> Void)?
    var onNumericApproval: (() -> Void)?
    var onSample: ((CMSampleBuffer, @escaping () -> Void) -> Void)?
    var onPointerMode: ((Bool) -> Void)?
    var onPointer: ((PointerUpdate) -> Void)?
    var onIdle: ((String) -> Void)?
    var onStop: ((String) -> Void)?

    init(address: LocalAddress, mode: LinkMode, format: StreamFormat, advertise: Bool = true) {
        self.address = address
        self.mode = mode
        self.format = format
        self.advertise = advertise
        self.builder = VideoSampleBuilder(codec: format.codec)
    }

    func start() throws {
        let listener = try NWListener(using: linkParameters(address: address), on: .any)
        self.listener = listener
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            guard let self, !self.stopped else { return }
            switch state {
            case .ready:
                guard let port = listener?.port else { return }
                if self.advertise {
                    listener?.service = NearbyReceiver.service(address: self.address, port: port, mode: self.mode)
                }
                self.onCode?(PairingCode(mode: self.mode, address: self.address.ip,
                                         port: port, secret: self.secret))
            case .failed(let error):
                self.stop("无法接收（\(error.localizedDescription)）。")
            default:
                break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self, !self.stopped, self.peer == nil else {
                connection.cancel()
                return
            }
            self.accept(connection)
        }
        listener.start(queue: .main)
    }

    func approveNumericPairing() {
        guard case .approval = numericStage, let peer else { return }
        do {
            var message = Data([NumericMessage.receiverApproved.rawValue])
            if let proposedTrustKey, WiredTrust.save(proposedTrustKey, as: WiredTrust.receiverAccount) {
                message.append(rememberWiredPairing)
            }
            proposedTrustKey = nil
            guard let approved = try cipher?.seal(message) else { return }
            numericStage = nil
            authenticated = true
            peer.send(approved)
            onPointerMode?(separatePointer)
        } catch {
            releasePeer(error.localizedDescription)
        }
    }

    func stop(_ message: String = "接收已停止。") {
        guard !stopped else { return }
        stopped = true
        listener?.cancel()
        listener = nil
        peer?.close()
        peer = nil
        onStop?(message)
    }

    private func accept(_ connection: NWConnection) {
        let wire = FrameWire(connection)
        peer = wire
        wire.onClose = { [weak self] in self?.releasePeer($0) }
        wire.onPacket = { [weak self] in self?.receive($0) }
        wire.start()
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(20)) { [weak self, weak wire] in
            guard let self, let wire, self.peer === wire, !self.numericPeer, !self.receivedFirstFrame else { return }
            self.releasePeer("未收到画面，等待主机重新连接。")
        }
    }

    private func receive(_ data: Data) {
        guard let peer else { return }
        do {
            if cipher == nil {
                if numericStage != nil || (data.count == 33 && data.first == NumericMessage.hostCommitment.rawValue) {
                    try receiveNumeric(data, from: peer)
                    return
                }
                let clientNonce: Data
                let sessionSecret: Data
                if data.count == 17, data.first == NumericMessage.trustedHello.rawValue {
                    guard mode == .thunderbolt, let saved = WiredTrust.read(WiredTrust.receiverAccount) else {
                        peer.send(Data([0]))
                        return
                    }
                    clientNonce = Data(data.dropFirst())
                    sessionSecret = saved
                } else {
                    guard data.count == 16 else { throw ConnectionProblem("握手数据无效。") }
                    clientNonce = data
                    sessionSecret = secret
                }
                let nonce = randomBytes(count: 16)
                var cipher = SessionCipher(secret: sessionSecret, clientNonce: clientNonce,
                                          serverNonce: nonce, isHost: false)
                peer.send(nonce + (try cipher.seal(format.message)))
                self.cipher = cipher
                return
            }
            guard let plaintext = try cipher?.open(data) else { return }
            if !authenticated {
                let remember = mode == .thunderbolt && numericPeer && plaintext.count == 3
                    && plaintext.first == 1 && plaintext.last == rememberWiredPairing
                    && plaintext[1] <= 1
                guard plaintext == startMessage || plaintext == startMessageWithPointer || remember else {
                    throw ConnectionProblem("主机没有完成配对。")
                }
                separatePointer = plaintext.count >= 2 && plaintext[1] == 1
                if !remember { proposedTrustKey = nil }
                if numericPeer {
                    guard case .waitingForHost = numericStage else {
                        throw ConnectionProblem("数字配对尚未完成。")
                    }
                    numericStage = .approval
                    onNumericApproval?()
                    return
                }
                authenticated = true
                onPointerMode?(separatePointer)
                return
            }
            if separatePointer, plaintext.first == pointerTag {
                guard let update = PointerUpdate(message: Data(plaintext.dropFirst())) else {
                    throw ConnectionProblem("收到无效的光标更新。")
                }
                onPointer?(update)
                return
            }
            guard plaintext.first == frameTag else { throw ConnectionProblem("视频消息无效。") }
            if let sample = try builder.sample(for: Data(plaintext.dropFirst())), let onSample {
                receivedFirstFrame = true
                onSample(sample) { [weak self, weak peer] in
                    guard let self, let peer, self.peer === peer else { return }
                    self.acknowledge(peer)
                }
            } else {
                acknowledge(peer)
            }
        } catch {
            releasePeer(authenticated ? error.localizedDescription : "等待主机连接。")
        }
    }

    private func receiveNumeric(_ data: Data, from peer: FrameWire) throws {
        switch numericStage {
        case nil:
            guard data.count == 33, data.first == NumericMessage.hostCommitment.rawValue else {
                throw ConnectionProblem("数字配对请求无效。")
            }
            numericPeer = true
            let exchange = NumericExchange(isHost: false)
            numericStage = .reveal(exchange, Data(data.dropFirst()))
            peer.send(NumericMessage.receiverCommitment.packet(exchange.commitment))
            DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(85)) { [weak self, weak peer] in
                guard let self, let peer, self.peer === peer, !self.receivedFirstFrame else { return }
                self.releasePeer("数字配对超时，等待下一次连接。")
            }
        case .reveal(let exchange, let commitment):
            guard data.count == 65, data.first == NumericMessage.hostReveal.rawValue else {
                throw ConnectionProblem("数字配对校验无效。")
            }
            let result = try exchange.finish(peerReveal: Data(data.dropFirst()), commitment: commitment)
            var cipher = result.cipher
            let config = try cipher.seal(format.message)
            self.cipher = cipher
            numericStage = .waitingForHost
            proposedTrustKey = mode == .thunderbolt ? result.trustKey : nil
            onNumericCode?(result.code)
            peer.send(NumericMessage.receiverReveal.packet(exchange.reveal + config))
        default:
            throw ConnectionProblem("数字配对状态无效。")
        }
    }

    private func acknowledge(_ peer: FrameWire) {
        do {
            if let confirmation = try cipher?.seal(acknowledgment) {
                peer.send(confirmation)
            }
        } catch {
            releasePeer(error.localizedDescription)
        }
    }

    private func releasePeer(_ reason: String) {
        peer?.close()
        peer = nil
        cipher = nil
        numericStage = nil
        numericPeer = false
        proposedTrustKey = nil
        builder = VideoSampleBuilder(codec: format.codec)
        authenticated = false
        separatePointer = false
        receivedFirstFrame = false
        if !stopped {
            onIdle?(reason)
        }
    }
}
