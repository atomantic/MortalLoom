import SwiftUI

/// Genome file import state. An import outlives the view model that started it
/// (the model is dropped when the Genome page is left), so the next model needs
/// to see it: to block a second import, wait before deleting and show errors.
@MainActor
@Observable
final class GenomeImportState {
    static let shared = GenomeImportState()
    fileprivate var task: Task<Void, Never>?
    fileprivate var error: String?
}

/// Owns the Genome screen's data loading, scan orchestration, ClinVar sync,
/// genome-action state, and the filter/priority derivation the three tabs
/// render. Extracted from `GenomeView` (issue #24) so each tab —
/// `EpigeneticAgeView`, `GenomeScanView`, `ClinVarView` — is pure presentation
/// and the application-layer coordination (genome-file parse, curated marker
/// scan, ClinVar match, priority ranking, and the genome-action/visit-note
/// persistence) lives in one place the views simply bind to.
///
/// Declared `@MainActor @Observable final class` to match the project's
/// service-object pattern (`AppearanceManager`, `HealthKitService`,
/// `ICloudMonitor`) and the sibling `OverviewViewModel` (#23) — the "no
/// classes" convention is for the data/engine layer; observable coordinators
/// are the established exception.
///
/// This is the *structural* extraction only. The scan-cancellation race on
/// rapid re-import is tracked separately in the perf issue (#30); moving the
/// orchestration here doesn't change its threading.
@MainActor
@Observable
final class GenomeViewModel {
    // MARK: - Epigenetic age
    private(set) var epigeneticTests: [EpigeneticTest] = []
    private(set) var sortedEpigeneticTests: [EpigeneticTest] = []

    // MARK: - Genome upload
    private(set) var genomeVariants: [GenomeVariant] = []
    private(set) var allGenomeVariants: [GenomeVariant] = []
    private(set) var totalVariantCount: Int = 0
    private(set) var genomeBuild: String?
    private let imports = GenomeImportState.shared
    var importError: String? {
        get { imports.error }
        set { imports.error = newValue }
    }
    var isImporting: Bool { imports.task != nil }
    /// Something remains to delete, even if no variants could be loaded.
    private(set) var hasStoredGenomeData = false
    /// Bumped whenever the genome state is replaced, so an older `load()` that
    /// is still parsing discards its result.
    private var genomeGeneration = 0
    /// Identifies the account session, deletion and import being displayed.
    private var genomeSource: DataStore.GenomeSource?
    var hasUnloadedScan: Bool {
        genomeSource?.record != nil && allGenomeVariants.isEmpty && hasStoredGenomeData
    }

    // MARK: - Marker scan
    private(set) var scanSummary: GenomeScanSummary?
    private(set) var isScanning = false
    var expandedCategories: Set<MarkerCategory> = []
    var showNotFound = false

    /// Handle to the in-flight marker `Task.detached`. A rapid re-import (or a
    /// view teardown) cancels it so a stale scan can't race the new one to set
    /// `scanSummary` or write a `GenomeScanRecord` from outdated variants (#30).
    private var markerScanTask: Task<Void, Never>?

    /// Handle to the in-flight ClinVar `Task.detached`, cancelled for the same
    /// reason as `markerScanTask` (#30).
    private var clinvarScanTask: Task<Void, Never>?
    /// What `clinvarHits` came from, set only by a completed scan.
    private var matchedIndexKey: ClinVarService.IndexKey?
    /// What the running ClinVar scan is reading.
    private var scanningIndexKey: ClinVarService.IndexKey?
    /// Include the gap between a new genome arriving and its index check
    /// completing. An empty list during that gap is not a negative result.
    var isScanningClinVar: Bool {
        scanningIndexKey != nil || (clinvarStatus.synced && !allGenomeVariants.isEmpty
            && matchedIndexKey == nil && !clinvarLoadFailed)
    }
    /// Bumped to discard the result of an older status check.
    private var clinvarCheckGeneration = 0

    // MARK: - Sex filter
    private(set) var sexFilter: SexFilter = .all
    private var hasInitializedSexFilter = false

