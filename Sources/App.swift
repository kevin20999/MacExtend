import AppKit
import AVFoundation
import CoreGraphics
import Network

@main
enum MacExtend {
    static func main() {
        let app = NSApplication.shared
        let controller = AppController()
        app.setActivationPolicy(.regular)
        app.delegate = controller
        withExtendedLifetime(controller) { app.run() }
    }
}

final class AppController: NSObject, NSApplicationDelegate {
    private let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 582, height: 383),
                                  styleMask: [.titled, .closable, .miniaturizable, .resizable],
                                  backing: .buffered, defer: false)
    private let roles = NSSegmentedControl(labels: ["主机", "接收端"], trackingMode: .selectOne,
                                            target: nil, action: nil)
    private let links = NSSegmentedControl(labels: ["雷雳直连", "局域网"], trackingMode: .selectOne,
                                            target: nil, action: nil)
    private let addresses = NSPopUpButton()
    private let nearbyPicker = NSPopUpButton()
    private let input = NSTextField()
    private let generated = NSTextField()
    private let hostPanel = NSStackView()
    private let receiverPanel = NSStackView()
    private let status = NSTextField(wrappingLabelWithString: "")
    private var connectButton: NSButton!
    private var disconnectButton: NSButton!
    private var sharedInputButton: NSButton!
    private var hostedDisplayID: CGDirectDisplayID?
    private var sharedInputWindow: SharedInputWindow?
    private let usePicker = NSSegmentedControl(labels: ["纯扩展屏", "键鼠共用", "扩展屏＋键鼠"],
                                                trackingMode: .selectOne, target: nil, action: nil)
    private var selectedConnectionUse: ConnectionUse { ConnectionUse(rawValue: usePicker.selectedSegment) ?? .display }
    private var inputOnlyScreenSize: CGSize?
    private var inputOnlyHostScreen: NSScreen?
    private var sharedInputMonitor: Timer?
    private var sharedInputCrossing = SharedInputCrossing()
    private var sharedInputRequested = false
    private var pendingSpaceStops = 0
    private var sharedInputReceiver: SharedInputReceiver?
    private var receiveButton: NSButton!
    private var copyButton: NSButton!
    private var approveButton: NSButton!
    private var localChoices: [LocalAddress] = []
    private var nearbyChoices: [NearbyReceiver] = []
    private var browser: NWBrowser?
    private var offeredWiredReceivers = Set<UUID>()
    private var enteringDigits = false
    private var backupCode: String?
    private var host: HostSession?
    private var receiver: ReceiverSession?
    private var viewer: VideoWindow?
    private var persistentCombinedVideo = false
    private let launchSession = LaunchSession(arguments: CommandLine.arguments)
    private lazy var frameMeter = launchSession.map { ReceivedFrameMeter(directory: $0.directory) }
    private lazy var pointerMeter = launchSession.map {
        ReceivedFrameMeter(directory: $0.directory, name: "receiver-pointer-rate")
    }
    private var pointerImage: (PointerImage, CGImage)?
    private var pointerPosition: PointerPosition?

    private var selectedLink: LinkMode { links.selectedSegment == 0 ? .thunderbolt : .localNetwork }

    func applicationDidFinishLaunching(_ notification: Notification) {
        installMenus()
        buildWindow()
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        if launchSession == nil, roles.selectedSegment == 1, selectedLink == .thunderbolt,
           WiredTrust.read(WiredTrust.receiverAccount) != nil {
            toggleReceiver()
        }
        if let launchSession {
            switch launchSession.role {
            case .host:
                roles.selectedSegment = 0
                changeRole()
                do {
                    input.stringValue = try launchSession.readCode()
                    connect()
                } catch {
                    show(error.localizedDescription)
                    launchSession.publishState("error \(error.localizedDescription)")
                }
            case .receiver(let link):
                roles.selectedSegment = 1
                links.selectedSegment = link == .thunderbolt ? 0 : 1
                changeRole()
                toggleReceiver()
            }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        host == nil && receiver == nil
    }

    func applicationWillTerminate(_ notification: Notification) {
        browser?.cancel()
        host?.stop()
        receiver?.stop()
    }

    private func buildWindow() {
        window.title = "Mac 扩展屏"
        window.contentMinSize = NSSize(width: 560, height: 383)
        window.isReleasedWhenClosed = false
        let root = NSView()
        window.contentView = root

        let title = NSTextField(labelWithString: "Mac 扩展屏")
        title.font = .systemFont(ofSize: 28, weight: .semibold)
        #if arch(x86_64)
        roles.selectedSegment = 1
        #else
        roles.selectedSegment = 0
        #endif
        roles.target = self
        roles.action = #selector(changeRole)
        links.selectedSegment = LocalAddress.available(for: .thunderbolt).isEmpty ? 1 : 0
        links.target = self
        links.action = #selector(changeLink)
        addresses.setAccessibilityLabel("接收地址")
        nearbyPicker.setAccessibilityLabel("附近的接收端")
        nearbyPicker.addItem(withTitle: "等待接收端")
        nearbyPicker.isEnabled = false

        input.placeholderString = "备用直连码，可留空"
        input.setAccessibilityLabel("连接数字或备用直连码")
        input.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        input.lineBreakMode = .byTruncatingTail
        input.cell?.usesSingleLineMode = true
        generated.setAccessibilityLabel("显示给主机的 6 位连接数字")
        generated.placeholderString = "主机请求连接后显示数字"
        generated.font = .monospacedDigitSystemFont(ofSize: 23, weight: .semibold)
        generated.isEditable = false
        generated.isSelectable = true

        connectButton = button("连接扩展屏", #selector(connect))
        disconnectButton = button("断开", #selector(disconnect))
        sharedInputButton = button("操作 Intel", #selector(toggleSharedInput))
        sharedInputButton.isHidden = true
        let launchMode = UserDefaults.standard.integer(forKey: "MacExtendConnectionMode")
        usePicker.selectedSegment = (ConnectionUse(rawValue: launchMode) ?? .display).rawValue
        usePicker.setAccessibilityLabel("连接模式")
        usePicker.target = self
        usePicker.action = #selector(changeConnectionUse)
        changeConnectionUse()
        receiveButton = button("开始接收", #selector(toggleReceiver))
        copyButton = button("复制备用直连码", #selector(copyCode))
        approveButton = button("允许连接", #selector(approveConnection))
        approveButton.bezelStyle = .rounded
        approveButton.bezelColor = .systemBlue
        approveButton.controlSize = .large
        connectButton.keyEquivalent = "\r"
        copyButton.isEnabled = false
        approveButton.isHidden = true
        disconnectButton.isEnabled = false

        let hostDescription = secondary("在副屏开始接收，再从下方选择它。")
        configure(hostPanel, views: [hostDescription, usePicker,
                                     row([NSTextField(labelWithString: "接收端"), nearbyPicker]),
                                     input, row([connectButton, disconnectButton, sharedInputButton])],
                  fullWidth: [input])
        configure(receiverPanel, views: [
            row([NSTextField(labelWithString: "连接方式"), links, addresses]),
            generated,
            approveButton,
            row([receiveButton, copyButton]),
        ], fullWidth: [generated, approveButton])
        let panels = NSStackView()
        configure(panels, views: [hostPanel, receiverPanel], fullWidth: [hostPanel, receiverPanel])

        status.textColor = .secondaryLabelColor
        status.font = .systemFont(ofSize: 13)
        status.maximumNumberOfLines = 3
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let content = NSStackView()
        configure(content, views: [title, roles, NSBox(), panels, status],
                  fullWidth: [panels, status])
        if let separator = content.arrangedSubviews[2] as? NSBox {
            separator.boxType = .separator
            separator.widthAnchor.constraint(equalTo: content.widthAnchor).isActive = true
        }
        content.spacing = 17
        content.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(content)
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: root.topAnchor, constant: 26),
            content.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 28),
            content.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -28),
            content.bottomAnchor.constraint(lessThanOrEqualTo: root.bottomAnchor, constant: -20),
        ])
        changeRole()
    }

    private func configure(_ stack: NSStackView, views: [NSView], fullWidth: [NSView]) {
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        views.forEach(stack.addArrangedSubview)
        for view in fullWidth {
            view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
    }

    private func row(_ views: [NSView]) -> NSStackView {
        let stack = NSStackView(views: views)
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 10
        return stack
    }

    private func secondary(_ text: String) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.textColor = .secondaryLabelColor
        return label
    }

    private func button(_ title: String, _ action: Selector) -> NSButton {
        NSButton(title: title, target: self, action: action)
    }

    private func show(_ message: String) {
        status.stringValue = message
    }

    @objc private func changeRole() {
        let isHost = roles.selectedSegment == 0
        hostPanel.isHidden = !isHost
        receiverPanel.isHidden = isHost
        if isHost {
            browseNearby()
            show("连接后，可把窗口拖到右侧扩展桌面。")
        } else {
            browser?.cancel()
            browser = nil
            changeLink()
        }
    }

    @objc private func changeLink() {
        localChoices = LocalAddress.available(for: selectedLink)
        addresses.removeAllItems()
        addresses.addItems(withTitles: localChoices.map { "\($0.ip)（\($0.interface)）" })
        addresses.isHidden = localChoices.count < 2
        if localChoices.isEmpty && selectedLink == .thunderbolt {
            show("雷雳网桥还没有 IPv4 地址。接好两台 Mac 后点「开始接收」重试。")
        } else {
            show("开始接收后，在主机上选择这台 Mac。全屏时按 Esc 退出。")
        }
    }

    private func browseNearby() {
        guard browser == nil else { return }
        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: NearbyReceiver.serviceType, domain: nil), using: .tcp)
        self.browser = browser
        browser.stateUpdateHandler = { [weak self] state in
            if case .waiting(let error) = state,
               case .dns(let code) = error, code == -65570, self?.host == nil {
                self?.show("请在「系统设置 → 隐私与安全性 → 本地网络」允许 Mac 扩展屏查找接收端。")
            }
        }
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            self?.updateNearbyDevices(results)
        }
        browser.start(queue: .main)
    }

    private func updateNearbyDevices(_ results: Set<NWBrowser.Result>) {
        let selection = nearbyChoices.indices.contains(nearbyPicker.indexOfSelectedItem)
            ? nearbyChoices[nearbyPicker.indexOfSelectedItem] : nil
        nearbyChoices = results.compactMap(NearbyReceiver.init(result:)).filter {
            (try? localAddress(for: $0.address, mode: $0.mode)) != nil
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        nearbyPicker.removeAllItems()
        if nearbyChoices.isEmpty {
            nearbyPicker.addItem(withTitle: "等待接收端")
        } else {
            let byName = Dictionary(grouping: nearbyChoices, by: \.name)
            nearbyPicker.addItems(withTitles: nearbyChoices.map {
                let link = $0.mode == .thunderbolt ? "雷雳" : "局域网"
                let details = byName[$0.name, default: []].count > 1
                    ? "\(link) · \($0.address):\($0.port.rawValue)" : link
                return "\($0.name)（\(details)）"
            })
            if let selection, let index = nearbyChoices.firstIndex(of: selection) {
                nearbyPicker.selectItem(at: index)
            }
        }
        nearbyPicker.isEnabled = !nearbyChoices.isEmpty && host == nil
        offeredWiredReceivers.formIntersection(nearbyChoices.compactMap(\.wiredID))
        guard roles.selectedSegment == 0, launchSession == nil, host == nil, input.stringValue.isEmpty else { return }
        let trusted = nearbyChoices.enumerated().filter { _, candidate in
            guard let id = candidate.wiredID, !offeredWiredReceivers.contains(id) else { return false }
            return WiredTrust.read(id.uuidString) != nil
        }
        guard trusted.count == 1, let (index, candidate) = trusted.first,
              let id = candidate.wiredID else { return }
        offeredWiredReceivers.insert(id)
        nearbyPicker.selectItem(at: index)
        connect()
    }

    private func localAddress(for address: IPv4Address, mode: LinkMode) throws -> LocalAddress {
        let candidates = LocalAddress.available(for: mode)
        guard let local = candidates.first(where: { $0.sharesSubnet(with: address) }),
              local.ip != address else {
            let message = mode == .thunderbolt
                ? "本机的雷雳网桥还无法到达接收端。请检查网桥连接和 IPv4 地址。"
                : "两台 Mac 需要使用同一局域网。"
            throw ConnectionProblem(message)
        }
        return local
    }

    @objc private func connect() {
        if enteringDigits, let host {
            host.submitNumericCode(input.stringValue.trimmingCharacters(in: .whitespacesAndNewlines))
            return
        }
        guard host == nil else { return }
        do {
            let text = input.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            let connectionUse = selectedConnectionUse
            let session: HostSession
            if text.isEmpty {
                guard nearbyChoices.indices.contains(nearbyPicker.indexOfSelectedItem) else {
                    throw ConnectionProblem("还没有找到接收端。请在另一台 Mac 点「开始接收」。")
                }
                let target = nearbyChoices[nearbyPicker.indexOfSelectedItem]
                if connectionUse.sharesInput {
                    guard target.mode == .thunderbolt, target.supportsSharedInput else {
                        throw ConnectionProblem("键鼠共用需要雷雳连接，两台 Mac 都要使用支持键鼠的版本。")
                    }
                    if !connectionUse.sendsVideo, !target.supportsInputOnly {
                        throw ConnectionProblem("接收端版本还不支持独立键鼠共用。")
                    }
                }
                session = HostSession(nearby: target, local: try localAddress(for: target.address, mode: target.mode),
                                      connectionUse: connectionUse)
            } else {
                guard !connectionUse.sharesInput else {
                    throw ConnectionProblem("键鼠共用需要从列表选择已通过雷雳发现的接收端。")
                }
                let code = try PairingCode(text: text)
                session = HostSession(code: code, local: try localAddress(for: code.address, mode: code.mode))
            }
            if connectionUse.sendsVideo {
                guard #available(macOS 12.3, *) else {
                    throw ConnectionProblem("扩展屏主机需要 macOS 12.3 或更新版本。")
                }
                guard CGPreflightScreenCaptureAccess() else {
                    show("请在「系统设置 → 隐私与安全 → 屏幕与系统音频录制」允许 Mac 扩展屏，再重新打开程序。")
                    launchSession?.publishState("screen-recording-required")
                    CGRequestScreenCaptureAccess()
                    return
                }
            }
            host = session
            launchSession?.publishState("connecting")
            roles.isEnabled = false
            usePicker.isEnabled = false
            nearbyPicker.isEnabled = false
            input.isEnabled = false
            connectButton.isEnabled = false
            disconnectButton.isEnabled = true
            session.onStatus = { [weak self] in self?.show($0) }
            session.onEnterNumericCode = { [weak self] in
                guard let self else { return }
                self.enteringDigits = true
                self.input.stringValue = ""
                self.input.placeholderString = "接收端显示的 6 位数字"
                self.input.isEnabled = true
                self.connectButton.title = "验证数字"
                self.connectButton.isEnabled = true
                self.window.makeFirstResponder(self.input)
                self.launchSession?.publishState("enter-digits")
            }
            session.onAwaitingApproval = { [weak self] in
                self?.enteringDigits = false
                self?.input.stringValue = ""
                self?.input.isEnabled = false
                self?.connectButton.isEnabled = false
                self?.launchSession?.publishState("awaiting-receiver-approval")
            }
            if let launchSession {
                session.onCaptureCounts = launchSession.publishCaptureCounts
            }
            session.onDisplay = { [weak self] display, _ in
                self?.hostedDisplayID = display
            }
            session.onSharedInputStatus = { [weak self] result in self?.updateSharedInput(result) }
            session.onVideo = { [weak self, weak session] size in
                let available = session?.canShareInput == true
                self?.sharedInputButton.isHidden = !available
                if available, let session {
                    self?.prepareCombinedDesktopSpace(for: session)
                } else {
                    self?.show("扩展屏已连接 · \(size.width) × \(size.height)。")
                }
                self?.launchSession?.publishState("sending \(size.width)x\(size.height)")
            }
            session.onInputOnlyReady = { [weak self] size in
                guard let self else { return }
                self.inputOnlyScreenSize = size
                self.sharedInputButton.isHidden = false
                self.show("键鼠共用已连接。把鼠标移到 M5 屏幕左边缘即可操作 Intel。")
                self.launchSession?.publishState("input-only-ready")
                self.startSharedInputMonitor()
            }
            session.onStop = { [weak self] reason in
                guard let self else { return }
                self.host = nil
                self.hostedDisplayID = nil
                self.stopSharedInputMonitor()
                self.sharedInputRequested = false
                self.pendingSpaceStops = 0
                self.closeSharedInputWindow()
                self.sharedInputButton.isHidden = true
                self.inputOnlyScreenSize = nil
                self.enteringDigits = false
                self.roles.isEnabled = true
                self.usePicker.isEnabled = true
                self.nearbyPicker.isEnabled = !self.nearbyChoices.isEmpty
                self.input.isEnabled = true
                self.input.stringValue = ""
                self.input.placeholderString = "备用直连码，可留空"
                self.changeConnectionUse()
                self.connectButton.isEnabled = true
                self.disconnectButton.isEnabled = false
                self.show(reason)
                self.launchSession?.publishState("disconnected \(reason)")
            }
            session.start()
        } catch {
            show(error.localizedDescription)
            launchSession?.publishState("error \(error.localizedDescription)")
        }
    }

    private func hostedScreen() -> NSScreen? {
        guard let display = hostedDisplayID else { return nil }
        return NSScreen.screens.first {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == display
        }
    }

    @objc private func changeConnectionUse() {
        connectButton.title = selectedConnectionUse.sendsVideo ? "连接扩展屏" : "连接键鼠"
    }

    private func startSharedInputMonitor() {
        guard sharedInputMonitor == nil, host?.canShareInput == true,
              inputOnlyScreenSize != nil else { return }
        let timer = Timer(timeInterval: 0.04, repeats: true) { [weak self] _ in self?.checkSharedInputCrossing() }
        sharedInputMonitor = timer
        RunLoop.main.add(timer, forMode: .common)
        checkSharedInputCrossing()
    }

    private func stopSharedInputMonitor() {
        sharedInputMonitor?.invalidate()
        sharedInputMonitor = nil
        sharedInputCrossing = SharedInputCrossing()
    }

    private func exposedLeftEdge(at pointer: CGPoint) -> NSScreen? {
        let screens = NSScreen.screens
        guard let screen = screens.first(where: { $0.frame.contains(pointer) }),
              pointer.x <= screen.frame.minX + 1,
              pointer.y > screen.frame.minY + 6, pointer.y < screen.frame.maxY - 6,
              !screens.contains(where: { $0.frame.contains(CGPoint(x: screen.frame.minX - 1, y: pointer.y)) })
        else { return nil }
        return screen
    }

    private func checkSharedInputCrossing() {
        guard inputOnlyScreenSize != nil, sharedInputWindow == nil else { return }
        let edge = exposedLeftEdge(at: NSEvent.mouseLocation)
        if let screen = edge, !sharedInputRequested { inputOnlyHostScreen = screen }
        if let activate = sharedInputCrossing.update(inside: edge != nil, dragging: NSEvent.pressedMouseButtons != 0) {
            if activate || inputOnlyHostScreen != nil { setSharedInput(activate) }
        }
    }

    private func prepareCombinedDesktopSpace(for host: HostSession) {
        guard host.supportsCombinedDesktopSpaces, NSScreen.screensHaveSeparateSpaces,
              let screen = hostedScreen() else {
            show("扩展屏已连接。点「操作 Intel」可以切换到 Intel 桌面。")
            return
        }
        let inputWindow = SharedInputWindow(screen: screen, dedicatedSpace: true, interactiveSlide: host.supportsDesktopSlide,
            send: { [weak host] in host?.sendSharedInput($0) },
            end: { [weak self] in self?.sharedInputWindow?.selectExtensionSpace() })
        sharedInputWindow = inputWindow
        host.onPointerBoundary = { [weak inputWindow] in inputWindow?.updatePointerOwnership() }
        sharedInputButton.isEnabled = false
        host.setVideoOutputPaused(true)
        inputWindow.onSpacePrepared = { [weak self, weak host] in
            guard let self else { return }
            host?.trackDesktopSlide(true)
            host?.setVideoOutputPaused(false)
            self.sharedInputButton.isEnabled = true
            self.showCombinedDesktopHint()
        }
        inputWindow.onSpaceSelection = { [weak self] in self?.setSharedInput($0) }
        let useManualSwitch = { [weak self, weak host] in
            guard let self else { return }
            host?.setVideoOutputPaused(false)
            self.closeSharedInputWindow()
            self.setSharedInput(false)
            self.show("扩展屏已连接。点「操作 Intel」可以切换到 Intel 桌面。")
        }
        inputWindow.onSpaceClosed = useManualSwitch
        inputWindow.onSpaceFailed = useManualSwitch
        inputWindow.openControlSpace()
    }

    private func showCombinedDesktopHint() {
        show("把鼠标移到扩展屏，在触控板上四指横滑，可切换到 Intel 桌面。")
    }

    @objc private func toggleSharedInput() {
        if let inputWindow = sharedInputWindow, inputWindow.usesDedicatedSpace {
            if inputWindow.spaceSelected { inputWindow.selectExtensionSpace() }
            else { inputWindow.selectControlSpace() }
            return
        }
        setSharedInput(!sharedInputRequested)
    }

    private func setSharedInput(_ active: Bool) {
        guard let host, host.canShareInput, active != sharedInputRequested else { return }
        sharedInputRequested = active
        let dedicated = sharedInputWindow?.usesDedicatedSpace == true
        if dedicated { host.setVideoOutputPaused(active) }
        if active {
            sharedInputButton.title = inputOnlyScreenSize == nil ? "返回扩展桌面" : "返回 M5"
            show("正在切换到 Intel 桌面…")
        } else if dedicated {
            pendingSpaceStops += 1
            sharedInputButton.title = "操作 Intel"
            showCombinedDesktopHint()
        } else {
            closeSharedInputWindow()
        }
        host.requestSharedInput(active)
    }

    private func closeSharedInputWindow() {
        host?.trackDesktopSlide(false)
        host?.onPointerBoundary = nil
        sharedInputWindow?.close()
        sharedInputWindow = nil
        inputOnlyHostScreen = nil
        sharedInputButton.title = "操作 Intel"
        sharedInputButton.isEnabled = true
    }

    private func updateSharedInput(_ result: SharedInputProtocol.Result) {
        switch result {
        case .active:
            guard sharedInputRequested, let host else { return }
            if let inputWindow = sharedInputWindow {
                if inputWindow.usesDedicatedSpace {
                    show("正在操作 Intel。在这块屏上反向四指横滑，即可返回扩展桌面。")
                    inputWindow.showForInput()
                }
                return
            }
            let remoteSize = inputOnlyScreenSize
            guard let screen = remoteSize == nil ? hostedScreen() : (inputOnlyHostScreen ?? NSScreen.main) else {
                setSharedInput(false)
                return
            }
            let inputWindow = SharedInputWindow(screen: screen, remoteSize: remoteSize, send: { [weak host] event in
                host?.sendSharedInput(event)
            }, end: { [weak self] in self?.setSharedInput(false) })
            sharedInputWindow = inputWindow
            show(remoteSize == nil
                 ? "正在操作 Intel。按 ⌃⌥Esc 可返回扩展桌面。"
                 : "正在操作 Intel。把鼠标从 Intel 屏幕右边缘移回，或按 ⌃⌥Esc。")
            inputWindow.showForInput()
        case .stopped:
            if pendingSpaceStops > 0 {
                pendingSpaceStops -= 1
                return
            }
            if let inputWindow = sharedInputWindow, inputWindow.usesDedicatedSpace {
                inputWindow.selectExtensionSpace()
                return
            }
            if sharedInputRequested, sharedInputWindow == nil { return }
            sharedInputRequested = false
            closeSharedInputWindow()
            show(inputOnlyScreenSize == nil ? "已返回扩展桌面。" : "已返回 M5。")
        case .inputOnlyReady:
            break
        case .needsPermission, .unavailable:
            guard sharedInputRequested else { return }
            sharedInputRequested = false
            host?.setVideoOutputPaused(false)
            sharedInputWindow?.selectExtensionSpace()
            closeSharedInputWindow()
            if result == .needsPermission {
                show("首次使用需在 Intel 上批准辅助功能。批准后再点「操作 Intel」。")
            } else {
                show("请解锁 Intel，再点「操作 Intel」。")
            }
        }
    }

    private func beginReceivingSharedInput(_ complete: @escaping (SharedInputProtocol.Result) -> Void) {
        guard SharedInputReceiver.canUseDesktop,
              let screen = receivingScreen(),
              let display = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
        else {
            complete(.unavailable)
            return
        }
        guard CGPreflightPostEventAccess() || CGRequestPostEventAccess() else {
            complete(.needsPermission)
            return
        }
        let inputReceiver = SharedInputReceiver(display: display)
        sharedInputReceiver = inputReceiver
        window.orderOut(nil)
        launchSession?.publishState("receiving-shared-input")
        if persistentCombinedVideo, let viewer {
            viewer.revealLocalDesktop()
            complete(.active)
        } else {
            dismissVideo(restoreControls: false) { complete(.active) }
        }
    }

    @objc private func revokeSharedInput() {
        receiver?.revokeSharedInput()
    }

    @objc private func disconnect() {
        host?.stop()
    }

    @objc private func toggleReceiver() {
        if let receiver {
            receiver.stop()
            return
        }
        let previouslySelected = addresses.selectedItem?.title
        changeLink()
        if let previouslySelected { addresses.selectItem(withTitle: previouslySelected) }
        let index = max(0, addresses.indexOfSelectedItem)
        guard localChoices.indices.contains(index) else {
            show(selectedLink == .thunderbolt
                ? "等待雷雳网桥取得 IPv4 地址。可在「系统设置 → 网络 → 雷雳网桥」查看。"
                : "还没有可用的局域网 IPv4 地址。")
            launchSession?.publishState("network-unavailable")
            return
        }
        let screen = receivingScreen()
        let highDPI = (screen?.backingScaleFactor ?? 1) >= 2
        var size = screen?.frame.size ?? CGSize(width: 1920, height: 1080)
        if highDPI, let screen {
            let screenNumber = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
            if let display = screenNumber?.uint32Value {
                let native = ExtensionNativePixelSize(display)
                if native.width > 0, native.height > 0 {
                    size = native
                } else {
                    size = CGSize(width: size.width * screen.backingScaleFactor,
                                  height: size.height * screen.backingScaleFactor)
                }
            }
        }
        let format = StreamFormat(size: VideoSize.matching(size, highDPI: highDPI),
                                  highDPI: highDPI, codec: .preferredForReceiving)
        let session = ReceiverSession(address: localChoices[index], mode: selectedLink,
                                      format: format)
        receiver = session
        roles.isEnabled = false
        links.isEnabled = false
        addresses.isEnabled = false
        receiveButton.title = "停止接收"
        show("正在生成连接码…")
        session.onCode = { [weak self] code in
            self?.backupCode = code.text
            self?.copyButton.isEnabled = true
            self?.show("在主机上选择这台 Mac。接到画面后会自动全屏，按 Esc 退出。")
            if let launchSession = self?.launchSession {
                do {
                    try launchSession.publishCode(code.text)
                    launchSession.publishState("waiting")
                } catch {
                    launchSession.publishState("error \(error.localizedDescription)")
                }
            }
        }
        session.onNumericCode = { [weak self] code in
            self?.generated.stringValue = code
            self?.show("把上面的 6 位数字输入主机。")
        }
        session.onNumericApproval = { [weak self] in
            self?.approveButton.isHidden = false
                self?.show("主机已验证数字。点上方「允许连接」，即可进入扩展屏。")
        }
        session.onSample = { [weak self] sample, acknowledge in
            self?.showVideo(sample, acknowledge: acknowledge)
        }
        if let launchSession { session.onPointerMode = launchSession.publishPointerMode }
        session.onPointer = { [weak self] update in self?.showPointer(update) }
        session.onCombinedVideo = { [weak self] in self?.persistentCombinedVideo = true }
        session.onDesktopSlide = { [weak self] fraction in
            guard let self, self.persistentCombinedVideo else { return }
            self.viewer?.slideDesktop(by: fraction, controlling: self.sharedInputReceiver != nil)
        }
        session.onSharedInputStart = { [weak self] complete in
            guard let self else { complete(.unavailable); return }
            self.beginReceivingSharedInput(complete)
        }
        session.onSharedInputEvent = { [weak self] event in
            guard let self, let input = self.sharedInputReceiver else { return }
            input.apply(event)
            switch event.kind {
            case .suspend: self.launchSession?.publishState("shared-input-paused")
            case .resume: self.launchSession?.publishState("receiving-shared-input")
            default: break
            }
        }
        session.onSharedInputStop = { [weak self] resumeVideo in
            guard let self else { return }
            self.sharedInputReceiver?.finish()
            self.sharedInputReceiver = nil
            if resumeVideo, self.persistentCombinedVideo {
                self.viewer?.showPersistentVideo()
            }
        }
        session.onIdle = { [weak self] reason in
            self?.persistentCombinedVideo = false
            self?.dismissVideo()
            self?.generated.stringValue = ""
            self?.approveButton.isHidden = true
            self?.show(reason)
            self?.launchSession?.publishState("waiting \(reason)")
        }
        session.onStop = { [weak self] reason in
            guard let self else { return }
            self.receiver = nil
            self.persistentCombinedVideo = false
            self.dismissVideo()
            self.roles.isEnabled = true
            self.links.isEnabled = true
            self.addresses.isEnabled = true
            self.generated.stringValue = ""
            self.backupCode = nil
            self.approveButton.isHidden = true
            self.copyButton.isEnabled = false
            self.receiveButton.title = "开始接收"
            self.show(reason)
            self.launchSession?.publishState("stopped \(reason)")
        }
        do {
            try session.start()
        } catch {
            session.stop(error.localizedDescription)
        }
    }

    @objc private func copyCode() {
        guard let backupCode else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(backupCode, forType: .string)
        show("已复制备用直连码。可粘贴到主机的备用直连码输入栏。")
    }

    @objc private func approveConnection() {
        approveButton.isHidden = true
        generated.stringValue = ""
        receiver?.approveNumericPairing()
    }

    private func receivingScreen() -> NSScreen? {
        NSScreen.screens.first {
            let id = $0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
            return id.map { CGDisplayIsBuiltin($0.uint32Value) != 0 } ?? false
        } ?? window.screen ?? NSScreen.main
    }

    private func showVideo(_ sample: CMSampleBuffer, acknowledge: @escaping () -> Void) {
        guard sharedInputReceiver == nil || (persistentCombinedVideo && viewer != nil) else {
            acknowledge()
            return
        }
        if viewer == nil {
            guard let screen = receivingScreen() else {
                receiver?.stop("接收端没有可用显示器。")
                return
            }
            let dimensions = sample.formatDescription.map(CMVideoFormatDescriptionGetDimensions)
            let videoSize = dimensions.map { CGSize(width: Int($0.width), height: Int($0.height)) }
            let viewer = VideoWindow(screen: screen, videoSize: videoSize ?? screen.frame.size,
                                     persistent: persistentCombinedVideo)
            viewer.onEscape = { [weak self] in self?.receiver?.stop() }
            if let launchSession {
                viewer.onFullscreenPicture = launchSession.publishState
                viewer.onLocalCursor = launchSession.publishLocalCursor
            }
            self.viewer = viewer
            window.orderOut(nil)
            viewer.beginViewing()
            if let (appearance, image) = pointerImage {
                viewer.setPointerImage(image, appearance: appearance)
            }
            viewer.movePointer(to: pointerPosition)
        }
        viewer?.display(sample) { [weak self] in
            self?.frameMeter?.record()
            acknowledge()
        }
    }

    private func showPointer(_ update: PointerUpdate) {
        switch update {
        case .hide:
            pointerPosition = nil
        case .move(let position):
            pointerPosition = position
            pointerMeter?.record()
        case .image(let appearance):
            if let image = appearance.decode() {
                pointerImage = (appearance, image)
                viewer?.setPointerImage(image, appearance: appearance)
            }
        }
        viewer?.movePointer(to: pointerPosition)
    }

    private func dismissVideo(restoreControls: Bool = true, completion: @escaping () -> Void = {}) {
        if restoreControls {
            pointerPosition = nil
            pointerImage = nil
        }
        let finished = { [weak self] in
            if let self, restoreControls, self.viewer == nil {
                self.window.makeKeyAndOrderFront(nil)
            }
            completion()
        }
        guard let viewer else { finished(); return }
        self.viewer = nil
        viewer.endViewing(finished)
    }

    @objc private func forgetWiredPairing() {
        if WiredTrust.forget() {
            show("已忘记本机的雷雳配对。下次连接需要验证 6 位数字。")
        } else {
            show("无法清除本机钥匙串中的雷雳配对。")
        }
    }

    private func installMenus() {
        let menu = NSMenu()
        let program = NSMenuItem()
        let programMenu = NSMenu(title: "Mac 扩展屏")
        let forget = programMenu.addItem(withTitle: "忘记雷雳配对", action: #selector(forgetWiredPairing), keyEquivalent: "")
        forget.target = self
        let revoke = programMenu.addItem(withTitle: "结束主机键鼠控制", action: #selector(revokeSharedInput),
                                         keyEquivalent: "")
        revoke.target = self
        programMenu.addItem(.separator())
        programMenu.addItem(withTitle: "退出 Mac 扩展屏", action: #selector(NSApplication.terminate(_:)),
                            keyEquivalent: "q")
        program.submenu = programMenu
        menu.addItem(program)
        let edit = NSMenuItem()
        let editMenu = NSMenu(title: "编辑")
        editMenu.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "复制", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        edit.submenu = editMenu
        menu.addItem(edit)
        NSApp.mainMenu = menu
    }
}

