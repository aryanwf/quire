import Foundation

enum UpdateSchedule {
    /// Automatic checks run at most once per interval. A last attempt in the future (the clock was changed)
    /// doesn't block checks.
    static func isDue(lastAttempt: Date?, now: Date, interval: TimeInterval = UpdateConfig.autoCheckInterval) -> Bool {
        guard let lastAttempt, now >= lastAttempt else { return true }
        return now.timeIntervalSince(lastAttempt) >= interval
    }

    /// A check that never reached GitHub doesn't use up the interval. Any answer does, including an error.
    static func countsAsAttempt(_ error: UpdateError) -> Bool {
        switch error {
        case .network, .cancelled: return false
        default: return true
        }
    }
}
