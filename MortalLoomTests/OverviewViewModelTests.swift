import XCTest
import os
@testable import MortalLoom

@MainActor
final class OverviewViewModelTests: XCTestCase {
    private let birthDate = "1985-06-15"

    /// An apex with a stale supporting goal and a fresh, reflected-on one, so
    /// alignment, streak and attention signals all have something to show.
    private func makeData(birthDate: String?) -> AppData {
        let today = DateFormatting.todayString()
        var apex = Goal(title: "North Star", goalType: .apex)
        apex.checkIns = [GoalCheckIn(date: today, note: "reflected", alignmentRating: 8)]
        let stale = Goal(
            title: "Stale",
            createdDate: DateFormatting.dateString(daysAgo: 90),
            parentId: apex.id,
            goalType: .standard
        )
        var fresh = Goal(title: "Fresh", parentId: apex.id, goalType: .standard)
        fresh.checkIns = [GoalCheckIn(date: today, note: "progress")]

        var data = AppData.empty
        data.profile.birthDate = birthDate
        data.goals = [apex, stale, fresh]
        return data
    }

    private func makeViewModel(
        reconcile: @escaping OverviewViewModel.StagnationAlertReconciler = { _, _ in }
    ) -> OverviewViewModel {
        OverviewViewModel(loadClinVarSyncedAt: { nil }, reconcileStagnationAlerts: reconcile)
    }

    private func assertNoClockValues(_ vm: OverviewViewModel, line: UInt = #line) {
        XCTAssertNil(vm.deathClock, line: line)
        XCTAssertNil(vm.levDeathClock, line: line)
        XCTAssertNil(vm.lev, line: line)
        XCTAssertEqual(vm.cachedSleepImpact, 0, line: line)
        XCTAssertEqual(vm.cachedHealthScore, 0, line: line)
        XCTAssertTrue(vm.cachedNormalPoints.isEmpty, line: line)
        XCTAssertTrue(vm.cachedLevPoints.isEmpty, line: line)
    }

    func testScanRecordFromOlderMarkerRulesIsRecounted() async {
        let saved = OSAllocatedUnfairLock<[GenomeScanRecord]>(initialState: [])
        let summary = GenomeEngine.fullScan(
            variants: [GenomeVariant(rsID: "rs1801133", chromosome: "1", position: "11856378", genotype: "AA")],
            markers: GenomeEngine.allCuratedMarkers
        )
        let vm = OverviewViewModel(
            loadClinVarSyncedAt: { nil },
            runGenomeScan: { _, _, _ in (summary, [], nil) },
            reconcileStagnationAlerts: { _, _ in },
            saveScanRecord: { record, _, _ in
                saved.withLock { $0.append(record) }
                return true
            }
        )
        var data = makeData(birthDate: birthDate)
        data.genomeScanRecord = GenomeScanRecord(
            scannedAt: Date(timeIntervalSince1970: 0),
            apoeHaplotype: nil,
            apoeStatus: nil,
            categoryRisks: [:]
        )

        vm.apply(data: data)
        await vm.loadGenomeInputsIfNeeded()
        await vm.waitForInFlightGenomeLoad()
        await vm.loadGenomeInputsIfNeeded()
        await vm.waitForInFlightGenomeLoad()

        XCTAssertEqual(saved.withLock { $0 }.count, 1)
        XCTAssertEqual(vm.data.genomeScanRecord?.rulesRevision, GenomeScanRecord.currentRulesRevision)
        XCTAssertEqual(vm.data.genomeScanRecord?.categoryRisks["methylation"]?.majorConcern, 1)
    }

