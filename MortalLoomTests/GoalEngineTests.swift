import XCTest
@testable import MortalLoom

// MARK: - GoalEngine View-Model Tests
//
// Pure-function tests for the GoalsView view-model builder and tree-flatten
// algorithm extracted out of GoalsView.loadData(), plus the smart-cadence
// math that previously had no coverage. (Projection-path coverage lives in
// the GoalEngineTests class in MortalLoomTests.swift.)

final class GoalEngineViewModelTests: XCTestCase {

    // MARK: - Fixtures

    /// Build an AppData carrying just a goal list (and optional habits) —
    /// everything else empty. Enough to exercise buildGoalsViewModel without
    /// a full profile (no birth date → no DeathClock, which is fine for the
    /// hierarchy/counting assertions).
    private func appData(goals: [Goal], habits: [Habit] = []) -> AppData {
        var data = AppData.empty
        data.goals = goals
        data.habits = habits
        return data
    }

    private func goal(
        title: String,
        type: GoalType? = .standard,
        status: GoalStatus = .active,
        parent: UUID? = nil,
        priority: GoalPriority = .medium,
        progress: Double? = nil,
        id: UUID = UUID()
    ) -> Goal {
        var g = Goal(id: id, title: title, status: status, priority: priority, parentId: parent, goalType: type)
        if let progress {
            g.checkIns = [GoalCheckIn(progressPct: progress)]
        }
        return g
    }

    // Goal.id is `let`, so build with an explicit id when the test needs one.
    private func goalWithId(
        _ id: UUID,
        title: String,
        type: GoalType? = .standard,
        status: GoalStatus = .active,
        parent: UUID? = nil,
        priority: GoalPriority = .medium
    ) -> Goal {
        Goal(id: id, title: title, status: status, priority: priority, parentId: parent, goalType: type)
    }

    // MARK: - buildGoalsViewModel: counting

    func testViewModelCountsActiveCompletedAndAbandoned() {
        let goals = [
            goal(title: "Active A", status: .active),
            goal(title: "Active B", status: .active),
            goal(title: "Paused C", status: .paused),
            goal(title: "Done D", status: .completed),
            goal(title: "Gone E", status: .abandoned),
        ]
        let vm = GoalEngine.buildGoalsViewModel(from: appData(goals: goals))

        // active + paused count as "active" in the header.
        XCTAssertEqual(vm.activeCount, 3)
        XCTAssertEqual(vm.completedCount, 1)
        // doneGoals holds both completed and abandoned.
        XCTAssertEqual(vm.doneGoals.count, 2)
    }

    func testViewModelIdentifiesApex() {
        let apexId = UUID()
        let goals = [
            goalWithId(apexId, title: "North Star", type: .apex),
            goal(title: "Standard", type: .standard),
        ]
        let vm = GoalEngine.buildGoalsViewModel(from: appData(goals: goals))
        XCTAssertEqual(vm.apexGoal?.id, apexId)
    }

    func testViewModelChildCounts() {
        let parentId = UUID()
        let goals = [
            goalWithId(parentId, title: "Parent", type: .subApex),
            goal(title: "Child 1", parent: parentId),
            goal(title: "Child 2", parent: parentId),
            goal(title: "Orphan"),
        ]
        let vm = GoalEngine.buildGoalsViewModel(from: appData(goals: goals))
        XCTAssertEqual(vm.childCounts[parentId], 2)
    }

    // MARK: - buildGoalsViewModel: roots & ordering

    func testRootsExcludeApexAndPlaceApexChildrenFirst() {
        let apexId = UUID()
        let pillarId = UUID()
        let goals = [
            goalWithId(apexId, title: "Apex", type: .apex),
            goalWithId(pillarId, title: "Pillar", type: .subApex, parent: apexId),
            goal(title: "Top-level standard", type: .standard, parent: nil, priority: .low),
        ]
        let vm = GoalEngine.buildGoalsViewModel(from: appData(goals: goals))

        // Apex itself is rendered in its own section, never a root row.
        XCTAssertFalse(vm.roots.contains { $0.id == apexId })
        // Apex's direct child (the pillar) sorts ahead of unrelated top-level goals.
        XCTAssertEqual(vm.roots.first?.id, pillarId)
    }

