import AppKit
import CoreGraphics
import CoreMedia
import Foundation
import Network
import OSLog

private let startMessage = Data([1])
private let startMessageWithPointer = Data([1, 1])
private let rememberWiredPairing: UInt8 = 2
private let acknowledgment = Data([3])
private let pointerTag: UInt8 = 4
private let desktopSlideTag: UInt8 = 8

final class HostSession {
    private enum NumericStage {
        case commitment
        case reveal(Data)
        case enterCode(String, StreamFormat)
        case approval(StreamFormat)
    }

    let connectionUse: ConnectionUse
    private var isPad = false
    private var peerAudio = false
    private var brightnessKeys: BrightnessKeys?
    private var brightnessDisplay: CGDirectDisplayID?
    private var speaker: SpeakerSender?
    private var queuedAudio = 0
    var onAudioFailure: ((String) -> Void)?
    var canPlayAudio: Bool {
        if #available(macOS 14.2, *) { return link.allowsSpeakerSync && trustedConnection && peerAudio && deliveredFirstFrame }
        return false
    }

    var onAudioReady: (() -> Void)?
    func forwardAudio(_ data: Data, target: Double, gain: UInt8) {
        guard !stopped, !powerPaused, canPlayAudio else { return }
        speaker?.forward(data, target: target, gain: gain)
    }

