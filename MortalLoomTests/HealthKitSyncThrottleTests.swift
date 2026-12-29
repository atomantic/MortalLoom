import HealthKit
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

        func average(_ nights: [SleepEngine.Night]) -> Double? {
            HealthKitSync.buildImport(quantities: [:], mindful: [], sleep: .init(nights: nights),
                                      now: now, calendar: calendar).avgSleep
        }
        XCTAssertNil(average(old + recent.prefix(2)))
        XCTAssertEqual(average(old + recent), 8)
    }

    func testDurationOnlyRefreshClearsStagesAndKeepsOtherReadings() throws {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: t0)
        let start = try XCTUnwrap(calendar.date(byAdding: .day, value: -3, to: today))
        func imported(_ stage: SleepEngine.Stage) throws -> [HealthMetricEntry] {
            let samples = try (0..<3).map { offset -> SleepEngine.Sample in
                let end = try XCTUnwrap(calendar.date(byAdding: .day, value: -offset, to: today))
                return .init(start: end.addingTimeInterval(-8 * 3600), end: end, stage: stage, source: "watch")
            }
            let nights = SleepEngine.nights(from: samples, within: start...t0, calendar: calendar)
            let result = HealthKitSync.buildImport(quantities: [:], mindful: [], sleep: nights, now: t0)
            XCTAssertEqual(result.avgSleep, 8)
            return result.metrics
        }

        var data = AppData.empty
        let staged = try imported(.core)
        let firstDay = try XCTUnwrap(staged.first?.date)
        XCTAssertTrue(data.upsertHealthMetrics(staged))
        XCTAssertTrue(data.upsertHealthMetrics([HealthMetricEntry(date: firstDay, steps: 100)]))
        let measured = try XCTUnwrap(SleepEngine.stageBreakdown(metrics: data.healthMetrics))
        XCTAssertEqual(measured.totalNights, 3)
        XCTAssertEqual(measured.avgDeepHours, 0)
        XCTAssertEqual(measured.avgRemHours, 0)
        XCTAssertEqual(measured.avgCoreHours, 8)

        let durationOnly = try imported(.unspecified)
        XCTAssertTrue(data.upsertHealthMetrics(durationOnly))
        XCTAssertFalse(data.upsertHealthMetrics(durationOnly))
        let saved = try JSONDecoder().decode(AppData.self, from: JSONEncoder().encode(data))
        XCTAssertEqual(saved.healthMetrics.first?.steps, 100)
        for entry in saved.healthMetrics {
            XCTAssertEqual(entry.sleepHours, 8)
            XCTAssertNil(entry.sleepDeepHours)
            XCTAssertNil(entry.sleepRemHours)
            XCTAssertNil(entry.sleepCoreHours)
        }
        let recent = try XCTUnwrap(SleepEngine.recentSleep(metrics: saved.healthMetrics, now: t0))
        XCTAssertEqual(recent.averageHours, 8)
        XCTAssertNil(recent.stageBreakdown)
        XCTAssertTrue(data.upsertHealthMetrics(staged))
        XCTAssertEqual(SleepEngine.stageBreakdown(metrics: data.healthMetrics)?.totalNights, 3)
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

/// Issue #252: how each Apple Health reading maps to a stored metric.
extension HealthKitSyncThrottleTests {
    private typealias Row = (identifier: HKQuantityTypeIdentifier, unit: String,
                             aggregation: HealthKitService.StatAggregation,
                             field: KeyPath<HealthMetricEntry, Double?>, scale: Double)

