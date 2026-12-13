import AppKit
import Network

// Independent of the Mac receiver browser and the USB ink session.
final class PadHost {
    private var browser: NWBrowser?
    private var session: HostSession?
    private var display: CGDirectDisplayID?
    private var allowTouch = false
    private var sheet: NSAlert?
    private weak var window: NSWindow?
    var status: ((String, Bool) -> Void)?
    private var timeout: Timer?

    func start(in window: NSWindow) {
        self.window = window
        let params = NWParameters.tcp
        params.requiredInterfaceType = .wifi
        let finder = NWBrowser(for: .bonjour(type: "_mxpad._tcp", domain: nil), using: params)
        browser = finder
        finder.stateUpdateHandler = { [weak self, weak finder] state in
            guard let self, let finder, self.browser === finder else { return }
            if case .failed(let error) = state { self.stop(error.localizedDescription) }
        }
        finder.browseResultsChangedHandler = { [weak self, weak finder] results, _ in
            guard let self, let finder, self.browser === finder, !results.isEmpty else { return }
            guard results.count == 1, let target = results.first else {
                self.status?("请只在目标 iPad 上开启接收。", false)
                return
            }
            self.timeout?.invalidate()
            self.browser = nil
            finder.cancel()
            self.connect(target.endpoint)
        }
        status?("正在查找 iPad，请在同一 Wi-Fi 的 iPad 上点「开始接收」。", false)
        timeout = Timer.scheduledTimer(withTimeInterval: 90, repeats: false) { [weak self] _ in
            self?.stop("未找到 iPad，请检查 Wi-Fi 和本地网络权限。")
        }
        finder.start(queue: .main)
    }

    private func connect(_ endpoint: NWEndpoint) {
        let host = HostSession(padEndpoint: endpoint)
        session = host
        host.onEnterNumericCode = { [weak self] in self?.askForDigits() }
        host.onStatus = { [weak self] message in self?.status?(message, false) }
        host.onAwaitingApproval = { [weak self] in self?.status?("请在 iPad 上点「允许连接」。", false) }
        host.onDisplay = { [weak self] id, _ in self?.display = id }
        host.onVideo = { [weak self] _ in self?.status?("iPad 已连接 · 2048 × 1536 · 三指轻点退出", false) }
        host.onStop = { [weak self] reason in self?.stop(reason) }
        host.padTap = { [weak self] x, y in self?.tap(x, y) }
        host.start()
    }

    private func askForDigits() {
        guard let window, let host = session else { return }
        let alert = NSAlert()
        sheet = alert
        alert.messageText = "连接 iPad 扩展屏"
        alert.informativeText = "请输入目标 iPad 显示的 6 位数字，再在 iPad 上允许连接。"
        let digits = NSTextField(frame: NSRect(x: 0, y: 36, width: 290, height: 30))
        digits.font = .monospacedDigitSystemFont(ofSize: 20, weight: .medium)
        digits.placeholderString = "000000"
        let touch = NSButton(checkboxWithTitle: "允许轻点 iPad 控制这块扩展屏", target: nil, action: nil)
        touch.sizeToFit()
        touch.state = allowTouch ? .on : .off
        touch.isEnabled = AXIsProcessTrusted()
        let panel = NSView(frame: NSRect(x: 0, y: 0, width: 290, height: 68))
        panel.addSubview(digits)
        panel.addSubview(touch)
        alert.accessoryView = panel
        alert.addButton(withTitle: "验证")
        alert.addButton(withTitle: "取消")
        window.makeKeyAndOrderFront(nil)
        alert.window.initialFirstResponder = digits
        alert.beginSheetModal(for: window) { [weak self, weak host] response in
            guard let self, let host, self.session === host else { return }
            self.sheet = nil
            guard response == .alertFirstButtonReturn else { self.stop(); return }
            self.allowTouch = touch.state == .on && touch.isEnabled
            var accepted = false
            let callback = host.onAwaitingApproval
            host.onAwaitingApproval = { accepted = true; callback?() }
            host.submitNumericCode(digits.stringValue.trimmingCharacters(in: .whitespacesAndNewlines))
            host.onAwaitingApproval = callback
            if !accepted && self.session === host { self.askForDigits() }
        }
    }

    private func tap(_ x: UInt16, _ y: UInt16) {
        guard allowTouch, let id = display, CGDisplayIsActive(id) != 0,
              CGDisplayIsInMirrorSet(id) == 0, AXIsProcessTrusted() else { return }
        let bounds = CGDisplayBounds(id)
        guard bounds.width > 1, bounds.height > 1 else { return }
        let location = CGPoint(x: bounds.minX + CGFloat(x) / 65535 * (bounds.width - 1),
                               y: bounds.minY + CGFloat(y) / 65535 * (bounds.height - 1))
        guard let down = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: location, mouseButton: .left),
              let up = CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: location, mouseButton: .left) else { return }
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
    }

    func stop(_ reason: String = "iPad 已断开。") {
        timeout?.invalidate()
        browser?.cancel()
        browser = nil
        let host = session
        session = nil
        host?.onStop = nil
        host?.stop()
        if let sheet { window?.endSheet(sheet.window) }
        sheet = nil
        display = nil
        allowTouch = false
        status?(reason, true)
    }
}