    // MARK: - ClinVar
    private(set) var clinvarHits: [ClinVarHit] = []
    private(set) var clinvarStatus: ClinVarService.SyncStatus = ClinVarService.SyncStatus(synced: false)
    /// The sync outlives this model, which is dropped when the Genome page is left.
    private let clinvarSync = ClinVarSync.shared
    var isSyncingClinVar: Bool { clinvarSync.isSyncing }
    var clinvarProgress: String { clinvarSync.progress }
    var clinvarError: String? {
        if clinvarDeleteFailed { return "Couldn’t remove all ClinVar files. Please try again." }
        if clinvarLoadFailed {
            return "Couldn’t read the ClinVar database. Reopen this tab to retry."
        }
        return clinvarSync.error
    }
    /// The last scan couldn't read the index, so an empty result means nothing.
    private(set) var clinvarLoadFailed = false
    var clinvarDeleteFailed = false
    /// False until the first status check lands.
    private(set) var hasCheckedClinVar = false
    var hasClinVarFiles = false
    private(set) var minimumStars: Int = 4
    var themeDisplayLimits: [ClinVarTheme: Int] = [:]
    var expandedThemes: Set<ClinVarTheme> = []

    // MARK: - Detail sheet + action state
    /// The finding whose detail sheet/inspector is currently presented. Set by
    /// row taps in the tabs and resolved asynchronously after a scan finishes
    /// (see `tryResolvePendingFinding`) — lives here, not in the view, so a
    /// cold-launch `.openGenomeFinding` tap-back can open the right finding
    /// once data lands.
    var selectedFinding: PriorityFindingSource? {
        didSet {
            if selectedFinding != oldValue {
                selectedFindingGeneration += 1
                actionError = nil
            }
        }
    }
    var actionError: String?
    private(set) var isSavingFindingState = false
    private var selectedFindingGeneration = 0
    /// Whether the full-screen Genome Visit Mode (`GenomeVisitModeView`) is
    /// presented. Lives here — like `selectedFinding` — so the deep-in-the-tree
    /// "Start Doctor Visit" button (`GenomeScanView`) can raise it and the host
    /// (`GenomeView`) can present it without threading another binding through
    /// `genomeTabBody` and both layouts.
    var showingVisitMode = false
    private(set) var actionStates: [String: GenomeActionState] = [:]
    private(set) var visitNotes: [VisitNote] = []
    private(set) var allGoals: [Goal] = []
    private(set) var allHabits: [Habit] = []

    // MARK: - Bridge presentations
    var pendingHabitTemplate: HabitTemplate?
    private(set) var pendingHabitEvidence: GeneticEvidence?
    var pendingGoalTemplate: GoalTemplate?
    private(set) var pendingGoalEvidence: GeneticEvidence?

    /// Finding key queued before `GenomeView` mounts (e.g. tapping a DNA
    /// recommendation on `OverviewView` which switches to `.genome`). Consumed
    /// once by `GenomeView` on mount or when `.openGenomeFinding` is received.
    static var pendingDeepLinkFindingKey: String?

    static func consumePendingDeepLinkFindingKey(matching key: String? = nil) -> String? {
        guard let pending = pendingDeepLinkFindingKey else { return nil }
        if let key, pending != key { return nil }
        pendingDeepLinkFindingKey = nil
        return pending
    }

    /// rsid / findingKey requested via `.openGenomeFinding` (banner tap-back
    /// from a Habit/Goal edit sheet) before this view's scan data loaded.
    /// Resolved at the end of `load()`/scan completion so a cold-launch
    /// tap-back still opens the right finding.
    private var pendingFindingKey: String?

    // MARK: - Priority engine output
    private(set) var topPriorities: [PriorityFinding] = []
    private(set) var totalPriorityCandidates: Int = 0
    private(set) var lifestyle: LifestyleData?

    static let themePageSize = 20

    // MARK: - Derived ClinVar grouping

    private var reviewedHits: [ClinVarHit] {
        minimumStars == 0 ? clinvarHits : clinvarHits.filter { $0.entry.reviewStars >= minimumStars }
    }

    var filteredClinvarHits: [ClinVarHit] {
        let hiddenThemes = sexFilter.hiddenClinVarThemes
        return reviewedHits.filter { !hiddenThemes.contains(GenomeEngine.classifyTheme($0)) }
    }

    var clinvarGrouped: [(theme: ClinVarTheme, hits: [ClinVarHit])] {
        GenomeEngine.groupByTheme(filteredClinvarHits)
    }

    // MARK: - Data Loading

