import AppKit
import CoreGraphics

enum ConnectionUse: Int {
    case display, keyboardMouse, combined

    var sendsVideo: Bool { self != .keyboardMouse }
    var sharesInput: Bool { self != .display }
}

enum SharedInputProtocol {
    static let request: UInt8 = 5
    static let event: UInt8 = 6
    static let response: UInt8 = 7
    static let prepareInputOnly: UInt8 = 2
    static let prepareCombined: UInt8 = 3

    enum Result: UInt8 {
        case stopped, active, needsPermission, unavailable, inputOnlyReady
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

    var modifiers: CGEventFlags { CGEventFlags(rawValue: flags).intersection(Self.allowedFlags) }
}

struct SharedInputCrossing {
    private var wasInside = false

    mutating func update(inside: Bool, dragging: Bool) -> Bool? {
        guard inside != wasInside else { return nil }
        wasInside = inside
        return inside && !dragging
    }
}

struct RelativeSharedPointer {
    let remoteSize: CGSize
    private var position: CGPoint

    init(remoteSize: CGSize, entryY: CGFloat) {
        self.remoteSize = remoteSize
        self.position = CGPoint(x: remoteSize.width - 4, y: entryY * remoteSize.height)
    }

    var normalized: CGPoint {
        CGPoint(x: min(1, position.x / remoteSize.width), y: position.y / remoteSize.height)
    }

    mutating func move(dx: CGFloat, dy: CGFloat, dragging: Bool) -> Bool {
        position.x = max(0, min(remoteSize.width + 12, position.x + dx))
        position.y = max(0, min(remoteSize.height, position.y + dy))
        return !dragging && position.x >= remoteSize.width + 12
    }
}

// This window receives input only while the user interacts with the extension.
// No global keyboard event tap or Input Monitoring permission is needed.
final class SharedInputWindow: NSWindow, NSWindowDelegate {
    private let send: (SharedInputEvent) -> Void
    private let end: () -> Void
    private var previousHostApp: NSRunningApplication?
    private weak var previousHostWindow: NSWindow?
    private var relativePointer: RelativeSharedPointer?
    private let localDisplay: CGDirectDisplayID?
    private var cursorCaptured = false
    private var closed = false
    let usesDedicatedSpace: Bool
    private let interactiveSlide: Bool
    private var focusObserver: NSObjectProtocol?
    private var inputReady = false
    private var ownsPointer = false
    private var forwardingScroll = false
    private var forwardingButtons = Set<Int>()
    private var spaceObserver: NSObjectProtocol?
    private var preparationTimeout: DispatchWorkItem?
    private var initialDesktopAnchor: NSWindow?
    private var enteringSpace = false
    private var spacePrepared = false
    private(set) var spaceSelected = false
    var onSpacePrepared: (() -> Void)?
    var onSpaceSelection: ((Bool) -> Void)?
    var onSpaceClosed: (() -> Void)?
    var onSpaceFailed: (() -> Void)?
    override var canBecomeKey: Bool { true }

    init(screen: NSScreen, remoteSize: CGSize? = nil, dedicatedSpace: Bool = false, interactiveSlide: Bool = false,
         send: @escaping (SharedInputEvent) -> Void, end: @escaping () -> Void) {
        self.send = send
        self.end = end
        usesDedicatedSpace = dedicatedSpace
        self.interactiveSlide = interactiveSlide
        localDisplay = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
        var inputFrame = screen.frame
        if let remoteSize {
            let y = max(0, min(1, (screen.frame.maxY - NSEvent.mouseLocation.y) / screen.frame.height))
            self.relativePointer = RelativeSharedPointer(remoteSize: remoteSize, entryY: y)
            inputFrame = CGRect(x: screen.frame.midX - 245, y: screen.frame.midY - 40, width: 490, height: 80)
        }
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
        } else if remoteSize == nil {
            isOpaque = false
            // Keep the underlying desktop usable by ScreenCaptureKit while
            // this window receives events for the remote side.
            alphaValue = 0.06
        } else {
            let hint = NSTextField(labelWithString: "正在操作 Intel · 从右边缘移回 M5，或按 ⌃⌥Esc")
            hint.textColor = .white
            hint.font = .systemFont(ofSize: 22, weight: .medium)
            hint.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(hint)
            NSLayoutConstraint.activate([hint.centerXAnchor.constraint(equalTo: content.centerXAnchor),
                                         hint.centerYAnchor.constraint(equalTo: content.centerYAnchor)])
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
        guard acceptsSharedInput else { return }
        orderFrontRegardless()
        if relativePointer != nil {
            takeKeyboardForReceiver()
            captureRelativeCursor(remainingAttempts: 8)
            return
        }
        let pointer = NSEvent.mouseLocation
        if frame.contains(pointer) {
            takeKeyboardForReceiver()
            send(SharedInputEvent(kind: .move, x: (pointer.x - frame.minX) / frame.width,
                                  y: (frame.maxY - pointer.y) / frame.height))
        }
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
        window.makeKeyAndOrderFront(nil)
        if #available(macOS 14.0, *) { NSApp.activate() }
        else { NSApp.activate(ignoringOtherApps: true) }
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
            onSpacePrepared?()
            return
        }
        guard spacePrepared, spaceSelected != isOnActiveSpace else { return }
        spaceSelected = isOnActiveSpace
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

