import AppKit
import CoreGraphics
import OSLog

enum DesktopSwitchLog {
    private static let logger = Logger(subsystem: "local.macextend.MacExtend", category: "DesktopSwitch")

    static func event(_ label: StaticString) {
        logger.notice("\(String(describing: label), privacy: .public)")
    }
}

enum ConnectionUse: Int {
    // Keep the combined value stable across upgrades. The retired value 1
    // falls back to display-only without enabling remote input.
    case display = 0
    case combined = 2

    var sharesInput: Bool { self != .display }
}

enum SharedInputProtocol {
    static let request: UInt8 = 5
    static let event: UInt8 = 6
    static let response: UInt8 = 7
    static let lockControl: UInt8 = 250
    static let prepareCombined: UInt8 = 3
    static let controlWithResumeFrame: UInt8 = 5

    enum Result: UInt8 {
        case stopped, active, needsPermission, unavailable
    }
}

struct SharedInputEvent: Codable {
    enum Kind: UInt8, Codable {
        case move, down, up, drag, keyDown, keyUp, modifiers, scroll, release
        case suspend = 10, resume
    }

    let kind: Kind
    var x: Double = 0
    var y: Double = 0
    var code: UInt16 = 0
    var flags: UInt64 = 0
    var count: Int32 = 0
    var dx: Int32 = 0
    var dy: Int32 = 0
    var scrollPhase: Int64 = 0
    var momentumPhase: Int64 = 0

    static let allowedFlags: CGEventFlags = [.maskAlphaShift, .maskShift, .maskControl,
                                           .maskAlternate, .maskCommand, .maskSecondaryFn,
                                           .maskNumericPad]

    // A zero after the event tag distinguishes motion from the JSON object.
    // Coordinates use the same 16-bit precision as the independent cursor.
    var compactMove: Data? {
        guard kind == .move, (0...1).contains(x), (0...1).contains(y) else { return nil }
        var data = Data([SharedInputProtocol.event, 0])
        for value in [x, y] {
            let word = UInt16((value * Double(UInt16.max)).rounded())
            data.append(UInt8(word >> 8))
            data.append(UInt8(truncatingIfNeeded: word))
        }
        withUnsafeBytes(of: flags.bigEndian) { data.append(contentsOf: $0) }
        return data
    }

    static func decodeMove(_ data: Data) -> SharedInputEvent? {
        guard data.count == 14, data.first == SharedInputProtocol.event else { return nil }
        let i = data.startIndex
        guard data[i + 1] == 0 else { return nil }
        func coordinate(_ offset: Int) -> Double {
            let word = UInt16(data[i + offset]) << 8 | UInt16(data[i + offset + 1])
            return Double(word) / Double(UInt16.max)
        }
        let flags = data.suffix(8).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        return SharedInputEvent(kind: .move, x: coordinate(2), y: coordinate(4), flags: flags)
    }

    var modifiers: CGEventFlags { CGEventFlags(rawValue: flags).intersection(Self.allowedFlags) }
}

// Only adjacent absolute positions with identical modifiers supersede each
// other. Drain before every other packet and before waiting for more data.
struct SharedMoveBatch {
    private var pending: SharedInputEvent?

    mutating func store(_ move: SharedInputEvent) -> SharedInputEvent? {
        precondition(move.kind == .move)
        let prior = pending
        pending = move
        return prior?.flags == move.flags ? nil : prior
    }

    mutating func take() -> SharedInputEvent? {
        defer { pending = nil }
        return pending
    }
}

// Both the display timer and AppKit can observe the same hardware move.
// Use the current position in either case, never replay an older queued event.
struct SharedPointerMotion {
    private var last: CGPoint?

    mutating func reset() { last = nil }

    mutating func sample(location: CGPoint, frame: CGRect, dragging: @autoclosure () -> Bool,
                         flags: @autoclosure () -> UInt64) -> SharedInputEvent? {
        guard frame.contains(location) else { return nil }
        let point = CGPoint(x: (location.x - frame.minX) / frame.width,
                            y: (frame.maxY - location.y) / frame.height)
        guard point != last, !dragging() else { return nil }
        last = point
        return SharedInputEvent(kind: .move, x: point.x, y: point.y, flags: flags())
    }
}