    // MARK: - buildHierarchy

    func testBuildHierarchyFlattensDepthFirst() {
        let rootId = UUID()
        let childId = UUID()
        let grandchildId = UUID()
        let root = goalWithId(rootId, title: "Root")
        let child = goalWithId(childId, title: "Child", parent: rootId)
        let grandchild = goalWithId(grandchildId, title: "Grandchild", parent: childId)

        let byParent: [UUID?: [Goal]] = [
            rootId: [child],
            childId: [grandchild],
        ]
        let items = GoalEngine.buildHierarchy(roots: [root], activeByParent: byParent, collapsedIds: [])

        XCTAssertEqual(items.map(\.goal.id), [rootId, childId, grandchildId])
        XCTAssertEqual(items.map(\.depth), [0, 1, 2])
        XCTAssertTrue(items[0].hasChildren)
        XCTAssertTrue(items[1].hasChildren)
        XCTAssertFalse(items[2].hasChildren)
    }

    func testBuildHierarchyCollapseHidesDescendants() {
        let rootId = UUID()
        let childId = UUID()
        let root = goalWithId(rootId, title: "Root")
        let child = goalWithId(childId, title: "Child", parent: rootId)
        let byParent: [UUID?: [Goal]] = [rootId: [child]]

        let collapsed = GoalEngine.buildHierarchy(roots: [root], activeByParent: byParent, collapsedIds: [rootId])
        XCTAssertEqual(collapsed.map(\.goal.id), [rootId])
        // Root still reports it has children so the expand affordance shows.
        XCTAssertTrue(collapsed[0].hasChildren)
    }

    func testHierarchyPreservesSiblingOrderAndContinuationGuides() {
        let root = goal(title: "Root")
        let next = goal(title: "Next root")
        let first = goal(title: "A", parent: root.id)
        let last = goal(title: "B", parent: root.id)
        let child = goal(title: "Nested", parent: first.id)
        let byParent: [UUID?: [Goal]] = [root.id: [last, first], first.id: [child]]

        let items = GoalEngine.buildHierarchy(roots: [root, next], activeByParent: byParent, collapsedIds: []) {
            $0.title < $1.title
        }
        XCTAssertEqual(items.map(\.goal), [root, first, child, last, next])
        XCTAssertEqual(items.map(\.isLastChild), [false, false, true, true, true])
        XCTAssertEqual(items.map(\.continuingDepths), [[0], [0, 1], [0, 1], [0], []])
    }

    func testBuildHierarchyIsCycleSafe() {
        // A malformed parent cycle must not infinite-loop.
        let aId = UUID()
        let bId = UUID()
        let a = goalWithId(aId, title: "A", parent: bId)
        let b = goalWithId(bId, title: "B", parent: aId)
        let byParent: [UUID?: [Goal]] = [aId: [b], bId: [a]]

        let items = GoalEngine.buildHierarchy(roots: [a], activeByParent: byParent, collapsedIds: [])
        // Each goal appears at most once thanks to the visited set.
        XCTAssertEqual(Set(items.map(\.goal.id)).count, items.count)
    }

    func testCyclicDraftWalksEachActiveGoalOnceAndExcludesTheRoot() {
        var root = Goal(title: "Root", createdDate: "2026-01-01", targetDate: "2026-05-01")
        let pillar = Goal(title: "Pillar", createdDate: "2026-01-02", parentId: root.id, goalType: .subApex)
        root.parentId = pillar.id
        let leaf = Goal(title: "Legacy", createdDate: "2026-01-03", parentId: pillar.id)
        let paused = Goal(title: "Paused", createdDate: "2026-01-04", status: .paused, parentId: pillar.id)
        let goals = [root, pillar, leaf, paused]

        XCTAssertEqual(GoalEngine.activeDescendants(of: root, in: goals), [pillar, leaf])
        XCTAssertEqual(GoalEngine.standardDescendants(of: root, in: goals), [leaf])
        XCTAssertEqual(goals.effectiveLatestCheckInDates(), [
            root.id: root.createdDate, pillar.id: leaf.createdDate, leaf.id: leaf.createdDate
        ])
        let markers = GoalEngine.goalMarkers(goals: goals, birthDate: Date(), deathDate: nil, healthyCognitiveDate: nil)
        XCTAssertEqual(markers.map(\.parentPath), [pillar.title])
        let allocation = TimeAllocationEngine.allocate(goals: goals, events: [(root.id, Date(), 15)])
        XCTAssertEqual(allocation.minutesByAncestor, [root.id: 15, pillar.id: 15])
    }

