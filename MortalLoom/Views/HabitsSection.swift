import SwiftUI

// MARK: - HabitTab

/// User-authored habits and the built-in alcohol, nicotine and sauna trackers.
enum HabitTab: String, CaseIterable, Hashable {
    case myHabits = "My Habits"
    case alcohol = "Alcohol"
    case nicotine = "Nicotine"
    case sauna = "Sauna"

    static let selectedKey = "habits.selectedTab"
    static let showAlcoholKey = "habits.showAlcohol"
    static let showNicotineKey = "habits.showNicotine"
    static let showSaunaKey = "habits.showSauna"
}

/// Pure tab-selection + transient-visibility state for `HabitsPage`.
/// Keeps deep-link focus on a hidden tab temporary without mutating the user's
/// saved tab selection or Settings visibility preferences.
struct HabitTabFocusState: Equatable, Sendable {
    var selectedTab: HabitTab
    var transientTab: HabitTab?
    let showAlcohol: Bool
    let showNicotine: Bool
    let showSauna: Bool

    var effectiveTab: HabitTab { transientTab ?? selectedTab }

    var visibleTabs: [HabitTab] {
        var tabs: [HabitTab] = [.myHabits]
        if showAlcohol || transientTab == .alcohol { tabs.append(.alcohol) }
        if showNicotine || transientTab == .nicotine { tabs.append(.nicotine) }
        if showSauna || transientTab == .sauna { tabs.append(.sauna) }
        return tabs
    }

    func isTabEnabled(_ tab: HabitTab) -> Bool {
        switch tab {
        case .myHabits: true
        case .alcohol: showAlcohol
        case .nicotine: showNicotine
        case .sauna: showSauna
        }
    }

    mutating func focus(_ tab: HabitTab) {
        if isTabEnabled(tab) {
            transientTab = nil
            selectedTab = tab
        } else {
            transientTab = tab
        }
    }

    mutating func clearTransient() {
        transientTab = nil
    }
}

// MARK: - HabitsPage

/// Top-level Habits page. Tabbed so the user lands back on whichever tracker
/// they used last. Built-in trackers can be hidden via Settings.
struct HabitsPage: View {
    @AppStorage(HabitTab.selectedKey) private var selectedTab: HabitTab = .myHabits
    @AppStorage(HabitTab.showAlcoholKey) private var showAlcohol: Bool = true
    @AppStorage(HabitTab.showNicotineKey) private var showNicotine: Bool = true
    @AppStorage(HabitTab.showSaunaKey) private var showSauna: Bool = true
    @State private var transientTab: HabitTab?

    private var focusState: HabitTabFocusState {
        HabitTabFocusState(
            selectedTab: selectedTab,
            transientTab: transientTab,
            showAlcohol: showAlcohol,
            showNicotine: showNicotine,
            showSauna: showSauna
        )
    }

    private var visibleTabs: [HabitTab] { focusState.visibleTabs }

    private var effectiveTab: HabitTab { focusState.effectiveTab }

    private func focusHabitTab(_ tab: HabitTab) {
        var state = focusState
        state.focus(tab)
        transientTab = state.transientTab
        selectedTab = state.selectedTab
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                if visibleTabs.count > 1 {
                    tabPicker
                }

                switch effectiveTab {
                case .myHabits:
                    HabitsSection()
                case .alcohol:
                    AlcoholView()
                case .nicotine:
                    NicotineView()
                case .sauna:
                    SaunaView()
                }
            }
            .padding(.vertical)
        }
        .background(Color.bg)
        .task {
            applyLaunchArg()
            if let tab = NavigationFocus.consumeHabitTab() {
                focusHabitTab(tab)
            }
            clampToVisibleTab()
        }
        .onDisappear {
            transientTab = nil
        }
        .onChange(of: visibleTabs) { _, _ in
            clampToVisibleTab()
        }
        .onReceive(NotificationCenter.default.publisher(for: .focusHabitTab)) { notif in
            guard let raw = notif.object as? String,
                  let rawTab = HabitTab(rawValue: raw),
                  let tab = NavigationFocus.consumeHabitTab(matching: rawTab) else { return }
            focusHabitTab(tab)
        }
    }

    private var tabPicker: some View {
        Picker("Habit Tab", selection: Binding(
            get: { effectiveTab },
            set: { newTab in
                transientTab = nil
                selectedTab = newTab
            }
        )) {
            ForEach(visibleTabs, id: \.self) { tab in
                Text(tab.rawValue).tag(tab)
            }
        }
        .pickerStyle(.segmented)
        .padding(.horizontal)
    }

    private func applyLaunchArg() {
        guard let arg = AppConstants.startHabitTab,
              let tab = HabitTab.allCases.first(where: { $0.rawValue.lowercased() == arg }),
              tab != selectedTab else { return }
        selectedTab = tab
    }

    /// Drop back to My Habits if the persisted tab was just hidden in Settings.
    private func clampToVisibleTab() {
        guard !visibleTabs.contains(selectedTab) else { return }
        selectedTab = .myHabits
    }
}