    func setAudio(_ enabled: Bool) {
        guard canPlayAudio, enabled else {
            speaker?.stop()
            speaker = nil
            return
        }
        let sender = speaker ?? SpeakerSender(receiver: wiredTarget)
        sender.onReady = onAudioReady
        guard speaker == nil else { return }
        speaker = sender
        sender.failure = { [weak self] message in
            self?.setAudio(false)
            self?.onAudioFailure?(message)
        }
        sender.send = { [weak self] data in
            guard let self, !self.stopped else { return }
            if data.first == SpeakerPacket.pcm && self.queuedAudio >= 12 { return }
            do {
                guard let packet = try self.cipher?.seal(data) else { return }
                self.queuedAudio += 1
                self.wire.send(packet) { [weak self] in self?.queuedAudio -= 1 }
            } catch { self.stop(error.localizedDescription) }
        }
        sender.start()
    }
    var padTap: ((UInt16, UInt16) -> Void)?
    private let code: PairingCode?
    private let wiredTarget: UUID?
    private let link: LinkMode
    private let peerSupportsSharedInput: Bool
    private let peerSupportsCompactMove: Bool
    private let peerSupportsResumeFrame: Bool
    private let peerSupportsPersistentVideo: Bool
    let supportsDesktopSlide: Bool
    private var trustedConnection = false
    private var filePeer: NearbyReceiver?
    var onDisks: (([String: Bool]) -> Void)?
    func watchDisks(_ names: [String]) {
        guard !stopped, verifiedFilePeer?.supportsDiskSync == true,
              let payload = try? JSONEncoder().encode(names), payload.count <= 16384 else { return }
        sendSharedInputPacket(Data([36]) + payload)
    }
    var onScreen: ((ScreenState) -> Void)?
    func screen(_ cmd: ScreenCommand) {
        guard !stopped, deliveredFirstFrame, verifiedFilePeer?.supportsScreenControl == true else { return }
        sendSharedInputPacket(Data([38, cmd.rawValue]))
    }
    var verifiedFilePeer: NearbyReceiver? { trustedConnection ? filePeer : nil }
    private var sharedInputActive = false
    private let sharedInputEncoder = JSONEncoder()
    var canShareInput: Bool {
        connectionUse.sharesInput && trustedConnection && peerSupportsSharedInput
            && deliveredFirstFrame
    }
    var supportsCombinedDesktopSpaces: Bool { connectionUse == .combined && peerSupportsPersistentVideo }
    var onDesktopMotion: (() -> Void)?
    var onPointerBoundary: (() -> Void)?
    var onSharedInputStatus: ((SharedInputProtocol.Result) -> Void)?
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
        self.link = code.mode
        self.connectionUse = .display
        self.wiredTarget = nil
        self.wiredSecret = nil
        self.peerSupportsSharedInput = false
        self.peerSupportsCompactMove = false
        self.peerSupportsResumeFrame = false
        self.peerSupportsPersistentVideo = false
        self.supportsDesktopSlide = false
        self.version = code.version
        self.numericExchange = nil
        wire = FrameWire(NWConnection(host: .ipv4(code.address), port: code.port,
                                     using: linkParameters(address: local)))
    }

    init(nearby: NearbyReceiver, local: LocalAddress, connectionUse: ConnectionUse = .display) throws {
        self.code = nil
        filePeer = nearby
        peerAudio = nearby.supportsAudio
        self.link = nearby.mode
        self.connectionUse = connectionUse
        self.version = 3
        self.wiredTarget = nearby.wiredID
        self.peerSupportsSharedInput = nearby.supportsSharedInput
        self.peerSupportsCompactMove = nearby.supportsCompactMove
        self.peerSupportsResumeFrame = nearby.supportsResumeFrame
        self.peerSupportsPersistentVideo = nearby.supportsPersistentVideo
        self.supportsDesktopSlide = connectionUse == .combined && nearby.supportsDesktopSlide
        self.wiredSecret = nearby.mode.pairedSecret(nearby.wiredID.flatMap { WiredTrust.read($0.uuidString) })
        self.numericExchange = wiredSecret == nil ? NumericExchange(isHost: true) : nil
        self.numericStage = wiredSecret == nil ? .commitment : nil
        if nearby.mode == .usb {
            wire = FrameWire(socket: try USBStream(local: local, ip: nearby.address, port: nearby.port))
        } else {
            wire = FrameWire(NWConnection(host: .ipv4(nearby.address), port: nearby.port,
                                         using: linkParameters(address: local, mode: nearby.mode)))
        }
    }

    init(padEndpoint: NWEndpoint) {
        code = nil
        link = .localNetwork
        connectionUse = .display
        version = 2
        wiredTarget = nil
        peerSupportsSharedInput = false
        peerSupportsCompactMove = false
        peerSupportsResumeFrame = false
        peerSupportsPersistentVideo = false
        supportsDesktopSlide = false
        wiredSecret = nil
        numericExchange = NumericExchange(isHost: true)
        numericStage = .commitment
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 8
        let params = NWParameters(tls: nil, tcp: tcp)
        params.requiredInterfaceType = .wifi
        wire = FrameWire(NWConnection(to: padEndpoint, using: params))
        isPad = true
    }

    func start() {
        guard link != .wifi || wiredSecret != nil else {
            stop("请先用 USB-C 或雷雳线完成一次配对，再连接 Wi-Fi。")
            return
        }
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
        brightnessKeys = nil
        speaker?.stop()
        speaker = nil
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
                let plaintext = try cipher?.open(data)
                if let plaintext, plaintext.first == 39 {
                    if plaintext.count == 2, deliveredFirstFrame, verifiedFilePeer?.supportsScreenControl == true {
                        onScreen?(ScreenState(rawValue: plaintext[1]))
                    }
                    return
                }
                if let plaintext, plaintext.first == 37, verifiedFilePeer?.supportsDiskSync == true {
                    if plaintext.count <= 32768, let state = try? JSONDecoder().decode([String: Bool].self, from: plaintext.dropFirst()) {
                        onDisks?(state)
                    }
                    return
                }
                if canPlayAudio, let plaintext, plaintext.first == SpeakerPacket.pong {
                    speaker?.reply(plaintext)
                    return
                }
                if isPad, deliveredFirstFrame, let p = plaintext, p.count == 5, p.first == 20 {
                    padTap?(UInt16(p[1]) << 8 | UInt16(p[2]), UInt16(p[3]) << 8 | UInt16(p[4]))
                    return
                }
                if canShareInput, let plaintext, plaintext.count == 2,
                   plaintext.first == SharedInputProtocol.response,
                   let result = SharedInputProtocol.Result(rawValue: plaintext[1]) {
                    sharedInputActive = result == .active
                    onSharedInputStatus?(result)
                    return
                }
                guard plaintext == acknowledgment, pendingFrames > 0 else {
                    throw ConnectionProblem("收到了意外的接收端应答。")
                }
                pendingFrames -= 1
                deadline = pendingFrames == 0 ? nil : Date().addingTimeInterval(6)
                source?.allowNextFrame()
                if !deliveredFirstFrame, let size {
                    deliveredFirstFrame = true
                    onVideo?(size)
                    enableBrightnessIfReady()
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
            if isPad && (format.size.width != 2048 || format.size.height != 1536 || !format.highDPI || format.codec != .h264) {
                throw ConnectionProblem("iPad 画面格式不匹配。")
            }
            self.cipher = cipher
            proposedTrustKey = wiredTarget == nil ? nil : result.trustKey
            numericStage = .enterCode(result.code, format)
            deadline = Date().addingTimeInterval(60)
            onEnterNumericCode?()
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
                trustedConnection = true
            }
            proposedTrustKey = nil
            numericStage = nil
            try startMode(format)
        }
    }

    private func authenticate(_ data: Data) throws {
        guard let secret = wiredSecret ?? code?.secret else { return }
        if wiredSecret != nil, data == Data([0]) {
            throw ConnectionProblem("接收端已忘记有线配对。请在菜单选择「忘记有线配对」后重新连接。")
        }
        guard data.count == (version == 1 ? 49 : 51) else {
            throw ConnectionProblem("接收端的握手消息无效。")
        }
        var cipher = SessionCipher(secret: secret, clientNonce: nonce,
                                  serverNonce: Data(data.prefix(16)), isHost: true)
        guard let config = try? cipher.open(Data(data.dropFirst(16))),
              let format = StreamFormat(message: config, version: min(version, 2)) else {
            if wiredTarget != nil {
                throw ConnectionProblem("有线配对已失效。请在菜单选择「忘记有线配对」后重新连接。")
            }
            throw ConnectionProblem("连接码与接收端不匹配。")
        }
        self.cipher = cipher
        trustedConnection = wiredSecret != nil
        try sendStart()
        try startMode(format)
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

    private func startMode(_ format: StreamFormat) throws {
        if connectionUse == .combined, trustedConnection, peerSupportsPersistentVideo {
            sendSharedInputPacket(Data([SharedInputProtocol.request, SharedInputProtocol.prepareCombined]))
        }
        let size = format.size
        self.size = size
        deadline = Date().addingTimeInterval(16)
        guard #available(macOS 12.3, *) else {
            throw ConnectionProblem("主机需要 macOS 12.3 或更新版本。")
        }
        let wired = link.isCable
        let limit = isPad ? 2 : version == 1 ? 1 : (wired ? 3 : (link == .wifi ? 2 : 4))
        let source = try HostedDisplay(format: format, maxOutstandingFrames: limit,
                                       showsCursor: !useSeparatePointer, wired: wired, pad: isPad,
                                       preferMain10: link == .thunderbolt && filePeer?.supportsMain10 == true)
        self.source = source
        source.onDisplay = { [weak self] displayID in
            guard let self else { return }
            self.brightnessDisplay = displayID
            self.onDisplay?(displayID, size)
            self.enableBrightnessIfReady()
            if self.useSeparatePointer {
                let pointer = PointerPublisher(displayID: displayID) { [weak self] update, processed in
                    self?.sendPointer(update, processed: processed)
                }
                pointer.checkBoundary = { [weak self] in self?.onPointerBoundary?() }
                self.pointer = pointer
                pointer.start()
            }
        }
        source.onFrame = { [weak self] data in self?.sendFrame(data) }
        source.onError = { [weak self] in self?.stop($0) }
        onStatus?("正在创建扩展桌面…")
        try source.start()
    }

    // ScreenCaptureKit can deliver a frame before its start completion callback.
    private func enableBrightnessIfReady() {
        guard !stopped, deliveredFirstFrame, trustedConnection, filePeer?.supportsBrightness == true,
              let display = brightnessDisplay, brightnessKeys == nil else { return }
        guard CGPreflightPostEventAccess() || CGRequestPostEventAccess() else {
            onStatus?("请在「隐私与安全性 → 辅助功能」允许 Mac 扩展屏，重新连接后即可调节亮度。")
            return
        }
        brightnessKeys = BrightnessKeys(display: display) { [weak self] step in
            self?.sendSharedInputPacket(Data([PanelBacklight.tag, step]))
        }
        if brightnessKeys == nil { onStatus?("亮度键未启用，请检查辅助功能权限后重连。") }
    }

    private func sendFrame(_ data: Data) {
        do {
            guard let packet = try cipher?.seal(data) else { return }
            if pendingFrames == 0 { deadline = Date().addingTimeInterval(6) }
            pendingFrames += 1
            wire.send(packet)
        } catch {
            stop(error.localizedDescription)
        }
    }

    private var desktopPaused = false
    private var powerPaused = false
    func setPowerPaused(_ paused: Bool) {
        guard paused != powerPaused else { return }
        powerPaused = paused
        setVideoOutputPaused(desktopPaused)
    }
    func setVideoOutputPaused(_ paused: Bool) {
        desktopPaused = paused
        let paused = desktopPaused || powerPaused
        source?.setVideoOutputPaused(paused)
        pointer?.setBoundaryOnly(paused)
    }

    func trackDesktopSlide(_ enabled: Bool) {
        guard supportsDesktopSlide, canShareInput else { return }
        if enabled {
            source?.onDesktopSlide = { [weak self] fraction in
                self?.onDesktopMotion?()
                self?.sendDesktopSlide(fraction)
            }
        } else if source?.onDesktopSlide != nil {
            source?.onDesktopSlide = nil
            sendDesktopSlide(0)
        }
    }

    private func sendDesktopSlide(_ fraction: CGFloat) {
        let distance = UInt16((abs(fraction) * CGFloat(UInt16.max)).rounded())
        sendSharedInputPacket(Data([desktopSlideTag, fraction < 0 ? 1 : 0,
                                    UInt8(distance >> 8), UInt8(truncatingIfNeeded: distance)]))
    }

    func requestSharedInput(_ active: Bool, videoPaused: Bool = false, lockOnly: Bool = false) {
        guard canShareInput else { return }
        if !active { sharedInputActive = false }
        let start: UInt8 = videoPaused && peerSupportsResumeFrame ? SharedInputProtocol.controlWithResumeFrame : 1
        sendSharedInputPacket(Data([SharedInputProtocol.request, active ? (lockOnly ? SharedInputProtocol.lockControl : start) : 0]))
    }

    func sendSharedInput(_ event: SharedInputEvent) {
        guard sharedInputActive else { return }
        if peerSupportsCompactMove, let move = event.compactMove {
            sendSharedInputPacket(move)
        } else if let payload = try? sharedInputEncoder.encode(event) {
            sendSharedInputPacket(Data([SharedInputProtocol.event]) + payload)
        }
    }

    private func sendSharedInputPacket(_ payload: Data) {
        do {
            if let packet = try cipher?.seal(payload) { wire.send(packet) }
        } catch {
            stop(error.localizedDescription)
        }
    }

    private func sendPointer(_ update: PointerUpdate, processed: @escaping () -> Void) {
        onPointerBoundary?()
        do {
            guard let packet = try cipher?.seal(Data([pointerTag]) + update.message) else { return }
            wire.send(packet, processed: processed)
        } catch {
            stop(error.localizedDescription)
        }
    }
}