    func testMissingParentRemainsALegacyRoot() throws {
        let orphan = Goal(title: "Orphan", createdDate: "2026-01-01", parentId: UUID())
        let child = Goal(title: "Child", createdDate: "2026-01-02", parentId: orphan.id)
        let data = appData(goals: [child, orphan])
        let decoded = try JSONDecoder().decode(AppData.self, from: JSONEncoder().encode(data))
        XCTAssertEqual(decoded.goals, data.goals)
        XCTAssertEqual(GoalEngine.buildGoalsViewModel(from: decoded).roots, [orphan])
        XCTAssertEqual(decoded.goals.effectiveLatestCheckInDates()[orphan.id], child.createdDate)
    }

    func testDeepGoalChainRollsUpWithoutRecursion() {
        let root = Goal(title: "Root", createdDate: "2026-01-01")
        var goals = [root]
        for _ in 0..<4096 {
            let parent = goals.last?.id
            goals.append(Goal(title: "Child", createdDate: "2026-01-01", parentId: parent))
        }
        let leaf = Goal(title: "Leaf", createdDate: "2026-02-01", parentId: goals.last?.id)
        goals.append(leaf)
        XCTAssertNil(appData(goals: goals).goalValidationError)
        XCTAssertEqual(goals.effectiveLatestCheckInDates()[root.id], leaf.createdDate)
        XCTAssertEqual(GoalEngine.activeDescendants(of: root, in: goals).count, goals.count - 1)
        let items = GoalEngine.buildHierarchy(
            roots: [root], activeByParent: Dictionary(grouping: goals, by: \.parentId), collapsedIds: []
        )
        XCTAssertEqual(items.last?.goal.id, leaf.id)
        XCTAssertEqual(items.last?.depth, goals.count - 1)
    }

    // MARK: - defaultCheckInIntervalDays

    func testDefaultCadenceNoTargetIsBiweekly() {
        let g = Goal(title: "Lifelong", goalType: .apex)
        XCTAssertEqual(GoalEngine.defaultCheckInIntervalDays(for: g), 14)
    }

    func testDefaultCadenceShortGoalIsFrequent() {
        // Pin `now` to midnight so the date-only target parses to an exact
        // whole-day delta (a wall-clock `now` would shave a partial day off).
        let now = Calendar.current.startOfDay(for: Date())
        let target = Calendar.current.date(byAdding: .day, value: 6, to: now)!
        let g = Goal(title: "Sprint", targetDate: DateFormatting.dateString(target))
        // 6 days / 3 = 2 — a week-long goal gets a couple-day cadence.
        XCTAssertEqual(GoalEngine.defaultCheckInIntervalDays(for: g, now: now), 2)
    }

    func testDefaultCadenceLongGoalIsWeekly() {
        let now = Date()
        let target = Calendar.current.date(byAdding: .day, value: 200, to: now)!
        let g = Goal(title: "Marathon", targetDate: DateFormatting.dateString(target))
        XCTAssertEqual(GoalEngine.defaultCheckInIntervalDays(for: g, now: now), 7)
    }

    func testDefaultCadencePastTargetClampsToOne() {
        let now = Date()
        let target = Calendar.current.date(byAdding: .day, value: -3, to: now)!
        let g = Goal(title: "Overdue", targetDate: DateFormatting.dateString(target))
        XCTAssertEqual(GoalEngine.defaultCheckInIntervalDays(for: g, now: now), 1)
    }

    // MARK: - Attention / needs-check-in math