// MARK: - HabitsSection

/// Custom-habit tracker — the body content of the Habits page.
/// Shows Habitica-style cards with streak, cadence, and a tap-to-complete action.
/// Precomputed per-habit stats. Cached in loadData so we don't re-run the
/// streak/hit-rate loops on every body render.
struct HabitStats: Sendable {
    let streak: Int
    let hitRate30d: Double
    let todayCount: Int
}

struct HabitsSection: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var habits: [Habit] = []
    @State private var goals: [Goal] = []
    @State private var habitStats: [UUID: HabitStats] = [:]
    @State private var editingHabit: Habit?
    @State private var expandedCalendarIDs: Set<UUID> = []
    @State private var showingAdd = false
    @State private var toastMessage: String?
    @State private var confirmDelete: Habit?
    @State private var apexGoal: Goal?
    @State private var showDailyNudge = false
    @State private var savingNudge = false
    @State private var showSaveFailure = false
    /// Rate-limits the daily nudge to once per calendar day. The stored
    /// value is a `YYYY-MM-DD` string so it auto-resets at midnight without
    /// any explicit clearing.
    static let dailyNudgeDismissedOnKey = "habits.dailyNudgeDismissedOn"
    @AppStorage(Self.dailyNudgeDismissedOnKey) private var nudgeDismissedOn: String = ""

    var body: some View {
        VStack(spacing: 12) {
            header

            if habits.isEmpty {
                emptyState
            } else {
                ForEach(activeHabits) { habit in
                    VStack(alignment: .leading, spacing: 0) {
                        habitCard(habit)
                        DisclosureGroup("Streak calendar", isExpanded: calendarBinding(habit.id)) {
                            if expandedCalendarIDs.contains(habit.id) {
                                HabitStreakCalendarView(periods: HabitStreakCalendar.periods(for: habit),
                                                        cadence: habit.cadence.period,
                                                        onLog: { logCompletion(habit, on: $0) },
                                                        onRemove: { removeLatestCompletion(habit, on: $0) })
                                    .padding(.top, 6)
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .accessibilityHint("Shows recent activity and which periods met the target")
                    }
                }

                if !archivedHabits.isEmpty {
                    archivedSection
                }
            }
        }
        .task { await loadData() }
        .onReceive(NotificationCenter.default.publisher(for: .dataDidSync)) { _ in
            Task { await loadData() }
        }
        .sheet(isPresented: $showingAdd) {
            HabitEditSheet(habit: nil, goals: goals) { newHabit in
                let saved = await DataStore.shared.addHabit(newHabit)
                await loadData()
                return saved
            }
        }
        .sheet(item: $editingHabit) { habit in
            HabitEditSheet(habit: habit, goals: goals, onSave: { updated in
                let saved = await DataStore.shared.updateHabit(updated, replacing: habit)
                await loadData()
                return saved
            }, onDelete: {
                confirmDelete = habit
            })
        }
        .alert("Delete habit?", isPresented: Binding(
            get: { confirmDelete != nil },
            set: { if !$0 { confirmDelete = nil } }
        )) {
            Button("Delete", role: .destructive) {
                if let h = confirmDelete {
                    Task {
                        await refreshAfterSave(DataStore.shared.removeHabit(id: h.id))
                    }
                }
                confirmDelete = nil
            }
            Button("Cancel", role: .cancel) { confirmDelete = nil }
        } message: {
            Text("This removes the habit and all its completions.")
        }
        .alert("Couldn’t save this change", isPresented: $showSaveFailure) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Check the latest habit and try again after syncing.")
        }
        .toast($toastMessage)
        .overlay(alignment: .bottom) {
            if showDailyNudge, let apex = apexGoal {
                DailyNudgeCard(
                    apexTitle: apex.title,
                    onRate: { logNudgeReflection(apex: apex, rating: $0) },
                    onDismiss: dismissNudge
                )
                .disabled(savingNudge)
                .padding(.horizontal)
                .padding(.bottom, 12)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(reduceMotion ? nil : .spring(response: 0.35, dampingFraction: 0.85), value: showDailyNudge)
    }

    // MARK: Data loading

    private func loadData() async {
        let data = await DataStore.shared.getData()
        habits = data.habits
        goals = data.goals
        apexGoal = data.goals.activeApex
        let now = Date()
        var stats: [UUID: HabitStats] = [:]
        for h in data.habits where h.isActive {
            stats[h.id] = HabitStats(
                streak: HabitEngine.currentStreak(h, now: now),
                hitRate30d: HabitEngine.targetHitRate(h, windowDays: 30, now: now),
                todayCount: HabitEngine.completionsInPeriod(h, containing: now)
            )
        }
        habitStats = stats
    }

    private func apexNeedsReflectionToday() -> Bool {
        guard let apex = apexGoal else { return false }
        let today = DateFormatting.todayString()
        return !apex.checkIns.contains { $0.isReflection && $0.date == today }
    }

    private func logNudgeReflection(apex: Goal, rating: Int) {
        guard !savingNudge else { return }
        savingNudge = true
        var updated = apex
        updated.checkIns.append(GoalCheckIn(
            progressPct: 0,
            note: "",
            alignmentRating: rating,
            promptAnswered: ReflectionPrompts.dailyNudge
        ))
        Task {
            defer { savingNudge = false }
            guard await refreshAfterSave(DataStore.shared.updateGoal(updated, replacing: apex)) else { return }
            dismissNudge()
        }
    }

    private func dismissNudge() {
        nudgeDismissedOn = DateFormatting.todayString()
        showDailyNudge = false
    }

    private var activeHabits: [Habit] {
        habits.filter { $0.isActive }
    }

    private var archivedHabits: [Habit] {
        habits.filter { !$0.isActive }
    }

    // MARK: Subviews

    private var header: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("My Habits")
                    .font(.headline)
                    .foregroundColor(.textPrimary)
                Text("Daily engagement for your goals")
                    .font(.caption)
                    .foregroundColor(.textSecondary)
            }
            Spacer()
            Button {
                showingAdd = true
            } label: {
                Label("Add", systemImage: "plus.circle.fill")
                    .font(.subheadline)
            }
        }
        .padding(.horizontal)
    }

    @ViewBuilder
    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "repeat.circle")
                .font(.system(size: 44))
                .foregroundColor(.textMuted)
            Text("No habits yet")
                .font(.headline)
                .foregroundColor(.textPrimary)
            Text("Habits are the daily actions that move you toward your goals — writing, meditation, exercise, reading. Link each one to a goal or life pillar so its streak health contributes to your alignment score.")
                .font(.caption)
                .foregroundColor(.textSecondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 24)
            Button {
                showingAdd = true
            } label: {
                Label("Add your first habit", systemImage: "plus.circle.fill")
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(LinearGradient.proBrand)
                    .foregroundColor(.white)
                    .cornerRadius(8)
            }
            .padding(.top, 4)
        }
        .padding(.vertical, 32)
        .frame(maxWidth: .infinity)
        // Hero glyph is a fixed 44pt; cap the surrounding copy's Dynamic Type
        // growth so the empty state stays balanced beyond AX3.
        .dynamicTypeSize(...DynamicTypeSize.accessibility3)
        .cardStyle()
    }

    private func habitCard(_ habit: Habit) -> some View {
        let stats = habitStats[habit.id] ?? HabitStats(streak: 0, hitRate30d: 0, todayCount: 0)
        let streak = stats.streak
        let hitRate = stats.hitRate30d
        let todayCount = stats.todayCount
        let target = habit.cadence.target
        let hitToday = todayCount >= target
        let weekly = habit.cadence.period == .weekly
        let streakUnit = weekly ? (streak == 1 ? "week" : "weeks") : (streak == 1 ? "day" : "days")

        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 12) {
                habitIcon(habit)

                VStack(alignment: .leading, spacing: 2) {
                    Text(habit.name)
                        .font(.headline)
                        .foregroundColor(.textPrimary)
                    HStack(spacing: 6) {
                        Text(habit.cadence.label)
                            .font(.caption)
                            .foregroundColor(.textSecondary)
                        if habit.kind == .negative {
                            Text("• Break")
                                .font(.caption)
                                .foregroundColor(.warning)
                        }
                    }
                    if let parentId = habit.parentGoalId,
                       let parent = goals.first(where: { $0.id == parentId }) {
                        HStack(spacing: 4) {
                            Image(systemName: parent.goalType?.icon ?? "target")
                                .font(.caption2)
                            Text(parent.title)
                                .font(.caption2)
                                .lineLimit(1)
                        }
                        .foregroundColor(.accentColor)
                    }
                }

                Spacer()

                completeButton(habit, hitToday: hitToday, todayCount: todayCount, target: target)
            }

            HStack(spacing: 14) {
                statChip(icon: "flame.fill", value: "\(streak)", label: streakUnit, color: streak > 0 ? .orange : .textMuted)
                statChip(icon: "chart.line.uptrend.xyaxis", value: "\(Int(hitRate))%", label: "30d", color: .accentColor)
                if target > 1 {
                    statChip(icon: "target", value: "\(todayCount)/\(target)", label: weekly ? "this week" : "today", color: hitToday ? .success : .textMuted)
                }
                Spacer()
            }
        }
        .padding()
        .cardStyle()
        .contextMenu {
            Button {
                editingHabit = habit
            } label: {
                Label("Edit", systemImage: "pencil")
            }
            if let latest = HabitEngine.latestCompletionInPeriod(habit, containing: Date()) {
                Button {
                    undoLastCompletion(habit, completion: latest)
                } label: {
                    Label("Undo last check-off", systemImage: "arrow.uturn.backward")
                }
            }
            Button(role: .destructive) {
                confirmDelete = habit
            } label: {
                Label("Delete", systemImage: "trash")
            }
        }
        .onTapGesture { editingHabit = habit }
        .accessibilityAddTraits(.isButton)
        .accessibilityHint("Opens the habit editor")
    }

    private func calendarBinding(_ habitID: UUID) -> Binding<Bool> {
        Binding(
            get: { expandedCalendarIDs.contains(habitID) },
            set: { isExpanded in
                if isExpanded { expandedCalendarIDs.insert(habitID) }
                else { expandedCalendarIDs.remove(habitID) }
            }
        )
    }

    private func habitIcon(_ habit: Habit) -> some View {
        ZStack {
            Circle()
                .fill(habit.color.opacity(0.15))
                .frame(width: 44, height: 44)
            Image(systemName: habit.icon)
                .font(.title3)
                .foregroundColor(habit.color)
        }
    }

    private func completeButton(_ habit: Habit, hitToday: Bool, todayCount: Int, target: Int) -> some View {
        Button {
            completeHabit(habit)
        } label: {
            ZStack {
                Circle()
                    .fill(hitToday ? Color.success : Color.bgInput)
                    .frame(width: 44, height: 44)
                Image(systemName: hitToday ? "checkmark" : "plus")
                    .font(.system(size: 18, weight: .bold))
                    .foregroundColor(hitToday ? .white : .accentColor)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(hitToday
                            ? "\(habit.name) complete for \(habit.cadence.period == .weekly ? "this week" : "today")"
                            : "Complete \(habit.name)")
    }

    private func statChip(icon: String, value: String, label: String, color: Color) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon)
                .font(.caption2)
                .foregroundColor(color)
            Text(value)
                .font(.caption).fontWeight(.semibold)
                .monospacedDigit()
                .foregroundColor(.textPrimary)
            Text(label)
                .font(.caption2)
                .foregroundColor(.textMuted)
        }
    }

    @ViewBuilder
    private var archivedSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            SectionLabel(text: "ARCHIVED")
            ForEach(archivedHabits) { habit in
                HStack {
                    Image(systemName: habit.icon)
                        .foregroundColor(.textMuted)
                    Text(habit.name)
                        .foregroundColor(.textSecondary)
                    Spacer()
                    Text("\(habit.completions.count) completions")
                        .font(.caption)
                        .foregroundColor(.textMuted)
                }
                .padding(10)
                .cardStyle()
                .onTapGesture { editingHabit = habit }
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(.isButton)
                .accessibilityHint("Opens the habit editor")
            }
        }
    }

    // MARK: Actions

    @discardableResult
    private func refreshAfterSave(_ saved: Bool) async -> Bool {
        await loadData()
        if !saved { showSaveFailure = true }
        return saved
    }

    private func undoLastCompletion(_ habit: Habit, completion: HabitCompletion) {
        Task {
            await refreshAfterSave(DataStore.shared.removeHabitCompletion(habitId: habit.id, completionId: completion.id))
        }
    }

    private func logCompletion(_ habit: Habit, on day: Date) {
        let completion = HabitCompletion(date: DateFormatting.dateString(day), count: 1, note: "")
        Task {
            await refreshAfterSave(DataStore.shared.logHabitCompletion(habitId: habit.id, completion: completion))
        }
    }

    private func removeLatestCompletion(_ habit: Habit, on day: Date) {
        guard let latest = HabitEngine.latestCompletion(habit, onDate: DateFormatting.dateString(day)) else { return }
        undoLastCompletion(habit, completion: latest)
    }

    private func completeHabit(_ habit: Habit) {
        let todayStr = DateFormatting.todayString()
        let completion = HabitCompletion(date: todayStr, count: 1, note: "")
        Task {
            let saved = await DataStore.shared.logHabitCompletion(habitId: habit.id, completion: completion)
            guard await refreshAfterSave(saved) else { return }
            await MainActor.run {
                // Shared toast (Theme.swift) auto-clears and shows a
                // checkmark icon, so the message is just the habit name.
                showToast($toastMessage, message: habit.name, duration: 1.5)
                if apexGoal != nil
                    && apexNeedsReflectionToday()
                    && nudgeDismissedOn != todayStr {
                    showDailyNudge = true
                }
            }
        }
    }
}

