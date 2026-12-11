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

#if os(iOS)
extension HealthKitSyncThrottleTests {
    @MainActor
    func testRefusedStageClearsThrottleAndPublishesPartialChangesOnce() async {
        let sync = HealthKitSync()
        let center = NotificationCenter()
        let update = XCTNSNotificationExpectation(name: .dataDidSync, object: nil, notificationCenter: center)
        update.assertForOverFulfill = true
        let redundant = XCTNSNotificationExpectation(name: .profileDidChange, object: nil, notificationCenter: center)
        redundant.isInverted = true

        sync.finishImport(body: false, weight: false, metrics: false, at: t0, notifications: center)
        XCTAssertEqual(sync.lastSuccessfulSync, t0)
        sync.finishImport(body: true, weight: nil, metrics: true, at: t0.addingTimeInterval(5), notifications: center)
        XCTAssertNil(sync.lastSuccessfulSync)
        await fulfillment(of: [update, redundant], timeout: 0.1)
    }

    @MainActor
    func testRefusalWithoutChangesDoesNotNotifyOrThrottle() async {
        let sync = HealthKitSync()
        let center = NotificationCenter()
        let update = XCTNSNotificationExpectation(name: .dataDidSync, object: nil, notificationCenter: center)
        update.isInverted = true
        sync.finishImport(body: nil, weight: false, metrics: false, at: t0, notifications: center)
        XCTAssertNil(sync.lastSuccessfulSync)
        sync.finishImport(body: false, weight: false, metrics: nil, at: t0, notifications: center)
        XCTAssertNil(sync.lastSuccessfulSync)
        await fulfillment(of: [update], timeout: 0.1)
    }

    func testWeightHistoryFillsOnlyMissingDaysAndKeepsManualEntries() throws {
        let yesterday = try XCTUnwrap(Calendar.current.date(byAdding: .day, value: -1, to: t0))
        let earlier = try XCTUnwrap(Calendar.current.date(byAdding: .day, value: -2, to: t0))
        let fat = BodyEntry(date: DateFormatting.dateString(t0), bodyFatPct: 21)
        let manual = BodyEntry(date: DateFormatting.dateString(yesterday), weightLbs: 140)
        let other = BodyEntry(date: manual.date, bodyFatPct: 20)
        var entries = [fat, manual, other]
        let samples = [(t0, 141.0), (yesterday, 145.0), (earlier, 142.0), (earlier, 143.0)]

        XCTAssertTrue(HealthKitSync.fillMissingWeights(samples, in: &entries))
        XCTAssertEqual(entries.count, 4)
        XCTAssertEqual(entries.first?.id, fat.id)
        XCTAssertEqual(entries.first?.weightLbs, 141)
        XCTAssertEqual(entries.first?.weightFromHealthKit, true)
        XCTAssertEqual(entries.first?.bodyFatPct, 21)
        XCTAssertEqual(entries[1], manual)
        XCTAssertEqual(entries[2], other)
        XCTAssertEqual(entries.last?.weightLbs, 142)
        XCTAssertFalse(HealthKitSync.fillMissingWeights(samples, in: &entries))
    }

    func testLatestSampleUpdatesOnlyItsOwnImportedFieldAfterRoundTrip() throws {
        var entries = [BodyEntry(date: DateFormatting.dateString(t0), bodyFatPct: 22)]
        XCTAssertTrue(HealthKitSync.applyLatest(140, on: t0, to: &entries,
                                                value: \.weightLbs, source: \.weightFromHealthKit))
        entries = try JSONDecoder().decode([BodyEntry].self, from: JSONEncoder().encode(entries))
        XCTAssertTrue(HealthKitSync.applyLatest(141, on: t0, to: &entries,
                                                value: \.weightLbs, source: \.weightFromHealthKit))
        XCTAssertFalse(HealthKitSync.applyLatest(25, on: t0, to: &entries,
                                                 value: \.bodyFatPct, source: \.bodyFatFromHealthKit))
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries.first?.weightLbs, 141)
        XCTAssertEqual(entries.first?.bodyFatPct, 22)
    }

    func testWeeklyExerciseRequiresThreeDistinctDaysWithinTheLastWeek() {
        var metrics: [String: HealthMetricEntry] = [:]
        for offset in [-1, 0, 4, 7, 9] {
            let date = DateFormatting.dateString(daysAgo: offset, from: t0)
            metrics[date] = HealthMetricEntry(date: date, exerciseMinutes: 30)
        }
        XCTAssertNil(HealthKitSync.weeklyExerciseMinutes(metrics, through: t0))

        let firstDay = DateFormatting.dateString(daysAgo: 6, from: t0)
        metrics[firstDay] = HealthMetricEntry(date: firstDay, exerciseMinutes: 24)
        XCTAssertEqual(HealthKitSync.weeklyExerciseMinutes(metrics, through: t0), 90)
    }
}
#endif
