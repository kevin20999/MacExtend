import AppKit
import AVFoundation
import CoreGraphics
import Network
import SwiftUI
import ServiceManagement
import Carbon.HIToolbox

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

final class AppController: NSObject, NSApplicationDelegate, ObservableObject {
    private let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 701, height: 486),
                                  styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                                  backing: .buffered, defer: false)
    #if arch(x86_64)
    @Published private(set) var isReceiver = true
    #else
    @Published private(set) var isReceiver = false
    #endif
    @Published private(set) var selectedLink: LinkMode = UserDefaults.standard.string(forKey: "ReceiverLink").flatMap(LinkMode.init(rawValue:)) ?? .automatic
    @Published private(set) var linkPreference = LinkMode.automatic
    private var linkClock: Timer?
    private var discovered: Set<NWBrowser.Result> = []
    var isReconnecting: Bool { reconnectTarget != nil }
    @Published private var reconnectTarget: NearbyReceiver?
    private var failedRoutes = Set<LinkMode>()
    private var switching = false
    private var reconnectAttempts = 0
    private var discoveryDeadline = Date.distantPast
    private var nextAttempt = Date.distantPast
    private var explicitDisconnect = false
    private var closing = false
    private var trustedIDs = Set<UUID>()
    private var offers = CableOffers()
    private var launchInBackground = false
    private var standbyEnabled = false
    private var loginItem: NSMenuItem?
    private var cableOfferID: UUID?
    private var receiverControlsHidden = false
    var selectableDevices: [NearbyReceiver] {
        var seen = Set<UUID>()
        return nearbyChoices.filter { item in
            guard let id = item.wiredID else { return true }
            return seen.insert(id).inserted
        }
    }

    @Published var selectedAddress: LocalAddress?
    @Published private(set) var selectedReceiver: NearbyReceiver?
    @Published private(set) var useDirectCode = false
    @Published var input = ""
    @Published private(set) var status = ""
    @Published private(set) var generated = ""
    @Published private(set) var awaitingApproval = false
    @Published private(set) var connected = false
    @Published private(set) var preparingSpace = false
    @Published private(set) var preferredUse = ConnectionUse(
        rawValue: UserDefaults.standard.integer(forKey: "MacExtendConnectionMode")) ?? .display

    var selectedConnectionUse: ConnectionUse {
        supports(preferredUse) ? preferredUse : .display
    }

    func supports(_ use: ConnectionUse) -> Bool {
        guard use.sharesInput else { return true }
        guard !useDirectCode, let selectedReceiver else { return false }
        return selectedReceiver.supportsSharedInput
    }

    private var pad: PadHost?
    @objc private func togglePad(_ item: NSMenuItem) {
        if let pad { pad.stop(); return }
        guard !isReceiver else { show("请先切到主机模式。"); return }
        let pad = PadHost()
        self.pad = pad
        item.title = "断开 iPad 扩展屏"
        pad.status = { [weak self, weak item] message, ended in
            if ended {
                self?.pad = nil
                item?.title = "连接 iPad 扩展屏（Wi-Fi）"
            }
            self?.show(message)
        }
        pad.start(in: window)
    }

    private var ink: InkSession?
    private let inkSettings = InkPreferences()
    private lazy var inkPanel: NSPanel = {
        let panel = NSPanel(contentRect: .zero, styleMask: [.titled, .closable, .utilityWindow],
                            backing: .buffered, defer: false)
        panel.title = "文石画质"
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        let view = NSHostingView(rootView: InkPanel(settings: inkSettings))
        panel.contentView = view
        panel.setContentSize(view.fittingSize)
        panel.center()
        return panel
    }()

    @objc private func showInkPanel() {
        inkPanel.makeKeyAndOrderFront(nil)
    }

    private var hostedDisplayID: CGDirectDisplayID?
    private var sharedInputWindow: SharedInputWindow?
    var hasControlSpace: Bool { sharedInputWindow?.usesDedicatedSpace == true }
    @Published private(set) var sharedInputRequested = false
    private var pendingSpaceStops = 0
    private var sharedInputReceiver: SharedInputReceiver?
    @Published private(set) var localChoices: [LocalAddress] = []
    @Published private(set) var nearbyChoices: [NearbyReceiver] = []
    private var browser: NWBrowser?
    @Published private(set) var enteringDigits = false
    @Published private(set) var backupCode: String?
    @Published private(set) var host: HostSession?
    @Published private(set) var receiver: ReceiverSession?
    let screens = ScreenControls()
    private let receiverScreen = ReceiverScreen()
    private var resumePeer: NearbyReceiver?
    private var viewer: VideoWindow?
    private var persistentCombinedVideo = false
    private let launchSession = LaunchSession(arguments: CommandLine.arguments)
    private lazy var frameMeter = launchSession.map { ReceivedFrameMeter(directory: $0.directory) }
    private lazy var pointerMeter = launchSession.map {
        ReceivedFrameMeter(directory: $0.directory, name: "receiver-pointer-rate")
    }
    private var pointerImage: (PointerImage, CGImage)?
    private var pointerPosition: PointerPosition?

    func applicationWillFinishLaunching(_ notification: Notification) {
        let event = NSAppleEventManager.shared().currentAppleEvent
        launchInBackground = event?.paramDescriptor(forKeyword: AEKeyword(keyAELaunchedAsLogInItem)) != nil
            || event?.paramDescriptor(forKeyword: AEKeyword(keyAEPropData))?.enumCodeValue == keyAELaunchedAsLogInItem
            || UserDefaults.standard.bool(forKey: "MacExtendStandby")
    }

    @available(macOS 13, *)
    private func refreshLoginItem() {
        let status = SMAppService.mainApp.status
        standbyEnabled = status == .enabled
        loginItem?.state = standbyEnabled ? .on : .off
        if status == .requiresApproval { show("请在系统设置的「登录项」中允许 Mac 扩展屏。") }
    }

    @available(macOS 13, *)
    @objc private func toggleLogin() {
        let service = SMAppService.mainApp
        do {
            switch service.status {
            case .enabled: try service.unregister()
            case .requiresApproval: SMAppService.openSystemSettingsLoginItems()
            default: try service.register()
            }
            refreshLoginItem()
        } catch { show("登录项设置失败：" + error.localizedDescription) }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        screens.onRest = { [weak self] resting in
            guard let self else { return }
            if resting {
                self.lockRequestUntil = 0
                if self.sharedInputRequested { self.setSharedInput(false) }
            }
            self.refreshScreenSync()
        }
        screens.systemSleep = { [weak self] asleep in
            guard let self else { return }
            if asleep {
                self.resumePeer = self.screens.available && self.screens.follow ? self.host?.verifiedFilePeer : nil
                return
            }
            defer { self.resumePeer = nil }
            guard let peer = self.resumePeer, !self.closing, !self.explicitDisconnect,
                  !self.isReceiver, self.host == nil else { return }
            self.failedRoutes.removeAll()
            self.reconnectAttempts = 0
            self.discoveryDeadline = Date().addingTimeInterval(40)
            self.nextAttempt = Date()
            self.reconnectTarget = peer
        }
        installMenus()
        if #available(macOS 13, *) {
            refreshLoginItem()
            if UserDefaults.standard.bool(forKey: "MacExtendRegisterOnNextLaunch") {
                UserDefaults.standard.removeObject(forKey: "MacExtendRegisterOnNextLaunch")
                let service = SMAppService.mainApp
                if service.status == .notRegistered || service.status == .notFound {
                    do { try service.register() }
                    catch { show("登录项设置失败：" + error.localizedDescription) }
                    refreshLoginItem()
                }
                UserDefaults.standard.set(SMAppService.mainApp.status.rawValue, forKey: "MacExtendLastLoginStatus")
            }
        }
        if let saved = UserDefaults.standard.object(forKey: "MacExtendReceiverRole") as? Bool {
            isReceiver = saved
        }
        receiverControlsHidden = launchInBackground && isReceiver
        buildWindow()
        window.center()
        if !launchInBackground {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }
        if launchSession == nil, isReceiver, (selectedLink.supportsTrustedInput || selectedLink == .automatic),
           WiredTrust.read(WiredTrust.receiverAccount) != nil {
            toggleReceiver()
        }
        if let launchSession {
            switch launchSession.role {
            case .host:
                isReceiver = false
                changeRole()
                do {
                    useDirectCode = true
                    input = try launchSession.readCode()
                    connect()
                } catch {
                    show(error.localizedDescription)
                    launchSession.publishState("error \(error.localizedDescription)")
                }
            case .receiver(let link):
                isReceiver = true
                selectedLink = link
                changeRole()
                toggleReceiver()
            }
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        if #available(macOS 13, *) { refreshLoginItem() }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        !standbyEnabled && host == nil && receiver == nil && pad == nil && ink == nil
    }

    func applicationWillTerminate(_ notification: Notification) {
        closing = true
        mixer.stop()
        linkClock?.invalidate()
        pad?.stop()
        ink?.stop()
        browser?.cancel()
        host?.stop()
        receiver?.stop()
    }

    let mixer = SpeakerMixer()
    let files = FileSharing()
    var fileDevice: NearbyReceiver? {
        guard !useDirectCode, let selectedReceiver else { return nil }
        if connected { return host?.verifiedFilePeer ?? selectedReceiver }
        return selectedReceiver.routes(in: nearbyChoices).first { $0.mode == .thunderbolt || $0.mode == .wifi }
    }
    var verifiedFileDevice: Bool { connected && host?.verifiedFilePeer != nil }

    private func buildWindow() {
        window.title = "Mac 扩展屏"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        if #available(macOS 26, *) {
            window.isOpaque = false
            window.backgroundColor = .clear
        }
        window.toolbar = NSToolbar(identifier: "MacExtend.Connection")
        window.toolbarStyle = .unified
        window.titlebarSeparatorStyle = .none
        window.contentMinSize = NSSize(width: 640, height: 486)
        window.isReleasedWhenClosed = false
        let content = NSHostingView(rootView: ConnectionPanel(app: self))
        if #available(macOS 13.3, *) { content.safeAreaRegions = [] }
        window.contentView = content
        changeRole()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if sharedInputWindow?.activatingForSwitch == true { return false }
        if viewer == nil { receiverControlsHidden = false; window.makeKeyAndOrderFront(nil) }
        return true
    }

    private func show(_ message: String) {
        status = message
    }

    func selectRole(receiver: Bool) {
        guard pad == nil, ink == nil, host == nil, self.receiver == nil, receiver != isReceiver else { return }
        isReceiver = receiver
        UserDefaults.standard.set(receiver, forKey: "MacExtendReceiverRole")
        useDirectCode = false
        input = ""
        changeRole()
    }

    private func changeRole() {
        if isReceiver { mixer.stop() } else { mixer.start() }
        let minimum: CGFloat = isReceiver ? 640 : 454
        window.contentMinSize = NSSize(width: minimum, height: 486)
        window.setContentSize(NSSize(width: isReceiver ? 701 : 464,
                                     height: min(isReceiver ? 520 : 540, window.screen?.visibleFrame.height ?? 540)))
        if isReceiver {
            linkClock?.invalidate()
            reconnectTarget = nil
            browser?.cancel()
            browser = nil
            changeLink(selectedLink)
        } else {
            show("")
            browseNearby()
        }
    }

    func changeLink(_ link: LinkMode) {
        guard receiver == nil else { return }
        selectedLink = link
        localChoices = LocalAddress.available(for: link)
        if !localChoices.contains(where: { $0 == selectedAddress }) {
            selectedAddress = localChoices.first
        }
        show(localChoices.isEmpty && link == .thunderbolt
             ? "请连接雷雳线，等待网桥取得 IPv4 地址。" : "")
    }

    func chooseReceiver(_ device: NearbyReceiver?, direct: Bool = false) {
        guard host == nil else { return }
        useDirectCode = direct
        reconnectTarget = nil
        failedRoutes.removeAll()
        linkPreference = preference(for: device)
        cableOfferID = nil
        selectedReceiver = device?.preferred(in: nearbyChoices, policy: linkPreference) ?? device
        input = ""
        show("")
    }

    func chooseMode(_ use: ConnectionUse) {
        guard host == nil, supports(use) else { return }
        preferredUse = use
        show("")
    }

    private func browseNearby() {
        guard browser == nil else { return }
        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: NearbyReceiver.serviceType, domain: nil), using: .tcp)
        self.browser = browser
        browser.stateUpdateHandler = { [weak self, weak browser] state in
            guard let self, let browser, self.browser === browser else { return }
            if case .waiting(let error) = state,
               case .dns(let code) = error, code == -65570, self.host == nil {
                self.show("请在「系统设置 → 隐私与安全性 → 本地网络」允许 Mac 扩展屏查找接收端。")
            }
        }
        browser.browseResultsChangedHandler = { [weak self, weak browser] results, _ in
            guard let self, let browser, self.browser === browser, !self.isReceiver else { return }
            self.updateNearbyDevices(results)
        }
        browser.start(queue: .main)
        linkClock = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            guard let self, !self.isReceiver else { return }
            self.updateNearbyDevices(self.discovered)
        }
    }

    private func preference(for receiver: NearbyReceiver?) -> LinkMode {
        guard let id = receiver?.wiredID,
              let raw = UserDefaults.standard.string(forKey: "HostLink." + id.uuidString),
              let policy = LinkMode(rawValue: raw), policy != .localNetwork else { return .automatic }
        return policy
    }

    var missingRoute: Bool {
        guard !useDirectCode, let selectedReceiver, selectedReceiver.wiredID != nil else { return false }
        return selectedReceiver.preferred(in: nearbyChoices, policy: linkPreference) == nil
    }

    var linkNotice: String? {
        if host == nil && reconnectTarget != nil { return "正在重新连接同一台 Mac…" }
        if host == nil && missingRoute { return linkPreference.label + "暂不可用，请检查连接或选择自动。" }
        return nil
    }

    func selectLink(_ policy: LinkMode) {
        guard let current = selectedReceiver, let id = current.wiredID,
              let target = current.preferred(in: nearbyChoices, policy: policy) else { return }
        reconnectTarget = nil
        linkPreference = policy
        UserDefaults.standard.set(policy.rawValue, forKey: "HostLink." + id.uuidString)
        failedRoutes.removeAll()
        reconnectAttempts = 0
        if connected && current != target { switchTo(target) }
        else if host == nil { selectedReceiver = target; show("") }
    }

    private func switchTo(_ target: NearbyReceiver) {
        guard let host, let id = target.wiredID, selectedReceiver?.wiredID == id,
              WiredTrust.read(id.uuidString) != nil else { return }
        switching = true
        reconnectTarget = target
        host.stop("正在切换到" + target.mode.label + "…")
    }

    private let linkScan = LinkScan()

    private func updateNearbyDevices(_ results: Set<NWBrowser.Result>) {
        discovered = results
        linkScan.refresh { [weak self] available in
            self?.applyNearbyDevices(available)
        }
    }

    private func applyNearbyDevices(_ available: [LinkMode: [LocalAddress]]) {
        guard !closing, !isReceiver, browser != nil else { return }
        let devices = discovered.compactMap(NearbyReceiver.init(result:))
        let choices = devices.filter { item in
            available[item.mode]?.contains { $0.ip != item.address && $0.sharesSubnet(with: item.address) } == true
        }.sorted { $0.mode.preferenceRank == $1.mode.preferenceRank
            ? $0.name.localizedStandardCompare($1.name) == .orderedAscending
            : $0.mode.preferenceRank < $1.mode.preferenceRank }
        if nearbyChoices != choices {
            nearbyChoices = choices
            trustedIDs = Set(choices.compactMap(\.wiredID).filter { WiredTrust.read($0.uuidString) != nil })
        }
        guard !isReceiver, !useDirectCode, launchSession == nil else { return }
        let active = Set(available.compactMap { $0.value.isEmpty ? nil : $0.key })
        let offer = offers.update(active: active, candidates: choices.filter {
            let policy = preference(for: $0)
            return policy == .automatic || policy == $0.mode
        }, trusted: trustedIDs, busy: host != nil || reconnectTarget != nil)
        if let host {
            guard connected, let current = selectedReceiver, let id = current.wiredID,
                  trustedIDs.contains(id), linkPreference == .automatic else { return }
            let routes = current.routes(in: choices)
            failedRoutes.formIntersection(routes.map(\.mode))
            if let best = current.preferred(in: choices, policy: .automatic, excluding: failedRoutes),
               best.mode.preferenceRank < current.mode.preferenceRank {
                switchTo(best)
            } else if current.mode.isCable && available[current.mode]?.isEmpty == true {
                host.stop("有线连接已断开。")
            }
            return
        }
        if let target = reconnectTarget {
            guard Date() >= nextAttempt else { return }
            let routes = target.routes(in: choices)
            failedRoutes.formIntersection(routes.map(\.mode))
            guard let next = target.preferred(in: choices, policy: linkPreference, excluding: failedRoutes),
                  let id = next.wiredID, trustedIDs.contains(id) else {
                // DHCP and Bonjour can outlast several polls after a cable swap.
                // Waiting for an address does not count as a failed connection.
                if Date() >= discoveryDeadline {
                    reconnectTarget = nil
                    return
                }
                if !routes.isEmpty { failedRoutes.removeAll() }
                nextAttempt = Date().addingTimeInterval(1.5)
                return
            }
            reconnectTarget = nil
            selectedReceiver = next
            startConnection()
            return
        }
        let target = selectedReceiver.flatMap { $0.routes(in: choices).first } ?? choices.first
        let policy = preference(for: target)
        if policy != linkPreference { linkPreference = policy }
        let selected = target?.preferred(in: choices, policy: policy) ?? target
        if selected != selectedReceiver { selectedReceiver = selected }
        if let offer {
            linkPreference = preference(for: offer)
            selectedReceiver = offer
            cableOfferID = offer.wiredID
            failedRoutes.removeAll()
            reconnectAttempts = 0
            show("检测到" + offer.mode.label + "，点击连接即可使用，接收端无需操作。")
            if window.isMiniaturized { window.deminiaturize(nil) }
            NSApp.unhide(nil)
            if window.screen == nil { window.center() }
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        } else if let id = cableOfferID {
            let notice: String
            if let cable = choices.first(where: { $0.mode.isCable && $0.wiredID == id }) {
                notice = "检测到" + cable.mode.label + "，点击连接即可使用，接收端无需操作。"
            } else if active.contains(where: { $0.isCable }) {
                notice = "已检测到数据线，正在等待接收端…"
            } else {
                cableOfferID = nil
                notice = "有线连接已拔出。"
            }
            if notice != status { show(notice) }
        }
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

    func connect() {
        startConnection()
    }

    private func startConnection() {
        if enteringDigits, let host {
            host.submitNumericCode(input.trimmingCharacters(in: .whitespacesAndNewlines))
            return
        }
        guard host == nil else { return }
        reconnectTarget = nil
        do {
            let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
            let connectionUse = selectedConnectionUse
            let session: HostSession
            if !useDirectCode {
                guard let target = selectedReceiver, nearbyChoices.contains(target) else {
                    throw ConnectionProblem("还没有找到接收端。请在另一台 Mac 点「开始接收」。")
                }
                if connectionUse.sharesInput {
                    guard target.mode.supportsTrustedInput, target.supportsSharedInput else {
                        throw ConnectionProblem("扩展屏＋键鼠需要已配对的 Wi-Fi、USB-C 或雷雳连接，两台 Mac 都要使用支持键鼠的版本。")
                    }
                }
                guard target.wiredID == nil || linkPreference == .automatic || linkPreference == target.mode else {
                    throw ConnectionProblem("所选连接方式暂不可用，请接线或选择自动。")
                }
                explicitDisconnect = false
                cableOfferID = nil
                session = try HostSession(nearby: target, local: try localAddress(for: target.address, mode: target.mode),
                                      connectionUse: connectionUse)
            } else {
                guard !connectionUse.sharesInput else {
                    throw ConnectionProblem("扩展屏＋键鼠需要从列表选择通过 Wi-Fi 配对或雷雳连接的接收端。")
                }
                let code = try PairingCode(text: text)
                session = HostSession(code: code, local: try localAddress(for: code.address, mode: code.mode))
            }
            guard #available(macOS 12.3, *) else {
                throw ConnectionProblem("扩展屏主机需要 macOS 12.3 或更新版本。")
            }
            guard CGPreflightScreenCaptureAccess() else {
                show("请在「系统设置 → 隐私与安全 → 屏幕与系统音频录制」允许 Mac 扩展屏，再重新打开程序。")
                launchSession?.publishState("screen-recording-required")
                CGRequestScreenCaptureAccess()
                return
            }
            host = session
            launchSession?.publishState("connecting")
            session.onStatus = { [weak self] in self?.show($0) }
            session.onEnterNumericCode = { [weak self] in
                guard let self else { return }
                self.show("")
                self.enteringDigits = true
                self.input = ""
                self.window.makeKeyAndOrderFront(nil)
                self.launchSession?.publishState("enter-digits")
            }
            session.onAwaitingApproval = { [weak self] in
                self?.enteringDigits = false
                self?.input = ""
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
                self?.connected = true
                self?.reconnectAttempts = 0
                if let id = self?.selectedReceiver?.wiredID, WiredTrust.read(id.uuidString) != nil {
                    self?.trustedIDs.insert(id)
                }
                if let session, let peer = session.verifiedFilePeer {
                    if let id = peer.wiredID, peer.supportsScreenControl {
                        session.onScreen = { [weak self] state in
                            self?.screens.received(state)
                            self?.refreshScreenSync()
                            self?.startLockInputIfReady()
                        }
                        self?.screens.attach(id) { [weak session] in session?.screen($0) }
                    }
                    session.onDisks = { [weak self] in self?.files.receiveDisks($0) }
                    self?.files.connected(peer, authenticated: peer.wiredID) { [weak session] in session?.watchDisks($0) }
                }
                self?.mixer.attach(session, id: self?.selectedReceiver?.wiredID, name: self?.selectedReceiver?.name ?? "扩展屏")
                if available, let session {
                    self?.prepareCombinedDesktopSpace(for: session)
                } else {
                    self?.show("")
                }
                self?.launchSession?.publishState("sending \(size.width)x\(size.height)")
            }
            session.onStop = { [weak self] reason in
                guard let self else { return }
                self.lockRequestUntil = 0
                self.syncTimer?.invalidate()
                self.syncTimer = nil
                self.screens.detach()
                self.files.disconnected()
                let wasConnected = self.connected
                let requestedSwitch = self.switching
                self.switching = false
                if !self.closing, !self.explicitDisconnect, !self.useDirectCode,
                   let current = self.selectedReceiver, let id = current.wiredID,
                   self.trustedIDs.contains(id), self.reconnectAttempts < 4,
                   requestedSwitch || (self.screens.follow && wasConnected && current.supportsScreenControl) || (self.linkPreference == .automatic && (wasConnected || self.reconnectAttempts > 0 || current.mode.isCable)) {
                    if !requestedSwitch {
                        self.failedRoutes.insert(current.mode)
                        self.reconnectTarget = current
                    }
                    self.discoveryDeadline = Date().addingTimeInterval(35)
                    self.reconnectAttempts += 1
                    self.nextAttempt = Date().addingTimeInterval(0.35)
                }
                self.mixer.attach(nil)
                self.host = nil
                self.hostedDisplayID = nil
                self.sharedInputRequested = false
                self.pendingSpaceStops = 0
                self.closeSharedInputWindow()
                self.connected = false
                self.enteringDigits = false
                self.input = ""
                if self.reconnectTarget == nil, !self.useDirectCode, !self.nearbyChoices.contains(where: { $0 == self.selectedReceiver }) {
                    self.selectedReceiver = self.nearbyChoices.first
                }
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

    private func prepareCombinedDesktopSpace(for host: HostSession) {
        guard host.supportsCombinedDesktopSpaces, NSScreen.screensHaveSeparateSpaces,
              let screen = hostedScreen() else {
            show("")
            return
        }
        let inputWindow = SharedInputWindow(screen: screen, dedicatedSpace: true, interactiveSlide: host.supportsDesktopSlide,
            send: { [weak host] in host?.sendSharedInput($0) },
            end: { [weak self] in self?.sharedInputWindow?.selectExtensionSpace() })
        sharedInputWindow = inputWindow
        host.onDesktopMotion = { [weak inputWindow] in inputWindow?.noteDesktopMotion() }
        host.onPointerBoundary = { [weak inputWindow] in inputWindow?.updatePointerOwnership(sampleMovement: true) }
        preparingSpace = true
        host.setVideoOutputPaused(true)
        inputWindow.onSpacePrepared = { [weak self, weak host] in
            guard let self else { return }
            host?.trackDesktopSlide(true)
            host?.setVideoOutputPaused(false)
            self.preparingSpace = false
            self.show("")
        }
        inputWindow.onSpaceSelection = { [weak self] active in
            guard let self else { return }
            if active && self.lockRequestUntil > ProcessInfo.processInfo.systemUptime {
                self.startLockInputIfReady()
            } else {
                self.lockRequestUntil = 0
                self.setSharedInput(active)
            }
        }
        let useManualSwitch = { [weak self, weak host] in
            guard let self else { return }
            host?.setVideoOutputPaused(false)
            self.closeSharedInputWindow()
            self.setSharedInput(false)
            self.show("")
        }
        inputWindow.onSpaceClosed = useManualSwitch
        inputWindow.onSpaceFailed = useManualSwitch
        inputWindow.openControlSpace()
    }

    private var syncTimer: Timer?
    private var sawPointerOutside = false
    private func refreshScreenSync() {
        let state = screens.state ?? []
        host?.setPowerPaused(screens.resting || (screens.follow && !state.intersection([.locked, .asleep]).isEmpty))
        guard screens.canPrepareInput, state.contains([.locked, .lockInput]),
              !state.contains(.failed), host?.canShareInput == true,
              host?.supportsCombinedDesktopSpaces == true else {
            syncTimer?.invalidate()
            syncTimer = nil
            return
        }
        guard syncTimer == nil else { return }
        sawPointerOutside = hostedScreen().map { !$0.frame.contains(NSEvent.mouseLocation) } ?? false
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] timer in
            guard let self, self.screens.canPrepareInput else {
                timer.invalidate()
                self?.syncTimer = nil
                return
            }
            guard !self.preparingSpace, !self.sharedInputRequested, let screen = self.hostedScreen(),
                  ScreenState.current.intersection([.locked, .asleep]).isEmpty else { return }
            if !screen.frame.contains(NSEvent.mouseLocation) { self.sawPointerOutside = true; return }
            guard self.sawPointerOutside, NSEvent.pressedMouseButtons == 0 else { return }
            timer.invalidate()
            self.syncTimer = nil
            self.toggleLockInput()
        }
        syncTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private var lockRequestUntil: TimeInterval = 0
    func toggleLockInput() {
        guard host?.canShareInput == true, screens.state?.contains([.locked, .lockInput]) == true,
              !preparingSpace else { return }
        screens.cancelPreparation()
        if sharedInputRequested { toggleSharedInput(); return }
        lockRequestUntil = ProcessInfo.processInfo.systemUptime + 8
        if screens.state?.contains(.asleep) == true { screens.perform(.wake) }
        else { startLockInputIfReady() }
    }

    private func startLockInputIfReady() {
        guard let state = screens.state, state.contains(.locked) else { lockRequestUntil = 0; return }
        guard !state.contains(.asleep), lockRequestUntil > ProcessInfo.processInfo.systemUptime,
              !sharedInputRequested else { return }
        if let input = sharedInputWindow, input.usesDedicatedSpace, !input.spaceSelected {
            if !input.selectControlSpace() { lockRequestUntil = 0 }
            return
        }
        lockRequestUntil = 0
        setSharedInput(true, lockOnly: true)
    }

    func toggleSharedInput() {
        DesktopSwitchLog.event("switch-button")
        if let inputWindow = sharedInputWindow, inputWindow.usesDedicatedSpace {
            if inputWindow.spaceSelected { inputWindow.selectExtensionSpace() }
            else { inputWindow.selectControlSpace() }
            return
        }
        setSharedInput(!sharedInputRequested)
    }

    private func setSharedInput(_ active: Bool, lockOnly: Bool = false) {
        if active, screens.state?.contains(.locked) == true, !lockOnly {
            sharedInputWindow?.selectExtensionSpace()
            return
        }
        guard let host, host.canShareInput, active != sharedInputRequested else { return }
        sharedInputRequested = active
        let dedicated = sharedInputWindow?.usesDedicatedSpace == true
        if dedicated { host.setVideoOutputPaused(active) }
        if active {
            show("正在切换到接收端桌面…")
        } else if dedicated {
            pendingSpaceStops += 1
            show("")
        } else {
            closeSharedInputWindow()
        }
        host.requestSharedInput(active, videoPaused: dedicated && active, lockOnly: lockOnly)
    }

    private func closeSharedInputWindow() {
        host?.trackDesktopSlide(false)
        host?.onDesktopMotion = nil
        host?.onPointerBoundary = nil
        sharedInputWindow?.close()
        sharedInputWindow = nil
        preparingSpace = false
    }

    private func updateSharedInput(_ result: SharedInputProtocol.Result) {
        switch result {
        case .active:
            guard sharedInputRequested, let host else { return }
            if let inputWindow = sharedInputWindow {
                if inputWindow.usesDedicatedSpace {
                    show("")
                    inputWindow.showForInput()
                }
                return
            }
            guard let screen = hostedScreen() else {
                setSharedInput(false)
                return
            }
            let inputWindow = SharedInputWindow(screen: screen, send: { [weak host] event in
                host?.sendSharedInput(event)
            }, end: { [weak self] in self?.setSharedInput(false) })
            sharedInputWindow = inputWindow
            show("")
            inputWindow.showForInput()
        case .stopped:
            if pendingSpaceStops > 0 {
                pendingSpaceStops -= 1
                return
            }
            if let inputWindow = sharedInputWindow, inputWindow.usesDedicatedSpace {
                DesktopSwitchLog.event("receiver-stopped")
                inputWindow.selectExtensionSpace()
                return
            }
            if sharedInputRequested, sharedInputWindow == nil { return }
            sharedInputRequested = false
            closeSharedInputWindow()
            show("")
        case .needsPermission, .unavailable:
            guard sharedInputRequested else { return }
            DesktopSwitchLog.event("receiver-unavailable")
            sharedInputRequested = false
            host?.setVideoOutputPaused(false)
            sharedInputWindow?.selectExtensionSpace()
            closeSharedInputWindow()
            if result == .needsPermission {
                show("首次使用需在另一台 Mac 上批准辅助功能。批准后再试。")
            } else {
                show("请解锁另一台 Mac 后重试。")
            }
        }
    }

    private func beginReceivingSharedInput(lockOnly: Bool, _ complete: @escaping (SharedInputProtocol.Result) -> Void) {
        guard SharedInputReceiver.canControl(lockOnly: lockOnly),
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
        let inputReceiver = SharedInputReceiver(display: display, lockOnly: lockOnly)
        sharedInputReceiver = inputReceiver
        if lockOnly {
            complete(.active)
            DispatchQueue.main.asyncAfter(deadline: .now()+90) { [weak self, weak inputReceiver] in
                guard let self, let inputReceiver, self.sharedInputReceiver === inputReceiver else { return }
                self.receiver?.revokeSharedInput()
            }
            return
        }
        window.orderOut(nil)
        launchSession?.publishState("receiving-shared-input")
        if persistentCombinedVideo, let viewer {
            viewer.revealLocalDesktop(resetStream: receiver?.resumeWithKeyframe == true)
            complete(.active)
        } else {
            dismissVideo(restoreControls: false) { complete(.active) }
        }
    }

    @objc private func revokeSharedInput() {
        receiver?.revokeSharedInput()
    }

    func disconnect() {
        screens.cancelPreparation()
        explicitDisconnect = true
        reconnectTarget = nil
        failedRoutes.removeAll()
        reconnectAttempts = 0

        host?.stop(connected ? "已断开连接。" : "已取消连接。")
    }

    func toggleReceiver() {
        if let receiver {
            receiver.stop()
            return
        }
        changeLink(selectedLink)
        let address = selectedAddress
        guard address != nil || selectedLink == .automatic else {
            show(selectedLink == .usb ? "未检测到 USB-C 网卡，请使用支持数据传输的线缆直连两台 Mac。" : selectedLink == .thunderbolt
                ? "等待雷雳网桥取得 IPv4 地址。可在「系统设置 → 网络 → 雷雳网桥」查看。"
                : "还没有可用的局域网 IPv4 地址。")
            launchSession?.publishState("network-unavailable")
            return
        }
        if selectedLink == .wifi && WiredTrust.read(WiredTrust.receiverAccount) == nil {
            show("请先用 USB-C 或雷雳线完成一次配对，再选择 Wi-Fi。")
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
        let session = ReceiverSession(address: address, mode: selectedLink,
                                      format: format)
        receiver = session
        show("正在生成连接码…")
        session.onCode = { [weak self] code in
            guard let link = self?.selectedLink else { return }
            UserDefaults.standard.set(link.rawValue, forKey: "ReceiverLink")
            if link == .automatic || link == .usb {
                self?.backupCode = nil
                self?.show(link == .automatic ? "自动接收 · 雷雳优先，其次 USB-C、Wi-Fi。" : "等待 USB-C 主机…")
                self?.launchSession?.publishState("waiting")
                return
            }
            if code.mode == .wifi {
                self?.backupCode = nil
                self?.show("等待同一 Wi-Fi 下已配对的主机…")
                self?.launchSession?.publishState("waiting")
                return
            }
            self?.backupCode = code.text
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
            self?.generated = code
            self?.show("把上面的 6 位数字输入主机。")
        }
        session.onNumericApproval = { [weak self] in
            self?.awaitingApproval = true
            self?.show("主机已验证数字，是否允许连接？")
            self?.window.makeKeyAndOrderFront(nil)
        }
        session.onSample = { [weak self] sample, acknowledge in
            self?.showVideo(sample, acknowledge: acknowledge)
        }
        receiverScreen.suspendWake = { [weak self] in self?.viewer?.setPowerSuspended($0) }
        receiverScreen.releaseInput = { [weak session] in session?.revokeSharedInput() }
        receiverScreen.onChange = { [weak self, weak session] state in
            if self?.sharedInputReceiver?.lockOnly == true && !state.contains(.locked) {
                session?.revokeSharedInput()
            }
            session?.reportScreen(state)
        }
        session.onScreenCommand = { [weak self] in self?.receiverScreen.handle($0) }
        session.onPointerMode = { [weak self] separate in
            self?.connected = true
            self?.show("")
            self?.launchSession?.publishPointerMode(separate)
        }
        session.onPointer = { [weak self] update in self?.showPointer(update) }
        session.onCombinedVideo = { [weak self] in self?.persistentCombinedVideo = true }
        session.onDesktopSlide = { [weak self] fraction in
            guard let self, self.persistentCombinedVideo else { return }
            self.viewer?.slideDesktop(by: fraction, controlling: self.sharedInputReceiver != nil)
        }
        session.onSharedInputStart = { [weak self] lockOnly, complete in
            guard let self else { complete(.unavailable); return }
            self.beginReceivingSharedInput(lockOnly: lockOnly, complete)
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
            self?.receiverScreen.stop()
            self?.persistentCombinedVideo = false
            self?.dismissVideo()
            self?.generated = ""
            self?.awaitingApproval = false
            self?.connected = false
            self?.show(reason)
            self?.launchSession?.publishState("waiting \(reason)")
        }
        session.onStop = { [weak self] reason in
            guard let self else { return }
            self.receiverScreen.stop()
            self.receiver = nil
            self.persistentCombinedVideo = false
            self.dismissVideo()
            self.generated = ""
            self.backupCode = nil
            self.awaitingApproval = false
            self.connected = false
            self.show(reason)
            self.launchSession?.publishState("stopped \(reason)")
        }
        do {
            try session.start()
        } catch {
            session.stop(error.localizedDescription)
        }
    }

    func copyCode() {
        guard let backupCode else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(backupCode, forType: .string)
        show("已复制备用直连码。可粘贴到主机的备用直连码输入栏。")
    }

    func declineConnection() {
        receiver?.declineNumericPairing()
    }

    func approveConnection() {
        awaitingApproval = false
        generated = ""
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
            if let self, restoreControls, self.viewer == nil, !self.receiverControlsHidden, !self.closing {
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
            trustedIDs.removeAll()
            reconnectTarget = nil
            cableOfferID = nil
            show("已忘记本机的有线配对。下次连接需要验证 6 位数字。")
        } else {
            show("无法清除本机钥匙串中的有线配对。")
        }
    }

    @objc private func toggleInk(_ item: NSMenuItem) {
        if let ink { ink.stop(); return }
        guard !isReceiver else { show("请先切换到主机。"); return }
        let alert = NSAlert()
        alert.messageText = "连接文石 Tab 10C Pro？"
        alert.informativeText = "请先安装文石接收端并结束 USB 文件传输。切换到配件模式后，独立桌面将通过 USB 发往文石。断开后拔插线缆即可恢复文件传输。"
        let rotationKey = "Ink.Clockwise"
        let rotation = NSButton(checkboxWithTitle: "横屏 · 画面顺时针旋转 90°", target: nil, action: nil)
        rotation.state = (UserDefaults.standard.object(forKey: rotationKey) as? Bool ?? true) ? .on : .off
        rotation.sizeToFit()
        alert.accessoryView = rotation
        alert.addButton(withTitle: "连接文石")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let clockwise = rotation.state == .on
        UserDefaults.standard.set(clockwise, forKey: rotationKey)
        inkSettings.landscape = clockwise
        let session = InkSession(clockwise: clockwise, settings: inkSettings)
        ink = session
        item.title = "断开文石扩展屏"
        session.onState = { [weak self, weak item] message, ended in
            if ended {
                self?.ink = nil
                item?.title = "连接文石扩展屏（USB）"
            }
            self?.show(message)
        }
        session.start()
    }

    private func installMenus() {
        let menu = NSMenu()
        let program = NSMenuItem()
        let programMenu = NSMenu(title: "Mac 扩展屏")
        let padItem = programMenu.addItem(withTitle: "连接 iPad 扩展屏（Wi-Fi）",
                                          action: #selector(togglePad(_:)), keyEquivalent: "")
        padItem.target = self
        let inkItem = programMenu.addItem(withTitle: "连接文石扩展屏（USB）",
                                          action: #selector(toggleInk(_:)), keyEquivalent: "")
        inkItem.target = self
        let quality = programMenu.addItem(withTitle: "文石画质…", action: #selector(showInkPanel), keyEquivalent: ",")
        quality.target = self
        programMenu.addItem(.separator())
        if #available(macOS 13, *) {
            let item = programMenu.addItem(withTitle: "登录后在后台待命", action: #selector(toggleLogin), keyEquivalent: "")
            item.target = self
            loginItem = item
        }
        let forget = programMenu.addItem(withTitle: "忘记有线配对", action: #selector(forgetWiredPairing), keyEquivalent: "")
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

final class VideoWindow: NSPanel, NSWindowDelegate {
    private let renderer = AVSampleBufferDisplayLayer()
    private let videoQueue = DispatchQueue(label: "MacExtend.gradient", qos: .userInteractive)
    private var gradientPass: GradientPass?
    private var useGradient: Bool?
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
        // A regular window can be ordered but off-Space while a different
        // application owns a fullscreen Space. The panel must be nonactivating
        // at creation, including the interactive preview before we become key.
        let style: NSWindow.StyleMask = persistent
            ? [.borderless, .nonactivatingPanel]
            : [.titled, .closable, .resizable, .fullSizeContentView]
        let bounds = persistent ? screen.frame : screen.visibleFrame
        super.init(contentRect: bounds, styleMask: style,
                   backing: .buffered, defer: false)
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        isMovable = false
        acceptsMouseMovedEvents = true
        title = "扩展桌面"
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        if persistent {
            canHide = false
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
        guard persistent, !isClosing else { return }
        // A player can move to a different Space while our cover is hidden.
        // Saved presentation options do not imply the cover is still visible.
        ignoresMouseEvents = false
        positionDesktop(at: 0)
        let foreground = NSWorkspace.shared.frontmostApplication
        if foreground?.processIdentifier != NSRunningApplication.current.processIdentifier {
            previousDesktopApp = foreground
        }
        presentationMode = "persistent-cover"
        if previousFallbackOptions == nil { previousFallbackOptions = NSApp.presentationOptions }
        NSApp.presentationOptions = [.hideDock, .hideMenuBar]
        orderFrontRegardless()
        makeKey()
        activateApplication()
        reportPicture()
    }

    func revealLocalDesktop(resetStream: Bool = false) {
        guard persistent, !isClosing else { return }
        // During a reverse swipe the full-size transparent part of the
        // preview must never intercept a click intended for the player.
        ignoresMouseEvents = true
        if resetStream {
            gradientPass = nil
            useGradient = nil
            // A hidden renderer can stop signalling readiness while the player
            // owns the display. Discard its obsolete work and return each credit.
            pendingRenderer?.stopRequestingMediaData()
            pendingRenderer = nil
            let obsolete = pendingFrames
            pendingFrames.removeAll()
            videoTarget.flush()
            for frame in obsolete { frame.acknowledge() }
        }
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
        positionDesktop(at: fraction)
        guard controlling else { return }
        if abs(fraction) == 1 {
            orderOut(nil)
        } else if fraction != 0 && (!isVisible || !isOnActiveSpace || !occlusionState.contains(.visible)) {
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

    private var powerSuspended = false
    func setPowerSuspended(_ blocked: Bool) {
        guard blocked != powerSuspended else { return }
        powerSuspended = blocked
        if blocked { displayWake.stop() } else { startKeepingDisplayAwake() }
    }
    private func startKeepingDisplayAwake() {
        guard !powerSuspended, ScreenState.current.intersection([.locked, .asleep]).isEmpty else { return }
        if !isClosing, isKeyWindow, isVisible, hasPicture, presentationMode != nil {
            displayWake.start()
        }
    }

    func windowDidChangeOcclusionState(_ notification: Notification) {
        if persistent, !ignoresMouseEvents, occlusionState.contains(.visible) {
            reportPicture()
        }
    }

    private func reportPicture() {
        guard !isClosing, isVisible, hasPicture, let presentationMode else { return }
        if persistent && (ignoresMouseEvents || !isOnActiveSpace || !occlusionState.contains(.visible)) { return }
        startKeepingDisplayAwake()
        let dockHidden = NSApp.currentSystemPresentationOptions.contains(.hideDock)
        onFullscreenPicture?("rendering-fullscreen \(Int(frame.width))x\(Int(frame.height)) \(presentationMode) dock=\(dockHidden ? "hidden" : "unconfirmed")")
    }

    private var videoTarget: AVQueuedSampleBufferRendering {
        if #available(macOS 14.0, *) {
            let target = renderer.sampleBufferRenderer
            if target.status == .failed { target.flush() }
            return target
        }
        if renderer.status == .failed { renderer.flush() }
        return renderer
    }

    func display(_ sample: CMSampleBuffer, acknowledge: @escaping () -> Void) {
        if useGradient == nil {
            useGradient = GradientPass.accepts(sample)
            if useGradient == true { gradientPass = GradientPass() }
        }
        guard let pass = gradientPass else {
            enqueueVideo(sample, acknowledge: acknowledge)
            return
        }
        videoQueue.async { [weak self] in
            let output = autoreleasepool { pass.process(sample) }
            DispatchQueue.main.async {
                guard let self, !self.isClosing, self.gradientPass === pass else {
                    acknowledge()
                    return
                }
                self.enqueueVideo(output, acknowledge: acknowledge)
            }
        }
    }

    private func enqueueVideo(_ sample: CMSampleBuffer, acknowledge: @escaping () -> Void) {
        let target = videoTarget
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
