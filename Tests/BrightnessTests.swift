import AppKit

@main enum BrightnessTests {
    static func main() {
        precondition(PanelBacklight.nativeKey(direction: 0, onlyPanel: true) == 3)
        precondition(PanelBacklight.nativeKey(direction: 1, onlyPanel: true) == 2)
        precondition(PanelBacklight.nativeKey(direction: 2, onlyPanel: true) == nil)
        precondition(PanelBacklight.nativeKey(direction: 0, onlyPanel: false) == nil)
        var press = BrightnessPress()
        for (code, expected) in [(144, 2), (145, 3), (120, 0), (122, 0), (0, 0)] {
            for down in [true, false] {
                let event = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(code), keyDown: down)!
                event.flags = CGEventFlags(rawValue: 8388864)
                let packet = BrightnessPress.displayKey(event)
                if expected == 0 { precondition(packet == nil); continue }
                precondition(packet == ((expected << 16) | (down ? 0xa00 : 0xb00)))
                if down {
                    event.setIntegerValueField(.keyboardEventAutorepeat, value: 1)
                    precondition(BrightnessPress.displayKey(event) == (packet! | 1))
                }
            }
        }
        var events = [UInt8]()
        func key(_ code: Int, _ inside: Bool) -> Bool {
            press.handle(code, inside: inside) { events.append($0) }
        }
        precondition(!key(0x20a00, false) && !key(0x20a01, true) && !key(0x20b00, true))
        precondition(!key(0x10a00, true))
        precondition(key(0x30a00, true) && key(0x30a01, true))
        precondition(key(0x30a01, false) && key(0x30b00, false))
        precondition(key(0x20a00, true) && key(0x20b00, true))
        precondition(events == [0, 0, 1])
        precondition(PanelBacklight.target(0.5, direction: 1) == 0.5625)
        precondition(PanelBacklight.target(0.99, direction: 1) == 1)
        precondition(PanelBacklight.target(0.01, direction: 0) == 0)
        print("PASS brightness routing, repeats, crossing, release, other keys, bounds")
    }
}
