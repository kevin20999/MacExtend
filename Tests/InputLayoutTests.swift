import AppKit

@main
enum InputLayoutTests {
    static func checkSwipes() {
        var recognizer = FourFingerSwipe()
        @discardableResult
        func step(_ dx: Float, _ dy: Float = 0, count: Int = 4, time: Double = 1) -> SwipeDirection? {
            let contacts = (0..<count).map { TrackpadContact(id: Int32($0), x: 0.5 + dx, y: 0.5 + dy) }
            return recognizer.update(contacts, at: time)
        }
        for d: Float in [-0.24, 0.24] {
            precondition(step(0) == nil && step(d) == nil)
            precondition(step(0, count: 0, time: 1.4) == (d < 0 ? .left : .right))
            precondition(step(0, count: 0) == nil)
        }
        for count in [3, 4, 5] {
            step(0, count: count)
            step(0.25, count: count)
            if count == 4 { step(0.02) }
            precondition(step(0, count: 0) == nil)
        }
        step(0)
        step(0.2, 0.3)
        precondition(step(0, count: 0) == nil)
        step(0)
        step(0.24)
        precondition(step(0, count: 0, time: 4) == nil)
        step(0)
        step(0.25)
        step(-0.25)
        precondition(step(0, count: 0) == .left)
    }

    static func checkPointerHandoff() {
        func route(_ inside: Bool, _ remote: Bool, _ mask: Int, origin: Int? = nil,
                   ending: Bool = false, active: Bool = true) -> PointerHandoff {
            PointerHandoff.resolve(active: active, inside: inside, ownsPointer: remote, pressed: mask,
                                   forwarding: remote, startingButton: origin, finishingDrag: ending)
        }
        for button in 0...2 {
            let mask = 1 << button
            // Drag from the host, reverse, cross again, then release without moving.
            precondition(route(false, false, mask) == .host)
            precondition(route(true, false, mask) == .waitForRelease)
            precondition(route(false, false, mask) == .host)
            precondition(route(true, false, mask) == .waitForRelease)
            precondition(route(true, false, 0) == .receiver)
            // A genuine down in the receiver must not be mistaken for a drag from the host.
            precondition(route(true, false, mask, origin: button) == .receiver)
            precondition(route(false, true, mask) == .waitForRelease)
            precondition(route(true, true, mask) == .receiver)
            precondition(route(false, true, 0, ending: true) == .waitForRelease)
            precondition(route(false, true, 0) == .host)
            precondition(route(false, true, mask, active: false) == .host)
        }
        precondition(route(true, false, 3, origin: 1) == .waitForRelease)
        precondition(route(false, true, 2) == .waitForRelease)
        precondition(route(true, false, 0, active: false) == .host)
        precondition(PointerHandoff.resolve(active: true, inside: false, ownsPointer: true,
                                            pressed: 1, forwarding: false) == .host)
        print("PASS drag handoff: both directions, reversal, stationary release, multiple buttons and cancellation")
    }