// MARK: - DailyNudgeCard

/// Three-tap reflection card shown after a habit completion — Yes / Partially /
/// No map to alignment ratings 8 / 5 / 2. Rate-limited to once per calendar day
/// via `HabitsSection.nudgeDismissedOn`.
private struct DailyNudgeCard: View {
    let apexTitle: String
    let onRate: (Int) -> Void
    let onDismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "crown.fill")
                    .foregroundStyle(LinearGradient(
                        colors: [.yellow, .orange],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ))
                Text("Daily check")
                    .font(.caption).fontWeight(.bold)
                    .foregroundColor(.textSecondary)
                    .tracking(1)
                Spacer()
                Button {
                    onDismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption2)
                        .foregroundColor(.textMuted)
                        .padding(6)
                        .background(Color.bgInput)
                        .clipShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss daily check")
            }

            Text("Did today move toward \(apexTitle)?")
                .font(.subheadline).fontWeight(.semibold)
                .foregroundColor(.textPrimary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 8) {
                nudgeButton(label: "Yes", rating: 8, color: .success)
                nudgeButton(label: "Partially", rating: 5, color: .warning)
                nudgeButton(label: "No", rating: 2, color: .danger)
            }
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardStyle(border: .accentColor.opacity(0.3))
        .shadow(color: .black.opacity(0.15), radius: 10, x: 0, y: 4)
    }

    private func nudgeButton(label: String, rating: Int, color: Color) -> some View {
        Button { onRate(rating) } label: {
            Text(label)
                .font(.caption).fontWeight(.semibold)
                .foregroundColor(color)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
                .background(color.opacity(0.12))
                .cornerRadius(8)
        }
        .buttonStyle(.plain)
    }
}