    func testViewModelFlagsStaleGoalAsNeedingCheckIn() {
        // A goal created well past its check-in interval, with no check-ins
        // and no linked-habit activity, must show up as needing attention.
        var g = goal(title: "Neglected")
        g.createdDate = DateFormatting.dateString(daysAgo: 30)
        g.checkInIntervalDays = 7
        let vm = GoalEngine.buildGoalsViewModel(from: appData(goals: [g]))
        XCTAssertTrue(vm.effectiveNeedsCheckInIds.contains(g.id))
        XCTAssertEqual(vm.attentionCount, 1)
    }

    func testViewModelHabitCompletionKeepsLinkedGoalFresh() {
        // Regression guard for the bug this refactor fixed: a recent
        // completion of a habit linked to a goal counts as activity on that
        // goal, so the goal should NOT be flagged as needing a check-in even
        // though the goal itself has no recent check-in. If habits were
        // dropped (the old `habits: []` bug), the goal would read as stale.
        let goalId = UUID()
        var g = goalWithId(goalId, title: "Write a book")
        g.createdDate = DateFormatting.dateString(daysAgo: 30)
        g.checkInIntervalDays = 7

        let habit = Habit(
            name: "Write daily",
            parentGoalId: goalId,
            createdDate: DateFormatting.dateString(daysAgo: 30),
            completions: [HabitCompletion(date: DateFormatting.todayString())]
        )

        let withHabit = GoalEngine.buildGoalsViewModel(from: appData(goals: [g], habits: [habit]))
        XCTAssertFalse(withHabit.effectiveNeedsCheckInIds.contains(goalId),
                       "recent linked-habit completion should silence the check-in nag")
        XCTAssertEqual(withHabit.attentionCount, 0)

        // Sanity: without the habit, the same goal IS stale — proving the
        // habit (not some other factor) is what cleared the flag.
        let withoutHabit = GoalEngine.buildGoalsViewModel(from: appData(goals: [g]))
        XCTAssertTrue(withoutHabit.effectiveNeedsCheckInIds.contains(goalId))
    }

    func testViewModelSnoozedStaleGoalIsNotFlaggedForAttention() {
        // A goal snoozed to a future date must not nag: no check-in flag and
        // no attention count, even though its check-in interval has lapsed.
        var g = goal(title: "Snoozed")
        g.createdDate = DateFormatting.dateString(daysAgo: 30)
        g.checkInIntervalDays = 7
        g.deferredUntil = DateFormatting.dateString(daysAgo: -5)
        let vm = GoalEngine.buildGoalsViewModel(from: appData(goals: [g]))
        XCTAssertFalse(vm.effectiveNeedsCheckInIds.contains(g.id))
        XCTAssertEqual(vm.attentionCount, 0)
    }

    func testViewModelExpiredSnoozeGoalIsFlaggedForAttentionAgain() {
        // Once the snooze date has passed, the stale goal counts again.
        var g = goal(title: "Snooze expired")
        g.createdDate = DateFormatting.dateString(daysAgo: 30)
        g.checkInIntervalDays = 7
        g.deferredUntil = DateFormatting.dateString(daysAgo: 1)
        let vm = GoalEngine.buildGoalsViewModel(from: appData(goals: [g]))
        XCTAssertTrue(vm.effectiveNeedsCheckInIds.contains(g.id))
        XCTAssertEqual(vm.attentionCount, 1)
    }

    // MARK: - alignmentScore

    /// A daily habit linked to `parent`, completed today so it has a non-zero
    /// (but unasserted) `alignmentContribution`. The blend tests assert against
    /// the engine's own contribution value rather than a hard-coded rate, so the
    /// exact 30-day hit-rate doesn't need to be reproduced here.
    private func linkedHabit(to parent: UUID) -> Habit {
        Habit(
            name: "Linked",
            parentGoalId: parent,
            completions: [HabitCompletion(date: DateFormatting.todayString())]
        )
    }

    func testAlignmentScoreGoalsOnlyAveragesStandardDescendants() {
        let rootId = UUID()
        let root = goalWithId(rootId, title: "Pillar", type: .subApex)
        let goals = [
            root,
            goal(title: "A", parent: rootId, progress: 80),
            goal(title: "B", parent: rootId, progress: 40),
        ]
        // No linked habits → pure goal average (80 + 40) / 2 = 60.
        let score = GoalEngine.alignmentScore(for: root, in: goals, habits: [])
        XCTAssertEqual(try XCTUnwrap(score), 60, accuracy: 0.0001)
    }

