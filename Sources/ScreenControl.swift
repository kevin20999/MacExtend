import AppKit
import IOKit.pwr_mgt

enum ScreenCommand: UInt8 {
    case observe, off, wake, lock, followOff, followWake, followLock
}

struct ScreenState: OptionSet {
    let rawValue: UInt8
    static let asleep = Self(rawValue: 1)
    static let locked = Self(rawValue: 2)
    static let failed = Self(rawValue: 4)
    static let lockInput = Self(rawValue: 16)
    static let following = Self(rawValue: 8)
    static var current: Self {
        var value = Self()
        if CGDisplayIsAsleep(CGMainDisplayID()) != 0 { value.insert(.asleep) }
        if (CGSessionCopyCurrentDictionary() as NSDictionary?)?["CGSSessionScreenIsLocked"] as? Bool == true {
            value.insert(.locked)
        }
        return value
    }
}

struct SleepPolicy {
    enum Reason: Hashable { case display, computer, saver, lock }
    private(set) var reasons = Set<Reason>()
    var enabled = true
    private var wokeWhileLocked = false
    var resting: Bool { enabled && !reasons.isEmpty }
    var shouldSleep: Bool {
        resting && (!wokeWhileLocked || reasons.contains(.display) || reasons.contains(.computer))
    }
    var initial: ScreenCommand {
        guard enabled else { return .observe }
        return shouldSleep ? (reasons.contains(.lock) ? .followLock : .followOff) : .followWake
    }
    mutating func change(_ reason: Reason, _ down: Bool) -> ScreenCommand? {
        let before = shouldSleep
        guard reasons.contains(reason) != down else { return nil }
        if down { reasons.insert(reason) } else { reasons.remove(reason) }
        if down || reasons.isEmpty { wokeWhileLocked = false }
        else if reason == .display && reasons.contains(.lock) { wokeWhileLocked = true }
        guard enabled else { return nil }
        if down && reason == .lock { return .followLock }
        guard before != shouldSleep else { return nil }
        return shouldSleep ? .followOff : .followWake
    }
}

final class ScreenControls: ObservableObject {
    @Published private(set) var available = false
    @Published private(set) var state: ScreenState?
    @Published private(set) var follow = true
    private var policy = SleepPolicy()
    private var key: String?
    private var send: ((ScreenCommand) -> Void)?
    private var observers = [(NotificationCenter, NSObjectProtocol)]()
    var onRest: ((Bool) -> Void)?
    var resting: Bool { policy.resting }
    private var resumeKey: String?
    private var autoUntil: TimeInterval = 0
    var canPrepareInput: Bool {
        available && follow && !resting && key == resumeKey &&
            ProcessInfo.processInfo.systemUptime < autoUntil
    }
    func cancelPreparation() { resumeKey = nil; autoUntil = 0 }
    func update(_ reason: SleepPolicy.Reason, resting: Bool) {
        let before = policy.resting
        let cmd = policy.change(reason, resting)
        if policy.resting != before {
            if policy.resting {
                resumeKey = state?.contains(.asleep) == true && state?.contains(.following) != true ? nil : key
                autoUntil = 0
            } else {
                autoUntil = ProcessInfo.processInfo.systemUptime + 90
            }
            onRest?(policy.resting)
        }
        if let cmd { send?(cmd) }
        if reason == .computer { systemSleep?(resting) }
    }
    var systemSleep: ((Bool) -> Void)?

    init() {
        let center = NSWorkspace.shared.notificationCenter
        let distributed = DistributedNotificationCenter.default()
        func watch(_ c: NotificationCenter, _ name: Notification.Name, _ reason: SleepPolicy.Reason, _ rest: Bool) {
            observers.append((c,c.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.update(reason, resting: rest)
            }))
        }
        watch(center, NSWorkspace.screensDidSleepNotification, .display, true)
        watch(center, NSWorkspace.screensDidWakeNotification, .display, false)
        watch(center, NSWorkspace.willSleepNotification, .computer, true)
        watch(center, NSWorkspace.didWakeNotification, .computer, false)
        watch(distributed, .init("com.apple.screenIsLocked"), .lock, true)
        watch(distributed, .init("com.apple.screenIsUnlocked"), .lock, false)
        watch(distributed, .init("com.apple.screensaver.didstart"), .saver, true)
        watch(distributed, .init("com.apple.screensaver.didstop"), .saver, false)
    }
    deinit { for (center, token) in observers { center.removeObserver(token) } }
    func attach(_ id: UUID, send: @escaping (ScreenCommand) -> Void) {
        let k = "MacExtend.followScreen." + id.uuidString
        if resumeKey != k { cancelPreparation() }
        key = k
        follow = UserDefaults.standard.object(forKey: k) as? Bool ?? true
        policy.enabled = follow
        self.send = send
        available = true
        onRest?(policy.resting)
        send(policy.initial)
    }
    func detach() { available = false; state = nil; send = nil; key = nil }
    func received(_ value: ScreenState) {
        guard available else { return }
        if !resting && !value.contains(.locked) && !value.contains(.asleep) { cancelPreparation() }
        state = value
    }
    func perform(_ command: ScreenCommand) { cancelPreparation(); send?(command) }
    func setFollow(_ value: Bool) {
        guard let key else { return }
        cancelPreparation()
        follow = value
        policy.enabled = value
        UserDefaults.standard.set(value, forKey: key)
        onRest?(policy.resting)
        send?(value ? policy.initial : .followWake)
    }
}