// A tracking-area enter/exit or a pointer sample can arrive before the
// corresponding AppKit button event. Only an actual down in this window can
// start a remote drag. A session/Space change always cancels the gesture.
enum PointerHandoff: Equatable {
    case host, receiver, waitForRelease

    static func resolve(active: Bool, inside: Bool, ownsPointer: Bool,
                        pressed: Int, forwarding: Bool, startingButton: Int? = nil,
                        finishingDrag: Bool = false) -> PointerHandoff {
        guard active else { return .host }
        if inside && !ownsPointer {
            let startingMask = startingButton.map { 1 << $0 } ?? 0
            if pressed & ~startingMask != 0 { return .waitForRelease }
        }
        if !inside && ownsPointer && forwarding && (pressed != 0 || finishingDrag) {
            return .waitForRelease
        }
        return inside ? .receiver : .host
    }
}

// This window receives input only while the user interacts with the extension.
// No global keyboard event tap or Input Monitoring permission is needed.
final class SharedInputWindow: NSWindow, NSWindowDelegate {
    private let send: (SharedInputEvent) -> Void
    private let end: () -> Void
    private var previousHostApp: NSRunningApplication?
    private weak var previousHostWindow: NSWindow?
    private var closed = false
    let usesDedicatedSpace: Bool
    private let interactiveSlide: Bool
    private var focusObserver: NSObjectProtocol?
    private var inputReady = false
    private var ownsPointer = false
    private var releaseCheck: Timer?
    private var motion = SharedPointerMotion()
    private var forwardingScroll = false
    private var forwardingButtons = Set<Int>()
    private var spaceObserver: NSObjectProtocol?
    private var preparationTimeout: DispatchWorkItem?
    private var initialDesktopAnchor: NSWindow?
    private var enteringSpace = false
    private var spacePrepared = false
    private var swipeTimer: Timer?
    private var trackingSwipe = false
    private var lastTransition: TimeInterval = 0
    private(set) var activatingForSwitch = false

    func noteDesktopMotion() {
        lastTransition = ProcessInfo.processInfo.systemUptime
    }