    func testAlignmentScoreHabitsOnlyWhenNoStandardDescendants() {
        let rootId = UUID()
        let root = goalWithId(rootId, title: "Pillar", type: .subApex)
        let habit = linkedHabit(to: rootId)
        // Root has no standard descendants → score is the linked-habit average,
        // which for a single habit equals its alignmentContribution.
        let score = GoalEngine.alignmentScore(for: root, in: [root], habits: [habit])
        XCTAssertEqual(try XCTUnwrap(score),
                       HabitEngine.alignmentContribution(habit), accuracy: 0.0001)
    }

    func testAlignmentScoreBlendsGoalAndHabitAtDefaultWeight() {
        let rootId = UUID()
        let root = goalWithId(rootId, title: "Pillar", type: .subApex)
        let goals = [root, goal(title: "A", parent: rootId, progress: 80)]
        let habit = linkedHabit(to: rootId)
        // Default habitWeight 0.3 → goal*0.7 + habit*0.3.
        let contribution = HabitEngine.alignmentContribution(habit)
        let score = GoalEngine.alignmentScore(for: root, in: goals, habits: [habit])
        XCTAssertEqual(try XCTUnwrap(score), 80 * 0.7 + contribution * 0.3, accuracy: 0.0001)
    }

    func testAlignmentScoreNilWhenNeitherGoalsNorHabits() {
        let rootId = UUID()
        let root = goalWithId(rootId, title: "Empty Pillar", type: .subApex)
        // No standard descendants and no linked habits → nothing to score.
        XCTAssertNil(GoalEngine.alignmentScore(for: root, in: [root], habits: []))
    }

    func testAlignmentScoreHonorsCustomHabitWeight() {
        let rootId = UUID()
        let root = goalWithId(rootId, title: "Pillar", type: .subApex)
        let goals = [root, goal(title: "A", parent: rootId, progress: 80)]
        let habit = linkedHabit(to: rootId)
        let contribution = HabitEngine.alignmentContribution(habit)
        // A heavier habit weight shifts the blend toward the habit average.
        let score = GoalEngine.alignmentScore(for: root, in: goals, habits: [habit], habitWeight: 0.6)
        XCTAssertEqual(try XCTUnwrap(score), 80 * 0.4 + contribution * 0.6, accuracy: 0.0001)
    }

    func testAlignmentScoreLeavesOutUnmetHabitInFirstPeriod() throws {
        let rootId = UUID()
        let root = goalWithId(rootId, title: "Pillar", type: .subApex)
        let goals = [root, goal(title: "A", parent: rootId, progress: 80)]
        let today = "2026-06-10"
        let now = try XCTUnwrap(DateFormatting.dateFromString(today))
        func score(_ goals: [Goal], _ habit: Habit) -> Double? {
            GoalEngine.alignmentScore(for: root, in: goals, habits: [habit], now: now)
        }
        for period in [HabitCadencePeriod.daily, .weekly] {
            var habit = Habit(name: "New", cadence: HabitCadence(period: period, target: 1),
                              parentGoalId: rootId, createdDate: today)
            XCTAssertEqual(score(goals, habit), 80)
            XCTAssertNil(score([root], habit))

            habit.completions = [HabitCompletion(date: today)]
            XCTAssertEqual(
                try XCTUnwrap(score(goals, habit)),
                80 * 0.7 + 100 * 0.3, accuracy: 0.0001)
        }
    }

    func testAlignmentScoreIgnoresArchivedHabit() {
        let rootId = UUID()
        let root = goalWithId(rootId, title: "Pillar", type: .subApex)
        let goals = [root, goal(title: "A", parent: rootId, progress: 80)]
        var archived = linkedHabit(to: rootId)
        archived.archivedDate = DateFormatting.todayString()
        // An inactive habit doesn't count, so the score stays the goal-only average.
        let score = GoalEngine.alignmentScore(for: root, in: goals, habits: [archived])
        XCTAssertEqual(try XCTUnwrap(score), 80, accuracy: 0.0001)
    }