// Owned by the receiver, across transient transport interruptions.
final class ReceiverScreen {
    var onChange: ((ScreenState) -> Void)?
    var suspendWake: ((Bool) -> Void)?
    var releaseInput: (() -> Void)?
    private var owner: Bool = false
    private var lockThenSleep = false
    private var manualOff = false
    private var pending: ScreenCommand?
    private var until: TimeInterval = 0
    private var timer: Timer?
    private var previous: ScreenState?
    private var failed = false
    private var process: Process?
    private var deferredWake = false
    private var activity = IOPMAssertionID(0)
    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }
    deinit { stop() }
    func stop() {
        timer?.invalidate()
        timer = nil
        deferredWake = false
        pending = nil
        lockThenSleep = false
        previous = nil
        if activity != 0 { IOPMAssertionRelease(activity); activity = 0 }
    }
    func handle(_ command: ScreenCommand) {
        if timer == nil {
            let clock = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in self?.sample() }
            RunLoop.main.add(clock, forMode: .common)
            timer = clock
        }
        previous = nil
        failed = false
        let state = ScreenState.current
        if command == .followWake || command == .wake || command == .off {
            lockThenSleep = false
        }
        switch command {
        case .observe: break
        case .followWake where !owner: break
        case .wake, .followWake:
            owner = false
            manualOff = false
            if process != nil { deferredWake = true; return }
            pending = .wake
            until = now + 3
            if IOPMAssertionDeclareUserActivity("MacExtend wake display" as CFString, kIOPMUserActiveLocal, &activity) != 0 {
                failed = true
            }
        case .off, .followOff:
            if command == .followOff && (state.contains(.asleep) || lockThenSleep || manualOff) { break }
            manualOff = command == .off
            owner = command == .followOff
            deferredWake = false
            guard process == nil else { return }
            suspendWake?(true)
            releaseInput?()
            if activity != 0 { IOPMAssertionRelease(activity); activity = 0 }
            pending = .off
            until = now + 4
            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
            task.arguments = ["displaysleepnow"]
            task.terminationHandler = { [weak self] task in
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.process = nil
                    if self.deferredWake {
                        self.deferredWake = false
                        self.handle(.wake)
                    } else if task.terminationStatus != 0 {
                        self.pending = nil; self.failed = true; self.sample()
                    }
                }
            }
            do { process = task; try task.run() }
            catch { process = nil; pending = nil; failed = true }
        case .lock, .followLock:
            let sync = command == .followLock
            if state.contains(.locked) {
                if sync && !state.contains(.asleep) { handle(.followOff); return }
                break
            }
            guard CGPreflightPostEventAccess() else { failed = true; break }
            lockThenSleep = sync
            owner = sync && !manualOff
            releaseInput?()
            suspendWake?(true)
            pending = .lock
            until = now + 4
            for down in [true, false] {
                let key = CGEvent(keyboardEventSource: nil, virtualKey: 12, keyDown: down)
                key?.flags = [.maskCommand, .maskControl]
                key?.post(tap: .cghidEventTap)
            }
        }
        sample()
    }

    private func sample() {
        var value = ScreenState.current
        if let pending {
            let done = pending == .off ? value.contains(.asleep) :
                (pending == .lock ? value.contains(.locked) : !value.contains(.asleep))
            if done || now >= until {
                self.pending = nil
                if pending == .lock && lockThenSleep {
                    lockThenSleep = false
                    if done {
                        if !value.contains(.asleep) {
                            let off: ScreenCommand = manualOff ? .off : .followOff
                            handle(off)
                            return
                        }
                    }
                }
                if !done { failed = true }
            }
        }
        if !value.contains(.asleep) && pending != .off && !lockThenSleep {
            owner = false
            manualOff = false
        }
        if value.contains(.locked), CGPreflightPostEventAccess() { value.insert(.lockInput) }
        if owner { value.insert(.following) }
        if failed { value.insert(.failed) }
        let blocked = !value.intersection([.asleep,.locked]).isEmpty
        suspendWake?(blocked || pending == .off || pending == .lock)
        if value.contains(.asleep) || (value.contains(.locked) && previous?.contains(.locked) != true) {
            releaseInput?()
        }
        if previous != value {
            previous = value
            onChange?(value)
        }
    }
}
