import UIKit
import AVFoundation
import Network

@main final class AppDelegate: UIResponder, UIApplicationDelegate {
    var window: UIWindow?
    private let screen = Receiver()
    func application(_ application: UIApplication, didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        window = UIWindow(frame: UIScreen.main.bounds)
        window?.rootViewController = screen
        window?.makeKeyAndVisible()
        return true
    }
    func applicationDidEnterBackground(_ application: UIApplication) { screen.stop("已暂停，点下方按钮重新接收。") }
}

final class Receiver: UIViewController {
    private let video = AVSampleBufferDisplayLayer()
    private let titleLabel = UILabel()
    private let detail = UILabel()
    private let action = UIButton(type: .system)
    private let stack = UIStackView()
    private var listener: NWListener?
    private var wire: FrameWire?
    private var session: PadProtocol?
    private var timer: Timer?
    private var pendingApproval: Data?
    override var prefersStatusBarHidden: Bool { true }
    override var prefersHomeIndicatorAutoHidden: Bool { true }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        video.videoGravity = .resizeAspect
        view.layer.addSublayer(video)
        stack.axis = .vertical
        stack.spacing = 26
        stack.alignment = .center
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        for label in [titleLabel, detail] {
            label.textAlignment = .center
            label.numberOfLines = 0
            stack.addArrangedSubview(label)
        }
        titleLabel.font = .monospacedDigitSystemFont(ofSize: 48, weight: .semibold)
        titleLabel.textColor = .white
        detail.textColor = .lightGray
        detail.font = .systemFont(ofSize: 21)
        action.configuration = .filled()
        action.configuration?.cornerStyle = .large
        action.addTarget(self, action: #selector(toggle), for: .touchUpInside)
        stack.addArrangedSubview(action)
        NSLayoutConstraint.activate([stack.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            stack.widthAnchor.constraint(equalTo: view.widthAnchor, multiplier: 0.88),
            action.widthAnchor.constraint(equalToConstant: 252), action.heightAnchor.constraint(equalToConstant: 56)])
        let leave = UITapGestureRecognizer(target: self, action: #selector(leaveVideo))
        leave.numberOfTouchesRequired = 3
        view.addGestureRecognizer(leave)
        view.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tap(_:))))
        stop("把这台 iPad 用作 Mac 的独立扩展屏。")
    }
    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        video.frame = view.bounds
    }

    @objc private func leaveVideo() { if stack.isHidden { stop("已断开。") } }
    @objc private func tap(_ gesture: UITapGestureRecognizer) {
        guard stack.isHidden, let session else { return }
        let p = gesture.location(in: view)
        let rect = AVMakeRect(aspectRatio: CGSize(width: 4, height: 3), insideRect: view.bounds)
        guard rect.contains(p), rect.width > 0, rect.height > 0 else { return }
        do {
            if let packet = try session.tap(x: UInt16((p.x - rect.minX) / rect.width * 65535),
                                            y: UInt16((p.y - rect.minY) / rect.height * 65535)) {
                wire?.send(packet)
            }
        } catch { stop(error.localizedDescription) }
    }

    func stop(_ status: String) {
        timer?.invalidate()
        listener?.cancel()
        listener = nil
        wire?.close()
        wire = nil
        pendingApproval = nil
        session = nil
        video.flushAndRemoveImage()
        stack.isHidden = false
        UIApplication.shared.isIdleTimerDisabled = false
        titleLabel.text = "Mac 扩展屏"
        detail.text = status
        action.setTitle("开始接收", for: .normal)
    }

    @objc private func toggle() {
        if let approval = pendingApproval {
            pendingApproval = nil
            wire?.send(approval)
            titleLabel.text = "正在连接"
            detail.text = "等待第一帧画面…"
            action.setTitle("取消", for: .normal)
            return
        }
        if listener != nil { stop("已停止接收。"); return }
        do {
            let tcp = NWProtocolTCP.Options()
            tcp.noDelay = true
            tcp.enableKeepalive = true
            tcp.keepaliveIdle = 8
            let params = NWParameters(tls: nil, tcp: tcp)
            params.requiredInterfaceType = .wifi
            let service = try NWListener(using: params)
            listener = service
            service.service = NWListener.Service(name: "iPad", type: "_mxpad._tcp")
            service.stateUpdateHandler = { [weak self, weak service] state in
                guard let self, let service, self.listener === service else { return }
                if case .failed(let error) = state { self.stop(error.localizedDescription) }
            }
            service.newConnectionHandler = { [weak self, weak service] connection in
                guard let self, let service, self.listener === service, self.wire == nil else { connection.cancel(); return }
                self.accept(connection)
            }
            service.start(queue: .main)
            UIApplication.shared.isIdleTimerDisabled = true
            titleLabel.text = "等待 Mac"
            detail.text = "两台设备连入同一 Wi-Fi，在 Mac 扩展屏菜单中选择「连接 iPad」。"
            action.setTitle("停止接收", for: .normal)
        } catch { stop(error.localizedDescription) }
    }

    private func accept(_ connection: NWConnection) {
        let peer = FrameWire(connection)
        let decoder = PadProtocol()
        session = decoder
        wire = peer
        timer = Timer.scheduledTimer(withTimeInterval: 75, repeats: false) { [weak self] _ in self?.stop("连接超时，请重试。") }
        decoder.onFrame = { [weak self] sample in
            guard let self else { return }
            guard self.pendingApproval == nil, self.video.status != .failed else {
                throw ConnectionProblem("无法显示视频，请重新连接。")
            }
            self.timer?.invalidate()
            self.video.enqueue(sample)
            self.stack.isHidden = true
        }
        peer.onClose = { [weak self] in self?.stop($0) }
        peer.onPacket = { [weak self, weak peer] data in
            guard let self, let peer, self.wire === peer else { return }
            do {
                let wasStreaming = decoder.streaming
                let response = try decoder.receive(data)
                if !wasStreaming && decoder.streaming {
                    self.pendingApproval = response
                    self.detail.text = "仅在 Mac 上输入了上方数字后允许连接。三指轻点可退出全屏。"
                    self.action.setTitle("允许连接", for: .normal)
                } else {
                    peer.send(response)
                    if let code = decoder.code {
                        self.titleLabel.text = code
                        self.detail.text = "请把这 6 位数字输入你的 Mac。"
                    }
                }
            } catch { self.stop(error.localizedDescription) }
        }
        peer.start()
    }
}
