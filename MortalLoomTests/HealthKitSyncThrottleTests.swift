import XCTest
@testable import MortalLoom

/// Issue #142: foreground HealthKit import throttle (pure, injected clock).
final class HealthKitSyncThrottleTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    func testNeverSyncedRuns() {
        XCTAssertTrue(HealthKitSyncThrottle.shouldSync(lastSuccess: nil, now: t0))
    }

    func testWithinIntervalSkips() {
        XCTAssertFalse(HealthKitSyncThrottle.shouldSync(lastSuccess: t0, now: t0))
        XCTAssertFalse(HealthKitSyncThrottle.shouldSync(lastSuccess: t0, now: t0.addingTimeInterval(14 * 60 + 59)))
    }

    func testAtAndAfterIntervalRuns() {
        XCTAssertTrue(HealthKitSyncThrottle.shouldSync(lastSuccess: t0, now: t0.addingTimeInterval(15 * 60)))
        XCTAssertTrue(HealthKitSyncThrottle.shouldSync(lastSuccess: t0, now: t0.addingTimeInterval(3 * 3600)))
    }

    func testClockMovedBackwardsRuns() {
        XCTAssertTrue(HealthKitSyncThrottle.shouldSync(lastSuccess: t0, now: t0.addingTimeInterval(-60)))
    }

    func testCustomInterval() {
        XCTAssertFalse(HealthKitSyncThrottle.shouldSync(lastSuccess: t0, now: t0.addingTimeInterval(30), minInterval: 60))
        XCTAssertTrue(HealthKitSyncThrottle.shouldSync(lastSuccess: t0, now: t0.addingTimeInterval(60), minInterval: 60))
    }
}
