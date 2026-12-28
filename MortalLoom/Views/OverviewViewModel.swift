import SwiftUI
import os

/// Owns the Overview screen's data loading and the multi-engine orchestration
/// that derives every cached value the view renders. Extracted from
/// `OverviewView` (issue #23) so the view is pure presentation and the
/// application-layer coordination — DeathClock / Sleep / Recommendation /
/// Stagnation / Goal engines plus the async genome scan and the local
/// notification reconcile — lives in one place the view simply binds to.
///
/// Declared `@MainActor @Observable final class` to match the project's
/// service-object pattern (`AppearanceManager`, `HealthKitService`,
/// `ICloudMonitor`) — the "no classes" convention is for the data/engine
/// layer; observable coordinators are the established exception.
///
/// This is the *structural* extraction only. Threading/perf of these engine
/// calls (they still run synchronously on the main actor) is tracked
/// separately in the perf issue (#31) — moving them here doesn't change when
/// or on which thread they run.
@MainActor
@Observable
final class OverviewViewModel {
    /// A point on one of the lifetime health trajectories. `id` is precomputed
    /// (year, offset for the LEV series) so `Chart`/`ForEach` don't hash on the
    /// fly in the render path.
    struct TrajectoryPoint: Identifiable {
        let year: Int
        let health: Double
        let series: TrajectorySeries
        let id: Int
    }

    enum TrajectorySeries: String { case normal = "Expected", lev = "LEV" }

    // Loaded application data.
    private(set) var data: AppData = .empty

    // Death-clock / LEV results.
    private(set) var deathClock: DeathClockEngine.DeathClockResult?
    private(set) var levDeathClock: DeathClockEngine.DeathClockResult?
    private(set) var lev: DeathClockEngine.LEVResult?
    private(set) var countdownMode: CountdownMode = .standard

    // Date strings, refreshed on each recalculate so a day boundary crossed
    // while the app was backgrounded is reflected on the next data load.
    private(set) var todayStr: String = DateFormatting.todayString()
    private(set) var weekAgoStr: String = SubstanceEngine.window(days: 7).lowerBound

    // Pre-sorted arrays to avoid sorting in the render path.
    private(set) var sortedBloodTests: [BloodTest] = []
    private(set) var sortedEpigeneticTests: [EpigeneticTest] = []
    private(set) var sortedEyeExams: [EyeExam] = []

    // Cached derived values — recomputed in recalculate(), not on every render.
    private(set) var cachedAlcoholRisk: AlcoholRisk = .low
    private(set) var cachedHealthScore: Double = 0
    private(set) var cachedNormalPoints: [TrajectoryPoint] = []
    private(set) var cachedLevPoints: [TrajectoryPoint] = []
    private(set) var cachedRecommendations: [RecommendationEngine.Recommendation] = []
    /// Top genome priorities used to seed DNA-derived recommendations alongside
    /// the lifestyle ones. Computed lazily off the main thread by parsing the
    /// persisted genome file and re-running the curated marker scan + ClinVar
    /// match. Empty until that work finishes — `recalculate()` re-runs the
    /// recommendation engine once it lands.
    private(set) var cachedGenomePriorities: [PriorityFinding] = []
    private(set) var cachedSleepImpact: Double = 0
    /// Keep the saved profile intact while using the same recent sleep as Lifestyle.
    private var effectiveLifestyle: LifestyleData = .default
    private(set) var cachedStagnationSignals: [StagnationSignal] = []
    private(set) var cachedReflectionStreak: Int = 0
    private(set) var cachedApexAlignment: Double?

    private struct GenomeScanCacheKey: Equatable {
        let record: GenomeScanRecord
        let clinvarSyncedAt: String?
    }

    /// Cached raw scan output, keyed by `lastScannedAt` and `lastClinVarSyncedAt`,
    /// so heavy genome-file parsing and ClinVar indexing only run when the
    /// underlying scan record or ClinVar index actually changes. Ranking runs
    /// cheaply in-memory on every `recalculate()` with the latest action states,
    /// lifestyle, and biological-sex filter.
    private var cachedScanSummary: GenomeScanSummary?
    private var cachedClinVarHits: [ClinVarHit] = []
    private var lastScannedAt: Date?
    private var lastImportID: UUID?

