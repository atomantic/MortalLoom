import Foundation
#if os(iOS)
import HealthKit
import os

private let logger = Logger(subsystem: "net.shadowpuppet.MeatSpaceTracker", category: "HealthKitSync")

/// The read-only queries used by an import. Tests can pause each fetch
/// across a real store reset without requesting access to Apple Health.
@MainActor
protocol HealthKitImportSource: Sendable {
    var isAvailable: Bool { get }
    var authorizationRequestCompleted: Bool { get }
    func latestValue(for identifier: HKQuantityTypeIdentifier, unit: HKUnit) async -> (value: Double, date: Date)?
    func dailyStats(for identifier: HKQuantityTypeIdentifier, unit: HKUnit,
                    aggregation: HealthKitService.StatAggregation, from: Date, to: Date) async -> [(date: Date, value: Double)]
    func dailySleepStages(from: Date, to: Date) async -> SleepEngine.Nights
    func dailyMindfulMinutes(from: Date, to: Date) async -> [(date: Date, value: Double)]
}

/// Pulls HealthKit metrics into AppData so they sync to macOS via iCloud.
/// Runs on iOS only since macOS doesn't have direct HealthKit access.
@MainActor
final class HealthKitSync {
    static let shared = HealthKitSync()

    private let hk: any HealthKitImportSource
    private let store: DataStore
    private let defaults: UserDefaults

    init(hk: any HealthKitImportSource = HealthKitService.shared, store: DataStore = .shared,
         defaults: UserDefaults = .standard) {
        self.hk = hk
        self.store = store
        self.defaults = defaults
    }

    /// A refused write clears the throttle, even after a recent successful run.
    private(set) var lastSuccessfulSync: Date?
    private var lastSyncGeneration: UUID?
    /// The import currently running, if any; later callers await it instead of starting another.
    private var inFlight: (generation: UUID, task: Task<Void, Never>)?

    /// How one Apple Health quantity is read.
    struct Reading: Sendable {
        let identifier: HKQuantityTypeIdentifier
        let unit: HKUnit
        let aggregation: HealthKitService.StatAggregation
        /// Multiplies the value read in `unit` into the stored one.
        var scale: Double = 1
    }

    /// A daily quantity and the `HealthMetricEntry` field that stores it.
    struct Metric: Sendable {
        let reading: Reading
        let field: WritableKeyPath<HealthMetricEntry, Double?> & Sendable

        init(_ identifier: HKQuantityTypeIdentifier, _ unit: HKUnit,
             _ aggregation: HealthKitService.StatAggregation,
             into field: WritableKeyPath<HealthMetricEntry, Double?> & Sendable, scale: Double = 1) {
            reading = Reading(identifier: identifier, unit: unit, aggregation: aggregation, scale: scale)
            self.field = field
        }
    }

    /// HealthKit returns percentages as 0-1 fractions; they are stored as 0-100.
    nonisolated private static let percentScale: Double = 100

    nonisolated static let weightReading = Reading(identifier: .bodyMass, unit: .pound(), aggregation: .average)
    nonisolated static let bodyFatReading = Reading(
        identifier: .bodyFatPercentage, unit: .percent(), aggregation: .average, scale: percentScale)
    nonisolated static let bmiReading = Reading(identifier: .bodyMassIndex, unit: .count(), aggregation: .average)

