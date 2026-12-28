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

    func testImportWindowStartsAtMidnightNinetyDaysBack() throws {
        let calendar = try losAngeles()
        // Evening import; the window crosses the 2026-03-08 spring-forward.
        let now = try date(2026, 5, 1, hour: 21, in: calendar)
        let window = HealthKitSync.importWindow(now: now, calendar: calendar)

        XCTAssertEqual(window.from, try date(2026, 1, 31, hour: 0, in: calendar))
        XCTAssertEqual(window.to, now)
    }

    func testImportWindowRepairCoversOnlyOlderStoredHistory() throws {
        let calendar = try losAngeles()
        let now = try date(2026, 12, 1, hour: 21, in: calendar)
        let older = try date(2025, 6, 15, hour: 12, in: calendar)
        let recent = try date(2026, 11, 1, hour: 0, in: calendar)

        XCTAssertEqual(HealthKitSync.importWindow(now: now, calendar: calendar, repairingFrom: older).from,
                       try date(2025, 6, 15, hour: 0, in: calendar))
        XCTAssertEqual(HealthKitSync.importWindow(now: now, calendar: calendar, repairingFrom: recent).from,
                       try date(2026, 9, 2, hour: 0, in: calendar))
        XCTAssertEqual(HealthKitSync.earliestMetricDate(
            ["2026-02-01", "not a date", "2025-03-04"].map { HealthMetricEntry(date: $0) }),
                       DateFormatting.dateFromString("2025-03-04"))
    }

    @MainActor
    func testHistoryRepairIsRecordedOnlyAfterASavedImportThatCoversIt() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let suite = "HealthKitRepair-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            try? FileManager.default.removeItem(at: dir)
            defaults.removePersistentDomain(forName: suite)
        }
        let local = dir.appendingPathComponent("local.json")
        try Data("unreadable".utf8).write(to: local)
        let refusing = DataStore(fixtureURLs: (local, nil))
        let store = DataStore(fixtureURLs: (dir.appendingPathComponent("good.json"), nil))

        var stored = HealthMetricEntry(date: "2025-03-04")
        stored.steps = 100
        var full = stored
        full.steps = 9_000
        let start = try XCTUnwrap(DateFormatting.dateFromString(stored.date))
        let later = try XCTUnwrap(Calendar.current.date(byAdding: .day, value: 1, to: start))
        _ = await store.ensureLoaded()
        await store.upsertHealthMetrics([stored])

        func run(_ metrics: [HealthMetricEntry], from: Date, into target: DataStore,
                 daysLater: Double = 0) async -> Bool? {
            await HealthKitSync.saveImport(metrics, avgSleep: nil, weeklyMinutes: 90,
                                           windowStart: from, store: target, defaults: defaults,
                                           now: t0.addingTimeInterval(daysLater * 86_400))
        }
        var result = await run([full], from: start, into: refusing)
        XCTAssertNil(result)
        XCTAssertNil(defaults.object(forKey: HealthKitSync.HistoryRepair.partialDays.repairedFromKey))

        // Nothing fetched, only recent data fetched, then a window that misses a stored day.
        let recent = HealthMetricEntry(date: DateFormatting.dateString(later))
        _ = await run([], from: start, into: store)
        _ = await run([recent], from: start, into: store)
        _ = await run([recent], from: later, into: store)
        XCTAssertNil(defaults.object(forKey: HealthKitSync.HistoryRepair.partialDays.repairedFromKey))

        result = await run([full], from: start, into: store)
        XCTAssertEqual(result, true)
        XCTAssertEqual(defaults.object(forKey: HealthKitSync.HistoryRepair.partialDays.repairedFromKey) as? Date, start)
        let repaired = await store.getData().healthMetrics.first { $0.date == stored.date }
        XCTAssertEqual(repaired?.steps, 9_000)

        // An import into an empty store must not settle history that arrives later.
        defaults.removePersistentDomain(forName: suite)
        let empty = DataStore(fixtureURLs: (dir.appendingPathComponent("empty.json"), nil))
        _ = await empty.ensureLoaded()
        _ = await run([recent], from: later, into: empty)
        XCTAssertTrue(HealthKitSync.HistoryRepair.partialDays.isNeeded(earliestStored: start, defaults: defaults))
        XCTAssertFalse(HealthKitSync.HistoryRepair.partialDays.isNeeded(earliestStored: later, defaults: defaults))

        // Health never supplies the oldest day: give up only after the grace period.
        defaults.removePersistentDomain(forName: suite)
        _ = await run([recent], from: start, into: store)
        _ = await run([recent], from: start, into: store, daysLater: 13)
        XCTAssertNil(defaults.object(forKey: HealthKitSync.HistoryRepair.partialDays.repairedFromKey))
        _ = await run([recent], from: start, into: refusing, daysLater: 15)
        XCTAssertNil(defaults.object(forKey: HealthKitSync.HistoryRepair.partialDays.repairedFromKey))
        _ = await run([recent], from: start, into: store, daysLater: 15)
        XCTAssertEqual(defaults.object(forKey: HealthKitSync.HistoryRepair.partialDays.repairedFromKey) as? Date, start)

        // A wait already under way doesn't cut short the one for older history.
        defaults.removePersistentDomain(forName: suite)
        _ = await run([recent], from: start, into: store)
        let older = try XCTUnwrap(Calendar.current.date(byAdding: .day, value: -30, to: start))
        await store.upsertHealthMetrics([HealthMetricEntry(date: DateFormatting.dateString(older), steps: 5)])
        _ = await run([recent], from: older, into: store, daysLater: 20)
        XCTAssertNil(defaults.object(forKey: HealthKitSync.HistoryRepair.partialDays.repairedFromKey))
    }

    func testAverageSleepIgnoresNightsOlderThanTheOrdinaryWindow() throws {
        let calendar = try losAngeles()
        let now = try date(2026, 5, 1, hour: 21, in: calendar)
        func night(_ month: Int, _ day: Int, _ hours: Double) throws -> SleepEngine.Night {
            .init(date: try date(2026, month, day, hour: 0, in: calendar),
                  totalHours: hours, deepHours: 0, remHours: 0, coreHours: hours)
        }
        let old = try [night(1, 1, 4), night(1, 2, 4), night(1, 3, 4)]
        let recent = try [night(4, 1, 7), night(4, 2, 8), night(4, 3, 9)]

        XCTAssertNil(HealthKitSync.averageSleepHours(old + recent.prefix(2), now: now, calendar: calendar))
        XCTAssertEqual(HealthKitSync.averageSleepHours(old + recent, now: now, calendar: calendar), 8)
    }

    @MainActor
    func testSleepRepairRunsAgainAfterARefusedSaveAndClearsMisdatedSleep() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let suite = "HealthKitSleepRepair-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            try? FileManager.default.removeItem(at: dir)
            defaults.removePersistentDomain(forName: suite)
        }
        let local = dir.appendingPathComponent("local.json")
        try Data("unreadable".utf8).write(to: local)
        let refusing = DataStore(fixtureURLs: (local, nil))
        let url = dir.appendingPathComponent("good.json")
        let store = DataStore(fixtureURLs: (url, nil))
        _ = await store.ensureLoaded()

        // Old grouping: the hours before midnight landed on the previous date.
        await store.upsertHealthMetrics([
            HealthMetricEntry(date: "2025-03-04", steps: 100, sleepHours: 1.5, sleepDeepHours: 1),
            HealthMetricEntry(date: "2025-03-05", sleepHours: 6.5),
        ])

        // A value the samples can't account for came from somewhere else.
        var other = await store.getData()
        XCTAssertFalse(other.clearSleep(matching: ["2025-03-04": 7]))
        XCTAssertEqual(other.healthMetrics.first { $0.date == "2025-03-04" }?.sleepHours, 1.5)
        let start = try XCTUnwrap(DateFormatting.dateFromString("2025-03-04"))
        let sleepRepair = HealthKitSync.HistoryRepair.sleepNights

        func run(into target: DataStore) async -> Bool? {
            await HealthKitSync.saveImport(
                [HealthMetricEntry(date: "2025-03-05", sleepHours: 8)], vacatedSleep: ["2025-03-04": 1.5],
                avgSleep: nil, weeklyMinutes: nil, windowStart: start.addingTimeInterval(200 * 86_400),
                sleepWindowStart: start, store: target, defaults: defaults, now: t0)
        }
        var result = await run(into: refusing)
        XCTAssertNil(result)
        XCTAssertTrue(sleepRepair.isNeeded(earliestStored: start, defaults: defaults))

        result = await run(into: store)
        XCTAssertEqual(result, true)
        XCTAssertFalse(sleepRepair.isNeeded(earliestStored: start, defaults: defaults))
        // The other repair's window missed these days, so it stays pending.
        XCTAssertTrue(HealthKitSync.HistoryRepair.partialDays.isNeeded(earliestStored: start, defaults: defaults))
        // Read back from disk: the cleared values must not survive the save.
        let reopened = DataStore(fixtureURLs: (url, nil))
        _ = await reopened.ensureLoaded()
        let saved = await reopened.getData().healthMetrics
        let vacated = saved.first { $0.date == "2025-03-04" }
        XCTAssertNil(vacated?.sleepHours)
        XCTAssertNil(vacated?.sleepDeepHours)
        XCTAssertEqual(vacated?.steps, 100)
        XCTAssertEqual(saved.first { $0.date == "2025-03-05" }?.sleepHours, 8)
    }

    private func losAngeles() throws -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))
        return calendar
    }

    private func date(_ year: Int, _ month: Int, _ day: Int, hour: Int, in calendar: Calendar) throws -> Date {
        try XCTUnwrap(calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour)))
    }
}
#endif