// MARK: - HabitEditSheet

struct HabitEditSheet: View {
    let habit: Habit?
    let goals: [Goal]
    let onSave: (Habit) async -> Bool
    let onDelete: (() -> Void)?
    /// Non-nil when this sheet was opened to accept a `GenomeAction`. The
    /// banner appears at the top and the evidence is attached on save. The
    /// sheet treats this as a "new" form (no archive/delete sections,
    /// "Suggested Habit" title) regardless of whether `habit` is nil.
    let prefillEvidence: GeneticEvidence?

    @Environment(\.dismiss) private var dismiss
    @State private var isSaving = false
    @State private var saveRefused = false
    @State private var name: String
    @State private var detail: String
    @State private var icon: String
    @State private var colorHex: String
    @State private var category: HabitCategory
    @State private var kind: HabitKind
    @State private var cadencePeriod: HabitCadencePeriod
    @State private var cadenceTarget: Int
    @State private var parentGoalId: UUID?
    @State private var archived: Bool

    /// True when this sheet is editing an existing saved habit (vs creating
    /// a new one, even one prefilled from a genome action).
    private var isEditingExisting: Bool { habit != nil && prefillEvidence == nil }

    /// Provenance shown on the banner. Prefer the prefill payload (a fresh
    /// suggestion in flight) over an already-saved habit's stored evidence —
    /// they refer to the same finding and the prefill text is canonical.
    private var displayEvidence: GeneticEvidence? {
        prefillEvidence ?? habit?.geneticEvidence
    }