final class ReceiverSession {
    private var diskWatch: DiskWatch?
    private let speakers = SpeakerReceiver()
    private enum NumericStage {
        case reveal(NumericExchange, Data)
        case waitingForHost
        case approval
    }

    private let address: LocalAddress?
    private let requestedMode: LinkMode
    private var mode: LinkMode
    private let format: StreamFormat
    private let secret = randomBytes(count: 16)
    private var listeners: [LinkMode: NWListener] = [:]
    private var bound: [LinkMode: LocalAddress] = [:]
    private var usb: USBListener?
    private var watcher: Timer?
    private var peer: FrameWire?
    private var cipher: SessionCipher?
    private var numericStage: NumericStage?
    private var numericPeer = false
    private var proposedTrustKey: Data?
    private let advertise: Bool
    private var builder: VideoSampleBuilder
    private var authenticated = false
    private var trustedConnection = false
    private var sharedInputActive = false
    private let sharedInputDecoder = JSONDecoder()
    private var moves = SharedMoveBatch()

    private var sharedInputRequest: UUID?
    var onCombinedVideo: (() -> Void)?
    private var combinedVideo = false
    private(set) var resumeWithKeyframe = false
    var onDesktopSlide: ((CGFloat) -> Void)?
    var onSharedInputStart: ((Bool, @escaping (SharedInputProtocol.Result) -> Void) -> Void)?
    var onSharedInputEvent: ((SharedInputEvent) -> Void)?
    var onSharedInputStop: ((Bool) -> Void)?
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