    private func hasCachedScan(for record: GenomeScanRecord) -> Bool {
        lastScannedAt == record.scannedAt && lastImportID == record.importID
    }
    /// Notification reconciliation generation captured when `data` was fetched,
    /// so recalculations on pre-reset or pre-account-switch data cannot re-add
    /// stale stagnation alerts after cleanup advances the generation.
    private var dataGeneration: UInt64 = 0
    private var lastClinVarSyncedAt: String?
    private var inFlightGenomeScanKey: GenomeScanCacheKey?
    private var genomeLoadTask: Task<Void, Never>?
    private var genomeLoadGeneration: UInt64 = 0
    private var genomeProbeGeneration: UInt64 = 0

    typealias GenomeScanResult = (
        summary: GenomeScanSummary,
        clinvarHits: [ClinVarHit],
        clinvarSyncedAt: String?
    )
    typealias ClinVarStatusLoader = @Sendable () async -> String?
    typealias GenomeScanLoader = @Sendable (GenomeScanRecord, GenomeScanSummary?, String?) async -> GenomeScanResult?
    typealias StagnationAlertReconciler = @Sendable ([StagnationSignal], UInt64) async -> Void
    typealias ScanRecordSaver = @Sendable (GenomeScanRecord, Int?, GenomeScanRecord) async -> Bool

    private let loadClinVarSyncedAt: ClinVarStatusLoader
    private let runGenomeScan: GenomeScanLoader
    private let reconcileStagnationAlerts: StagnationAlertReconciler
    private let saveScanRecord: ScanRecordSaver

    init(
        loadClinVarSyncedAt: @escaping ClinVarStatusLoader = OverviewViewModel.defaultLoadClinVarSyncedAt,
        runGenomeScan: @escaping GenomeScanLoader = OverviewViewModel.defaultRunGenomeScan,
        reconcileStagnationAlerts: @escaping StagnationAlertReconciler = OverviewViewModel.defaultReconcileStagnationAlerts,
        saveScanRecord: @escaping ScanRecordSaver = OverviewViewModel.defaultSaveScanRecord
    ) {
        self.loadClinVarSyncedAt = loadClinVarSyncedAt
        self.runGenomeScan = runGenomeScan
        self.reconcileStagnationAlerts = reconcileStagnationAlerts
        self.saveScanRecord = saveScanRecord
    }

    private static let defaultReconcileStagnationAlerts: StagnationAlertReconciler = { signals, generation in
        await NotificationService.shared.reconcileStagnationAlerts(signals, generation: generation)
    }

    private static let defaultLoadClinVarSyncedAt: ClinVarStatusLoader = {
        await Task.detached(priority: .utility) {
            ClinVarService.getStatus().syncedAt
        }.value
    }

    private static let genomeScanCache = GenomeScanCache()

    private static let defaultSaveScanRecord: ScanRecordSaver = { record, removedAt, previous in
        await DataStore.shared.saveGenomeScanRecord(record, removalMarker: removedAt, replacing: previous)
    }

    private static let defaultRunGenomeScan: GenomeScanLoader = { record, existingSummary, clinvarSyncedAt in
        guard let initial = await DataStore.shared.genomeScanStamp(for: record.scannedAt),
              initial.importID == record.importID else { return nil }
        let result = await genomeScanCache.result(
            clinvarSyncedAt: clinvarSyncedAt,
            stamp: { await DataStore.shared.genomeScanStamp(for: record.scannedAt) },
            scan: { await scanGenomeFile(existingSummary, clinvarSyncedAt) }
        )
        guard await DataStore.shared.genomeScanStamp(for: record.scannedAt) == initial else { return nil }
        return result
    }