    init(
        habit: Habit?,
        goals: [Goal],
        defaultParentGoalId: UUID? = nil,
        prefillEvidence: GeneticEvidence? = nil,
        onSave: @escaping (Habit) async -> Bool,
        onDelete: (() -> Void)? = nil
    ) {
        self.habit = habit
        self.goals = goals
        self.prefillEvidence = prefillEvidence
        self.onSave = onSave
        self.onDelete = onDelete
        _name = State(initialValue: habit?.name ?? "")
        _detail = State(initialValue: habit?.detail ?? "")
        _icon = State(initialValue: habit?.icon ?? "checkmark.circle")
        _colorHex = State(initialValue: habit?.colorHex ?? "#4C8BF5")
        _category = State(initialValue: habit?.category ?? .general)
        _kind = State(initialValue: habit?.kind ?? .positive)
        _cadencePeriod = State(initialValue: habit?.cadence.period ?? .daily)
        _cadenceTarget = State(initialValue: habit?.cadence.target ?? 1)
        // New habits opened from a pillar dashboard default to that pillar as
        // their parent goal; existing habits keep their saved link (even if nil,
        // so editing never silently re-parents an intentionally unlinked habit).
        _parentGoalId = State(initialValue: habit == nil ? defaultParentGoalId : habit?.parentGoalId)
        _archived = State(initialValue: habit?.archivedDate != nil)
    }

