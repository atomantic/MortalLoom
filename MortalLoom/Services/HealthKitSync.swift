import Foundation
#if os(iOS)
import HealthKit
import os

private let logger = Logger(subsystem: "net.shadowpuppet.MeatSpaceTracker", category: "HealthKitSync")

/// Pulls HealthKit metrics into AppData so they sync to macOS via iCloud.
/// Runs on iOS only since macOS doesn't have direct HealthKit access.
@MainActor
final class HealthKitSync {
    static let shared = HealthKitSync()

    private let hk = HealthKitService.shared

    /// A refused write clears the throttle, even after a recent successful run.
    private(set) var lastSuccessfulSync: Date?
    /// The import currently running, if any; later callers await it instead of starting another.
    private var inFlight: Task<Void, Never>?

    /// Runs body metrics -> weight history -> health metrics, strictly sequentially
    /// (they read-modify-write the same AppData; see #28). Never runs two imports
    /// concurrently: a caller arriving mid-import awaits the running one. With
    /// `throttled`, a recent successful import (< 15 min) makes this a no-op.
    /// Posts `.dataDidSync` once if anything changed.
    func syncAll(throttled: Bool = false, now: @escaping () -> Date = Date.init) async {
        if let running = inFlight {
            await running.value
            return
        }
        if throttled, !HealthKitSyncThrottle.shouldSync(lastSuccess: lastSuccessfulSync, now: now()) { return }
        let task = Task { @MainActor in
            let body = await self.syncBodyMetrics()
            let weight = await self.syncWeightHistory()
            let metrics = await self.syncHealthMetrics()
            self.finishImport(body: body, weight: weight, metrics: metrics, at: now())
        }
        inFlight = task
        await task.value
        inFlight = nil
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
    private func syncBodyMetrics() async -> Bool? {
        guard hk.isAvailable, hk.authorizationRequestCompleted else { return nil }

        // Fetch every HealthKit value FIRST, before touching the store. Each
        // `await hk.…` is a suspension point; doing them up front means the
        // read-modify-write below runs without one, so it can't be clobbered by
        // a concurrent sync's stale snapshot (issue #28).
        let weight = await hk.latestValue(for: .bodyMass, unit: .pound())
        let bodyFat = await hk.latestValue(for: .bodyFatPercentage, unit: .percent())
        let bmi = await hk.latestValue(for: .bodyMassIndex, unit: .count())

        return await DataStore.shared.mutate { data -> (persist: Bool, result: Bool) in
            var changed = false

            if let weight {
                changed = Self.applyLatest(weight.value, on: weight.date, to: &data.bodyEntries,
                                           value: \.weightLbs, source: \.weightFromHealthKit)
            }
            if let bodyFat {
                let updated = Self.applyLatest(bodyFat.value * 100, on: bodyFat.date, to: &data.bodyEntries,
                                               value: \.bodyFatPct, source: \.bodyFatFromHealthKit)
                changed = changed || updated
            }

            // Sync BMI into lifestyle profile if available
            if let result = bmi, data.profile.lifestyle.bmi != result.value {
                data.profile.lifestyle.bmi = result.value
                changed = true
            }

            return (persist: changed, result: changed)
        }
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
    private func syncWeightHistory() async -> Bool? {
        guard hk.isAvailable, hk.authorizationRequestCompleted else { return nil }

        let (from, to) = Self.importWindow(now: Date())

        let weightData = await hk.dailyStats(for: .bodyMass, unit: .pound(), aggregation: .average, from: from, to: to)
        guard !weightData.isEmpty else { return false }

        // Apply atomically — fetch is already done, so the read-modify-write
        // runs in a single actor hop and can't lose a concurrent sync's changes.
        return await DataStore.shared.mutate { data -> (persist: Bool, result: Bool) in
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

    /// The last 30 recorded nights of the ordinary 90-day window, needing three:
    /// a history repair fetches far older nights that must not stand in.
    nonisolated static func averageSleepHours(
        _ nights: [SleepEngine.Night], now: Date, calendar: Calendar = .current
    ) -> Double? {
        let start = importWindow(now: now, calendar: calendar).from
        let recent = nights.filter { $0.date >= start }.suffix(30)
        guard recent.count >= 3 else { return nil }
        return (recent.map(\.totalHours).reduce(0, +) / Double(recent.count) * 10).rounded() / 10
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
    private func syncHealthMetrics() async -> Bool? {
        guard hk.isAvailable, hk.authorizationRequestCompleted else { return nil }

        let earliestStored = Self.earliestMetricDate(await DataStore.shared.getData().healthMetrics)
        func repairStart(_ repair: HistoryRepair) -> Date? {
            earliestStored.flatMap { repair.isNeeded(earliestStored: $0, defaults: .standard) ? $0 : nil }
        }
        let (from, to) = Self.importWindow(now: Date(), repairingFrom: repairStart(.partialDays))
        // Sleep has its own repair, which may reach further back than the rest.
        let sleepFrom = min(from, Self.importWindow(now: to, repairingFrom: repairStart(.sleepNights)).from)

        // Fetch all metric types in parallel
        async let hrvData = hk.dailyStats(for: .heartRateVariabilitySDNN, unit: .secondUnit(with: .milli), aggregation: .average, from: from, to: to)
        async let hrData = hk.dailyStats(for: .heartRate, unit: .count().unitDivided(by: .minute()), aggregation: .average, from: from, to: to)
        async let rhrData = hk.dailyStats(for: .restingHeartRate, unit: .count().unitDivided(by: .minute()), aggregation: .average, from: from, to: to)
        async let stepsData = hk.dailyStats(for: .stepCount, unit: .count(), aggregation: .sum, from: from, to: to)
        async let activeEnergyData = hk.dailyStats(for: .activeEnergyBurned, unit: .kilocalorie(), aggregation: .sum, from: from, to: to)
        async let exerciseData = hk.dailyStats(for: .appleExerciseTime, unit: .minute(), aggregation: .sum, from: from, to: to)
        async let flightsData = hk.dailyStats(for: .flightsClimbed, unit: .count(), aggregation: .sum, from: from, to: to)
        async let vo2Data = hk.dailyStats(for: .vo2Max, unit: HKUnit(from: "mL/min*kg"), aggregation: .average, from: from, to: to)
        async let spo2Data = hk.dailyStats(for: .oxygenSaturation, unit: .percent(), aggregation: .average, from: from, to: to)
        async let respData = hk.dailyStats(for: .respiratoryRate, unit: .count().unitDivided(by: .minute()), aggregation: .average, from: from, to: to)
        async let sleepStageData = hk.dailySleepStages(from: sleepFrom, to: to)

        // Cardio recovery, gait, activity, environment
        async let cardioRecoveryData = hk.dailyStats(for: .heartRateRecoveryOneMinute, unit: .count().unitDivided(by: .minute()), aggregation: .average, from: from, to: to)
        async let walkingSpeedData = hk.dailyStats(for: .walkingSpeed, unit: HKUnit.meter().unitDivided(by: .second()), aggregation: .average, from: from, to: to)
        async let walkingDistanceData = hk.dailyStats(for: .distanceWalkingRunning, unit: .meterUnit(with: .kilo), aggregation: .sum, from: from, to: to)
        async let walkingAsymmetryData = hk.dailyStats(for: .walkingAsymmetryPercentage, unit: .percent(), aggregation: .average, from: from, to: to)
        async let walkingDoubleSupportData = hk.dailyStats(for: .walkingDoubleSupportPercentage, unit: .percent(), aggregation: .average, from: from, to: to)
        async let stairUpData = hk.dailyStats(for: .stairAscentSpeed, unit: HKUnit.meter().unitDivided(by: .second()), aggregation: .average, from: from, to: to)
        async let stairDownData = hk.dailyStats(for: .stairDescentSpeed, unit: HKUnit.meter().unitDivided(by: .second()), aggregation: .average, from: from, to: to)
        async let walkingHRData = hk.dailyStats(for: .walkingHeartRateAverage, unit: .count().unitDivided(by: .minute()), aggregation: .average, from: from, to: to)
        async let standData = hk.dailyStats(for: .appleStandTime, unit: .minute(), aggregation: .sum, from: from, to: to)
        async let basalEnergyData = hk.dailyStats(for: .basalEnergyBurned, unit: .kilocalorie(), aggregation: .sum, from: from, to: to)
        async let daylightData = hk.dailyStats(for: .timeInDaylight, unit: .minute(), aggregation: .sum, from: from, to: to)

        // Previously requested but not synced
        async let cyclingData = hk.dailyStats(for: .distanceCycling, unit: .meterUnit(with: .kilo), aggregation: .sum, from: from, to: to)
        async let stepLengthData = hk.dailyStats(for: .walkingStepLength, unit: .meter(), aggregation: .average, from: from, to: to)
        async let leanMassData = hk.dailyStats(for: .leanBodyMass, unit: .pound(), aggregation: .average, from: from, to: to)
        async let envAudioData = hk.dailyStats(for: .environmentalAudioExposure, unit: .decibelAWeightedSoundPressureLevel(), aggregation: .average, from: from, to: to)
        async let headphoneAudioData = hk.dailyStats(for: .headphoneAudioExposure, unit: .decibelAWeightedSoundPressureLevel(), aggregation: .average, from: from, to: to)

        // New longevity-relevant types
        async let bpSystolicData = hk.dailyStats(for: .bloodPressureSystolic, unit: .millimeterOfMercury(), aggregation: .average, from: from, to: to)
        async let bpDiastolicData = hk.dailyStats(for: .bloodPressureDiastolic, unit: .millimeterOfMercury(), aggregation: .average, from: from, to: to)
        async let glucoseData = hk.dailyStats(for: .bloodGlucose, unit: HKUnit.gramUnit(with: .milli).unitDivided(by: .literUnit(with: .deci)), aggregation: .average, from: from, to: to)
        async let bodyTempData = hk.dailyStats(for: .bodyTemperature, unit: .degreeFahrenheit(), aggregation: .average, from: from, to: to)
        async let wristTempData = hk.dailyStats(for: .appleSleepingWristTemperature, unit: .degreeCelsius(), aggregation: .average, from: from, to: to)
        async let hkAlcoholData = hk.dailyStats(for: .numberOfAlcoholicBeverages, unit: .count(), aggregation: .sum, from: from, to: to)
        async let steadinessData = hk.dailyStats(for: .appleWalkingSteadiness, unit: .percent(), aggregation: .average, from: from, to: to)
        async let physicalEffortData = hk.dailyStats(for: .physicalEffort, unit: HKUnit.kilocalorie().unitDivided(by: HKUnit.gramUnit(with: .kilo).unitMultiplied(by: .hour())), aggregation: .average, from: from, to: to)
        async let mindfulData = hk.dailyMindfulMinutes(from: from, to: to)
        async let breathingDisturbanceData: [(date: Date, value: Double)] = {
            if #available(iOS 18.0, *) {
                // Native unit is the dimensionless HKUnit.count() — the raw
                // per-sample value already represents events per hour. The
                // earlier .count()/.hour() form added a time dimension and
                // raised an NSException inside HKQuantity.doubleValue(for:).
                return await hk.dailyStats(for: .appleSleepingBreathingDisturbances, unit: .count(), aggregation: .average, from: from, to: to)
            }
            return []
        }()

        // Collect all results
        let hrv = await hrvData
        let hr = await hrData
        let rhr = await rhrData
        let steps = await stepsData
        let energy = await activeEnergyData
        let exercise = await exerciseData
        let flights = await flightsData
        let vo2 = await vo2Data
        let spo2 = await spo2Data
        let resp = await respData
        let sleep = await sleepStageData

        let cardioRecovery = await cardioRecoveryData
        let walkSpeed = await walkingSpeedData
        let walkDist = await walkingDistanceData
        let walkAsym = await walkingAsymmetryData
        let walkDS = await walkingDoubleSupportData
        let stairUp = await stairUpData
        let stairDown = await stairDownData
        let walkHR = await walkingHRData
        let stand = await standData
        let basalE = await basalEnergyData
        let daylight = await daylightData

        // Previously requested but not synced
        let cycling = await cyclingData
        let stepLength = await stepLengthData
        let leanMass = await leanMassData
        let envAudio = await envAudioData
        let headphoneAudio = await headphoneAudioData

        // New longevity types
        let bpSystolic = await bpSystolicData
        let bpDiastolic = await bpDiastolicData
        let glucose = await glucoseData
        let bodyTemp = await bodyTempData
        let wristTemp = await wristTempData
        let hkAlcohol = await hkAlcoholData
        let steadiness = await steadinessData
        let physicalEffort = await physicalEffortData
        let mindful = await mindfulData
        let breathingDisturbances = await breathingDisturbanceData

        // Build a date-keyed dictionary of all metrics
        var byDate: [String: HealthMetricEntry] = [:]

        func merge(_ data: [(date: Date, value: Double)], into path: WritableKeyPath<HealthMetricEntry, Double?>, transform: ((Double) -> Double)? = nil) {
            for item in data {
                let dateStr = DateFormatting.dateString(item.date)
                var entry = byDate[dateStr] ?? HealthMetricEntry(date: dateStr)
                entry[keyPath: path] = transform?(item.value) ?? item.value
                byDate[dateStr] = entry
            }
        }

        merge(hrv, into: \.hrv)
        merge(hr, into: \.heartRate)
        merge(rhr, into: \.restingHeartRate)
        merge(steps, into: \.steps)
        merge(energy, into: \.activeEnergy)
        merge(exercise, into: \.exerciseMinutes)
        merge(flights, into: \.flightsClimbed)
        merge(vo2, into: \.vo2Max)
        merge(resp, into: \.respiratoryRate)

        // Sleep stages — merge total + breakdown
        for stage in sleep.nights {
            let dateStr = DateFormatting.dateString(stage.date)
            var entry = byDate[dateStr] ?? HealthMetricEntry(date: dateStr)
            entry.sleepHours = stage.totalHours
            entry.sleepDeepHours = stage.deepHours
            entry.sleepRemHours = stage.remHours
            entry.sleepCoreHours = stage.coreHours
            byDate[dateStr] = entry
        }

        // Cardio recovery, gait, activity, environment
        merge(cardioRecovery, into: \.cardioRecovery)
        merge(walkSpeed, into: \.walkingSpeed)
        merge(walkDist, into: \.walkingDistance)
        merge(stairUp, into: \.stairSpeedUp)
        merge(stairDown, into: \.stairSpeedDown)
        merge(walkHR, into: \.walkingHRAverage)
        merge(stand, into: \.standMinutes)
        merge(basalE, into: \.basalEnergy)
        merge(daylight, into: \.daylightMinutes)

        // Previously requested but not synced
        merge(cycling, into: \.distanceCycling)
        merge(stepLength, into: \.walkingStepLength)
        merge(leanMass, into: \.leanBodyMass)
        merge(envAudio, into: \.environmentalAudioExposure)
        merge(headphoneAudio, into: \.headphoneAudioExposure)

        // New longevity types
        merge(bpSystolic, into: \.bloodPressureSystolic)
        merge(bpDiastolic, into: \.bloodPressureDiastolic)
        merge(glucose, into: \.bloodGlucose)
        merge(bodyTemp, into: \.bodyTemperature)
        merge(wristTemp, into: \.wristTemperature)
        merge(hkAlcohol, into: \.hkAlcoholicBeverages)
        merge(physicalEffort, into: \.physicalEffort)
        merge(mindful, into: \.mindfulMinutes)
        merge(breathingDisturbances, into: \.breathingDisturbances)

        // HealthKit returns these as 0-1 fractions; convert to 0-100 percentages
        let toPercent: (Double) -> Double = { $0 * 100 }
        merge(walkAsym, into: \.walkingAsymmetry, transform: toPercent)
        merge(walkDS, into: \.walkingDoubleSupport, transform: toPercent)
        merge(spo2, into: \.oxygenSaturation, transform: toPercent)
        merge(steadiness, into: \.walkingSteadiness, transform: toPercent)

        // Derive the lifestyle-profile patches from the already-fetched data so
        // the metric upsert AND both profile patches can be applied in ONE
        // atomic read-modify-write. Previously the upsert and each patch did
        // their own getData()→mutate→save round trips across separate actor
        // hops, any of which could interleave with the body sync or an iCloud
        // reload and lose changes (issue #28).

        let newMetrics = byDate.values.sorted { $0.date < $1.date }

        // Sync 30-day average sleep hours into lifestyle profile (HealthKit as source of truth)
        let avgSleep = Self.averageSleepHours(sleep.nights, now: to)

        let weeklyMinutes = Self.weeklyExerciseMinutes(byDate, through: to)

        let vacatedSleep = Dictionary(uniqueKeysWithValues: sleep.vacatedHours.map { (DateFormatting.dateString($0.key), $0.value) })

        return await Self.saveImport(newMetrics, vacatedSleep: vacatedSleep,
                                     avgSleep: avgSleep, weeklyMinutes: weeklyMinutes,
                                     windowStart: from, sleepWindowStart: sleepFrom,
                                     store: .shared, defaults: .standard)
    }

    /// Commit fetched metrics and the profile values derived from them. Each
    /// history repair is recorded only when the save was not refused and its
    /// window reached every stored day.
    static func saveImport(
        _ newMetrics: [HealthMetricEntry], vacatedSleep: [String: Double] = [:],
        avgSleep: Double?, weeklyMinutes: Int?,
        windowStart: Date, sleepWindowStart: Date? = nil,
        store: DataStore, defaults: UserDefaults, now: Date = Date()
    ) async -> Bool? {
        guard !newMetrics.isEmpty || !vacatedSleep.isEmpty || avgSleep != nil || weeklyMinutes != nil else { return false }
        let sleepStart = sleepWindowStart ?? windowStart

        let oldestFetched = earliestMetricDate(newMetrics)
        let oldestFetchedSleep = [
            earliestMetricDate(newMetrics.filter { $0.sleepHours != nil }),
            vacatedSleep.keys.compactMap { DateFormatting.dateFromString($0) }.min(),
        ].compactMap { $0 }.min()

        let outcome = await store.mutate { data -> (persist: Bool, result: (changed: Bool, oldestStored: Date?, oldestSleep: Date?)) in
            // Read here: iCloud may have delivered older days during the fetch.
            let oldestStored = earliestMetricDate(data.healthMetrics)
            let oldestSleep = earliestMetricDate(data.healthMetrics.filter { $0.sleepHours != nil })
            let sleepCleared = data.clearSleep(matching: vacatedSleep)
            let metricsChanged = data.upsertHealthMetrics(newMetrics)

            var profileChanged = false
            if let avgSleep, abs(data.profile.lifestyle.sleepHoursPerNight - avgSleep) >= 0.05 {
                data.profile.lifestyle.sleepHoursPerNight = avgSleep
                profileChanged = true
            }
            if let weeklyMinutes, data.profile.lifestyle.exerciseMinutesPerWeek != weeklyMinutes {
                data.profile.lifestyle.exerciseMinutesPerWeek = weeklyMinutes
                profileChanged = true
            }

            let changed = sleepCleared || metricsChanged || profileChanged
            return (persist: changed, result: (changed, oldestStored, oldestSleep))
        }

        guard let outcome else { return nil }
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
