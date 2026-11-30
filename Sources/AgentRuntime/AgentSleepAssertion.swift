import Foundation
import IOKit.pwr_mgt

/// Keeps the Mac from idle-sleeping while held, as while agents work. The display may
/// still sleep, and closing a laptop's lid still sleeps it.
final class AgentSleepAssertion: @unchecked Sendable {
    private let reason: String
    private let lock = NSLock()
    private var assertion: IOPMAssertionID?

    init(reason: String) {
        self.reason = reason
    }

    deinit {
        if let assertion { IOPMAssertionRelease(assertion) }
    }

    var isHeld: Bool { lock.withLock { assertion != nil } }

    func hold(_ held: Bool) {
        lock.lock()
        defer { lock.unlock() }
        if held, assertion == nil {
            var created = IOPMAssertionID(0)
            let result = IOPMAssertionCreateWithName(kIOPMAssertPreventUserIdleSystemSleep as CFString,
                                                     IOPMAssertionLevel(kIOPMAssertionLevelOn), reason as CFString, &created)
            guard result == kIOReturnSuccess else {
                AgentLog.error("couldn't keep the Mac awake (\(reason)): \(result)")
                return
            }
            assertion = created
        } else if !held, let current = assertion {
            IOPMAssertionRelease(current)
            assertion = nil
        }
    }
}