    // MARK: - milestoneProgressChanged

    private let milestones = [
        GoalMilestone(title: "5k", completed: true, completedDate: "2026-01-01"),
        GoalMilestone(title: "10k"),
    ]

    func testMilestoneProgressUnchangedWhenNothingEdited() {
        XCTAssertFalse(GoalEngine.milestoneProgressChanged(from: milestones, to: milestones))
        XCTAssertFalse(GoalEngine.milestoneProgressChanged(from: [], to: []))
    }

    func testMilestoneProgressUnchangedByRenameOrReorder() {
        var edited = Array(milestones.reversed())
        edited[0].title = "Ten kilometres"
        XCTAssertFalse(GoalEngine.milestoneProgressChanged(from: milestones, to: edited))
    }

    func testMilestoneProgressChangedByCompleting() {
        var edited = milestones
        edited[1].completed = true
        XCTAssertTrue(GoalEngine.milestoneProgressChanged(from: milestones, to: edited))
    }

    func testMilestoneProgressChangedByReopening() {
        var edited = milestones
        edited[0].completed = false
        XCTAssertTrue(GoalEngine.milestoneProgressChanged(from: milestones, to: edited))
    }

    func testMilestoneProgressChangedByAddingOrRemoving() {
        let added = milestones + [GoalMilestone(title: "Half")]
        XCTAssertTrue(GoalEngine.milestoneProgressChanged(from: milestones, to: added))
        XCTAssertTrue(GoalEngine.milestoneProgressChanged(from: milestones, to: [milestones[0]]))
    }

    // MARK: - Reopening

    func testReopeningCompletedGoalRestoresEarlierProgressAndKeepsHistory() {
        var done = goal(title: "Done", status: .completed)
        done.completedDate = "2026-03-02"
        done.checkIns = [40, 70, 100].map { GoalCheckIn(date: "2026-03-01", progressPct: $0) }

        let reopened = GoalEngine.reopened(done, today: "2026-03-05")

        XCTAssertEqual(reopened.status, .active)
        XCTAssertNil(reopened.completedDate)
        XCTAssertEqual(Array(reopened.checkIns.dropLast()), done.checkIns)
        XCTAssertEqual(reopened.progressPercent, 70)
        XCTAssertEqual(reopened.checkIns.last?.date, "2026-03-05")
        XCTAssertEqual(reopened.checkIns.last?.note, "Reopened goal")

        let vm = GoalEngine.buildGoalsViewModel(from: appData(goals: [reopened]))
        XCTAssertEqual(vm.roots.map(\.id), [done.id])
        XCTAssertTrue(vm.doneGoals.isEmpty)
    }

    func testReopeningCompletedGoalWithOnlyFullCheckInStartsAtZero() {
        let done = goal(title: "Done", status: .completed, progress: 100)

        let reopened = GoalEngine.reopened(done)

        XCTAssertEqual(reopened.progressPercent, 0)
        XCTAssertEqual(reopened.checkIns.count, 2)
    }

    func testReopeningAbandonedPillarReturnsItToTheTreeWithoutCheckIn() {
        let apex = goal(title: "North", type: .apex)
        let pillar = goal(title: "Pillar", type: .subApex, status: .abandoned, parent: apex.id)

        let reopened = GoalEngine.reopened(pillar)

        XCTAssertEqual(reopened.status, .active)
        XCTAssertEqual(reopened.checkIns, pillar.checkIns)
        let vm = GoalEngine.buildGoalsViewModel(from: appData(goals: [apex, reopened]))
        XCTAssertEqual(vm.roots.map(\.id), [pillar.id])
        XCTAssertEqual(vm.childCounts[apex.id], 1)
    }
}

// MARK: - Check-in averaging for the alignment trend

final class GoalEngineCheckInAverageTests: XCTestCase {

    private func goal(checkIns: [(date: String, progress: Double)]) -> Goal {
        var g = Goal(title: "Goal")
        g.checkIns = checkIns.map { GoalCheckIn(date: $0.date, progressPct: $0.progress) }
        return g
    }