    init(address: LocalAddress?, mode: LinkMode, format: StreamFormat, advertise: Bool = true) {
        self.address = address
        self.mode = mode
        self.requestedMode = mode
        self.format = format
        self.advertise = advertise
        self.builder = VideoSampleBuilder(codec: format.codec)
    }

    private var displayObserver: NSObjectProtocol?
    private var lastProfile = MacProfile.local

    private func refreshDisplayAdvertisement() {
        let profile = MacProfile.local
        guard !stopped, advertise, lastProfile != profile else { return }
        lastProfile = profile
        for (link, listener) in listeners {
            if let address = bound[link], let port = listener.port {
                listener.service = NearbyReceiver.service(address: address, port: port, mode: link,
                                                         main10: link == .thunderbolt && Main10Video.canDecode)
            }
        }
        if let address = bound[.usb] { usb?.updateRecord(address) }
    }

    deinit {
        if let displayObserver { NotificationCenter.default.removeObserver(displayObserver) }
    }

    func start() throws {
        if advertise {
            displayObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
            ) { [weak self] _ in self?.refreshDisplayAdvertisement() }
        }
        if requestedMode == .automatic {
            refreshLinks()
            watcher = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
                self?.linkScan.refresh { [weak self] snapshot in
                    self?.refreshLinks(snapshot)
                }
            }
        } else {
            guard let address else { throw ConnectionProblem("等待网络接口。") }
            try listen(address, requestedMode)
        }
    }

    private let linkScan = LinkScan()

    private func refreshLinks(_ snapshot: [LinkMode: [LocalAddress]]? = nil) {
        guard !stopped else { return }
        for link in LinkMode.priority {
            let next = (snapshot?[link] ?? LocalAddress.available(for: link)).first
            guard bound[link] != next else { continue }
            if mode == link && peer != nil { releasePeer("连接方式已变化，等待主机。") }
            listeners.removeValue(forKey: link)?.cancel()
            if link == .usb { usb = nil }
            bound[link] = nil
            if let next {
                do { try listen(next, link) }
                catch { if bound.isEmpty { onIdle?(error.localizedDescription) } }
            }
        }
    }

    private func listen(_ local: LocalAddress, _ link: LinkMode) throws {
        if link == .usb {
            let listener = try USBListener(local: local) { [weak self] wire in
                guard let self, self.bound[link] == local else { wire.close(); return }
                self.accept(wire, link)
            }
            usb = listener
            bound[link] = local
            if peer == nil { onCode?(PairingCode(mode: link, address: local.ip, port: listener.port, secret: secret)) }
            return
        }
        let listener = try NWListener(using: linkParameters(address: local, mode: link), on: .any)
        listeners[link] = listener
        bound[link] = local
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            guard let self, let listener, !self.stopped, self.listeners[link] === listener else { return }
            switch state {
            case .ready:
                guard let port = listener.port else { return }
                if self.advertise {
                    listener.service = NearbyReceiver.service(address: local, port: port, mode: link,
                                                             main10: link == .thunderbolt && Main10Video.canDecode)
                }
                if self.peer == nil {
                    self.onCode?(PairingCode(mode: link, address: local.ip, port: port, secret: self.secret))
                }
            case .failed(let error):
                self.listeners.removeValue(forKey: link)?.cancel()
                self.bound[link] = nil
                if self.requestedMode != .automatic { self.stop("无法接收（\(error.localizedDescription)）。") }
            default: break
            }
        }
        listener.newConnectionHandler = { [weak self, weak listener] connection in
            guard let self, let listener, self.listeners[link] === listener else { connection.cancel(); return }
            if link == .wifi {
                guard case .hostPort(.ipv4(let ip), _) = connection.endpoint,
                      local.sharesSubnet(with: ip), WiredTrust.read(WiredTrust.receiverAccount) != nil else {
                    connection.cancel()
                    return
                }
            }
            self.accept(FrameWire(connection), link)
        }
        listener.start(queue: .main)
    }

    func declineNumericPairing() {
        guard case .approval = numericStage else { return }
        releasePeer("已拒绝本次连接，正在等待主机。")
    }

    func approveNumericPairing() {
        guard case .approval = numericStage, let peer else { return }
        do {
            var message = Data([NumericMessage.receiverApproved.rawValue])
            if let proposedTrustKey, WiredTrust.save(proposedTrustKey, as: WiredTrust.receiverAccount) {
                message.append(rememberWiredPairing)
                trustedConnection = true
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
        speakers.stop()
        stopSharedInput(resumeVideo: false)
        watcher?.invalidate()
        if let displayObserver { NotificationCenter.default.removeObserver(displayObserver); self.displayObserver = nil }
        usb = nil
        listeners.values.forEach { $0.cancel() }
        listeners.removeAll()
        bound.removeAll()
        peer?.close()
        diskWatch = nil
        peer = nil
        onStop?(message)
    }

    private func accept(_ wire: FrameWire, _ link: LinkMode) {
        guard !stopped, peer == nil else { wire.close(); return }
        mode = link
        peer = wire
        wire.onInputBatchEnd = { [weak self] in self?.deliverMove() }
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
                if mode == .wifi && (data.count != 17 || data.first != NumericMessage.trustedHello.rawValue) {
                    throw ConnectionProblem("Wi-Fi 仅接受已配对的主机。")
                }
                if numericStage != nil || (data.count == 33 && data.first == NumericMessage.hostCommitment.rawValue) {
                    try receiveNumeric(data, from: peer)
                    return
                }
                let clientNonce: Data
                let sessionSecret: Data
                if data.count == 17, data.first == NumericMessage.trustedHello.rawValue {
                    guard let saved = mode.pairedSecret(WiredTrust.read(WiredTrust.receiverAccount)) else {
                        peer.send(Data([0]))
                        return
                    }
                    clientNonce = Data(data.dropFirst())
                    sessionSecret = saved
                    trustedConnection = true
                } else {
                    guard mode != .usb, requestedMode != .automatic, data.count == 16 else { throw ConnectionProblem("握手数据无效。") }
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
                let remember = mode.isCable && numericPeer && plaintext.count == 3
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
            // Authenticate every packet in order. Only adjacent absolute
            // moves may replace each other. Clicks and drags are barriers.
            if peer.readingInput, sharedInputActive, mode.supportsTrustedInput, trustedConnection,
               let move = SharedInputEvent.decodeMove(plaintext) {
                if let prior = moves.store(move) { onSharedInputEvent?(prior) }
                return
            }
            deliverMove()
            if plaintext.first == 38 {
                if trustedConnection, mode.supportsTrustedInput, receivedFirstFrame, plaintext.count == 2,
                   let command = ScreenCommand(rawValue: plaintext[1]) { onScreenCommand?(command) }
                return
            }
            if plaintext.first == 36 {
                guard trustedConnection, receivedFirstFrame, mode == .wifi || mode == .thunderbolt,
                      plaintext.count <= 16385,
                      let names = try? JSONDecoder().decode([String].self, from: plaintext.dropFirst()) else { return }
                diskWatch = nil
                if !names.isEmpty {
                    diskWatch = DiskWatch(names: Set(names)) { [weak self, weak peer] state in
                        guard let self, let peer, self.peer === peer,
                              let payload = try? JSONEncoder().encode(state),
                              let packet = try? self.cipher?.seal(Data([37]) + payload) else { return }
                        peer.send(packet)
                    }
                }
                return
            }
            if plaintext.first == PanelBacklight.tag {
                if trustedConnection, mode.supportsTrustedInput, receivedFirstFrame {
                    PanelBacklight.adjust(plaintext)
                }
                return
            }
            if plaintext.first == SharedInputProtocol.request || plaintext.first == SharedInputProtocol.event {
                try receiveSharedInput(plaintext, from: peer)
                return
            }
            if trustedConnection, receivedFirstFrame, let tag = plaintext.first,
               tag == SpeakerPacket.ping || tag == SpeakerPacket.pcm || tag == SpeakerPacket.stop {
                // Ignore audio from older peers on other links without dropping video.
                guard mode.allowsSpeakerSync else { return }
                if let response = speakers.receive(plaintext), let packet = try cipher?.seal(response) {
                    peer.send(packet)
                }
                return
            }
            if plaintext.first == desktopSlideTag {
                guard combinedVideo, trustedConnection, receivedFirstFrame,
                      plaintext.count == 4, plaintext[1] <= 1 else {
                    throw ConnectionProblem("桌面滑动消息无效。")
                }
                let distance = UInt16(plaintext[2]) << 8 | UInt16(plaintext[3])
                let fraction = CGFloat(distance) / CGFloat(UInt16.max)
                onDesktopSlide?(plaintext[1] == 1 ? -fraction : fraction)
                return
            }
            if separatePointer, plaintext.first == pointerTag {
                guard let update = PointerUpdate(message: Data(plaintext.dropFirst())) else {
                    throw ConnectionProblem("收到无效的光标更新。")
                }
                onPointer?(update)
                return
            }
            guard plaintext.first == VideoEncoder.frameTag else { throw ConnectionProblem("视频消息无效。") }
            // Already encoded frames may arrive after the display has been
            // hidden. The negotiated resume frame starts a new reference chain.
            if resumeWithKeyframe && sharedInputActive {
                acknowledge(peer)
                return
            }
            if let sample = try builder.sample(for: plaintext.dropFirst()), let onSample {
                if !receivedFirstFrame, let description = sample.formatDescription,
                   let atoms = CMFormatDescriptionGetExtension(description,
                       extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms) as? [String: Any],
                   let config = atoms["hvcC"] as? Data, config.count >= 19 {
                    // HEVCDecoderConfigurationRecord stores bitDepthLumaMinus8 in byte 17.
                    let depth = 8 + Int(config[17] & 7)
                    Logger(subsystem: "local.macextend.MacExtend", category: "Video")
                        .notice("First HEVC frame: luma bits=\(depth, privacy: .public)")
                }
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

    private func deliverMove() {
        guard let move = moves.take() else { return }
        if sharedInputActive { onSharedInputEvent?(move) }
    }

    private func receiveSharedInput(_ plaintext: Data, from peer: FrameWire) throws {
        guard mode.supportsTrustedInput, trustedConnection else {
            throw ConnectionProblem("此连接未获准共享键盘鼠标。")
        }
        if plaintext == Data([SharedInputProtocol.request, SharedInputProtocol.prepareCombined]),
           !receivedFirstFrame {
            combinedVideo = true
            onCombinedVideo?()
            return
        }
        guard receivedFirstFrame else {
            throw ConnectionProblem("接收端尚未准备好接收键鼠输入。")
        }
        if plaintext.first == SharedInputProtocol.request {
            let sync = combinedVideo && plaintext == Data([SharedInputProtocol.request, SharedInputProtocol.controlWithResumeFrame])
            let lockOnly = combinedVideo && plaintext == Data([SharedInputProtocol.request, SharedInputProtocol.lockControl])
            guard plaintext.count == 2, plaintext[1] <= 1 || sync || lockOnly else {
                throw ConnectionProblem("键鼠控制请求无效。")
            }
            if plaintext[1] == 0 {
                stopSharedInput()
                try sendSharedInputResult(.stopped, to: peer)
            } else if sharedInputActive {
                try sendSharedInputResult(.active, to: peer)
            } else if sharedInputRequest == nil {
                let request = UUID()
                sharedInputRequest = request
                guard let onSharedInputStart else {
                    sharedInputRequest = nil
                    try sendSharedInputResult(.unavailable, to: peer)
                    return
                }
                resumeWithKeyframe = sync || lockOnly
                onSharedInputStart(lockOnly) { [weak self, weak peer] result in
                    guard let self, let peer, self.peer === peer, self.sharedInputRequest == request else { return }
                    self.sharedInputRequest = nil
                    self.sharedInputActive = result == .active
                    if !self.sharedInputActive { self.resumeWithKeyframe = false }
                    peer.readingInput = self.sharedInputActive
                    do { try self.sendSharedInputResult(result, to: peer) }
                    catch { self.releasePeer(error.localizedDescription) }
                }
            }
        } else if sharedInputActive, plaintext.count <= 512 {
            if let move = SharedInputEvent.decodeMove(plaintext) {
                onSharedInputEvent?(move)
            } else if let event = try? sharedInputDecoder.decode(SharedInputEvent.self, from: plaintext.dropFirst()) {
                onSharedInputEvent?(event)
            }
        }
    }

    var onScreenCommand: ((ScreenCommand) -> Void)?
    func reportScreen(_ state: ScreenState) {
        guard let peer, trustedConnection, mode.supportsTrustedInput, receivedFirstFrame,
              let packet = try? cipher?.seal(Data([39, state.rawValue])) else { return }
        peer.send(packet)
    }

    func revokeSharedInput() {
        guard sharedInputActive || sharedInputRequest != nil, let peer else { return }
        stopSharedInput()
        do { try sendSharedInputResult(.stopped, to: peer) }
        catch { releasePeer(error.localizedDescription) }
    }

    private func stopSharedInput(resumeVideo: Bool = true) {
        guard sharedInputActive || sharedInputRequest != nil else { return }
        sharedInputRequest = nil
        moves = SharedMoveBatch()
        peer?.readingInput = false
        sharedInputActive = false
        resumeWithKeyframe = false
        onSharedInputStop?(resumeVideo)
    }

    private func sendSharedInputResult(_ result: SharedInputProtocol.Result, to peer: FrameWire) throws {
        if let packet = try cipher?.seal(Data([SharedInputProtocol.response, result.rawValue])) {
            peer.send(packet)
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
            proposedTrustKey = mode.isCable ? result.trustKey : nil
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
        speakers.stop()
        peer?.close()
        diskWatch = nil
        peer = nil
        stopSharedInput(resumeVideo: false)
        cipher = nil
        trustedConnection = false
        numericStage = nil
        numericPeer = false
        proposedTrustKey = nil
        builder = VideoSampleBuilder(codec: format.codec)
        authenticated = false
        separatePointer = false
        receivedFirstFrame = false
        combinedVideo = false
        if !stopped {
            onIdle?(reason)
        }
    }
}