    /// Every daily quantity imported into `HealthMetricEntry`. Sleep and
    /// mindful minutes are category samples, so they are read separately.
    nonisolated static let metricTable: [Metric] = {
        let perMinute = HKUnit.count().unitDivided(by: .minute())
        let metersPerSecond = HKUnit.meter().unitDivided(by: .second())
        let kilometer = HKUnit.meterUnit(with: .kilo)
        let audioLevel = HKUnit.decibelAWeightedSoundPressureLevel()

        var table: [Metric] = [
            // Heart and respiratory
            Metric(.heartRateVariabilitySDNN, .secondUnit(with: .milli), .average, into: \.hrv),
            Metric(.heartRate, perMinute, .average, into: \.heartRate),
            Metric(.restingHeartRate, perMinute, .average, into: \.restingHeartRate),
            Metric(.heartRateRecoveryOneMinute, perMinute, .average, into: \.cardioRecovery),
            Metric(.walkingHeartRateAverage, perMinute, .average, into: \.walkingHRAverage),
            Metric(.oxygenSaturation, .percent(), .average, into: \.oxygenSaturation, scale: percentScale),
            Metric(.respiratoryRate, perMinute, .average, into: \.respiratoryRate),
            Metric(.vo2Max, HKUnit(from: "mL/min*kg"), .average, into: \.vo2Max),
            Metric(.bloodPressureSystolic, .millimeterOfMercury(), .average, into: \.bloodPressureSystolic),
            Metric(.bloodPressureDiastolic, .millimeterOfMercury(), .average, into: \.bloodPressureDiastolic),

            // Activity
            Metric(.stepCount, .count(), .sum, into: \.steps),
            Metric(.activeEnergyBurned, .kilocalorie(), .sum, into: \.activeEnergy),
            Metric(.basalEnergyBurned, .kilocalorie(), .sum, into: \.basalEnergy),
            Metric(.appleExerciseTime, .minute(), .sum, into: \.exerciseMinutes),
            Metric(.appleStandTime, .minute(), .sum, into: \.standMinutes),
            Metric(.flightsClimbed, .count(), .sum, into: \.flightsClimbed),
            Metric(.distanceWalkingRunning, kilometer, .sum, into: \.walkingDistance),
            Metric(.distanceCycling, kilometer, .sum, into: \.distanceCycling),
            Metric(.physicalEffort, HKUnit.kilocalorie().unitDivided(by: HKUnit.gramUnit(with: .kilo).unitMultiplied(by: .hour())),
                   .average, into: \.physicalEffort),

            // Gait
            Metric(.walkingSpeed, metersPerSecond, .average, into: \.walkingSpeed),
            Metric(.walkingStepLength, .meter(), .average, into: \.walkingStepLength),
            Metric(.walkingAsymmetryPercentage, .percent(), .average, into: \.walkingAsymmetry, scale: percentScale),
            Metric(.walkingDoubleSupportPercentage, .percent(), .average, into: \.walkingDoubleSupport, scale: percentScale),
            Metric(.stairAscentSpeed, metersPerSecond, .average, into: \.stairSpeedUp),
            Metric(.stairDescentSpeed, metersPerSecond, .average, into: \.stairSpeedDown),
            Metric(.appleWalkingSteadiness, .percent(), .average, into: \.walkingSteadiness, scale: percentScale),

            // Body, metabolic, sleep, substance, environment
            Metric(.leanBodyMass, .pound(), .average, into: \.leanBodyMass),
            Metric(.bloodGlucose, HKUnit.gramUnit(with: .milli).unitDivided(by: .literUnit(with: .deci)),
                   .average, into: \.bloodGlucose),
            Metric(.bodyTemperature, .degreeFahrenheit(), .average, into: \.bodyTemperature),
            Metric(.appleSleepingWristTemperature, .degreeCelsius(), .average, into: \.wristTemperature),
            Metric(.numberOfAlcoholicBeverages, .count(), .sum, into: \.hkAlcoholicBeverages),
            Metric(.timeInDaylight, .minute(), .sum, into: \.daylightMinutes),
            Metric(.environmentalAudioExposure, audioLevel, .average, into: \.environmentalAudioExposure),
            Metric(.headphoneAudioExposure, audioLevel, .average, into: \.headphoneAudioExposure),
        ]
        if #available(iOS 18.0, *) {
            // Native unit is the dimensionless HKUnit.count() — the raw
            // per-sample value already represents events per hour. The
            // earlier .count()/.hour() form added a time dimension and
            // raised an NSException inside HKQuantity.doubleValue(for:).
            table.append(Metric(.appleSleepingBreathingDisturbances, .count(), .average, into: \.breathingDisturbances))
        }
        return table
    }()

    /// Runs body metrics -> weight history -> health metrics, strictly sequentially
    /// (they read-modify-write the same AppData; see #28). Never runs two imports
    /// concurrently: a caller arriving mid-import awaits the running one. With
    /// `throttled`, a recent successful import (< 15 min) makes this a no-op.
    /// Posts `.dataDidSync` once if anything changed.
    func syncAll(generation: UUID, throttled: Bool = false, now: @escaping () -> Date = Date.init) async {
        while let running = inFlight {
            await running.task.value
            // A fresh request after reset still needs its own import.
            if running.generation == generation { return }
        }
        if throttled, generation == lastSyncGeneration,
           !HealthKitSyncThrottle.shouldSync(lastSuccess: lastSuccessfulSync, now: now()) { return }
        let task = Task { @MainActor in
            defer { self.inFlight = nil }
            guard await self.canContinue(generation) else { return }
            self.lastSuccessfulSync = nil
            let body = await self.syncBodyMetrics(generation: generation)
            guard await self.canContinue(generation) else { return }
            let weight = await self.syncWeightHistory(generation: generation)
            guard await self.canContinue(generation) else { return }
            let metrics = await self.syncHealthMetrics(generation: generation)
            guard await self.canContinue(generation) else { return }
            self.lastSyncGeneration = generation
            self.finishImport(body: body, weight: weight, metrics: metrics, at: now())
        }
        inFlight = (generation, task)
        await task.value
    }

    private func canContinue(_ generation: UUID) async -> Bool {
        await store.resetGeneration == generation && !Task.isCancelled
    }

    /// Runs on the same actor as repair bookkeeping. A late query may still
    /// return after cancellation, so every store mutation also checks its generation.
    func clearAfterReset() {
        inFlight?.task.cancel()
        lastSuccessfulSync = nil
        lastSyncGeneration = nil
        for repair in [HistoryRepair.partialDays, .sleepNights] {
            defaults.removeObject(forKey: repair.repairedFromKey)
            defaults.removeObject(forKey: repair.shortSinceKey)
            defaults.removeObject(forKey: repair.shortForKey)
        }
    }

    /// Each stage mirrors DataStore.mutate: nil means the write was refused,
    /// false means no changes were necessary, and true means changes committed.
    func finishImport(body: Bool?, weight: Bool?, metrics: Bool?, at date: Date,
                      notifications: NotificationCenter = .default) {
        if body == nil || weight == nil || metrics == nil {
            lastSuccessfulSync = nil
            logger.warning("🏃 HealthKit import incomplete, will retry on next foreground")
        } else {
            lastSuccessfulSync = date
            logger.info("✅ HealthKit sync complete")
        }

        // All profile observers also observe dataDidSync. Publish once, including
        // partial commits when another stage was unable to save.
        if body == true || weight == true || metrics == true {
            notifications.post(name: .dataDidSync, object: nil)
        }
    }

    /// Pull latest weight and body fat from HealthKit into bodyEntries.
    /// Merges with existing data — HealthKit entries won't duplicate manual entries.
    private func syncBodyMetrics(generation: UUID) async -> Bool? {
        guard hk.isAvailable, hk.authorizationRequestCompleted else { return nil }

        // Fetch every HealthKit value FIRST, before touching the store. Each
        // `await hk.…` is a suspension point; doing them up front means the
        // read-modify-write below runs without one, so it can't be clobbered by
        // a concurrent sync's stale snapshot (issue #28).
        let weight = await latest(Self.weightReading)
        let bodyFat = await latest(Self.bodyFatReading)
        let bmi = await latest(Self.bmiReading)

        return await store.mutate(ifGeneration: generation) { data -> (persist: Bool, result: Bool) in
            let changed = Self.applyBodyReadings(weight: weight, bodyFat: bodyFat, bmi: bmi, to: &data)
            return (persist: changed, result: changed)
        }
    }

    private func latest(_ reading: Reading) async -> (value: Double, date: Date)? {
        await hk.latestValue(for: reading.identifier, unit: reading.unit)
    }

    /// Apply the latest body samples, given in their readings' units.
    nonisolated static func applyBodyReadings(
        weight: (value: Double, date: Date)?, bodyFat: (value: Double, date: Date)?,
        bmi: (value: Double, date: Date)?, to data: inout AppData
    ) -> Bool {
        var changed = false

        if let weight {
            changed = applyLatest(weight.value * weightReading.scale, on: weight.date, to: &data.bodyEntries,
                                  value: \.weightLbs, source: \.weightFromHealthKit)
        }
        if let bodyFat {
            let updated = applyLatest(bodyFat.value * bodyFatReading.scale, on: bodyFat.date, to: &data.bodyEntries,
                                      value: \.bodyFatPct, source: \.bodyFatFromHealthKit)
            changed = changed || updated
        }

        // Sync BMI into lifestyle profile if available
        if data.profile.lifestyle.applyHealthImport(bmi: bmi.map { $0.value * bmiReading.scale }) {
            changed = true
        }

        return changed
    }

    /// A one-time reimport of stored history. It records how far back a saved
    /// import has rewritten it, as a date rather than a flag, so older days that
    /// iCloud delivers later are repaired too.
    struct HistoryRepair: Sendable {
        let repairedFromKey: String
        /// When a saved repair first fell short of the oldest stored day.
        let shortSinceKey: String
        /// The oldest stored day that timer is waiting on.
        let shortForKey: String

        /// Partial first days that earlier versions wrote over complete history (#231).
        static let partialDays = HistoryRepair(
            repairedFromKey: "healthKitPartialDayRepairedFrom",
            shortSinceKey: "healthKitPartialDayRepairShortSince",
            shortForKey: "healthKitPartialDayRepairShortFor")
        /// Sleep that earlier versions split at midnight or counted once per source (#241).
        static let sleepNights = HistoryRepair(
            repairedFromKey: "healthKitSleepNightRepairedFrom",
            shortSinceKey: "healthKitSleepNightRepairShortSince",
            shortForKey: "healthKitSleepNightRepairShortFor")

        func isNeeded(earliestStored: Date, defaults: UserDefaults) -> Bool {
            (defaults.object(forKey: repairedFromKey) as? Date).map { earliestStored < $0 } ?? true
        }

        /// Call after a saved import whose window reached every stored day. The
        /// repair is recorded once the fetched data did too (or the grace ran out).
        func record(windowStart: Date, oldestStored: Date?, oldestFetched: Date?,
                    defaults: UserDefaults, now: Date) {
            // Nil when access is denied or the device locked: nothing was repaired.
            guard let oldestFetched, isNeeded(earliestStored: windowStart, defaults: defaults) else { return }
            // Older history that arrives mid-wait gets a grace period of its own.
            let waitingFor = defaults.object(forKey: shortForKey) as? Date
            let sameWait = oldestStored.flatMap { oldest in waitingFor.map { oldest >= $0 } } ?? false
            let shortSince = (sameWait ? defaults.object(forKey: shortSinceKey) as? Date : nil) ?? now
            if oldestStored.map({ oldestFetched <= $0 }) ?? true
                || now.timeIntervalSince(shortSince) >= historyRepairGrace {
                defaults.set(windowStart, forKey: repairedFromKey)
                defaults.removeObject(forKey: shortSinceKey)
                defaults.removeObject(forKey: shortForKey)
            } else {
                defaults.set(shortSince, forKey: shortSinceKey)
                defaults.set(oldestStored, forKey: shortForKey)
            }
        }
    }

    /// How long to wait for Health to supply older days (a new phone may still
    /// be downloading them) before accepting that it no longer has them.
    nonisolated static let historyRepairGrace: TimeInterval = 14 * 24 * 60 * 60

    /// The last 90 days as whole calendar days: HealthKit's daily buckets start
    /// at midnight, so a later `from` would give a partial total for the first
    /// one. `earliestStored` widens the window for the one-time history repair.
    nonisolated static func importWindow(
        now: Date, calendar: Calendar = .current, repairingFrom earliestStored: Date? = nil
    ) -> (from: Date, to: Date) {
        let ninetyDaysAgo = calendar.date(byAdding: .day, value: -90, to: now) ?? now
        let start = min(ninetyDaysAgo, earliestStored ?? ninetyDaysAgo)
        return (calendar.startOfDay(for: start), now)
    }

    nonisolated static func earliestMetricDate(_ metrics: [HealthMetricEntry]) -> Date? {
        metrics.compactMap { DateFormatting.dateFromString($0.date) }.min()
    }

    /// Pull historical weight data for the last 90 days.
    private func syncWeightHistory(generation: UUID) async -> Bool? {
        guard hk.isAvailable, hk.authorizationRequestCompleted else { return nil }

        let (from, to) = Self.importWindow(now: Date())

        let weightData = await dailyStats(Self.weightReading, from: from, to: to)
        guard !weightData.isEmpty else { return false }

        // Apply atomically — fetch is already done, so the read-modify-write
        // runs in a single actor hop and can't lose a concurrent sync's changes.
        return await store.mutate(ifGeneration: generation) { data -> (persist: Bool, result: Bool) in
            let changed = Self.fillMissingWeights(weightData, in: &data.bodyEntries)
            return (persist: changed, result: changed)
        }
    }

    /// Update only a field populated by HealthKit, or fill a gap. A manual
    /// reading may be on a separate row for the same date.
    nonisolated static func applyLatest(
        _ sample: Double, on date: Date, to entries: inout [BodyEntry],
        value: WritableKeyPath<BodyEntry, Double?>, source: WritableKeyPath<BodyEntry, Bool?>
    ) -> Bool {
        let day = DateFormatting.dateString(date)
        let rows = entries.indices.filter { entries[$0].date == day }
        if rows.contains(where: { entries[$0][keyPath: value] != nil && entries[$0][keyPath: source] != true }) {
            return false
        }
        let index = rows.first { entries[$0][keyPath: source] == true } ?? rows.first ?? entries.endIndex
        if index == entries.endIndex { entries.append(BodyEntry(date: day)) }
        guard entries[index][keyPath: value] != sample else { return false }
        entries[index][keyPath: value] = sample
        entries[index][keyPath: source] = true
        return true
    }

    /// Daily averages may fill gaps but must not replace a latest reading.
    nonisolated static func fillMissingWeights(
        _ samples: [(date: Date, value: Double)], in entries: inout [BodyEntry]
    ) -> Bool {
        var indexByDate: [String: Int] = [:]
        for (index, entry) in entries.enumerated() {
            if indexByDate[entry.date] == nil || entry.weightLbs != nil {
                indexByDate[entry.date] = index
            }
        }
        var changed = false
        for sample in samples {
            let date = DateFormatting.dateString(sample.date)
            if let index = indexByDate[date] {
                guard entries[index].weightLbs == nil else { continue }
                entries[index].weightLbs = sample.value
                entries[index].weightFromHealthKit = true
            } else {
                indexByDate[date] = entries.count
                var entry = BodyEntry(date: date, weightLbs: sample.value)
                entry.weightFromHealthKit = true
                entries.append(entry)
            }
            changed = true
        }
        return changed
    }

    /// Match Lifestyle's three-day minimum in the last seven calendar days.
    /// Round to the slider's step to avoid writes for minute-to-minute drift.
    nonisolated static func weeklyExerciseMinutes(
        _ byDate: [String: HealthMetricEntry], through date: Date
    ) -> Int? {
        let minutes = (0..<7).compactMap { byDate[DateFormatting.dateString(daysAgo: $0, from: date)]?.exerciseMinutes }
        guard minutes.count >= 3 else { return nil }
        return Int(exactly: (minutes.reduce(0, +) / 15).rounded() * 15)
    }

    /// Pull 90 days of daily health metrics (HRV, heart rate, steps, etc.) into AppData,
    /// or further back to cover stored history that hasn't been repaired yet.
    /// These persist to iCloud so macOS can render correlation charts without HealthKit.
    private func syncHealthMetrics(generation: UUID) async -> Bool? {
        guard hk.isAvailable, hk.authorizationRequestCompleted else { return nil }

        let earliestStored = Self.earliestMetricDate(await store.getData().healthMetrics)
        func repairStart(_ repair: HistoryRepair) -> Date? {
            earliestStored.flatMap { repair.isNeeded(earliestStored: $0, defaults: defaults) ? $0 : nil }
        }
        let (from, to) = Self.importWindow(now: Date(), repairingFrom: repairStart(.partialDays))
        // Sleep has its own repair, which may reach further back than the rest.
        let sleepFrom = min(from, Self.importWindow(now: to, repairingFrom: repairStart(.sleepNights)).from)

        async let sleepStages = hk.dailySleepStages(from: sleepFrom, to: to)
        async let mindfulMinutes = hk.dailyMindfulMinutes(from: from, to: to)

        // Every quantity in the table is read concurrently.
        let quantities = await withTaskGroup(
            of: (HKQuantityTypeIdentifier, [(date: Date, value: Double)]).self
        ) { group in
            for metric in Self.metricTable {
                group.addTask {
                    (metric.reading.identifier, await self.dailyStats(metric.reading, from: from, to: to))
                }
            }
            var results: [HKQuantityTypeIdentifier: [(date: Date, value: Double)]] = [:]
            for await (identifier, data) in group {
                results[identifier] = data
            }
            return results
        }
        let sleep = await sleepStages
        let mindful = await mindfulMinutes

        // Derive the lifestyle-profile patches from the already-fetched data so
        // the metric upsert AND both profile patches can be applied in ONE
        // atomic read-modify-write. Previously the upsert and each patch did
        // their own getData()→mutate→save round trips across separate actor
        // hops, any of which could interleave with the body sync or an iCloud
        // reload and lose changes (issue #28).
        let imported = Self.buildImport(quantities: quantities, mindful: mindful, sleep: sleep, now: to)

        return await Self.saveImport(imported.metrics, vacatedSleep: imported.vacatedSleep,
                                     avgSleep: imported.avgSleep, weeklyMinutes: imported.weeklyMinutes,
                                     windowStart: from, sleepWindowStart: sleepFrom,
                                     store: store, defaults: defaults, generation: generation)
    }

    private func dailyStats(_ reading: Reading, from: Date, to: Date) async -> [(date: Date, value: Double)] {
        await hk.dailyStats(for: reading.identifier, unit: reading.unit,
                            aggregation: reading.aggregation, from: from, to: to)
    }

    /// Turn fetched readings into what `saveImport` commits. `quantities` holds
    /// each `metricTable` row's daily values, still in the row's unit.
    nonisolated static func buildImport(
        quantities: [HKQuantityTypeIdentifier: [(date: Date, value: Double)]],
        mindful: [(date: Date, value: Double)], sleep: SleepEngine.Nights,
        now: Date, calendar: Calendar = .current
    ) -> (metrics: [HealthMetricEntry], vacatedSleep: [String: Double], avgSleep: Double?, weeklyMinutes: Int?) {
        var byDate: [String: HealthMetricEntry] = [:]

        func merge(_ data: [(date: Date, value: Double)], into path: WritableKeyPath<HealthMetricEntry, Double?>, scale: Double = 1) {
            for item in data {
                let dateStr = DateFormatting.dateString(item.date)
                var entry = byDate[dateStr] ?? HealthMetricEntry(date: dateStr)
                entry[keyPath: path] = item.value * scale
                byDate[dateStr] = entry
            }
        }

        for metric in metricTable {
            merge(quantities[metric.reading.identifier] ?? [], into: metric.field, scale: metric.reading.scale)
        }
        merge(mindful, into: \.mindfulMinutes)

        // Sleep stages — merge total + breakdown
        for stage in sleep.nights {
            let dateStr = DateFormatting.dateString(stage.date)
            var entry = byDate[dateStr] ?? HealthMetricEntry(date: dateStr)
            entry.sleepHours = stage.totalHours
            entry.sleepDeepHours = stage.deepHours
            entry.sleepRemHours = stage.remHours
            entry.sleepCoreHours = stage.coreHours
            entry.sleepStagesRecorded = stage.deepHours != nil || stage.remHours != nil || stage.coreHours != nil
            byDate[dateStr] = entry
        }

        let metrics = byDate.values.map { entry in
            var entry = entry
            entry.recordImportedBloodPressure()
            return entry
        }.sorted { $0.date < $1.date }
        return (
            metrics: metrics,
            vacatedSleep: Dictionary(uniqueKeysWithValues: sleep.vacatedHours.map { (DateFormatting.dateString($0.key), $0.value) }),
            avgSleep: SleepEngine.recentSleep(metrics: metrics, now: now, calendar: calendar)?.averageHours,
            weeklyMinutes: weeklyExerciseMinutes(byDate, through: now)
        )
    }

    /// Commit fetched metrics and the profile values derived from them. Each
    /// history repair is recorded only when the save was not refused and its
    /// window reached every stored day.
    static func saveImport(
        _ newMetrics: [HealthMetricEntry], vacatedSleep: [String: Double] = [:],
        avgSleep: Double?, weeklyMinutes: Int?,
        windowStart: Date, sleepWindowStart: Date? = nil,
        store: DataStore, defaults: UserDefaults, now: Date = Date(), generation: UUID? = nil
    ) async -> Bool? {
        guard !newMetrics.isEmpty || !vacatedSleep.isEmpty || avgSleep != nil || weeklyMinutes != nil else { return false }
        // syncAll supplies the generation from before any asynchronous reads.
        // A direct save of already available samples starts here.
        let expected = if let generation { generation } else { await store.resetGeneration }
        let sleepStart = sleepWindowStart ?? windowStart

        let oldestFetched = earliestMetricDate(newMetrics)
        let oldestFetchedSleep = [
            earliestMetricDate(newMetrics.filter { $0.sleepHours != nil }),
            vacatedSleep.keys.compactMap { DateFormatting.dateFromString($0) }.min(),
        ].compactMap { $0 }.min()

        let outcome = await store.mutate(ifGeneration: expected) { data -> (persist: Bool, result: (changed: Bool, oldestStored: Date?, oldestSleep: Date?)) in
            // Read here: iCloud may have delivered older days during the fetch.
            let oldestStored = earliestMetricDate(data.healthMetrics)
            let oldestSleep = earliestMetricDate(data.healthMetrics.filter { $0.sleepHours != nil })
            let sleepCleared = data.clearSleep(matching: vacatedSleep)
            let metricsChanged = data.upsertHealthMetrics(newMetrics)

            let profileChanged = data.profile.lifestyle.applyHealthImport(
                sleepHours: avgSleep, exerciseMinutes: weeklyMinutes)

            let changed = sleepCleared || metricsChanged || profileChanged
            return (persist: changed, result: (changed, oldestStored, oldestSleep))
        }

        guard let outcome, await store.resetGeneration == expected, !Task.isCancelled else { return nil }
        if outcome.oldestStored.map({ $0 >= windowStart }) ?? true {
            HistoryRepair.partialDays.record(windowStart: windowStart, oldestStored: outcome.oldestStored,
                                             oldestFetched: oldestFetched, defaults: defaults, now: now)
        }
        if outcome.oldestSleep.map({ $0 >= sleepStart }) ?? true {
            HistoryRepair.sleepNights.record(windowStart: sleepStart, oldestStored: outcome.oldestSleep,
                                             oldestFetched: oldestFetchedSleep, defaults: defaults, now: now)
        }
        return outcome.changed
    }
}
#endif