    static func main() {
        checkPointerHandoff()
        checkSwipes()
        for x in [0.0, 0.2, 0.5, 1.0] {
            let event = SharedInputEvent(kind: .move, x: x, y: 1 - x, flags: 0x10000200)
            let packet = event.compactMove!
            let sliced = (Data([1,2]) + packet).dropFirst(2)
            let decoded = SharedInputEvent.decodeMove(sliced)!
            precondition(decoded.flags == event.flags && decoded.kind == .move)
            precondition(abs(decoded.x - x) <= 1 / 65535 && abs(decoded.y - (1-x)) <= 1 / 65535)
            precondition(SharedInputEvent.decodeMove(packet.dropLast()) == nil)
            precondition(SharedInputEvent.decodeMove(Data([6]) + (try! JSONEncoder().encode(event))) == nil)
        }
        precondition(SharedInputEvent(kind: .move, x: .nan).compactMove == nil)
        precondition(SharedInputEvent(kind: .drag).compactMove == nil)
        precondition(SharedInputEvent(kind: .down).compactMove == nil)
        print("PASS compact motion, modifier flags, old wire format and invalid packets")
        var clicks = SharedMouseClicks()
        func mouse(_ kind: SharedInputEvent.Kind, _ count: Int32, _ code: UInt16 = 0) -> (Int64, Int64) {
            let event = CGEvent(mouseEventSource: nil, mouseType: kind == .down ? .leftMouseDown : .leftMouseUp,
                                mouseCursorPosition: .zero, mouseButton: .left)!
            clicks.apply(SharedInputEvent(kind: kind, code: code, count: count), to: event)
            return (event.getIntegerValueField(.mouseEventNumber), event.getIntegerValueField(.mouseEventClickState))
        }
        let press = mouse(.down, 1)
        precondition(press.0 != 0 && press.1 == 1 && mouse(.up, 0) == press)
        let secondPress = mouse(.down, 2)
        let otherButton = mouse(.down, 1, 1)
        precondition(secondPress.0 != press.0 && secondPress.1 == 2)
        precondition(mouse(.drag, 0) == secondPress && mouse(.up, 1, 1) == otherButton)
        precondition(mouse(.up, 0) == secondPress)
        clicks.reset()
        precondition(mouse(.down, 1).1 == 1)
        print("PASS double click, matched press/release, drag, independent buttons and reset")
        var moves = SharedMoveBatch()
        precondition(moves.store(SharedInputEvent(kind: .move, x: 0.1)) == nil)
        precondition(moves.store(SharedInputEvent(kind: .move, x: 0.2)) == nil)
        let beforeShift = moves.store(SharedInputEvent(kind: .move, x: 0.3, flags: 0x20000))
        precondition(beforeShift?.x == 0.2 && beforeShift?.flags == 0)
        precondition(moves.take()?.x == 0.3 && moves.take() == nil)
        precondition(moves.store(SharedInputEvent(kind: .move, x: 0.4)) == nil)
        precondition(moves.take()?.x == 0.4)
        print("PASS adjacent moves, modifier boundary and draining before another event")
        let frame = CGRect(x: 1512, y: -200, width: 1440, height: 900)
        let middle = CGPoint(x: frame.midX, y: frame.midY)
        var motion = SharedPointerMotion()
        func read(_ point: CGPoint, dragging: Bool = false) -> SharedInputEvent? {
            motion.sample(location: point, frame: frame, dragging: dragging, flags: 0x20000)
        }
        let first = read(middle)!
        precondition(first.kind == .move && first.x == 0.5 && first.y == 0.5 && first.flags == 0x20000)
        var buttonReads = 0
        func checkButtons() -> Bool { buttonReads += 1; return false }
        for _ in 0..<120 {
            let duplicate = motion.sample(location: middle, frame: frame, dragging: checkButtons(), flags: 0)
            precondition(duplicate == nil)
        }
        precondition(buttonReads == 0)
        let next = CGPoint(x: middle.x + 45, y: frame.maxY - 90)
        precondition(read(next, dragging: true) == nil)
        precondition(read(next)?.y == 0.1 && read(next) == nil)
        precondition(read(.zero) == nil)
        motion.reset()
        precondition(read(next) != nil)
        print("PASS timer and AppKit deduplication, drag protection, re-entry, coordinate mapping")

        precondition(ConnectionUse(rawValue: 0) == .display)
        precondition(ConnectionUse(rawValue: 1) == nil)
        precondition(ConnectionUse(rawValue: 2) == .combined)
        precondition(!ConnectionUse.display.sharesInput && ConnectionUse.combined.sharesInput)
        let a = InputDisplay(id: "a", name: "Mac", frame: frame)
        let b = InputDisplay(id: "b", name: "Studio", frame: CGRect(x: 0, y: -1440, width: 2560, height: 1440))
        precondition(InputDisplay.signature([a,b]) == InputDisplay.signature([b,a]))
        print("PASS stable mode IDs, input isolation and display arrangement key")
    }
}