    /// Written out independently of `metricTable`: a unit that is compatible but
    /// wrong (km for m), a swapped field or a dropped percent scale fails here.
    private var expectedRows: [Row] {
        var rows: [Row] = [
            (.heartRateVariabilitySDNN, "ms", .average, \.hrv, 1),
            (.heartRate, "count/min", .average, \.heartRate, 1),
            (.restingHeartRate, "count/min", .average, \.restingHeartRate, 1),
            (.heartRateRecoveryOneMinute, "count/min", .average, \.cardioRecovery, 1),
            (.walkingHeartRateAverage, "count/min", .average, \.walkingHRAverage, 1),
            (.oxygenSaturation, "%", .average, \.oxygenSaturation, 100),
            (.respiratoryRate, "count/min", .average, \.respiratoryRate, 1),
            (.vo2Max, "mL/min*kg", .average, \.vo2Max, 1),
            (.bloodPressureSystolic, "mmHg", .average, \.bloodPressureSystolic, 1),
            (.bloodPressureDiastolic, "mmHg", .average, \.bloodPressureDiastolic, 1),
            (.stepCount, "count", .sum, \.steps, 1),
            (.activeEnergyBurned, "kcal", .sum, \.activeEnergy, 1),
            (.basalEnergyBurned, "kcal", .sum, \.basalEnergy, 1),
            (.appleExerciseTime, "min", .sum, \.exerciseMinutes, 1),
            (.appleStandTime, "min", .sum, \.standMinutes, 1),
            (.flightsClimbed, "count", .sum, \.flightsClimbed, 1),
            (.distanceWalkingRunning, "km", .sum, \.walkingDistance, 1),
            (.distanceCycling, "km", .sum, \.distanceCycling, 1),
            (.physicalEffort, "kcal/(kg*hr)", .average, \.physicalEffort, 1),
            (.walkingSpeed, "m/s", .average, \.walkingSpeed, 1),
            (.walkingStepLength, "m", .average, \.walkingStepLength, 1),
            (.walkingAsymmetryPercentage, "%", .average, \.walkingAsymmetry, 100),
            (.walkingDoubleSupportPercentage, "%", .average, \.walkingDoubleSupport, 100),
            (.stairAscentSpeed, "m/s", .average, \.stairSpeedUp, 1),
            (.stairDescentSpeed, "m/s", .average, \.stairSpeedDown, 1),
            (.appleWalkingSteadiness, "%", .average, \.walkingSteadiness, 100),
            (.leanBodyMass, "lb", .average, \.leanBodyMass, 1),
            (.bloodGlucose, "mg/dL", .average, \.bloodGlucose, 1),
            (.bodyTemperature, "degF", .average, \.bodyTemperature, 1),
            (.appleSleepingWristTemperature, "degC", .average, \.wristTemperature, 1),
            (.numberOfAlcoholicBeverages, "count", .sum, \.hkAlcoholicBeverages, 1),
            (.timeInDaylight, "min", .sum, \.daylightMinutes, 1),
            (.environmentalAudioExposure, "dBASPL", .average, \.environmentalAudioExposure, 1),
            (.headphoneAudioExposure, "dBASPL", .average, \.headphoneAudioExposure, 1),
        ]
        if #available(iOS 18.0, *) {
            rows.append((.appleSleepingBreathingDisturbances, "count", .average, \.breathingDisturbances, 1))
        }
        return rows
    }

    private var allReadings: [HealthKitSync.Reading] {
        HealthKitSync.metricTable.map(\.reading)
            + [HealthKitSync.weightReading, HealthKitSync.bodyFatReading, HealthKitSync.bmiReading]
    }

    func testEveryReadingSuitsItsHealthKitType() throws {
        for reading in allReadings {
            let name = reading.identifier.rawValue
            let type = try XCTUnwrap(HKQuantityType.quantityType(forIdentifier: reading.identifier), name)
            XCTAssertTrue(type.is(compatibleWith: reading.unit), "\(name): \(reading.unit)")
            XCTAssertEqual(reading.aggregation == .sum, type.aggregationStyle == .cumulative, name)
        }
    }

    func testNoTwoReadingsShareAnIdentifierOrAField() {
        let table = HealthKitSync.metricTable
        XCTAssertEqual(Set(table.map(\.reading.identifier)).count, table.count)
        // Mindful minutes and sleep are written outside the table.
        let outside: [KeyPath<HealthMetricEntry, Double?>] = [
            \.mindfulMinutes, \.sleepHours, \.sleepDeepHours, \.sleepRemHours, \.sleepCoreHours,
        ]
        let fields: [KeyPath<HealthMetricEntry, Double?>] = table.map { $0.field } + outside
        XCTAssertEqual(Set(fields).count, fields.count)
    }

    func testEachReadingIsStoredInItsFieldAndScale() throws {
        let rows = expectedRows
        XCTAssertEqual(Set(HealthKitSync.metricTable.map(\.reading.identifier)), Set(rows.map(\.identifier)))
        for row in rows {
            let metric = try XCTUnwrap(HealthKitSync.metricTable.first { $0.reading.identifier == row.identifier })
            XCTAssertEqual(metric.reading.unit, HKUnit(from: row.unit), row.identifier.rawValue)
            XCTAssertEqual(metric.reading.aggregation, row.aggregation, row.identifier.rawValue)
        }

        // Binary fractions, so scaling by 100 compares exactly.
        let quantities = Dictionary(uniqueKeysWithValues: rows.enumerated().map {
            ($1.identifier, [(date: t0, value: Double($0 + 1) / 128)])
        })
        let night = SleepEngine.Night(date: t0, totalHours: 7, deepHours: 1, remHours: 2, coreHours: 4)
        let imported = HealthKitSync.buildImport(
            quantities: quantities, mindful: [(date: t0, value: 12)],
            sleep: .init(nights: [night], vacatedHours: [t0: 1.5]), now: t0)

        XCTAssertEqual(imported.metrics.count, 1)
        let entry = try XCTUnwrap(imported.metrics.first)
        XCTAssertEqual(entry.date, DateFormatting.dateString(t0))
        for (index, row) in rows.enumerated() {
            XCTAssertEqual(entry[keyPath: row.field], Double(index + 1) / 128 * row.scale, row.identifier.rawValue)
        }
        XCTAssertNotNil(entry.systolicFromHealthKit)
        XCTAssertEqual(entry.systolicFromHealthKit, entry.bloodPressureSystolic)
        XCTAssertNotNil(entry.diastolicFromHealthKit)
        XCTAssertEqual(entry.diastolicFromHealthKit, entry.bloodPressureDiastolic)
        XCTAssertEqual(entry.mindfulMinutes, 12)
        XCTAssertEqual(entry.sleepHours, 7)
        XCTAssertEqual(entry.sleepDeepHours, 1)
        XCTAssertEqual(entry.sleepRemHours, 2)
        XCTAssertEqual(entry.sleepCoreHours, 4)
        XCTAssertEqual(imported.vacatedSleep, [DateFormatting.dateString(t0): 1.5])
    }

    func testBodyReadingsAreStoredWithTheirUnitsAndScale() {
        XCTAssertEqual(HealthKitSync.weightReading.identifier, .bodyMass)
        XCTAssertEqual(HealthKitSync.weightReading.unit, HKUnit(from: "lb"))
        XCTAssertEqual(HealthKitSync.weightReading.aggregation, .average)
        XCTAssertEqual(HealthKitSync.bodyFatReading.identifier, .bodyFatPercentage)
        XCTAssertEqual(HealthKitSync.bodyFatReading.unit, HKUnit(from: "%"))
        XCTAssertEqual(HealthKitSync.bmiReading.identifier, .bodyMassIndex)
        XCTAssertEqual(HealthKitSync.bmiReading.unit, HKUnit(from: "count"))

        var data = AppData.empty
        XCTAssertTrue(HealthKitSync.applyBodyReadings(
            weight: (150, t0), bodyFat: (0.25, t0), bmi: (23, t0), to: &data))
        XCTAssertEqual(data.bodyEntries.count, 1)
        XCTAssertEqual(data.bodyEntries.first?.weightLbs, 150)
        XCTAssertEqual(data.bodyEntries.first?.bodyFatPct, 25)
        XCTAssertEqual(data.profile.lifestyle.bmi, 23)
        XCTAssertEqual(data.profile.lifestyle.bmiFromHealthKit, 23)
        XCTAssertFalse(HealthKitSync.applyBodyReadings(
            weight: (150, t0), bodyFat: (0.25, t0), bmi: (23, t0), to: &data))
    }

    func testAverageSleepNeedsThreeNightsAndUsesTheLatestThirty() throws {
        func average(_ hours: [Double]) throws -> Double? {
            let nights = try hours.enumerated().map { index, total in
                let date = try XCTUnwrap(Calendar.current.date(byAdding: .day, value: index - hours.count, to: t0))
                return SleepEngine.Night(date: date, totalHours: total, deepHours: 0, remHours: 0, coreHours: total)
            }
            return HealthKitSync.buildImport(
                quantities: [:], mindful: [], sleep: .init(nights: nights), now: t0).avgSleep
        }
        XCTAssertNil(try average([8, 8]))
        XCTAssertEqual(try average([7, 8, 9]), 8)
        XCTAssertEqual(try average([2, 2, 2] + Array(repeating: 8, count: 30)), 8)
    }

    func testImportedExerciseFeedsTheWeeklyMinutes() throws {
        let days = try (0..<3).map { offset in
            (date: try XCTUnwrap(Calendar.current.date(byAdding: .day, value: -offset, to: t0)), value: 31.0)
        }
        let imported = HealthKitSync.buildImport(
            quantities: [.appleExerciseTime: days], mindful: [], sleep: .init(), now: t0)
        XCTAssertEqual(imported.weeklyMinutes, 90)
        XCTAssertEqual(imported.metrics.map(\.date), imported.metrics.map(\.date).sorted())
        XCTAssertEqual(imported.metrics.count, 3)
    }
}
#endif