    func load(from store: DataStore = .shared) async {
        let started = genomeGeneration
        let (data, source, hasFile) = await store.genomePageState()
        guard started == genomeGeneration, !Task.isCancelled else { return }
        epigeneticTests = data.epigeneticTests
        sortedEpigeneticTests = data.epigeneticTests.sorted(by: { $0.date > $1.date })
        actionStates = data.genomeActionStates
        visitNotes = data.genomeVisitNotes
        allGoals = data.goals
        allHabits = data.habits
        lifestyle = data.profile.lifestyle
        if source != genomeSource {
            genomeSource = source
            clearGenomeState()
        }

        // Default sex filter from profile on first load
        if !hasInitializedSexFilter, let sex = data.profile.biologicalSex {
            hasInitializedSexFilter = true
            sexFilter = sex == .male ? .male : .female
        }
        recomputePriorities()

        // A file not yet downloaded from iCloud still counts as present.
        if data.genomeScanRecord == nil && !hasFile { clearGenomeState() }
        hasStoredGenomeData = hasFile || data.genomeScanRecord != nil
        guard let source else { return }

        // Restore genome variants from persisted file (survives app updates + syncs via iCloud)
        let generation = genomeGeneration
        if allGenomeVariants.isEmpty, let rawContent = await store.loadGenomeFile() {
            let parseResult = await Task.detached(priority: .userInitiated) {
                GenomeParser.parse(rawContent)
            }.value
            guard await store.genomeSource() == source, generation == genomeGeneration, !Task.isCancelled else { return }
            if !parseResult.variants.isEmpty {
                replaceGenome(with: parseResult)
                runMarkerScan(source: source, store: store)
            }
        } else if scanSummary == nil, !allGenomeVariants.isEmpty, !isScanning {
            // Variants are loaded but there's no scan result and nothing is
            // running — i.e. a previous scan was cancelled mid-flight (#30,
            // e.g. cancelScans() on teardown). Re-run it so the screen recovers
            // instead of showing an empty Genome tab. Guarded on !isScanning so
            // a load() triggered while the initial scan is still in progress
            // doesn't restart it.
            runMarkerScan(source: source, store: store)
        }
    }

    // MARK: - Genome removal

    func deleteGenomeData() async {
        // Let a pending import finish writing so it cannot land afterwards.
        await imports.task?.value
        let result = await DataStore.shared.clearGenomeData()
        guard result != .refused else {
            importError = "Genome data was not removed. MortalLoom couldn’t safely save its data."
            return
        }
        clearGenomeState()
        hasStoredGenomeData = result == .fileRemains
        importError = result == .fileRemains
            ? "Scan results were removed, but the genome file could not be deleted. MortalLoom won’t read it again and will try to delete it again later."
            : nil
        NotificationCenter.default.post(name: .dataDidSync, object: nil)
    }

    /// Forget everything derived from the genome file. The ClinVar index is
    /// public reference data and stays.
    private func clearGenomeState() {
        genomeGeneration += 1
        clinvarCheckGeneration += 1
        cancelMarkerScan()
        // A cold-launch deep link can precede the first load. A request
        // queued against a previously loaded genome belongs to that genome.
        if !allGenomeVariants.isEmpty { pendingFindingKey = nil }
        allGenomeVariants = []
        genomeVariants = []
        totalVariantCount = 0
        genomeBuild = nil
        scanSummary = nil
        expandedCategories = []
        selectedFinding = nil
        showingVisitMode = false
        pendingHabitTemplate = nil
        pendingHabitEvidence = nil
        pendingGoalTemplate = nil
        pendingGoalEvidence = nil
        pdfExport = nil
        clearClinVarResults()
    }

    /// Replace only after a successful import or read. Keep user preferences,
    /// action progress and visit notes across genome changes.
    func replaceGenome(with result: GenomeParseResult) {
        clearGenomeState()
        hasStoredGenomeData = true
        totalVariantCount = result.variants.count
        genomeBuild = result.build
        allGenomeVariants = result.variants
        genomeVariants = Array(result.variants.prefix(1000))
    }

    func applyMarkerScan(_ summary: GenomeScanSummary) {
        withAnimation(.easeInOut(duration: 0.3)) {
            scanSummary = summary
            isScanning = false
        }
        recomputePriorities()
        tryResolvePendingFinding()
    }

    // MARK: - Filters