    private static let scanGenomeFile: @Sendable (GenomeScanSummary?, String?) async -> GenomeScanResult? = { existingSummary, currentClinVarSyncedAt in
        guard let rawContent = await DataStore.shared.loadGenomeFile() else { return nil }
        guard !Task.isCancelled else { return nil }

        let worker = Task.detached(priority: .utility) { () -> GenomeScanResult? in
            let parsed = GenomeParser.parse(rawContent)
            guard !parsed.variants.isEmpty, !Task.isCancelled else { return nil }
            let summary = existingSummary ?? GenomeEngine.fullScan(
                variants: parsed.variants,
                markers: GenomeEngine.allCuratedMarkers
            )
            guard !Task.isCancelled else { return nil }
            let clinvarHits: [ClinVarHit]
            let committedClinVarSyncedAt: String?
            if let expectedSyncedAt = currentClinVarSyncedAt {
                if let index = ClinVarService.loadIndex() {
                    clinvarHits = GenomeEngine.scanClinVar(variants: parsed.variants, index: index)
                    committedClinVarSyncedAt = expectedSyncedAt
                } else {
                    // Index temporarily unavailable — cache the curated summary,
                    // but leave lastClinVarSyncedAt unset so the next refresh retries.
                    clinvarHits = []
                    committedClinVarSyncedAt = nil
                }
            } else {
                clinvarHits = []
                committedClinVarSyncedAt = nil
            }
            guard !Task.isCancelled else { return nil }
            return (summary, clinvarHits, committedClinVarSyncedAt)
        }

        return await withTaskCancellationHandler {
            await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    // MARK: - Derived convenience

    var apexGoal: Goal? { data.goals.activeApex }
    var activeGoalCount: Int { data.goals.activeCount }

    /// The death-clock result the UI should currently surface — the LEV
    /// variant when the user has switched the countdown to LEV mode, otherwise
    /// the standard estimate.
    var activeDC: DeathClockEngine.DeathClockResult? {
        if countdownMode == .lev, let levDC = levDeathClock { return levDC }
        return deathClock
    }

    // MARK: - Data Loading

    /// Loads the latest app data, refreshes the pre-sorted arrays, and re-runs
    /// the engine orchestration. The single entry point the view's `.task` and
    /// sync/profile-change handlers call.
    func load() async {
        let generation = NotificationService.shared.currentReconciliationGeneration
        let loaded = await DataStore.shared.getData()
        apply(data: loaded, generation: generation)
    }

    func apply(
        data loaded: AppData,
        generation: UInt64 = NotificationService.shared.currentReconciliationGeneration
    ) {
        data = loaded
        dataGeneration = generation
        sortedBloodTests = loaded.bloodTests.sorted(by: { $0.date > $1.date })
        sortedEpigeneticTests = loaded.epigeneticTests.sorted(by: { $0.date > $1.date })
        sortedEyeExams = loaded.eyeExams.sorted(by: { $0.date > $1.date })
        recalculate()
    }

    private func recalculate() {
        todayStr = DateFormatting.todayString()
        weekAgoStr = SubstanceEngine.window(days: 7).lowerBound

        // Only the longevity clock needs a birth date; goals, habits, genome
        // and notifications are refreshed either way.
        let birthDate = data.profile.birthDate
        countdownMode = data.profile.countdownMode
        let estimate = DeathClockEngine.estimate(from: data)
        effectiveLifestyle = estimate.lifestyle
        deathClock = estimate.clock
        cachedAlcoholRisk = DeathClockEngine.alcoholRisk(drinks: data.alcoholDrinks, sex: data.profile.biologicalSex)
        if let record = data.genomeScanRecord {
            if let summary = cachedScanSummary, hasCachedScan(for: record) {
                cachedGenomePriorities = Self.rankGenomePriorities(
                    summary: summary,
                    clinvarHits: cachedClinVarHits,
                    biologicalSex: data.profile.biologicalSex,
                    actionStates: data.genomeActionStates,
                    lifestyle: effectiveLifestyle
                )
            } else if !hasCachedScan(for: record) {
                if inFlightGenomeScanKey?.record != record {
                    cancelInFlightGenomeLoad()
                }
                cachedScanSummary = nil
                cachedClinVarHits = []
                cachedGenomePriorities = []
            }
        } else {
            genomeProbeGeneration &+= 1
            cancelInFlightGenomeLoad()
            cachedScanSummary = nil
            cachedClinVarHits = []
            cachedGenomePriorities = []
            lastScannedAt = nil
            lastImportID = nil
            lastClinVarSyncedAt = nil
            // Deleted or reset: don't keep the old findings in memory.
            Self.genomeScanCache.clear()
        }
        replayLifestyleRecs()
        if data.genomeScanRecord != nil {
            Task { await loadGenomeInputsIfNeeded() }
        }
        let now = Date()
        cachedStagnationSignals = StagnationEngine.signals(
            goals: data.goals,
            habits: data.habits,
            deathDate: deathClock?.deathDate,
            healthyCognitiveDate: GoalEngine.cognitiveDeadline(from: deathClock),
            scheduledGoalIds: TimeAllocationLoader.upcomingScheduledGoalIds(goals: data.goals, now: now),
            now: now
        )
        cachedReflectionStreak = apexGoal.map { GoalEngine.dailyReflectionStreak(for: $0) } ?? 0
        cachedApexAlignment = apexGoal.flatMap {
            GoalEngine.alignmentScore(for: $0, in: data.goals, habits: data.habits)
        }
        // Reconcile local notifications against the latest signals so the
        // user isn't nagged about stagnation that no longer exists.
        let signalsSnapshot = cachedStagnationSignals
        let generation = dataGeneration
        let reconcile = reconcileStagnationAlerts
        Task { @MainActor in
            await reconcile(signalsSnapshot, generation)
        }
        if let birthDate, let dc = deathClock {
            cachedSleepImpact = SleepEngine.enhancedLongevityImpact(
                averageHours: effectiveLifestyle.sleepHoursPerNight,
                stageBreakdown: estimate.stages
            )
            levDeathClock = DeathClockEngine.calculateLEVResult(standardResult: dc, birthDateStr: birthDate, levTargetAge: data.profile.levTargetAge)
            lev = DeathClockEngine.calculateLEV(
                birthDateStr: birthDate,
                lifeExpectancy: dc.lifeExpectancy.total
            )
            recomputeChartData(dc)
        } else {
            levDeathClock = nil
            lev = nil
            cachedSleepImpact = 0
            cachedHealthScore = 0
            cachedNormalPoints = []
            cachedLevPoints = []
        }
    }

    private func recomputeChartData(_ dc: DeathClockEngine.DeathClockResult) {
        let currentYear = Calendar.current.component(.year, from: Date())
        let birthYear = currentYear - dc.ageYears
        let deathYear = birthYear + Int(dc.lifeExpectancy.total)
        let levYear = DeathClockEngine.Constants.levTargetYear
        let levDeathYear = birthYear + Int(data.profile.levTargetAge)

        cachedHealthScore = DeathClockEngine.healthScore(
            lifestyle: effectiveLifestyle,
            ageYears: dc.ageYears,
            latestEpigeneticTest: sortedEpigeneticTests.first,
            alcoholRisk: cachedAlcoholRisk,
            healthMetrics: data.healthMetrics
        )

        cachedNormalPoints = normalTrajectory(currentYear: currentYear, deathYear: deathYear, currentHealth: cachedHealthScore)
        cachedLevPoints = levTrajectory(currentYear: currentYear, levYear: levYear, levDeathYear: levDeathYear, currentHealth: cachedHealthScore, normalPoints: cachedNormalPoints)
    }

    /// Pure priority ranking with biological-sex filtering matching
    /// `GenomeViewModel.recomputePriorities()`.
    static func rankGenomePriorities(
        summary: GenomeScanSummary,
        clinvarHits: [ClinVarHit],
        biologicalSex: BiologicalSex?,
        actionStates: [String: GenomeActionState],
        lifestyle: LifestyleData
    ) -> [PriorityFinding] {
        let (filteredSummary, filteredClinvar) = SexFilter(biologicalSex: biologicalSex)
            .filter(summary: summary, clinvarHits: clinvarHits)
        return GenomePriorityEngine.rank(
            summary: filteredSummary,
            clinvarHits: filteredClinvar,
            library: GenomeActionLibrary.all,
            states: actionStates,
            lifestyle: lifestyle
        )
    }

    /// Commit parsed genome scan output into the cache and re-rank priorities
    /// + recommendations against the latest `data`.
    func applyGenomeScan(
        summary: GenomeScanSummary,
        clinvarHits: [ClinVarHit],
        scannedAt: Date,
        clinvarSyncedAt: String?
    ) {
        cachedScanSummary = summary
        cachedClinVarHits = clinvarHits
        lastScannedAt = scannedAt
        lastImportID = data.genomeScanRecord?.importID
        lastClinVarSyncedAt = clinvarSyncedAt
        recomputeGenomeRecommendations()
    }

    private func cancelInFlightGenomeLoad() {
        genomeLoadGeneration &+= 1
        genomeLoadTask?.cancel()
        genomeLoadTask = nil
        inFlightGenomeScanKey = nil
    }

    func waitForInFlightGenomeLoad() async {
        await genomeLoadTask?.value
    }

    /// Immediately invalidates cached ClinVar hits and cancels any scan started
    /// against the previous ClinVar index when ClinVar is synced or removed.
    func handleClinVarIndexChanged() {
        cancelInFlightGenomeLoad()
        if !cachedClinVarHits.isEmpty || lastClinVarSyncedAt != nil {
            cachedClinVarHits = []
            lastClinVarSyncedAt = nil
            recomputeGenomeRecommendations()
        }
        Task { @MainActor [weak self] in
            await self?.loadGenomeInputsIfNeeded()
        }
    }

    /// Refresh the cached raw genome scan summary and ClinVar hits when the
    /// persisted genome scan record or on-disk ClinVar index has changed.
    /// Heavy parsing/indexing runs off the main actor; once landed, priorities
    /// are re-ranked against the latest action states, lifestyle, and
    /// biological sex.
    func loadGenomeInputsIfNeeded() async {
        guard let record = data.genomeScanRecord else { return }

        genomeProbeGeneration &+= 1
        let probeGeneration = genomeProbeGeneration

        let currentClinVarSyncedAt = await loadClinVarSyncedAt()

        // Discard superseded status probes so an older probe resuming late
        // cannot cancel or override a newer refresh's scan.
        guard probeGeneration == genomeProbeGeneration,
              data.genomeScanRecord == record else { return }

        let cacheKey = GenomeScanCacheKey(record: record, clinvarSyncedAt: currentClinVarSyncedAt)

        // If an in-flight scan was started for a different input key (e.g. a
        // ClinVar index that has since been deleted or re-synced), invalidate
        // it even if our committed cache already matches `cacheKey`, so the
        // superseded scan cannot commit stale hits.
        if let inFlightKey = inFlightGenomeScanKey, inFlightKey != cacheKey {
            cancelInFlightGenomeLoad()
        }

        let needsFullScan = cachedScanSummary == nil || !hasCachedScan(for: record)
        let needsClinVarScan = lastClinVarSyncedAt != currentClinVarSyncedAt
        guard needsFullScan || needsClinVarScan else { return }

        // Drop superseded ClinVar hits and invalidate the cached ClinVar version
        // immediately when the index version changes so stale recommendations
        // don't linger if the genome file is unreadable, and reverting to the
        // previous version still triggers a fresh scan.
        if needsClinVarScan && !cachedClinVarHits.isEmpty {
            cachedClinVarHits = []
            lastClinVarSyncedAt = nil
            recomputeGenomeRecommendations()
        }

        if inFlightGenomeScanKey == cacheKey { return }

        cancelInFlightGenomeLoad()
        inFlightGenomeScanKey = cacheKey
        let generation = genomeLoadGeneration

        let existingSummary = needsFullScan ? nil : cachedScanSummary
        let removalMarker = data.genomeDataRemovedAt
        let scanRunner = runGenomeScan
        let loadTask = Task<Void, Never> { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.genomeLoadGeneration == generation {
                    self.inFlightGenomeScanKey = nil
                    self.genomeLoadTask = nil
                }
            }

            // ClinVar was deleted while we already have the curated scan summary:
            // clear ClinVar hits without re-reading the genome file.
            if let existingSummary, currentClinVarSyncedAt == nil {
                guard !Task.isCancelled,
                      self.genomeLoadGeneration == generation,
                      self.data.genomeScanRecord == record else { return }
                self.applyGenomeScan(
                    summary: existingSummary,
                    clinvarHits: [],
                    scannedAt: record.scannedAt,
                    clinvarSyncedAt: nil
                )
                return
            }

            let result = await scanRunner(record, existingSummary, currentClinVarSyncedAt)

            guard !Task.isCancelled,
                  self.genomeLoadGeneration == generation,
                  let result,
                  self.data.genomeScanRecord == record else { return }

            self.applyGenomeScan(
                summary: result.summary,
                clinvarHits: result.clinvarHits,
                scannedAt: record.scannedAt,
                clinvarSyncedAt: result.clinvarSyncedAt
            )
            if (record.rulesRevision ?? 0) < GenomeScanRecord.currentRulesRevision {
                await self.replaceOutdatedScanRecord(record, with: result.summary, removalMarker: removalMarker)
            }
        }
        genomeLoadTask = loadTask
    }

    /// Redo the saved counts, which the longevity estimate reads, after the
    /// marker rules changed. Without this they stay until the Genome tab opens.
    private func replaceOutdatedScanRecord(
        _ outdated: GenomeScanRecord,
        with summary: GenomeScanSummary,
        removalMarker: Int?
    ) async {
        var fresh = GenomeScanRecord.from(summary)
        // Keep the scan's time so a recount never outranks a newer scan in a merge.
        fresh.scannedAt = outdated.scannedAt
        fresh.importID = outdated.importID
        guard await saveScanRecord(fresh, removalMarker, outdated),
              data.genomeDataRemovedAt == removalMarker,
              data.genomeScanRecord == outdated else { return }
        data.genomeScanRecord = fresh
        recalculate()
    }

    /// Re-rank cached scan inputs against the latest action states, lifestyle,
    /// and biological sex, then replay `RecommendationEngine.generate`.
    private func recomputeGenomeRecommendations() {
        guard let summary = cachedScanSummary else {
            cachedGenomePriorities = []
            replayLifestyleRecs()
            return
        }
        cachedGenomePriorities = Self.rankGenomePriorities(
            summary: summary,
            clinvarHits: cachedClinVarHits,
            biologicalSex: data.profile.biologicalSex,
            actionStates: data.genomeActionStates,
            lifestyle: effectiveLifestyle
        )
        replayLifestyleRecs()
    }

    /// Re-run `RecommendationEngine.generate` after the genome priorities
    /// change so the DNA-derived recommendations land in the same list as the
    /// lifestyle ones (and resort by years gained).
    private func replayLifestyleRecs() {
        cachedRecommendations = RecommendationEngine.generate(
            lifestyle: effectiveLifestyle,
            alcoholRisk: cachedAlcoholRisk,
            hasGenomeData: data.genomeScanRecord != nil,
            hasEpigeneticData: !data.epigeneticTests.isEmpty,
            hasBloodTests: !data.bloodTests.isEmpty,
            genomePriorities: cachedGenomePriorities
        )
    }

    // MARK: - Trajectory math

    /// Now → LE: flat/improving for ~10 years, gentle decline mid-life, steeper only in final 5 years
    private func normalTrajectory(currentYear: Int, deathYear: Int, currentHealth: Double) -> [TrajectoryPoint] {
        var points: [TrajectoryPoint] = []
        // Three phases: improvement (10yr), slow decline, steep final (5yr)
        let improvementEndYear = currentYear + 10
        let steepDeclineYear = deathYear - 5
        let peakHealth = min(95, currentHealth + 5) // slight improvement from active health work
        // Health at start of steep decline — gradual loss over the middle years
        let atSteepStart = peakHealth * 0.55

        for year in stride(from: currentYear, through: deathYear, by: 1) {
            let health: Double
            if year <= improvementEndYear {
                // Flat to slightly improving — active health optimization
                let t = Double(year - currentYear) / Double(max(1, improvementEndYear - currentYear))
                health = currentHealth + (peakHealth - currentHealth) * t
            } else if year <= steepDeclineYear {
                // Gradual age-related decline
                let t = Double(year - improvementEndYear) / Double(max(1, steepDeclineYear - improvementEndYear))
                health = peakHealth + (atSteepStart - peakHealth) * t
            } else {
                // Steep final decline
                let t = Double(year - steepDeclineYear) / Double(max(1, deathYear - steepDeclineYear))
                health = atSteepStart * (1.0 - t * t)
            }
            points.append(TrajectoryPoint(year: year, health: max(0, health), series: .normal, id: year))
        }
        return points
    }

    /// Same as normal until LEV year, then therapies maintain/improve health far longer
    private func levTrajectory(currentYear: Int, levYear: Int, levDeathYear: Int, currentHealth: Double, normalPoints: [TrajectoryPoint]) -> [TrajectoryPoint] {
        var points: [TrajectoryPoint] = []
        // Find health at LEV year from normal trajectory
        let healthAtLEV = normalPoints.first(where: { $0.year == levYear })?.health ?? currentHealth
        let peakHealth = min(98, healthAtLEV + 8) // LEV therapies recover + improve
        let declineStart = levDeathYear - 10

        for year in stride(from: levYear, through: levDeathYear, by: 1) {
            let health: Double
            let yearsAfterLEV = Double(year - levYear)
            let rampUpYears = 10.0 // takes ~10 years for full LEV therapies to kick in
            if yearsAfterLEV <= rampUpYears {
                // Recovery and improvement as therapies take effect
                let t = yearsAfterLEV / rampUpYears
                health = healthAtLEV + (peakHealth - healthAtLEV) * t
            } else if year <= declineStart {
                // Maintained near-peak with very slow aging
                let t = Double(year - levYear - Int(rampUpYears)) / Double(max(1, declineStart - levYear - Int(rampUpYears)))
                health = peakHealth - (peakHealth * 0.08 * t)
            } else {
                // Gentle decline at end
                let t = Double(year - declineStart) / Double(max(1, levDeathYear - declineStart))
                let atDecline = peakHealth * 0.92
                health = atDecline * (1.0 - 0.6 * t * t)
            }
            points.append(TrajectoryPoint(year: year, health: max(0, health), series: .lev, id: year + 10000))
        }
        return points
    }
}

/// The last genome scan, kept for the life of the app: leaving Overview discards
/// its view model, and reading and parsing the genome file again takes seconds.
/// Holds the summary and hits only, never the variants or file text.
struct GenomeScanCache: Sendable {
    private typealias Entry = (stamp: DataStore.GenomeScanStamp, result: OverviewViewModel.GenomeScanResult)