    private func observeSwipes() {
        guard interactiveSlide, swipeTimer == nil else { return }
        let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] timer in
            guard let self, !self.closed else { timer.invalidate(); return }
            let inside = self.frame.contains(NSEvent.mouseLocation)
            guard inside != self.trackingSwipe else { return }
            if !inside {
                MacTrackpadSwipe.shared.stop()
                self.trackingSwipe = false
                return
            }
            self.trackingSwipe = MacTrackpadSwipe.shared.start { [weak self] direction, began in
                self?.finishSwipe(direction, began: began)
            }
            if !self.trackingSwipe { timer.invalidate() }
        }
        swipeTimer = timer
        RunLoop.main.add(timer, forMode: .common)
        timer.fire()
    }

    private func finishSwipe(_ direction: SwipeDirection, began: TimeInterval) {
        // A native transition, including one reversed halfway, wins. Only
        // request a specific destination, never toggle a second time.
        guard !closed, spacePrepared, trackingSwipe, began > lastTransition,
              frame.contains(NSEvent.mouseLocation), NSEvent.pressedMouseButtons == 0,
              let anchor = initialDesktopAnchor, anchor.isOnActiveSpace != isOnActiveSpace,
              spaceSelected == isOnActiveSpace, spaceSelected == (direction == .right) else { return }
        noteDesktopMotion()
        DesktopSwitchLog.event(direction == .left ? "swipe-to-receiver" : "swipe-to-extension")
        if direction == .left { _ = selectControlSpace() }
        else { selectExtensionSpace() }
    }

    private(set) var spaceSelected = false
    var onSpacePrepared: (() -> Void)?
    var onSpaceSelection: ((Bool) -> Void)?
    var onSpaceClosed: (() -> Void)?
    var onSpaceFailed: (() -> Void)?
    override var canBecomeKey: Bool { true }

    init(screen: NSScreen, dedicatedSpace: Bool = false, interactiveSlide: Bool = false,
         send: @escaping (SharedInputEvent) -> Void, end: @escaping () -> Void) {
        self.send = send
        self.end = end
        usesDedicatedSpace = dedicatedSpace
        self.interactiveSlide = interactiveSlide
        let inputFrame = screen.frame
        super.init(contentRect: inputFrame,
                   styleMask: dedicatedSpace ? [.titled, .resizable, .fullSizeContentView] : [.borderless],
                   backing: .buffered, defer: false)
        setFrame(inputFrame, display: true)
        isReleasedWhenClosed = false
        acceptsMouseMovedEvents = true
        level = dedicatedSpace ? .normal : .floating
        collectionBehavior = dedicatedSpace ? [.fullScreenPrimary] : [.canJoinAllSpaces]
        animationBehavior = .none
        backgroundColor = .black
        let content = interactiveSlide ? DesktopSlideSurface() : NSView()
        if dedicatedSpace {
            title = "Intel 桌面"
            titlebarAppearsTransparent = true
            delegate = self
        } else {
            isOpaque = false
            // Keep the underlying desktop usable by ScreenCaptureKit while
            // this window receives events for the remote side.
            alphaValue = 0.06
        }
        content.addTrackingArea(NSTrackingArea(rect: .zero,
            options: [.inVisibleRect, .activeAlways, .mouseEnteredAndExited, .enabledDuringMouseDrag],
            owner: self, userInfo: nil))
        contentView = content
    }

    func showForInput() {
        if usesDedicatedSpace {
            guard spaceSelected, !closed else { return }
            inputReady = true
            updatePointerOwnership()
            if !ownsPointer {
                if interactiveSlide { send(SharedInputEvent(kind: .suspend)) }
                returnKeyboardToHost()
            }
            return
        }
        guard !closed else { return }
        inputReady = true
        orderFrontRegardless()
        updatePointerOwnership()
    }

    func openControlSpace() {
        guard usesDedicatedSpace, !closed, !enteringSpace, !spacePrepared, let screen else { return }
        rememberHostFocus()
        focusObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.processIdentifier != NSRunningApplication.current.processIdentifier else { return }
            self?.previousHostApp = app
        }
        // A temporary window identifies the existing desktop of this display
        // so it stays selected once AppKit has created the adjacent Space.
        let anchorFrame = CGRect(x: screen.frame.midX - 40, y: screen.frame.midY - 24, width: 80, height: 48)
        let anchor = NSWindow(contentRect: anchorFrame, styleMask: [.titled], backing: .buffered, defer: false)
        anchor.setFrame(anchorFrame, display: false)
        anchor.alphaValue = 0.01
        anchor.isReleasedWhenClosed = false
        initialDesktopAnchor = anchor
        enter(anchor)
        spaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.updateSpaceSelection() }
        let timeout = DispatchWorkItem { [weak self] in self?.onSpaceFailed?() }
        preparationTimeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: timeout)
        enteringSpace = true
        enter(self)
        toggleFullScreen(nil)
    }

    @discardableResult
    func selectControlSpace() -> Bool {
        guard spacePrepared, !closed else { return false }
        enter(self)
        return true
    }

    func selectExtensionSpace() {
        if let anchor = initialDesktopAnchor, spacePrepared, !closed { enter(anchor) }
    }

    private func enter(_ window: NSWindow) {
        // An inactive app can have its foreground request denied. Reopen
        // the running bundle first, without bringing the settings panel up.
        if spacePrepared, !NSApp.isActive, Bundle.main.bundleURL.pathExtension == "app" {
            guard !activatingForSwitch else { return }
            activatingForSwitch = true
            let config = NSWorkspace.OpenConfiguration()
            config.createsNewApplicationInstance = false
            config.activates = true
            let wasSelected = spaceSelected
            NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: config) {
                [weak self, weak window] app, _ in
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.activatingForSwitch = false
                    guard let window, !self.closed, self.spaceSelected == wasSelected,
                          app?.processIdentifier == NSRunningApplication.current.processIdentifier
                    else { return }
                    window.makeKeyAndOrderFront(nil)
                }
            }
            return
        }
        window.makeKeyAndOrderFront(nil)
        if !NSApp.isActive {
            if #available(macOS 14.0, *) { NSApp.activate() }
            else { NSApp.activate(ignoringOtherApps: true) }
        }
    }

    func windowDidEnterFullScreen(_ notification: Notification) {
        enteringSpace = false
        guard !closed else {
            delegate = nil
            super.close()
            return
        }
        DispatchQueue.main.async { [weak self] in
            guard let self, let anchor = self.initialDesktopAnchor else { return }
            self.enter(anchor)
            self.updateSpaceSelection()
        }
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        onSpaceClosed?()
    }

    func windowDidFailToEnterFullScreen(_ window: NSWindow) {
        enteringSpace = false
        if closed {
            delegate = nil
            super.close()
        } else {
            onSpaceFailed?()
        }
    }

    func windowDidChangeOcclusionState(_ notification: Notification) {
        updateSpaceSelection()
    }

    private func updateSpaceSelection() {
        guard usesDedicatedSpace, !closed, !enteringSpace, styleMask.contains(.fullScreen) else { return }
        if !spacePrepared, let anchor = initialDesktopAnchor {
            guard anchor.isOnActiveSpace, !isOnActiveSpace else { return }
            preparationTimeout?.cancel()
            preparationTimeout = nil
            spacePrepared = true
            observeSwipes()
            onSpacePrepared?()
            return
        }
        guard spacePrepared, spaceSelected != isOnActiveSpace else { return }
        noteDesktopMotion()
        spaceSelected = isOnActiveSpace
        DesktopSwitchLog.event(spaceSelected ? "space-receiver" : "space-extension")
        if !spaceSelected {
            inputReady = false
            updatePointerOwnership()
        }
        onSpaceSelection?(spaceSelected)
    }

    private func clearSpacePreparation() {
        preparationTimeout?.cancel()
        preparationTimeout = nil
        let anchor = initialDesktopAnchor
        initialDesktopAnchor = nil
        anchor?.close()
    }

    override func mouseEntered(with event: NSEvent) {
        if usesDedicatedSpace { updateSpaceSelection() }
        updatePointerOwnership()
    }

    // The app that began a local drag receives its mouseUp, even when the
    // pointer stops on our screen. Recheck without installing a global tap.
    private func waitForRelease() {
        guard releaseCheck == nil else { return }
        let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] timer in
            guard let self, !self.closed else { timer.invalidate(); return }
            if NSEvent.pressedMouseButtons == 0 { self.updatePointerOwnership() }
        }
        releaseCheck = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    func updatePointerOwnership(sampleMovement: Bool = false, startingButton: Int? = nil,
                                finishingDrag: Bool = false) {
        // A fullscreen transition can deliver the Space notification before
        // AppKit updates window membership. Reconcile only a completed return,
        // never a partially visible or reversed swipe.
        let activeSpace = !closed && (!usesDedicatedSpace || (spaceSelected && isOnActiveSpace))
        if sampleMovement, !closed, spaceSelected, !activeSpace,
           initialDesktopAnchor?.isOnActiveSpace == true {
            updateSpaceSelection()
            return
        }
        let location = NSEvent.mouseLocation
        let handoff = PointerHandoff.resolve(active: activeSpace && inputReady, inside: frame.contains(location),
            ownsPointer: ownsPointer, pressed: NSEvent.pressedMouseButtons,
            forwarding: !forwardingButtons.isEmpty, startingButton: startingButton, finishingDrag: finishingDrag)
        if handoff == .waitForRelease {
            waitForRelease()
            return
        }
        releaseCheck?.invalidate()
        releaseCheck = nil
        let inside = handoff == .receiver
        let changed = inside != ownsPointer
        if changed {
            ownsPointer = inside
            motion.reset()
            if inside {
                takeKeyboardForReceiver()
                if interactiveSlide { send(SharedInputEvent(kind: .resume)) }
            } else {
                forwardingScroll = false
                forwardingButtons.removeAll()
                send(SharedInputEvent(kind: interactiveSlide ? .suspend : .release))
                if !usesDedicatedSpace || spaceSelected { returnKeyboardToHost() }
            }
        }
        guard inside, changed || (sampleMovement && isKeyWindow),
              let event = motion.sample(location: location, frame: frame,
                dragging: !forwardingButtons.isEmpty || NSEvent.pressedMouseButtons != 0,
                flags: UInt64(NSEvent.modifierFlags.rawValue)) else { return }
        send(event)
    }

    private func takeKeyboardForReceiver() {
        guard !isKeyWindow else { return }
        if !usesDedicatedSpace { rememberHostFocus() }
        if !NSApp.isActive {
            if #available(macOS 14.0, *) { NSApp.activate() }
            else { NSApp.activate(ignoringOtherApps: true) }
        }
        makeKey()
    }

    private func rememberHostFocus() {
        let front = NSWorkspace.shared.frontmostApplication
        if front?.processIdentifier != NSRunningApplication.current.processIdentifier {
            previousHostApp = front
            previousHostWindow = nil
        } else {
            previousHostApp = nil
            previousHostWindow = NSApp.keyWindow
        }
    }

    override func mouseExited(with event: NSEvent) {
        updatePointerOwnership()
    }

    override func resignKey() {
        forwardingButtons.removeAll()
        forwardingScroll = false
        if !usesDedicatedSpace || ownsPointer { send(SharedInputEvent(kind: .release)) }
        if !usesDedicatedSpace {
            previousHostApp = nil
            previousHostWindow = nil
        }
        super.resignKey()
    }

    override func close() {
        guard !closed else { return }
        closed = true
        releaseCheck?.invalidate()
        releaseCheck = nil
        swipeTimer?.invalidate()
        swipeTimer = nil
        if trackingSwipe {
            MacTrackpadSwipe.shared.stop()
            trackingSwipe = false
        }
        if let focusObserver { NSWorkspace.shared.notificationCenter.removeObserver(focusObserver) }
        focusObserver = nil
        if let spaceObserver { NSWorkspace.shared.notificationCenter.removeObserver(spaceObserver) }
        spaceObserver = nil
        clearSpacePreparation()
        returnKeyboardToHost()
        guard !enteringSpace else { return }
        delegate = nil
        super.close()
    }

    private func returnKeyboardToHost() {
        guard isKeyWindow else { return }
        if !usesDedicatedSpace && closed { send(SharedInputEvent(kind: .release)) }
        if usesDedicatedSpace && !closed {
            // A foreground request for an app whose windows are all on the
            // extension can take the display back there. Restore only a
            // visible host target. Input is already suspended independently.
            guard NSApp.isActive, isOnActiveSpace else { return }
            if let app = previousHostApp, !app.isTerminated,
               hasVisibleHostWindow(for: app.processIdentifier) {
                DesktopSwitchLog.event("restore-visible-host-app")
                app.activate()
            } else if let window = NSApp.orderedWindows.first(where: {
                $0 !== self && $0 !== initialDesktopAnchor && $0.isVisible &&
                $0.isOnActiveSpace && $0.canBecomeKey && !$0.frame.intersects(frame)
            }) {
                DesktopSwitchLog.event("restore-host-window")
                window.makeKey()
            }
            return
        }
        if let previousHostApp, !previousHostApp.isTerminated {
            previousHostApp.activate()
        } else {
            previousHostWindow?.makeKey()
        }
    }

    private func hasVisibleHostWindow(for pid: pid_t) -> Bool {
        guard let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                       kCGNullWindowID) as? [[String: Any]] else { return false }
        return windows.contains { window in
            guard window[kCGWindowOwnerPID as String] as? pid_t == pid,
                  window[kCGWindowLayer as String] as? Int == 0,
                  let bounds = window[kCGWindowBounds as String] as? [String: Any],
                  let rect = CGRect(dictionaryRepresentation: bounds as CFDictionary),
                  !rect.isEmpty else { return false }
            return NSScreen.screens.contains { screen in
                guard screen != self.screen,
                      let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
                else { return false }
                return CGDisplayBounds(id.uint32Value).contains(CGPoint(x: rect.midX, y: rect.midY))
            }
        }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard acceptsSharedInput, event.window === self, frame.contains(NSEvent.mouseLocation) else {
            return super.performKeyEquivalent(with: event)
        }
        sendEvent(event)
        return true
    }

    override func sendEvent(_ event: NSEvent) {
        let move = event.type == .mouseMoved && event.window === self
        let startingButton: Int?
        let continuing: Bool
        switch event.type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            startingButton = event.window === self && frame.contains(convertPoint(toScreen: event.locationInWindow))
                ? event.buttonNumber : nil
            continuing = false
        case .leftMouseDragged, .rightMouseDragged, .otherMouseDragged,
             .leftMouseUp, .rightMouseUp, .otherMouseUp:
            startingButton = nil
            continuing = event.window === self && forwardingButtons.contains(event.buttonNumber)
        default:
            startingButton = nil
            continuing = false
        }
        updatePointerOwnership(sampleMovement: move && usesDedicatedSpace,
                               startingButton: startingButton, finishingDrag: continuing)
        if usesDedicatedSpace && move && ownsPointer { return }
        guard acceptsSharedInput || (continuing && ownsPointer && !closed) else {
            super.sendEvent(event)
            return
        }
        let flags = event.modifierFlags
        if event.type == .keyDown, event.keyCode == 53,
           flags.intersection(.deviceIndependentFlagsMask) == [.control, .option] {
            DesktopSwitchLog.event("escape-to-extension")
            end()
            return
        }
        let kind: SharedInputEvent.Kind
        switch event.type {
        case .mouseMoved: kind = .move
        case .leftMouseDown, .rightMouseDown, .otherMouseDown: kind = .down
        case .leftMouseUp, .rightMouseUp, .otherMouseUp: kind = .up
        case .leftMouseDragged, .rightMouseDragged, .otherMouseDragged: kind = .drag
        case .keyDown: kind = .keyDown
        case .keyUp: kind = .keyUp
        case .flagsChanged: kind = .modifiers
        case .scrollWheel: kind = .scroll
        default:
            super.sendEvent(event)
            return
        }
        guard let eventWindow = event.window, eventWindow === self else { return }
        let location = event.locationInWindow
        let point = CGPoint(x: min(1, max(0, location.x / frame.width)),
                            y: min(1, max(0, 1 - location.y / frame.height)))
        if kind == .keyDown || kind == .keyUp || kind == .modifiers {
            guard frame.contains(NSEvent.mouseLocation) else { return }
        }
        let button = kind == .down || kind == .up || kind == .drag ? event.buttonNumber : 0
        guard (0...2).contains(button) else { return }
        switch kind {
        case .down:
            motion.reset()
            forwardingButtons.insert(button)
        case .drag: guard forwardingButtons.contains(button) else { return }
        case .up: guard forwardingButtons.remove(button) != nil else { return }
        case .scroll where usesDedicatedSpace:
            if event.phase.contains(.began) { forwardingScroll = true }
            if !event.momentumPhase.isEmpty || !event.phase.isEmpty {
                guard forwardingScroll else { return }
            }
            if event.momentumPhase.contains(.ended) || event.phase.contains(.cancelled) { forwardingScroll = false }
        default: break
        }
        let key = kind == .keyDown || kind == .keyUp || kind == .modifiers ? event.keyCode : UInt16(button)
        let clickCount = kind == .down || kind == .up || kind == .drag ? min(event.clickCount, 3) : 0
        var input = SharedInputEvent(kind: kind,
                                     x: point.x, y: point.y,
                                     code: key, flags: UInt64(flags.rawValue), count: Int32(clickCount))
        if kind == .scroll, let scroll = event.cgEvent {
            input.dx = Int32(clamping: scroll.getIntegerValueField(.scrollWheelEventPointDeltaAxis2))
            input.dy = Int32(clamping: scroll.getIntegerValueField(.scrollWheelEventPointDeltaAxis1))
            input.scrollPhase = scroll.getIntegerValueField(.scrollWheelEventScrollPhase)
            input.momentumPhase = scroll.getIntegerValueField(.scrollWheelEventMomentumPhase)
        }
        send(input)
        if kind == .up { updatePointerOwnership() }
    }

    private var acceptsSharedInput: Bool {
        !closed && ownsPointer && (!usesDedicatedSpace || isOnActiveSpace) && frame.contains(NSEvent.mouseLocation)
    }
}

