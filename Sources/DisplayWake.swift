import Foundation
import IOKit.pwr_mgt

// A receiving Mac can be idle locally while its screen is still in use.
final class DisplayWake {
    private static let reason = "MacExtend remote display session" as CFString
    private var displayAssertion = IOPMAssertionID(kIOPMNullAssertionID)
    private var userActivity = IOPMAssertionID(kIOPMNullAssertionID)
    private var timer: Timer?

    func start() {
        guard timer == nil else { return }
        renew()
        let timer = Timer(timeInterval: 15, repeats: true) { [weak self] _ in self?.renew() }
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        if userActivity != kIOPMNullAssertionID {
            IOPMAssertionRelease(userActivity)
            userActivity = IOPMAssertionID(kIOPMNullAssertionID)
        }
        if displayAssertion != kIOPMNullAssertionID {
            IOPMAssertionRelease(displayAssertion)
            displayAssertion = IOPMAssertionID(kIOPMNullAssertionID)
        }
    }

    deinit { stop() }

    private func renew() {
        if displayAssertion == kIOPMNullAssertionID {
            IOPMAssertionCreateWithName(kIOPMAssertPreventUserIdleDisplaySleep as CFString,
                                       IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                       Self.reason, &displayAssertion)
        }
        IOPMAssertionDeclareUserActivity(Self.reason, kIOPMUserActiveRemote, &userActivity)
    }
}
