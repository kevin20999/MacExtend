import AppKit
import CoreGraphics

// DisplayServices is private and optional. Never substitute a gamma or overlay change.
enum PanelBacklight {
    static let tag: UInt8 = 35
    typealias Get = @convention(c) (UInt32, UnsafeMutablePointer<Float>) -> Int32
    typealias SetLevel = @convention(c) (UInt32, Float) -> Int32
    private static let library = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_LAZY)
    private static let get = library.flatMap { dlsym($0, "DisplayServicesGetBrightness") }.map { unsafeBitCast($0, to: Get.self) }
    private static let set = library.flatMap { dlsym($0, "DisplayServicesSetBrightness") }.map { unsafeBitCast($0, to: SetLevel.self) }

    static func read() -> (CGDirectDisplayID, Float)? {
        guard let get, set != nil else { return nil }
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(16, &ids, &count) == .success,
              let id = ids.prefix(Int(count)).first(where: { CGDisplayIsBuiltin($0) != 0 }) else { return nil }
        var value: Float = 0
        guard get(id, &value) == 0, (0...1).contains(value) else { return nil }
        return (id, value)
    }

    static func target(_ current: Float, direction: UInt8) -> Float {
        min(1, max(0, current + (direction == 1 ? 1 : -1) / 16))
    }

    // Let macOS register a user brightness adjustment. A direct write alone
    // can be reversed by the ambient-light controller within seconds.
    static func nativeKey(direction: UInt8, onlyPanel: Bool) -> Int? {
        guard onlyPanel, direction <= 1 else { return nil }
        return direction == 1 ? 2 : 3
    }

    private static func postKey(_ step: UInt8, display: CGDirectDisplayID) -> Bool {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success,
              let code = nativeKey(direction: step, onlyPanel: count == 1 && CGMainDisplayID() == display),
              CGPreflightPostEventAccess() else { return false }
        func make(_ state: Int) -> CGEvent? {
            NSEvent.otherEvent(with: .systemDefined, location: .zero,
                modifierFlags: NSEvent.ModifierFlags(rawValue: UInt(state)),
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: 0,
                context: nil, subtype: 8, data1: code << 16 | state, data2: -1)?.cgEvent
        }
        guard let down = make(0xa00), let up = make(0xb00) else { return false }
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
        return true
    }

    static func adjust(_ packet: Data) {
        guard packet.count == 2, packet.first == tag, let step = packet.last, step <= 1,
              let (id, level) = read() else { return }
        let posted = postKey(step, display: id)
        NSLog("MacExtend backlight native=%d direction=%d", posted ? 1 : 0, Int(step))
        if posted { return }
        if set?(id, target(level, direction: step)) != 0 {
            NSLog("MacExtend: built-in backlight adjustment failed")
        }
    }
}

struct BrightnessPress {
    private var captured = Set<Int>()

    // Apple Bluetooth keyboards can send translated display keys as ordinary
    // key events with the secondary Fn flag. Leave standard F1/F2 untouched.
    static func displayKey(_ event: CGEvent) -> Int? {
        guard event.type == .keyDown || event.type == .keyUp else { return nil }
        let direction: Int
        switch event.getIntegerValueField(.keyboardEventKeycode) {
        case 144: direction = 2
        case 145: direction = 3
        default: return nil
        }
        let state = event.type == .keyDown ? 0x0a00 : 0x0b00
        let repeated = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
        return (direction << 16) | state | (repeated ? 1 : 0)
    }

    // NX_SUBTYPE_AUX_CONTROL_BUTTONS. A press belongs to the screen on which it began.
    mutating func handle(_ data: Int, inside: Bool, send: (UInt8) -> Void) -> Bool {
        let code = (data >> 16) & 0xffff
        guard code == 2 || code == 3 else { return false }
        switch (data >> 8) & 0xff {
        case 0x0b: return captured.remove(code) != nil
        case 0x0a:
            if data & 1 == 0 {
                captured.remove(code)
                guard inside else { return false }
                captured.insert(code)
            }
            guard captured.contains(code) else { return false }
            if inside { send(code == 2 ? 1 : 0) }
            return true
        default: return false
        }
    }
}

final class BrightnessKeys {
    private var tap: CFMachPort?
    private var press = BrightnessPress()
    private let display: CGDirectDisplayID
    private let send: (UInt8) -> Void

    init?(display: CGDirectDisplayID, send: @escaping (UInt8) -> Void) {
        self.display = display
        self.send = send
        let mask = (CGEventMask(1) << NSEvent.EventType.systemDefined.rawValue)
            | (CGEventMask(1) << CGEventType.keyDown.rawValue)
            | (CGEventMask(1) << CGEventType.keyUp.rawValue)
        guard let port = CGEvent.tapCreate(tap: .cghidEventTap, place: .headInsertEventTap,
            options: .defaultTap, eventsOfInterest: mask, callback: { _, type, event, context in
                let pass = Unmanaged.passUnretained(event)
                guard let context else { return pass }
                let keys = Unmanaged<BrightnessKeys>.fromOpaque(context).takeUnretainedValue()
                if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                    if let port = keys.tap { CGEvent.tapEnable(tap: port, enable: true) }
                    return pass
                }
                return keys.consume(event) ? nil : pass
            }, userInfo: Unmanaged.passUnretained(self).toOpaque()) else { return nil }
        tap = port
        let source = CFMachPortCreateRunLoopSource(nil, port, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
    }

    private func consume(_ event: CGEvent) -> Bool {
        let data: Int
        if event.type.rawValue == NSEvent.EventType.systemDefined.rawValue {
            guard let key = NSEvent(cgEvent: event), key.subtype.rawValue == 8 else { return false }
            data = key.data1
        } else {
            guard let translated = BrightnessPress.displayKey(event) else { return false }
            data = translated
        }
        let inside = CGDisplayIsActive(display) != 0 &&
            CGDisplayBounds(display).contains(CGEvent(source: nil)?.location ?? event.location) &&
            event.flags.intersection([.maskCommand,.maskControl,.maskAlternate,.maskShift]).isEmpty
        return press.handle(data, inside: inside, send: send)
    }

    deinit { if let tap { CFMachPortInvalidate(tap) } }
}