    /// `clears` lets a scan that was running during `clear()` know not to keep its result.
    private let state = OSAllocatedUnfairLock<(entry: Entry?, clears: Int)>(initialState: (nil, 0))

    /// `scan`'s earlier result while the store's genome inputs and the ClinVar
    /// index are unchanged. A nil `stamp` means nothing may be reused or kept.
    func result(
        clinvarSyncedAt: String?,
        stamp: @Sendable () async -> DataStore.GenomeScanStamp?,
        scan: @Sendable () async -> OverviewViewModel.GenomeScanResult?
    ) async -> OverviewViewModel.GenomeScanResult? {
        guard let current = await stamp() else {
            clear()
            return await scan()
        }
        let (kept, clears) = state.withLock { ($0.entry, $0.clears) }
        if let kept, kept.stamp == current,
           kept.result.clinvarSyncedAt == clinvarSyncedAt {
            return kept.result
        }
        guard let fresh = await scan() else { return nil }
        // A mismatch means the ClinVar index did not load, so it has to be retried.
        // The stamp is re-read in case the genome data changed during the scan.
        if fresh.clinvarSyncedAt == clinvarSyncedAt, await stamp() == current {
            state.withLock {
                if $0.clears == clears { $0.entry = (current, fresh) }
            }
        }
        return fresh
    }

    func clear() {
        state.withLock { $0 = (nil, $0.clears + 1) }
    }
}