    func setSexFilter(_ filter: SexFilter) {
        hasInitializedSexFilter = true
        sexFilter = filter
        filtersChanged()
    }

    func toggleMinimumStars(_ star: Int) {
        minimumStars = minimumStars == star ? 0 : star
        filtersChanged()
    }

    private func filtersChanged() {
        themeDisplayLimits = [:]
        pdfExport = nil
        recomputePriorities()
    }

    // MARK: - Priorities

    func recomputePriorities() {
        guard let summary = scanSummary else {
            topPriorities = []
            totalPriorityCandidates = 0
            return
        }
        // Apply both filters before ranking and capping. Visit Mode and both
        // reports take their findings and talking points from these priorities.
        let (filteredSummary, filteredClinvar) = sexFilter.filter(
            summary: summary,
            clinvarHits: reviewedHits
        )

        topPriorities = GenomePriorityEngine.rank(
            summary: filteredSummary,
            clinvarHits: filteredClinvar,
            library: GenomeActionLibrary.all,
            states: actionStates,
            lifestyle: lifestyle
        )
        var total = 0
        for r in filteredSummary.markerResults where r.status != .notFound && r.status != .typical && !r.isNeutralProtective {
            total += 1
        }
        if let a = summary.apoeResult, a.status != .typical { total += 1 }
        for h in filteredClinvar where ["pathogenic", "risk_factor", "drug_response"].contains(h.entry.severity) {
            total += 1
        }
        totalPriorityCandidates = total
    }

    func actionsForFinding(_ finding: PriorityFindingSource) -> [GenomeAction] {
        GenomePriorityEngine.actions(for: finding)
    }

    // MARK: - Finding resolution

    /// Look up a `PriorityFindingSource` by `findingKey` (rsid or
    /// "<rsid>:<condition>") across the loaded scan + ClinVar data so the
    /// `.openGenomeFinding` notification can open the correct detail sheet.
    func resolveFinding(forKey key: String) -> PriorityFindingSource? {
        if key == "apoe", let apoe = scanSummary?.apoeResult {
            return .apoe(apoe)
        }
        if let marker = scanSummary?.markerResults.first(where: { $0.marker.rsid == key }) {
            return .marker(marker)
        }
        if let hit = clinvarHits.first(where: { hit in
            let candidate = PriorityFindingSource.clinvar(hit).findingKey
            return candidate == key || hit.rsid == key
        }) {
            return .clinvar(hit)
        }
        return nil
    }

    /// Record a deferred `.openGenomeFinding` request and try to satisfy it
    /// immediately; falls back to resolving it once scan/ClinVar data lands.
    func requestFinding(forKey key: String) {
        if let finding = resolveFinding(forKey: key) {
            selectedFinding = finding
        } else {
            pendingFindingKey = key
        }
    }

    /// Try to satisfy a deferred `.openGenomeFinding` request now that more
    /// scan/ClinVar data is available. Clears the pending key on success.
    private func tryResolvePendingFinding() {
        guard let key = pendingFindingKey,
              let finding = resolveFinding(forKey: key) else { return }
        pendingFindingKey = nil
        selectedFinding = finding
    }

    // MARK: - Bridge handling

    func handleBridge(finding: PriorityFindingSource, action: GenomeAction, bridge: GenomeActionBridge) {
        let evidence = GeneticEvidence(
            rsid: finding.findingKey,
            gene: geneLabel(for: finding),
            reason: action.detail,
            actionId: action.id
        )
        switch bridge {
        case .habitTemplate(let template):
            pendingHabitEvidence = evidence
            pendingHabitTemplate = template
        case .goalTemplate(let template):
            pendingGoalEvidence = evidence
            pendingGoalTemplate = template
        case .bloodMarkerKey(let key):
            markActionStatus(finding: finding, action: action, status: .inProgress)
            selectedFinding = nil
            NavigationFocus.routeToBloodMarker(key)
        case .lifestyleField(let field):
            markActionStatus(finding: finding, action: action, status: .inProgress)
            selectedFinding = nil
            NavigationFocus.routeToLifestyleField(field)
        case .external(let url):
            #if os(iOS)
            UIApplication.shared.open(url)
            #elseif os(macOS)
            NSWorkspace.shared.open(url)
            #endif
        }
    }