    private func captureRelativeCursor(remainingAttempts: Int) {
        guard !closed, !cursorCaptured, let point = relativePointer?.normalized else { return }
        if (!isKeyWindow || !NSApp.isActive), remainingAttempts > 0 {
            if NSApp.isActive { makeKey() }
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(50)) { [weak self] in
                self?.captureRelativeCursor(remainingAttempts: remainingAttempts - 1)
            }
            return
        }
        guard let localDisplay, isKeyWindow, NSApp.isActive, let screen,
              CGAssociateMouseAndMouseCursorPosition(0) == .success else {
            end()
            return
        }
        cursorCaptured = true
        CGDisplayMoveCursorToPoint(localDisplay, CGPoint(x: frame.midX - screen.frame.minX,
                                                        y: screen.frame.maxY - frame.midY))
        NSCursor.hide()
        send(SharedInputEvent(kind: .move, x: point.x, y: point.y))
    }

    private func releaseRelativeCursor() {
        guard cursorCaptured else { return }
        cursorCaptured = false
        CGAssociateMouseAndMouseCursorPosition(1)
        NSCursor.unhide()
        if let localDisplay, let y = relativePointer?.normalized.y {
            let bounds = CGDisplayBounds(localDisplay)
            CGDisplayMoveCursorToPoint(localDisplay, CGPoint(x: 12, y: bounds.height * y))
        }
    }

    override func mouseEntered(with event: NSEvent) {
        if usesDedicatedSpace {
            updateSpaceSelection()
            updatePointerOwnership()
        } else if relativePointer == nil {
            takeKeyboardForReceiver()
        }
    }

    // A Space may stay selected while the pointer is using another display.
    // Recheck on pointer updates as AppKit can omit exit events during a drag.
    func updatePointerOwnership() {
        guard usesDedicatedSpace else { return }
        let location = NSEvent.mouseLocation
        let inside = !closed && inputReady && spaceSelected && isOnActiveSpace && frame.contains(location)
        guard inside != ownsPointer else { return }
        ownsPointer = inside
        if inside {
            takeKeyboardForReceiver()
            if interactiveSlide { send(SharedInputEvent(kind: .resume)) }
            send(SharedInputEvent(kind: .move, x: (location.x - frame.minX) / frame.width,
                                  y: (frame.maxY - location.y) / frame.height))
        } else {
            forwardingScroll = false
            forwardingButtons.removeAll()
            send(SharedInputEvent(kind: interactiveSlide ? .suspend : .release))
            if spaceSelected { returnKeyboardToHost() }
        }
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
        if usesDedicatedSpace {
            updatePointerOwnership()
        } else if relativePointer == nil {
            returnKeyboardToHost()
        }
    }

    override func resignKey() {
        if cursorCaptured {
            releaseRelativeCursor()
            DispatchQueue.main.async { [weak self] in self?.end() }
        }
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
        if let focusObserver { NSWorkspace.shared.notificationCenter.removeObserver(focusObserver) }
        focusObserver = nil
        if let spaceObserver { NSWorkspace.shared.notificationCenter.removeObserver(spaceObserver) }
        spaceObserver = nil
        clearSpacePreparation()
        releaseRelativeCursor()
        returnKeyboardToHost()
        guard !enteringSpace else { return }
        delegate = nil
        super.close()
    }

