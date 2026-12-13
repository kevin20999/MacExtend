import AppKit

// Independent of HostSession: the Intel display keeps its own frame budget,
// pointer routing, Space and connection lifecycle.
final class InkSession {
    private let desktopSize: VideoSize

    private let settings: InkPreferences

    init(clockwise: Bool, settings: InkPreferences) {
        self.settings = settings
        desktopSize = clockwise ? VideoSize(width: 2480, height: 1860)! : VideoSize(width: 1860, height: 2480)!
    }

    private let usb = BooxUSB()
    private let io = DispatchQueue(label: "local.macextend.ink")
    private var display: DisplaySource?
    private var stopped = false
    private var heartbeat: Timer?
    private var busy = false
    private var pending: Data?
    private var firstFrame = true
    var onState: ((String, Bool) -> Void)?

    func start() {
        guard #available(macOS 12.3, *) else { return stop("文石扩展屏需要 macOS 12.3 或更高版本。") }
        guard CGPreflightScreenCaptureAccess() else {
            CGRequestScreenCaptureAccess()
            return stop("请允许屏幕录制后重新连接。")
        }
        onState?("请在文石上允许打开 MacExtend", false)
        io.async { [weak self, usb] in
            guard usb.requestAccessory() else {
                DispatchQueue.main.async { self?.stop("未找到文石。请解锁，选择 USB 文件传输，再连接。") }
                return
            }
            for _ in 0..<40 {
                guard self != nil else { return }
                if usb.openInterface() {
                    let ready = usb.receiveReady()
                    DispatchQueue.main.async {
                        if ready { self?.beginDisplay() }
                        else { self?.stop("文石未就绪。请确认已安装接收端，拔插 USB 后重试。") }
                    }
                    return
                }
                Thread.sleep(forTimeInterval: 0.2)
            }
            DispatchQueue.main.async { self?.stop("文石没有切换到 USB 配件模式，请拔插后重试。") }
        }
    }

    @available(macOS 12.3, *)
    private func beginDisplay() {
        guard !stopped else { return }
        do {
            let format = StreamFormat(size: desktopSize, highDPI: true)
            let screen = try HostedDisplay(format: format, maxOutstandingFrames: 1,
                                           showsCursor: true, wired: true, ink: true)
            display = screen
            settings.warning = nil
            screen.onInkWarning = { [weak self] message in self?.settings.warning = message }
            screen.applyInk(settings.quality)
            settings.apply = { [weak screen] value in screen?.applyInk(value) ?? false }
            screen.onError = { [weak self] in self?.stop($0) }
            screen.onFrame = { [weak self] image in
                guard let self, !self.stopped else { return }
                if self.busy { self.pending = image } else { self.send(image) }
            }
            try screen.start()
            heartbeat = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
                if let self, !self.busy { self.send(Data()) }
            }
        } catch { stop(error.localizedDescription) }
    }

    private func send(_ image: Data) {
        busy = true
        io.async { [weak self, usb] in
            let ok = usb.sendFrame(image)
            DispatchQueue.main.async {
                guard let self, !self.stopped else { return }
                guard ok else { return self.stop("文石连接已断开。重新连接前请拔插 USB。") }
                self.busy = false
                if !image.isEmpty {
                    if self.firstFrame {
                        self.firstFrame = false
                        self.settings.connected = true
                        self.onState?("文石 USB 已连接 · \(self.desktopSize.width) × \(self.desktopSize.height)", false)
                    }
                    self.display?.allowNextFrame()
                } else if let next = self.pending {
                    self.pending = nil
                    self.send(next)
                }
            }
        }
    }

    func stop(_ message: String = "文石扩展屏已断开") {
        guard !stopped else { return }
        stopped = true
        settings.connected = false
        settings.apply = nil
        heartbeat?.invalidate()
        display?.stop()
        display = nil
        io.async { [usb] in usb.close() }
        onState?(message, true)
    }
}