    private func geneLabel(for finding: PriorityFindingSource) -> String {
        switch finding {
        case .marker(let r): r.marker.gene
        case .clinvar(let h): h.entry.gene.isEmpty ? h.rsid : h.entry.gene
        case .apoe(let a): "APOE \(a.haplotype)"
        }
    }

    func prefilledHabit(from template: HabitTemplate) -> Habit {
        Habit(
            name: template.title,
            detail: template.detail,
            icon: template.icon,
            colorHex: "#4C8BF5",
            category: template.category,
            kind: template.kind,
            cadence: template.cadence
        )
    }

    func prefilledGoal(from template: GoalTemplate) -> Goal {
        Goal(
            title: template.title,
            notes: template.notes,
            horizon: template.horizon,
            category: template.category,
            goalType: .standard
        )
    }

    /// Persist a habit created from a genome-action bridge, link it to the
    /// originating evidence, and reload.
    @discardableResult
    func completeHabitBridge(_ newHabit: Habit) async -> Bool {
        guard await DataStore.shared.addHabit(newHabit) else { return false }
        if let evidence = pendingHabitEvidence {
            await DataStore.shared.setGenomeActionStatus(
                rsid: evidence.rsid,
                actionId: evidence.actionId,
                status: .inProgress,
                linkedHabitId: newHabit.id
            )
        }
        pendingHabitEvidence = nil
        await load()
        return true
    }

    /// Persist a goal created from a genome-action bridge, link it to the
    /// originating evidence, and reload.
    @discardableResult
    func completeGoalBridge(_ newGoal: Goal) async -> Bool {
        guard await DataStore.shared.addGoal(newGoal) else { return false }
        if let evidence = pendingGoalEvidence {
            await DataStore.shared.setGenomeActionStatus(
                rsid: evidence.rsid,
                actionId: evidence.actionId,
                status: .inProgress,
                linkedGoalId: newGoal.id
            )
        }
        pendingGoalEvidence = nil
        await load()
        return true
    }

    func linkedHabits(for finding: PriorityFindingSource) -> [Habit] {
        let key = finding.findingKey
        return allHabits.filter { $0.geneticEvidence?.rsid == key && $0.isActive }
    }

    func linkedGoals(for finding: PriorityFindingSource) -> [Goal] {
        let key = finding.findingKey
        return allGoals.filter { $0.geneticEvidence?.rsid == key && $0.status == .active }
    }

    // MARK: - Action status mutations

    func markActionStatus(finding: PriorityFindingSource, action: GenomeAction, status: GenomeActionStatus) {
        Task {
            await DataStore.shared.setGenomeActionStatus(
                rsid: finding.findingKey,
                actionId: action.id,
                status: status
            )
            await load()
        }
    }

    func snoozeAllActions(for finding: PriorityFindingSource) {
        guard !isSavingFindingState else { return }
        isSavingFindingState = true
        actionError = nil
        let generation = selectedFindingGeneration
        Task {
            defer { isSavingFindingState = false }
            let saved = await DataStore.shared.setGenomeActionStatus(
                rsid: finding.findingKey,
                actionId: GenomeActionState.findingSentinelActionId,
                status: .snoozed
            )
            guard saved else {
                if selectedFindingGeneration == generation {
                    actionError = "Couldn’t snooze this finding. MortalLoom couldn’t safely save its data. Try again."
                }
                return
            }
            if selectedFindingGeneration == generation {
                selectedFinding = nil
            }
            await load()
        }
    }

    func dismissAllActions(for finding: PriorityFindingSource) {
        guard !isSavingFindingState else { return }
        isSavingFindingState = true
        actionError = nil
        let generation = selectedFindingGeneration
        Task {
            defer { isSavingFindingState = false }
            let saved = await DataStore.shared.setGenomeActionStatus(
                rsid: finding.findingKey,
                actionId: GenomeActionState.findingSentinelActionId,
                status: .dismissed
            )
            guard saved else {
                if selectedFindingGeneration == generation {
                    actionError = "Couldn’t dismiss this finding. MortalLoom couldn’t safely save its data. Try again."
                }
                return
            }
            if selectedFindingGeneration == generation {
                selectedFinding = nil
            }
            await load()
        }
    }