    private func day(_ string: String) -> Date {
        DateFormatting.dateFromString(string)!
    }

    /// 2026-12-28 is a Monday, so 2026-12-21 is the Monday before it.
    /// The week that ends at the next Monday boundary is `before: 2026-12-28`.
    func testMondayCheckInDoesNotCountInWeekEndingThatMonday() {
        let goals = [goal(checkIns: [("2026-12-21", 40), ("2026-12-28", 90)])]
        let result = GoalEngine.averageProgressFromCheckIns(goals, before: day("2026-12-28"))
        XCTAssertEqual(result, 40)
    }

    func testSundayCheckInCountsInWeekEndingThatDay() {
        let goals = [goal(checkIns: [("2026-12-27", 55)])]
        let result = GoalEngine.averageProgressFromCheckIns(goals, before: day("2026-12-28"))
        XCTAssertEqual(result, 55)
    }

    /// The week starting Monday 2026-12-28 ends before Monday 2027-01-04.
    func testMondayCheckInCountsInItsOwnWeek() {
        let goals = [goal(checkIns: [("2026-12-21", 40), ("2026-12-28", 90)])]
        let result = GoalEngine.averageProgressFromCheckIns(goals, before: day("2027-01-04"))
        XCTAssertEqual(result, 90)
    }

    func testAveragesLatestCheckInPerGoalAndSkipsGoalsWithoutOne() {
        let goals = [
            goal(checkIns: [("2026-12-20", 20), ("2026-12-25", 60)]),
            goal(checkIns: [("2026-12-30", 99)]),
            goal(checkIns: [("2026-12-10", 40)])
        ]
        let result = GoalEngine.averageProgressFromCheckIns(goals, before: day("2026-12-28"))
        XCTAssertEqual(result, 50)
    }

    func testEmptyGoalsReturnNil() {
        XCTAssertNil(GoalEngine.averageProgressFromCheckIns([], before: day("2026-12-28")))
    }
}

// MARK: - Reflection prompt rotation

final class ReflectionPromptRotationTests: XCTestCase {

    private let pool = ["p0", "p1", "p2", "p3"]

    func testRepeatedTapsCycleThroughEveryPromptBeforeRepeating() {
        var current = ReflectionPrompts.pick(from: pool)
        var seen = [current]
        for _ in 0..<(pool.count - 1) {
            current = ReflectionPrompts.nextPrompt(for: nil, excluding: current, pool: pool)
            seen.append(current)
        }
        XCTAssertEqual(Set(seen), Set(pool))
        XCTAssertEqual(seen, ["p0", "p1", "p2", "p3"])
    }

    func testWrapsAroundToTheStartOfThePool() {
        XCTAssertEqual(ReflectionPrompts.nextPrompt(for: nil, excluding: "p3", pool: pool), "p0")
    }

    func testSkipsRecentlyAnsweredPrompts() {
        let goal = Goal(
            title: "G",
            checkIns: [GoalCheckIn(date: "2026-12-01", promptAnswered: "p1")]
        )
        XCTAssertEqual(ReflectionPrompts.nextPrompt(for: goal, excluding: "p0", pool: pool), "p2")
    }

    func testFallsBackToNextInOrderWhenEveryOtherPromptWasRecent() {
        let goal = Goal(
            title: "G",
            checkIns: pool.dropFirst().map { GoalCheckIn(date: "2026-12-01", promptAnswered: $0) }
        )
        XCTAssertEqual(ReflectionPrompts.nextPrompt(for: goal, excluding: "p0", pool: pool), "p1")
    }

    func testOnePromptPoolReturnsThatPrompt() {
        XCTAssertEqual(ReflectionPrompts.nextPrompt(for: nil, excluding: "only", pool: ["only"]), "only")
        XCTAssertEqual(ReflectionPrompts.nextPrompt(for: nil, excluding: nil, pool: ["only"]), "only")
    }

    func testSameInputGivesSameOutput() {
        XCTAssertEqual(
            ReflectionPrompts.nextPrompt(for: nil, excluding: "p1", pool: pool),
            ReflectionPrompts.nextPrompt(for: nil, excluding: "p1", pool: pool)
        )
    }
}