    private let iconOptions: [String] = [
        "checkmark.circle", "pencil", "book", "music.note",
        "figure.run", "heart.fill", "leaf.fill", "brain.head.profile",
        "paintbrush", "guitars", "camera", "moon.stars",
        "fork.knife", "drop.fill", "dumbbell", "flame.fill"
    ]

    private let colorOptions: [String] = [
        "#4C8BF5", "#8B5CF6", "#EC4899", "#EF4444",
        "#F59E0B", "#10B981", "#06B6D4", "#6366F1"
    ]

    private var parentCandidates: [Goal] {
        goals.filter { $0.status == .active }
    }

    var body: some View {
        NavigationStack {
            Form {
                if let evidence = displayEvidence {
                    Section {
                        GeneticEvidenceBanner(evidence: evidence, dismiss: dismiss)
                    }
                }

                Section("Habit") {
                    TextField("Name (e.g. Write 500 words)", text: $name)
                    TextField("Notes (optional)", text: $detail, axis: .vertical)
                        .lineLimit(2...4)
                }

                Section("Icon & Color") {
                    iconPicker
                    colorPicker
                }

                Section("Type") {
                    Picker("Build or Break", selection: $kind) {
                        ForEach(HabitKind.allCases, id: \.self) { k in
                            Label(k.label, systemImage: k.icon).tag(k)
                        }
                    }
                    .pickerStyle(.segmented)

                    Picker("Category", selection: $category) {
                        ForEach(HabitCategory.allCases, id: \.self) { c in
                            Label(c.label, systemImage: c.icon).tag(c)
                        }
                    }
                }

                Section("Cadence") {
                    Picker("Period", selection: $cadencePeriod) {
                        Text("Daily").tag(HabitCadencePeriod.daily)
                        Text("Weekly").tag(HabitCadencePeriod.weekly)
                    }
                    .pickerStyle(.segmented)

                    Stepper(value: $cadenceTarget, in: 1...30) {
                        HStack {
                            Text(cadencePeriod == .daily ? "Times per day" : "Times per week")
                            Spacer()
                            Text("\(cadenceTarget)")
                                .foregroundColor(.secondary)
                        }
                    }
                }

                Section("Link to goal") {
                    Picker("Parent goal", selection: $parentGoalId) {
                        Text("None").tag(UUID?.none)
                        ForEach(parentCandidates, id: \.id) { g in
                            Text(g.title).tag(UUID?.some(g.id))
                        }
                    }
                    Text("Linked habits contribute to the alignment score of their parent goal or life pillar.")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }

                if isEditingExisting {
                    Section("Archive") {
                        Toggle("Archived", isOn: $archived)
                        Text("Archived habits stop contributing to alignment but keep their history.")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }

                    if onDelete != nil {
                        Section {
                            Button(role: .destructive) {
                                onDelete?()
                                dismiss()
                            } label: {
                                Label("Delete Habit", systemImage: "trash")
                                    .frame(maxWidth: .infinity)
                            }
                        }
                    }
                }
            }
            .macGroupedFormStyle()
            .sheetScrollProgress()
            .navigationTitle(prefillEvidence != nil ? "Suggested Habit" : (habit == nil ? "New Habit" : "Edit Habit"))
            .inlineNavigationTitle()
            .macSheetFrame()
            .saveRefusedNotice(saveRefused)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save() }
                        .disabled(isSaving || name.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
    }

    @ViewBuilder
    private var iconPicker: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 10) {
                ForEach(iconOptions, id: \.self) { option in
                    Button {
                        icon = option
                    } label: {
                        Image(systemName: option)
                            .font(.title3)
                            .frame(width: 40, height: 40)
                            .background(icon == option ? Color.accentColor.opacity(0.2) : Color.bgInput)
                            .foregroundColor(icon == option ? .accentColor : .textSecondary)
                            .cornerRadius(8)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    @ViewBuilder
    private var colorPicker: some View {
        HStack(spacing: 10) {
            ForEach(colorOptions, id: \.self) { hex in
                Button {
                    colorHex = hex
                } label: {
                    Circle()
                        .fill(Color(hex: hex) ?? .accentColor)
                        .frame(width: 32, height: 32)
                        .overlay(
                            Circle()
                                .stroke(colorHex == hex ? Color.textPrimary : Color.clear, lineWidth: 2)
                        )
                }
                .buttonStyle(.plain)
            }
            Spacer()
        }
    }

    private func save() {
        // For prefilled-suggested flow, always create a fresh Habit (don't
        // reuse the prefill habit's id) so saving doesn't accidentally
        // overwrite a real existing habit.
        var result: Habit
        if isEditingExisting, let h = habit {
            result = h
        } else {
            result = Habit(name: name)
            if let evidence = prefillEvidence {
                result.geneticEvidence = evidence
            }
        }
        result.name = name.trimmingCharacters(in: .whitespaces)
        result.detail = detail.trimmingCharacters(in: .whitespaces)
        result.icon = icon
        result.colorHex = colorHex
        result.category = category
        result.kind = kind
        result.cadence = HabitCadence(period: cadencePeriod, target: cadenceTarget)
        result.parentGoalId = parentGoalId
        if archived && result.archivedDate == nil {
            result.archivedDate = DateFormatting.todayString()
        } else if !archived {
            result.archivedDate = nil
        }
        commitSheetSave(saving: $isSaving, refused: $saveRefused, dismiss: dismiss) { await onSave(result) }
    }
}