    func restoreFinding(_ finding: PriorityFindingSource) {
        guard !isSavingFindingState else { return }
        isSavingFindingState = true
        actionError = nil
        let generation = selectedFindingGeneration
        let actionIds = actionsForFinding(finding).map(\.id)
        Task {
            defer { isSavingFindingState = false }
            let saved = await DataStore.shared.restoreGenomeFinding(
                rsid: finding.findingKey,
                actionIds: actionIds
            )
            guard saved else {
                if selectedFindingGeneration == generation {
                    actionError = "Couldn’t restore this finding. MortalLoom couldn’t safely save its data. Try again."
                }
                return
            }
            await load()
        }
    }

    // MARK: - Epigenetic test + visit note persistence

    @discardableResult
    func addEpigeneticTest(_ test: EpigeneticTest) async -> Bool {
        let saved = await DataStore.shared.addEpigeneticTest(test)
        await load()
        return saved
    }

    @discardableResult
    func removeEpigeneticTest(id: UUID) async -> Bool {
        let removed = await DataStore.shared.removeEpigeneticTest(id: id)
        await load()
        return removed
    }

    @discardableResult
    func addVisitNote(
        _ note: VisitNote, actionIds: [String] = [], autoDiscussPending: Bool = true
    ) async -> Bool {
        let saved = await DataStore.shared.addVisitNote(
            note, actionIds: actionIds, autoDiscussPending: autoDiscussPending
        )
        await load()
        return saved
    }

    @discardableResult
    func updateVisitNote(_ note: VisitNote, replacing original: VisitNote) async -> Bool {
        let saved = await DataStore.shared.updateVisitNote(note, replacing: original)
        await load()
        return saved
    }

    func removeVisitNote(id: UUID) async -> Bool {
        let removed = await DataStore.shared.removeVisitNote(id: id)
        await load()
        return removed
    }

    // MARK: - Visit report export

    /// PDF queued for export (pre-visit prep). Presented by the host via the
    /// `.pdfExport` modifier; nil when nothing is being shared.
    var pdfExport: PDFExport?

    /// Build the pre-visit prep PDF (top priorities + drug-response variants +
    /// talking points) and hand it to the export UI.
    func exportPrevisitPDF(date: Date = Date()) {
        guard scanSummary != nil else { return }
        let content = GenomeReport.previsit(
            priorities: topPriorities,
            // Use the same sex+star-filtered hits the on-screen ClinVar list
            // shows, so the doctor-facing PDF never surfaces low-confidence
            // variants the app itself hides.
            clinvarHits: filteredClinvarHits,
            date: date
        )
        pdfExport = PDFExport(
            data: GenomeReport.pdfData(for: content),
            filename: GenomeReport.filename(prefix: "VisitPrep", date: date)
        )
    }

    // MARK: - File Import

    func handleFileImport(_ result: Result<[URL], Error>) {
        // A late picker result must not change the running import's status.
        guard !isImporting else { return }
        switch result {
        case .success(let urls):
            guard let url = urls.first else { return }
            importError = nil
            guard let source = genomeSource else {
                importError = "Wait for your data to finish loading, then try importing again."
                return
            }
            // Assigned before the read starts, so a deletion waits for all of it.
            imports.task = Task {
                await importGenome(from: url, source: source)
                imports.task = nil
            }

        case .failure(let error):
            importError = "Failed to select file: \(error.localizedDescription)"
        }
    }

    private func importGenome(from url: URL, source: DataStore.GenomeSource) async {
        let read = await Task.detached(priority: .userInitiated) { () -> GenomeFileRead in
            guard url.startAccessingSecurityScopedResource() else {
                return .failed("Could not access the selected file. Check file permissions.")
            }
            defer { url.stopAccessingSecurityScopedResource() }
            do {
                return Self.parseGenomeFile(try Data(contentsOf: url))
            } catch {
                return .failed("Could not read file: \(error.localizedDescription)")
            }
        }.value

        let content: String
        let parseResult: GenomeParseResult
        switch read {
        case .failed(let message):
            importError = message
            return
        case .parsed(let text, let result):
            content = text
            parseResult = result
        }

        let summary = await Task.detached(priority: .userInitiated) {
            GenomeEngine.fullScan(variants: parseResult.variants, markers: GenomeEngine.allCuratedMarkers)
        }.value
        let importID = UUID()
        switch await DataStore.shared.saveGenomeFile(content, removalMarker: source.removedAt, source: source,
                                                     scan: .from(summary), importID: importID) {
        case .saved: break
        case .failed:
            importError = "MortalLoom couldn’t save the genome file. Free up storage and try again."
            return
        case .superseded:
            importError = "Genome data changed while this file was importing. Check the current data before trying again."
            await load()
            return
        }
        guard let current = await DataStore.shared.genomeSource(), current.record?.importID == importID else { return }
        genomeSource = current
        replaceGenome(with: parseResult)
        applyMarkerScan(summary)
        loadClinVarStatus()
        // Tell a Genome page opened since this import started.
        NotificationCenter.default.post(name: .dataDidSync, object: nil)
    }

