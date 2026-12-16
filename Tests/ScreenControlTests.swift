import AppKit

@main
struct ScreenControlTests {
    static func main() {
        var policy = SleepPolicy()
        precondition(policy.change(.lock, true) == .followLock)
        precondition(policy.change(.display, true) == nil)
        precondition(policy.change(.saver, true) == nil)
        precondition(policy.change(.lock, false) == nil)
        precondition(policy.change(.display, false) == nil)
        precondition(policy.change(.saver, false) == .followWake)
        policy.enabled = false
        precondition(policy.change(.computer, true) == nil)
        precondition(policy.change(.computer, false) == nil)
        let controls = ScreenControls()
        var sent = [ScreenCommand]()
        controls.attach(UUID()) { sent.append($0) }
        let center = NSWorkspace.shared.notificationCenter
        for event in [NSWorkspace.screensDidSleepNotification, NSWorkspace.willSleepNotification,
                      NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification] {
            center.post(name: event, object: nil)
        }
        let peer = UUID()
        controls.detach()
        controls.attach(peer) { sent.append($0) }
        controls.received([])
        controls.update(.display, resting: true)
        controls.update(.lock, resting: true)
        controls.update(.lock, resting: true)
        controls.received([.asleep, .following, .locked])
        controls.update(.display, resting: false)
        precondition(!controls.canPrepareInput)
        controls.update(.lock, resting: false)
        precondition(controls.canPrepareInput)
        controls.detach()
        controls.attach(peer) { sent.append($0) }
        precondition(controls.canPrepareInput)
        controls.received([])
        precondition(!controls.canPrepareInput)
        controls.received([.asleep])
        controls.update(.lock, resting: true)
        controls.update(.lock, resting: false)
        precondition(!controls.canPrepareInput)
        controls.detach()
        controls.perform(.off)
        precondition(sent == [.followWake, .followOff, .followWake, .followWake, .followOff, .followLock, .followWake, .followWake, .followLock, .followWake])
        print("Screen policy and workspace events passed")
    }
}