    func testGenomeScanIsReusedUntilItsInputsChange() async {
        let cache = GenomeScanCache()
        let scans = OSAllocatedUnfairLock(initialState: 0)
        let summary = GenomeScanSummary(markerResults: [], apoeResult: nil, scannedAt: Date(), statusCounts: [:])
        @Sendable func stamp(_ time: TimeInterval, revision: Int = 0) -> DataStore.GenomeScanStamp {
            .init(scannedAt: Date(timeIntervalSince1970: time), revision: revision, removedAt: nil, files: [])
        }
        /// Runs one load and reports how many scans have happened so far.
        func load(_ stamp: DataStore.GenomeScanStamp?, _ syncedAt: String?, indexLoads: Bool = true) async -> Int {
            let result = await cache.result(clinvarSyncedAt: syncedAt, stamp: { stamp }, scan: {
                scans.withLock { $0 += 1 }
                return (summary, [], indexLoads ? syncedAt : nil)
            })
            XCTAssertNotNil(result)
            return scans.withLock { $0 }
        }

        var count = await load(stamp(1), "a")
        XCTAssertEqual(count, 1)
        count = await load(stamp(1), "a")
        XCTAssertEqual(count, 1, "Unchanged inputs must not scan again")
        count = await load(stamp(2), "a")
        XCTAssertEqual(count, 2, "A new import")
        count = await load(stamp(2), "b")
        XCTAssertEqual(count, 3, "A ClinVar download")
        count = await load(stamp(2), nil)
        XCTAssertEqual(count, 4, "A ClinVar removal")
        count = await load(stamp(2, revision: 1), nil)
        XCTAssertEqual(count, 5, "A replaced file or account")
        count = await load(nil, nil)
        XCTAssertEqual(count, 6, "No genome data in the store")
        count = await load(stamp(2, revision: 1), nil)
        XCTAssertEqual(count, 7, "Nothing survives removal")
        count = await load(stamp(3), "c", indexLoads: false)
        XCTAssertEqual(count, 8)
        count = await load(stamp(3), "c")
        XCTAssertEqual(count, 9, "An unloaded index is retried")

        // Removal lands while a scan is running.
        _ = await cache.result(clinvarSyncedAt: "d", stamp: { stamp(4) }, scan: {
            cache.clear()
            return (summary, [], "d")
        })
        count = await load(stamp(4), "d")
        XCTAssertEqual(count, 10, "A scan cleared mid-way is not kept")
    }

    func testGoalDerivedValuesDoNotDependOnBirthDate() {
        var data = makeData(birthDate: birthDate)
        let withDate = makeViewModel()
        withDate.apply(data: data)
        data.profile.birthDate = nil
        let withoutDate = makeViewModel()
        withoutDate.apply(data: data)

        XCTAssertNotNil(withDate.deathClock)
        XCTAssertFalse(withDate.cachedNormalPoints.isEmpty)
        XCTAssertNotNil(withoutDate.cachedApexAlignment)
        XCTAssertEqual(withoutDate.cachedApexAlignment, withDate.cachedApexAlignment)
        XCTAssertEqual(withoutDate.cachedReflectionStreak, 1)
        XCTAssertEqual(withDate.cachedReflectionStreak, 1)
        XCTAssertFalse(withoutDate.cachedStagnationSignals.isEmpty)
        XCTAssertEqual(
            withoutDate.cachedStagnationSignals.map(\.title),
            withDate.cachedStagnationSignals.map(\.title)
        )
        assertNoClockValues(withoutDate)
    }

    func testRemovingBirthDateAndResettingLeaveNothingStale() {
        var data = makeData(birthDate: birthDate)
        let vm = makeViewModel()
        vm.apply(data: data)

        data.profile.birthDate = nil
        vm.apply(data: data)
        assertNoClockValues(vm)

        vm.apply(data: .empty)
        assertNoClockValues(vm)
        XCTAssertTrue(vm.cachedStagnationSignals.isEmpty)
        XCTAssertNil(vm.cachedApexAlignment)
        XCTAssertEqual(vm.cachedReflectionStreak, 0)
    }

    func testStagnationAlertsAreReconciledWithoutBirthDate() async {
        let recorder = ReconcileRecorder()
        let first = expectation(description: "signals reconciled")
        let second = expectation(description: "cleared signals reconciled")
        let vm = makeViewModel(reconcile: { signals, _ in
            let call = await recorder.record(signals.map(\.title))
            (call == 1 ? first : second).fulfill()
        })

        vm.apply(data: makeData(birthDate: nil))
        await fulfillment(of: [first], timeout: 5)
        vm.apply(data: .empty)
        await fulfillment(of: [second], timeout: 5)

        let calls = await recorder.calls
        XCTAssertEqual(calls.first?.isEmpty, false)
        XCTAssertEqual(calls.last, [])
    }
}

private actor ReconcileRecorder {
    private(set) var calls: [[String]] = []

    func record(_ titles: [String]) -> Int {
        calls.append(titles)
        return calls.count
    }
}