    enum GenomeFileRead: Sendable {
        case parsed(content: String, result: GenomeParseResult)
        case failed(String)
    }

    /// Zip check, decode and parse. Call off the main actor: a consumer DNA
    /// export takes seconds.
    nonisolated static func parseGenomeFile(_ data: Data) -> GenomeFileRead {
        if GenomeParser.isZipFile(data) {
            return .failed("This appears to be a .zip file. Please extract it first, then import the .txt file inside.")
        }

        guard let content = String(data: data, encoding: .utf8)
                ?? String(data: data, encoding: .ascii) else {
            return .failed("Could not decode file contents. Expected a UTF-8 text file.")
        }

        // Strip BOM if present
        let cleaned = content.hasPrefix("\u{FEFF}") ? String(content.dropFirst()) : content

        let parseResult = GenomeParser.parse(cleaned)
        if parseResult.variants.isEmpty {
            return .failed("No valid variants found. Expected tab-separated 23andMe or AncestryDNA format with rsID, chromosome, position, and genotype columns.")
        }
        return .parsed(content: cleaned, result: parseResult)
    }

    // MARK: - Marker Scan Logic

    private func runMarkerScan(source: DataStore.GenomeSource, store: DataStore) {
        // A marker scan supersedes any in-flight scan: cancel the prior marker
        // task and the dependent ClinVar task so neither writes stale results
        // (scanSummary / GenomeScanRecord / clinvarHits) for the previous
        // variants once the new import's data arrives (#30).
        markerScanTask?.cancel()
        cancelClinVarScan()
        matchedIndexKey = nil

        isScanning = true
        scanSummary = nil
        expandedCategories = []

        let variants = allGenomeVariants
        let markers = GenomeEngine.allCuratedMarkers
        markerScanTask = Task.detached(priority: .userInitiated) {
            let summary = GenomeEngine.fullScan(variants: variants, markers: markers)
            if Task.isCancelled { return }
            let record = GenomeScanRecord.from(summary)
            let saved = await store.saveGenomeScanRecord(record, removalMarker: source.removedAt,
                                                         source: source, onlyIfResultsChanged: true)
            let current = await store.genomeSource()
            await MainActor.run {
                guard !Task.isCancelled else { return }
                guard let current, current.revision == source.revision, current.removedAt == source.removedAt,
                      current.record?.importID == source.record?.importID,
                      current.record?.hasSameResults(as: record) == true else {
                    self.clearGenomeState()
                    if !saved && current == source {
                        self.importError = "The genome file could not be matched to its scan. Try importing it again."
                    }
                    return
                }
                self.genomeSource = current
                self.applyMarkerScan(summary)
                self.loadClinVarStatus()
            }
        }
    }

    // MARK: - ClinVar Logic

    /// Refresh the ClinVar status off the main thread (resolving the iCloud container is slow),
    /// and match again only if the index differs from the one behind the current matches.
    func loadClinVarStatus() {
        clinvarCheckGeneration += 1
        let generation = clinvarCheckGeneration
        Task {
            let (status, hasFiles, key) = await Task.detached(priority: .userInitiated) {
                let local = DataStore.localDocumentsDirectory
                let cloud = DataStore.iCloudDocumentsDirectory
                let status = ClinVarService.getStatus(local: local, cloud: cloud)
                let key = status.synced
                    ? ClinVarService.indexKey(syncedAt: status.syncedAt, local: local, cloud: cloud)
                    : nil
                return (status, ClinVarService.hasAnyFiles(), key)
            }.value
            // A newer check or a removal supersedes this one.
            guard generation == clinvarCheckGeneration else { return }
            clinvarStatus = status
            hasClinVarFiles = hasFiles
            hasCheckedClinVar = true
            guard let key else {
                clearClinVarResults()
                return
            }
            if ClinVarService.needsScan(current: key, matched: matchedIndexKey, scanning: scanningIndexKey) {
                runClinVarScan(key: key)
            }
        }
    }