// CGEvent-created presses and releases otherwise all have event number 0.
// Preserve the host's click count and pair each release with its own press.
struct SharedMouseClicks {
    private var next: UInt16 = 0
    private var active: [UInt16: (number: UInt16, count: Int32)] = [:]

    mutating func reset() { active.removeAll() }

    mutating func apply(_ input: SharedInputEvent, to event: CGEvent?) {
        if input.kind == .down {
            next = next == UInt16.max ? 1 : next + 1
            active[input.code] = (next, min(3, max(1, input.count)))
        }
        guard input.kind != .move, let press = active[input.code] else { return }
        event?.setIntegerValueField(.mouseEventNumber, value: Int64(press.number))
        event?.setIntegerValueField(.mouseEventClickState, value: Int64(press.count))
        if input.kind == .up { active[input.code] = nil }
    }
}

final class SharedInputReceiver {
    private let source = CGEventSource(stateID: .privateState)
    private let display: CGDirectDisplayID
    private var keys = Set<CGKeyCode>()
    private var buttons = Set<UInt16>()
    private var clicks = SharedMouseClicks()
    private var lastPoint = CGPoint.zero
    private var suspended = false
    private var activity: NSObjectProtocol?

    // All receiver windows can be hidden while forwarding to a foreground
    // player. Request interactive scheduling only while control is active.
    private func setInteractive(_ active: Bool) {
        if active, activity == nil {
            activity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
                reason: "Remote keyboard and pointer control")
        } else if !active, let activity {
            ProcessInfo.processInfo.endActivity(activity)
            self.activity = nil
        }
    }

    deinit { setInteractive(false) }

    private var scrolling = false
    private var momentum = false

    let lockOnly: Bool
    static func canControl(lockOnly: Bool) -> Bool {
        guard let session = CGSessionCopyCurrentDictionary() as NSDictionary?,
              session[kCGSessionOnConsoleKey as String] as? Bool == true,
              (session["CGSSessionScreenIsLocked"] as? Bool == true) == lockOnly else { return false }
        return true
    }

    init(display: CGDirectDisplayID, lockOnly: Bool = false) {
        self.lockOnly = lockOnly
        self.display = display
        source?.localEventsSuppressionInterval = 0
    }

    func apply(_ input: SharedInputEvent) {
        if input.kind == .suspend {
            suspended = true
            setInteractive(false)
            releaseAll()
            if !lockOnly && Self.canControl(lockOnly: false) { NSCursor.setHiddenUntilMouseMoves(true) }
            return
        }
        if input.kind == .resume {
            if suspended { NSCursor.setHiddenUntilMouseMoves(false) }
            suspended = false
            return
        }
        guard !suspended else { return }
        guard Self.canControl(lockOnly: lockOnly) else {
            setInteractive(false)
            releaseAll()
            return
        }
        guard (0...1).contains(input.x), (0...1).contains(input.y) else { return }
        setInteractive(input.kind != .release)
        let bounds = CGDisplayBounds(display)
        let point = CGPoint(x: bounds.minX + input.x * max(0, bounds.width - 1),
                            y: bounds.minY + input.y * max(0, bounds.height - 1))
        let event: CGEvent?
        switch input.kind {
        case .move, .down, .up, .drag:
            guard input.code <= 2 else { return }
            let index = Int(input.code)
            let types: [CGEventType]
            switch input.kind {
            case .down: types = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
            case .up: types = [.leftMouseUp, .rightMouseUp, .otherMouseUp]
            case .drag: types = [.leftMouseDragged, .rightMouseDragged, .otherMouseDragged]
            default: types = [.mouseMoved, .mouseMoved, .mouseMoved]
            }
            if input.kind == .down { buttons.insert(input.code) }
            if input.kind == .up { buttons.remove(input.code) }
            lastPoint = point
            event = mouse(types[index], at: point, button: input.code)
            clicks.apply(input, to: event)
        case .keyDown, .keyUp, .modifiers:
            guard input.code <= 127 else { return }
            if input.kind == .keyDown { keys.insert(input.code) }
            if input.kind == .keyUp { keys.remove(input.code) }
            event = CGEvent(keyboardEventSource: source, virtualKey: input.code, keyDown: input.kind != .keyUp)
            if input.kind == .modifiers {
                event?.type = .flagsChanged
                if Self.modifierFlag(for: input.code).map(input.modifiers.contains) == true {
                    keys.insert(input.code)
                } else {
                    keys.remove(input.code)
                }
            }
        case .scroll:
            scrolling = input.scrollPhase & 3 != 0
            momentum = input.momentumPhase == 1 || input.momentumPhase == 2
            lastPoint = point
            event = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2,
                            wheel1: min(2000, max(-2000, input.dy)), wheel2: min(2000, max(-2000, input.dx)), wheel3: 0)
            event?.location = point
            event?.setIntegerValueField(.scrollWheelEventScrollPhase, value: input.scrollPhase & 15)
            event?.setIntegerValueField(.scrollWheelEventMomentumPhase, value: input.momentumPhase & 7)
        case .release, .suspend, .resume:
            releaseAll()
            return
        }
        event?.flags = input.modifiers
        event?.post(tap: .cghidEventTap)
    }

    func finish() {
        setInteractive(false)
        if suspended { NSCursor.setHiddenUntilMouseMoves(false) }
        releaseAll()
    }

    private func releaseAll() {
        defer {
            keys.removeAll()
            buttons.removeAll()
            clicks.reset()
            scrolling = false
            momentum = false
        }
        guard Self.canControl(lockOnly: lockOnly) else { return }
        if scrolling || momentum {
            let stop = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2,
                               wheel1: 0, wheel2: 0, wheel3: 0)
            stop?.location = lastPoint
            stop?.setIntegerValueField(.scrollWheelEventScrollPhase, value: scrolling ? 8 : 0)
            stop?.setIntegerValueField(.scrollWheelEventMomentumPhase, value: momentum ? 3 : 0)
            stop?.post(tap: .cghidEventTap)
        }
        for code in keys {
            let event = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: false)
            event?.flags = []
            if Self.modifierFlag(for: code) != nil { event?.type = .flagsChanged }
            event?.post(tap: .cghidEventTap)
        }
        let types: [CGEventType] = [.leftMouseUp, .rightMouseUp, .otherMouseUp]
        for button in buttons {
            let up = mouse(types[Int(button)], at: lastPoint, button: button)
            clicks.apply(SharedInputEvent(kind: .up, code: button), to: up)
            up?.post(tap: .cghidEventTap)
        }
    }

    private func mouse(_ type: CGEventType, at point: CGPoint, button: UInt16) -> CGEvent? {
        guard let button = CGMouseButton(rawValue: UInt32(button)) else { return nil }
        return CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: button)
    }

    private static func modifierFlag(for key: CGKeyCode) -> CGEventFlags? {
        switch key {
        case 54, 55: return .maskCommand
        case 56, 60: return .maskShift
        case 58, 61: return .maskAlternate
        case 59, 62: return .maskControl
        case 57: return .maskAlphaShift
        case 63: return .maskSecondaryFn
        default: return nil
        }
    }
}
