import Foundation

/// Pure throttle decision for the foreground HealthKit import (issue #142).
/// The clock is injected (`now`) so the policy is testable in isolation.
enum HealthKitSyncThrottle {
    /// Minimum gap between foreground-triggered imports.
    static let foregroundInterval: TimeInterval = 15 * 60

    /// True when a foreground import should run: never synced this process, the
    /// interval has elapsed, or the clock moved backwards (a stale timestamp
    /// must not suppress syncing indefinitely).
    static func shouldSync(lastSuccess: Date?, now: Date, minInterval: TimeInterval = foregroundInterval) -> Bool {
        guard let lastSuccess else { return true }
        let elapsed = now.timeIntervalSince(lastSuccess)
        return elapsed < 0 || elapsed >= minInterval
    }
}