    private func clearClinVarResults() {
        cancelClinVarScan()
        matchedIndexKey = nil
        clinvarLoadFailed = false
        if !clinvarHits.isEmpty { pdfExport = nil }
        clinvarHits = []
        themeDisplayLimits = [:]
        expandedThemes = []
        if case .clinvar = selectedFinding {
            selectedFinding = nil
        }
        recomputePriorities()
    }

    typealias ClinVarMatcher = @Sendable ([GenomeVariant], ClinVarService.IndexKey)
        -> (hits: [ClinVarHit]?, isUnchanged: Bool)

    nonisolated private static func matchClinVar(
        variants: [GenomeVariant], key: ClinVarService.IndexKey
    ) -> (hits: [ClinVarHit]?, isUnchanged: Bool) {
        let hits = ClinVarService.loadIndex().map { GenomeEngine.scanClinVar(variants: variants, index: $0) }
        // iCloud may swap the file between the status check and the read.
        return (hits, ClinVarService.indexKey(syncedAt: key.syncedAt) == key)
    }

    @discardableResult
    func runClinVarScan(
        key: ClinVarService.IndexKey, match: @escaping ClinVarMatcher = GenomeViewModel.matchClinVar
    ) -> Task<Void, Never>? {
        guard !allGenomeVariants.isEmpty else { return nil }

        // A different index invalidates the old matches immediately, even
        // if this read fails. Keep the current genome's marker priorities.
        clearClinVarResults()
        scanningIndexKey = key

        let variants = allGenomeVariants
        let generation = genomeGeneration
        clinvarScanTask = Task.detached(priority: .userInitiated) {
            guard !Task.isCancelled else { return }
            let (hits, isUnchanged) = match(variants, key)
            await MainActor.run {
                guard !Task.isCancelled, generation == self.genomeGeneration,
                      self.scanningIndexKey == key else { return }
                self.scanningIndexKey = nil
                // Never publish matches from a replaced index; match the new one instead.
                guard isUnchanged else {
                    self.loadClinVarStatus()
                    return
                }
                // A failed load records nothing, so the next visit retries.
                guard let hits else {
                    self.clinvarLoadFailed = true
                    return
                }
                self.matchedIndexKey = key
                if !hits.isEmpty { self.pdfExport = nil }
                withAnimation {
                    self.clinvarHits = hits
                }
                self.recomputePriorities()
                self.tryResolvePendingFinding()
            }
        }
        return clinvarScanTask
    }

    private func cancelClinVarScan() {
        clinvarScanTask?.cancel()
        clinvarScanTask = nil
        scanningIndexKey = nil
    }

    private func cancelMarkerScan() {
        markerScanTask?.cancel()
        markerScanTask = nil
        // A cancelled scan is no longer in progress — clear the flag so the
        // view never strands on a permanent "scanning" spinner if this model
        // outlives the teardown (#30). load() re-runs the scan on return.
        isScanning = false
    }

    /// Cancel any in-flight marker/ClinVar scans. Called from the view's
    /// `.onDisappear` so leaving the Genome screen mid-scan doesn't leave a
    /// detached task running (and racing) in the background (#30).
    func cancelScans() {
        // A pending status check must not start a scan after the page is left.
        clinvarCheckGeneration += 1
        cancelMarkerScan()
        cancelClinVarScan()
    }

    func syncClinVar() {
        clinvarDeleteFailed = false
        clinvarSync.start()
    }

    func deleteClinVar() {
        guard !isSyncingClinVar else { return }
        clinvarCheckGeneration += 1
        cancelClinVarScan()
        let removed = ClinVarService.deleteClinVar()
        let actualStatus = ClinVarService.getStatus()
        clinvarStatus = actualStatus
        hasClinVarFiles = ClinVarService.hasAnyFiles()
        clinvarSync.clearError()
        clearClinVarResults()
        clinvarDeleteFailed = !removed || actualStatus.synced || hasClinVarFiles
        if clinvarDeleteFailed {
            if actualStatus.synced {
                loadClinVarStatus()
            }
        }
        NotificationCenter.default.post(name: .clinvarDidChange, object: nil)
    }
}