    private func returnKeyboardToHost() {
        guard isKeyWindow else { return }
        if !usesDedicatedSpace { send(SharedInputEvent(kind: .release)) }
        if let previousHostApp, !previousHostApp.isTerminated {
            previousHostApp.activate()
        } else {
            previousHostWindow?.makeKey()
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
        if usesDedicatedSpace { updatePointerOwnership() }
        guard acceptsSharedInput else { super.sendEvent(event); return }
        let flags = event.modifierFlags
        if event.type == .keyDown, event.keyCode == 53,
           flags.intersection(.deviceIndependentFlagsMask) == [.control, .option] {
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
        let point: CGPoint
        if var relative = relativePointer {
            guard cursorCaptured else { return }
            if kind == .move || kind == .drag {
                let shouldReturn = relative.move(dx: event.deltaX, dy: event.deltaY,
                                                 dragging: NSEvent.pressedMouseButtons != 0)
                relativePointer = relative
                if shouldReturn { end(); return }
            }
            point = relative.normalized
        } else {
            let location = event.locationInWindow
            point = CGPoint(x: min(1, max(0, location.x / frame.width)),
                            y: min(1, max(0, 1 - location.y / frame.height)))
        }
        if kind == .keyDown || kind == .keyUp || kind == .modifiers {
            guard frame.contains(NSEvent.mouseLocation) else { return }
        }
        let button = kind == .down || kind == .up || kind == .drag ? event.buttonNumber : 0
        guard (0...2).contains(button) else { return }
        if usesDedicatedSpace {
            switch kind {
            case .down: forwardingButtons.insert(button)
            case .drag: guard forwardingButtons.contains(button) else { return }
            case .up: guard forwardingButtons.remove(button) != nil else { return }
            case .scroll:
                if event.phase.contains(.began) { forwardingScroll = true }
                if !event.momentumPhase.isEmpty || !event.phase.isEmpty {
                    guard forwardingScroll else { return }
                }
                if event.momentumPhase.contains(.ended) || event.phase.contains(.cancelled) { forwardingScroll = false }
            default: break
            }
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
    }

    private var acceptsSharedInput: Bool {
        !closed && (!usesDedicatedSpace || (ownsPointer && isOnActiveSpace && frame.contains(NSEvent.mouseLocation)))
    }
}

final class SharedInputReceiver {
    private let source = CGEventSource(stateID: .privateState)
    private let display: CGDirectDisplayID
    private var keys = Set<CGKeyCode>()
    private var buttons = Set<UInt16>()
    private var lastPoint = CGPoint.zero
    private var suspended = false
    private var scrolling = false
    private var momentum = false

    static var canUseDesktop: Bool {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any],
              session[kCGSessionOnConsoleKey as String] as? Bool == true,
              session["CGSSessionScreenIsLocked"] as? Bool != true else { return false }
        return true
    }

    init(display: CGDirectDisplayID) {
        self.display = display
        source?.localEventsSuppressionInterval = 0
    }

    func apply(_ input: SharedInputEvent) {
        if input.kind == .suspend {
            suspended = true
            releaseAll()
            if Self.canUseDesktop { NSCursor.setHiddenUntilMouseMoves(true) }
            return
        }
        if input.kind == .resume {
            if suspended { NSCursor.setHiddenUntilMouseMoves(false) }
            suspended = false
            return
        }
        guard !suspended else { return }
        guard Self.canUseDesktop else {
            releaseAll()
            return
        }
        guard (0...1).contains(input.x), (0...1).contains(input.y) else { return }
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
            event?.setIntegerValueField(.mouseEventClickState, value: Int64(max(0, min(input.count, 3))))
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
        if suspended { NSCursor.setHiddenUntilMouseMoves(false) }
        releaseAll()
    }

    private func releaseAll() {
        defer {
            keys.removeAll()
            buttons.removeAll()
            scrolling = false
            momentum = false
        }
        guard Self.canUseDesktop else { return }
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
            mouse(types[Int(button)], at: lastPoint, button: button)?.post(tap: .cghidEventTap)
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