final class VideoWindow: NSWindow, NSWindowDelegate {
    private let renderer = AVSampleBufferDisplayLayer()
    private let pointerLayer = CALayer()
    private let videoSize: CGSize
    private let intendedScreen: NSScreen
    private let persistent: Bool
    private var previousDesktopApp: NSRunningApplication?
    private var slideFraction: CGFloat = 0
    private var pointerSize: CGSize = .zero
    private var hotSpot: CGPoint = .zero
    private var pendingRenderer: AVQueuedSampleBufferRendering?
    private var pendingFrames: [(sample: CMSampleBuffer, acknowledge: () -> Void)] = []
    private var pictureObservation: NSKeyValueObservation?
    private var lastPointerPosition: PointerPosition?
    private var isEntering = false
    private var isClosing = false
    private var hasPicture = false
    private var presentationMode: String?
    private var previousFallbackOptions: NSApplication.PresentationOptions?
    private var closeCompletion: (() -> Void)?
    private let displayWake = DisplayWake()
    private var cursorIdleTimer: Timer?
    private var hidLocalCursor = false
    var onEscape: (() -> Void)?
    var onFullscreenPicture: ((String) -> Void)?
    var onLocalCursor: ((Bool) -> Void)?
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    init(screen: NSScreen, videoSize: CGSize, persistent: Bool = false) {
        self.videoSize = videoSize
        self.intendedScreen = screen
        self.persistent = persistent
        let style: NSWindow.StyleMask = persistent ? .borderless : [.titled, .closable, .resizable, .fullSizeContentView]
        let bounds = persistent ? screen.frame : screen.visibleFrame
        super.init(contentRect: bounds, styleMask: style,
                   backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        isMovable = false
        acceptsMouseMovedEvents = true
        title = "扩展桌面"
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        if persistent {
            animationBehavior = .none
            hasShadow = false
            isOpaque = false
            collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.dockWindow)) + 1)
        } else {
            collectionBehavior = [.fullScreenPrimary]
        }
        backgroundColor = persistent ? .clear : .black
        let canvas = NSView(frame: NSRect(origin: .zero, size: bounds.size))
        let layer = CALayer()
        canvas.layer = layer
        canvas.wantsLayer = true
        layer.backgroundColor = persistent ? NSColor.clear.cgColor : NSColor.black.cgColor
        layer.masksToBounds = true
        renderer.frame = canvas.bounds
        renderer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        renderer.videoGravity = .resizeAspect
        renderer.backgroundColor = NSColor.black.cgColor
        layer.addSublayer(renderer)
        pointerLayer.isHidden = true
        pointerLayer.contentsScale = screen.backingScaleFactor
        layer.addSublayer(pointerLayer)
        contentView = canvas
        setFrame(bounds, display: true)
        delegate = self
    }

    func beginViewing() {
        observePicture()
        if persistent {
            showPersistentVideo()
            return
        }
        makeKeyAndOrderFront(nil)
        activateApplication()
        isEntering = true
        toggleFullScreen(nil)
    }

    func showPersistentVideo() {
        guard persistent, !isClosing, previousFallbackOptions == nil else { return }
        positionDesktop(at: 0)
        let foreground = NSWorkspace.shared.frontmostApplication
        if foreground?.processIdentifier != NSRunningApplication.current.processIdentifier {
            previousDesktopApp = foreground
        }
        presentationMode = "persistent-cover"
        previousFallbackOptions = NSApp.presentationOptions
        NSApp.presentationOptions = [.hideDock, .hideMenuBar]
        makeKeyAndOrderFront(nil)
        activateApplication()
        reportPicture()
    }

    func revealLocalDesktop() {
        guard persistent, isVisible else { return }
        displayWake.stop()
        restoreLocalCursor()
        restorePresentationOptions()
        orderOut(nil)
        previousDesktopApp?.activate()
        previousDesktopApp = nil
    }

    // Only the extension layer moves. The uncovered pixels belong to the
    // live Intel desktop, including apps that change during the gesture.
    func slideDesktop(by fraction: CGFloat, controlling: Bool) {
        guard persistent, !isClosing else { return }
        if controlling, abs(fraction) == 1 {
            if isVisible { orderOut(nil) }
            return
        }
        positionDesktop(at: fraction)
        if controlling, !isVisible, fraction != 0 {
            orderFrontRegardless()
        }
    }

    private func positionDesktop(at fraction: CGFloat) {
        slideFraction = fraction
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        renderer.setAffineTransform(CGAffineTransform(translationX: -fraction * frame.width, y: 0))
        pointerLayer.isHidden = fraction != 0 || lastPointerPosition == nil || pointerLayer.contents == nil
        CATransaction.commit()
    }

    private func activateApplication() {
        if #available(macOS 14.0, *) {
            NSApp.activate()
        } else {
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    func endViewing(_ completion: @escaping () -> Void) {
        guard !isClosing else { return }
        isClosing = true
        displayWake.stop()
        restoreLocalCursor()
        closeCompletion = completion
        pictureObservation = nil
        pendingRenderer?.stopRequestingMediaData()
        pendingRenderer = nil
        pendingFrames.removeAll()
        if !isEntering { finishClosing() }
    }

    private func finishClosing() {
        restorePresentationOptions()
        let completion = closeCompletion
        closeCompletion = nil
        delegate = nil
        super.close()
        completion?()
    }

    private func restorePresentationOptions() {
        if let previousFallbackOptions {
            NSApp.presentationOptions = previousFallbackOptions
        }
        previousFallbackOptions = nil
    }

    func window(_ window: NSWindow,
                willUseFullScreenPresentationOptions proposedOptions: NSApplication.PresentationOptions)
        -> NSApplication.PresentationOptions {
        [.fullScreen, .hideDock, .hideMenuBar]
    }

    func windowDidEnterFullScreen(_ notification: Notification) {
        isEntering = false
        if isClosing {
            finishClosing()
        } else {
            presentationMode = "native"
            restartCursorIdleTimer()
            movePointer(to: lastPointerPosition)
            reportPicture()
        }
    }

    func windowDidFailToEnterFullScreen(_ window: NSWindow) {
        isEntering = false
        if isClosing {
            finishClosing()
            return
        }
        styleMask = [.borderless]
        level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.dockWindow)) + 1)
        previousFallbackOptions = NSApp.presentationOptions
        NSApp.presentationOptions = [.hideDock, .hideMenuBar]
        setFrame(intendedScreen.frame, display: true)
        makeKeyAndOrderFront(nil)
        presentationMode = "cover"
        restartCursorIdleTimer()
        reportPicture()
    }

    func windowWillExitFullScreen(_ notification: Notification) {
        presentationMode = nil
        displayWake.stop()
        restoreLocalCursor()
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        if !isClosing { onEscape?() }
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard !isClosing else { return true }
        onEscape?()
        return false
    }

    func windowDidResize(_ notification: Notification) {
        movePointer(to: lastPointerPosition)
    }

    func windowDidBecomeKey(_ notification: Notification) {
        restartCursorIdleTimer()
        startKeepingDisplayAwake()
    }

    func windowDidResignKey(_ notification: Notification) {
        displayWake.stop()
        restoreLocalCursor()
    }

    override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged,
             .leftMouseDown, .rightMouseDown, .otherMouseDown,
             .leftMouseUp, .rightMouseUp, .otherMouseUp, .scrollWheel:
            restartCursorIdleTimer()
        default:
            break
        }
        super.sendEvent(event)
    }

    private func restartCursorIdleTimer() {
        guard !isClosing, isKeyWindow, presentationMode != nil else { return }
        showLocalCursor()
        let deadline = Date().addingTimeInterval(2)
        if let cursorIdleTimer {
            cursorIdleTimer.fireDate = deadline
            return
        }
        let timer = Timer(fire: deadline, interval: 0, repeats: false) { [weak self] _ in
            guard let self else { return }
            self.cursorIdleTimer = nil
            let position = NSEvent.mouseLocation
            guard self.isKeyWindow, self.presentationMode != nil, NSEvent.pressedMouseButtons == 0,
                  self.frame.contains(position),
                  NSWindow.windowNumber(at: position, belowWindowWithWindowNumber: 0) == self.windowNumber
            else { return }
            NSCursor.setHiddenUntilMouseMoves(true)
            self.hidLocalCursor = true
            self.onLocalCursor?(true)
        }
        cursorIdleTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func showLocalCursor() {
        guard hidLocalCursor else { return }
        NSCursor.setHiddenUntilMouseMoves(false)
        hidLocalCursor = false
        onLocalCursor?(false)
    }

    private func restoreLocalCursor() {
        cursorIdleTimer?.invalidate()
        cursorIdleTimer = nil
        showLocalCursor()
    }

    func setPointerImage(_ image: CGImage, appearance: PointerImage) {
        pointerSize = appearance.size
        hotSpot = appearance.hotSpot
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        pointerLayer.contents = image
        CATransaction.commit()
    }

    func movePointer(to position: PointerPosition?) {
        lastPointerPosition = position
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if let position, pointerLayer.contents != nil, let bounds = contentView?.bounds {
            let picture = AVMakeRect(aspectRatio: videoSize, insideRect: bounds)
            let x = picture.minX + CGFloat(position.x) / CGFloat(UInt16.max) * picture.width
            let y = picture.maxY - CGFloat(position.y) / CGFloat(UInt16.max) * picture.height
            pointerLayer.frame = CGRect(x: x - hotSpot.x, y: y + hotSpot.y - pointerSize.height,
                                        width: pointerSize.width, height: pointerSize.height)
            pointerLayer.isHidden = slideFraction != 0
        } else {
            pointerLayer.isHidden = true
        }
        CATransaction.commit()
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { onEscape?() } else { super.keyDown(with: event) }
    }

    override func cancelOperation(_ sender: Any?) {
        onEscape?()
    }

    private func observePicture() {
        let acceptPicture = { [weak self] in
            guard let self else { return }
            self.hasPicture = true
            self.reportPicture()
        }
        if #available(macOS 14.4, *) {
            pictureObservation = renderer.observe(\.isReadyForDisplay, options: [.initial, .new]) { renderer, _ in
                if renderer.isReadyForDisplay { DispatchQueue.main.async(execute: acceptPicture) }
            }
        } else {
            pictureObservation = renderer.observe(\.status, options: [.initial, .new]) { renderer, _ in
                if renderer.status == .rendering { DispatchQueue.main.async(execute: acceptPicture) }
            }
        }
    }

    private func startKeepingDisplayAwake() {
        if !isClosing, isKeyWindow, isVisible, hasPicture, presentationMode != nil {
            displayWake.start()
        }
    }

    private func reportPicture() {
        guard !isClosing, isVisible, hasPicture, let presentationMode else { return }
        startKeepingDisplayAwake()
        let dockHidden = NSApp.currentSystemPresentationOptions.contains(.hideDock)
        onFullscreenPicture?("rendering-fullscreen \(Int(frame.width))x\(Int(frame.height)) \(presentationMode) dock=\(dockHidden ? "hidden" : "unconfirmed")")
    }

    func display(_ sample: CMSampleBuffer, acknowledge: @escaping () -> Void) {
        let target: AVQueuedSampleBufferRendering
        if #available(macOS 14.0, *) {
            let receiver = renderer.sampleBufferRenderer
            if receiver.status == .failed { receiver.flush() }
            target = receiver
        } else {
            if renderer.status == .failed { renderer.flush() }
            target = renderer
        }
        if pendingFrames.isEmpty, target.isReadyForMoreMediaData {
            target.enqueue(sample)
            acknowledge()
            return
        }
        pendingFrames.append((sample, acknowledge))
        guard pendingRenderer == nil else { return }
        pendingRenderer = target
        target.requestMediaDataWhenReady(on: .main) { [weak self] in self?.submitPendingFrames() }
    }

    private func submitPendingFrames() {
        guard let target = pendingRenderer else { return }
        while target.isReadyForMoreMediaData, !pendingFrames.isEmpty {
            let frame = pendingFrames.removeFirst()
            target.enqueue(frame.sample)
            frame.acknowledge()
        }
        if pendingFrames.isEmpty {
            target.stopRequestingMediaData()
            pendingRenderer = nil
        }
    }
}
