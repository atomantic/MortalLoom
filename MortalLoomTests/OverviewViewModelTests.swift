import XCTest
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
        let (stream, continuation) = AsyncStream.makeStream(of: [String].self)
        let vm = makeViewModel(reconcile: { signals, _ in
            continuation.yield(signals.map(\.title))
        })
        var reconciled = stream.makeAsyncIterator()

        vm.apply(data: makeData(birthDate: nil))
        let titles = await reconciled.next()
        XCTAssertFalse(vm.cachedStagnationSignals.isEmpty)
        XCTAssertEqual(titles, vm.cachedStagnationSignals.map(\.title))

        vm.apply(data: .empty)
        let cleared = await reconciled.next()
        XCTAssertEqual(cleared, [])
    }
}
