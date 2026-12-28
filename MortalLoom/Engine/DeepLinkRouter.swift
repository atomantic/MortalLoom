import Foundation

// MARK: - DeepLinkRoute

/// Typed routes the app can deep-link to from notifications, widget taps,
/// and `mortalloom://` URLs. Pure value type — parsing is handled by
/// `DeepLinkRouter.parse(_:)`.
///
/// Sheet-presenting routes (goal edit, goal reflect, weekly review, monthly
/// rethink) navigate to the owning page AND queue + post a request the
/// destination view consumes to open the target sheet — see
/// `applySideEffects()`.
enum DeepLinkRoute: Equatable, Sendable {
    /// Navigate to the given page without opening any sheet.
    case page(AppPage)
    /// Open the goal-edit sheet for a specific goal (or the pillar dashboard
    /// if the goal is a sub-apex — decided by the view layer which has the
    /// full goal list).
    case goalEdit(UUID)
    /// Open the check-in / reflect sheet for a specific goal.
    case goalReflect(UUID)
    /// Trigger the weekly review sheet.
    case weeklyReview
    /// Trigger the monthly rethink sheet.
    case monthlyRethink
    /// Legacy `mortalloom://substances` alias — navigate to Habits with the
    /// alcohol tab pre-selected. Kept as a distinct case (rather than a plain
    /// `.page(.habits)`) so `parse(_:)` stays pure: the tab-selection side
    /// effect is applied by the call site, the same way `.goalReflect` posts
    /// its notification there.
    case substancesAlias

    var targetPage: AppPage {
        switch self {
        case .page(let page): page
        case .goalEdit, .goalReflect: .goals
        case .weeklyReview, .monthlyRethink: .overview
        case .substancesAlias: .habits
        }
    }

    /// Apply the non-navigation side effects a route implies — queueing and
    /// posting the sheet-open requests the destination views consume (goal
    /// edit, goal reflect, weekly review, monthly rethink) and pre-selecting
    /// the Habits alcohol tab. The queued `NavigationFocus` target covers a
    /// destination view that hasn't mounted yet; callers must navigate (and
    /// clear superseded targets) first. Keeps the dispatch in one place so the
    /// `onOpenURL` handler and the notification-tap handler stay identical:
    /// they navigate via `targetPage`, then call this. `parse(_:)` itself stays
    /// pure; the effects live here, at the call site.
    @MainActor
    func applySideEffects(center: NotificationCenter = .default) {
        switch self {
        case .goalEdit(let id):
            NavigationFocus.queue(.goalEdit(id))
            center.post(name: .openGoalEdit, object: id)
        case .goalReflect(let id):
            NavigationFocus.queue(.goalReflect(id))
            center.post(name: .openGoalReflect, object: id)
        case .weeklyReview:
            NavigationFocus.queue(.weeklyReview)
            center.post(name: .openWeeklyReview, object: nil)
        case .monthlyRethink:
            NavigationFocus.queue(.monthlyRethink)
            center.post(name: .openMonthlyRethink, object: nil)
        case .substancesAlias:
            // Legacy mortalloom://substances alias — land on the alcohol tab.
            UserDefaults.standard.set(HabitTab.alcohol.rawValue, forKey: HabitTab.selectedKey)
        case .page:
            // The newest link wins, even over a sheet queued for the same page.
            NavigationFocus.clear()
        }
    }
}

// MARK: - DeepLinkRouter

/// Maps `mortalloom://` URLs to typed `DeepLinkRoute` values. Invalid URLs
/// return nil. Pure — no side effects. The legacy `mortalloom://substances`
/// alias maps to `.substancesAlias`; the call site is responsible for
/// pre-selecting the Habits alcohol tab. Supported URL shapes:
///
/// - `mortalloom://overview` / `mortalloom://goals` / `mortalloom://reflections`
///   / `mortalloom://reports` / `mortalloom://calendar` / `mortalloom://habits`
///   / `mortalloom://body` / `mortalloom://sleep` / `mortalloom://blood`
///   / `mortalloom://lifestyle` / `mortalloom://genome` / `mortalloom://settings`
/// - `mortalloom://goal/<uuid>` — open goal edit sheet
/// - `mortalloom://goal/<uuid>/reflect` — open reflection / check-in sheet
/// - `mortalloom://review/weekly` — open weekly review flow
/// - `mortalloom://review/monthly` — open monthly rethink flow
enum DeepLinkRouter {
    static func parse(_ url: URL) -> DeepLinkRoute? {
        guard url.scheme?.lowercased() == "mortalloom" else { return nil }
        // URL.host is the first segment after `//`; pathComponents starts
        // with "/". Normalise into a single lowercase segment list so the
        // match order below doesn't care where the first word lands.
        var segments: [String] = []
        if let host = url.host, !host.isEmpty { segments.append(host.lowercased()) }
        for component in url.pathComponents where component != "/" {
            segments.append(component.lowercased())
        }
        guard let head = segments.first else { return nil }

        switch head {
        case "review":
            if segments.count > 1 {
                if segments[1] == "weekly" { return .weeklyReview }
                if segments[1] == "monthly" { return .monthlyRethink }
            }
            return nil

        case "goal":
            guard segments.count >= 2, let id = UUID(uuidString: segments[1]) else {
                return nil
            }
            if segments.count >= 3, segments[2] == "reflect" {
                return .goalReflect(id)
            }
            return .goalEdit(id)

        default:
            // Legacy alias for widgets / shortcuts still using
            // mortalloom://substances — land on the alcohol tab in Habits.
            // The tab-selection side effect lives at the call site.
            if head == "substances" {
                return .substancesAlias
            }
            if let page = AppPage.allCases.first(where: { $0.title.lowercased() == head }) {
                return .page(page)
            }
            return nil
        }
    }
}

// MARK: - Notification names

extension Notification.Name {
    static let navigateToPage = Notification.Name("navigateToPage")
    /// Posted with a `UUID` object to request the edit sheet (or pillar
    /// dashboard, for a life-pillar sub-apex) for a specific goal. GoalsView
    /// observes this and opens the queued target once data has loaded. Used by the
    /// `mortalloom://goal/<uuid>` deep link from notifications and widgets.
    static let openGoalEdit = Notification.Name("openGoalEdit")
    /// Posted with a `UUID` object to request the check-in / reflect sheet
    /// for a specific goal. GoalsView observes this and opens the sheet once
    /// data has loaded. Used by the widget tap-through flow.
    static let openGoalReflect = Notification.Name("openGoalReflect")
    /// Posted (no object) to request the weekly review sheet. OverviewView
    /// observes this and opens the sheet. Used by the weekly-review reminder
    /// notification (`mortalloom://review/weekly`).
    static let openWeeklyReview = Notification.Name("openWeeklyReview")
    /// Posted (no object) to request the monthly rethink sheet. OverviewView
    /// observes this and opens the sheet. Used by the monthly-rethink reminder
    /// notification (`mortalloom://review/monthly`).
    static let openMonthlyRethink = Notification.Name("openMonthlyRethink")
    /// Posted with a `String` object (rsid / findingKey) to request the
    /// `GenomeDetailSheet` for a specific finding. GenomeView observes this
    /// and opens the matching marker / ClinVar hit / APOE result once its
    /// scan data has loaded. Used by the "🧬 Suggested by your DNA" banner
    /// on Habit/Goal edit sheets to tap back to the originating finding.
    static let openGenomeFinding = Notification.Name("openGenomeFinding")
    /// Posted with a `String` object (canonical `BloodMarkerRef.key`) to switch
    /// `BloodPage` to `.tests` and focus that marker in `BloodView` /
    /// `BloodTestFormView`.
    static let focusBloodMarker = Notification.Name("focusBloodMarker")
    /// Posted with a `String` object (`LifestyleField.rawValue`) to scroll
    /// `LifestyleView` to the matching questionnaire row.
    static let focusLifestyleField = Notification.Name("focusLifestyleField")
    /// Posted with a `String` object (`HabitTab.rawValue`) to switch
    /// `HabitsPage` to the requested tab (e.g. `.alcohol` for `.alcoholIntake`).
    static let focusHabitTab = Notification.Name("focusHabitTab")
}

// MARK: - NavigationFocus

/// Pending focus targets queued before a destination view mounts (cold
/// navigation). The sender stores the target before posting `.navigateToPage`
/// and the focus notification; the destination view consumes it either in
/// `.onReceive` (warm) or `.task`/`.onAppear` (cold).
@MainActor
enum NavigationFocus {
    enum PendingTarget: Equatable {
        case bloodMarker(String)
        case lifestyleField(LifestyleField)
        case habitTab(HabitTab)
        case goalEdit(UUID)
        case goalReflect(UUID)
        case weeklyReview
        case monthlyRethink

        var targetPage: AppPage {
            switch self {
            case .bloodMarker: .blood
            case .lifestyleField: .lifestyle
            case .habitTab: .habits
            case .goalEdit, .goalReflect: .goals
            case .weeklyReview, .monthlyRethink: .overview
            }
        }
    }

    private(set) static var pendingTarget: PendingTarget?

    static var pendingBloodMarkerKey: String? {
        if case .bloodMarker(let key) = pendingTarget { return key }
        return nil
    }

    static var pendingLifestyleField: LifestyleField? {
        if case .lifestyleField(let field) = pendingTarget { return field }
        return nil
    }

    static var pendingHabitTab: HabitTab? {
        if case .habitTab(let tab) = pendingTarget { return tab }
        return nil
    }

    static func queue(_ target: PendingTarget) {
        pendingTarget = target
    }

    static func clear() {
        pendingTarget = nil
    }

    /// Invalidates any pending focus whose destination page does not match a
    /// superseding navigation request.
    static func clearIfSuperseded(navigatingTo page: AppPage?) {
        if let pendingTarget, pendingTarget.targetPage != page {
            self.pendingTarget = nil
        }
    }

    static func consumeBloodMarkerKey(matching key: String? = nil) -> String? {
        guard case .bloodMarker(let pending) = pendingTarget else { return nil }
        if let key, pending != key { return nil }
        pendingTarget = nil
        return pending
    }

    static func consumeLifestyleField(matching field: LifestyleField? = nil) -> LifestyleField? {
        guard case .lifestyleField(let pending) = pendingTarget else { return nil }
        if let field, pending != field { return nil }
        pendingTarget = nil
        return pending
    }

    static func consumeHabitTab(matching tab: HabitTab? = nil) -> HabitTab? {
        guard case .habitTab(let pending) = pendingTarget else { return nil }
        if let tab, pending != tab { return nil }
        pendingTarget = nil
        return pending
    }

    static func consumeGoalEdit(matching id: UUID) -> Bool {
        consume(.goalEdit(id))
    }

    static func consumeGoalReflect(matching id: UUID) -> Bool {
        consume(.goalReflect(id))
    }

    static func consumeWeeklyReview() -> Bool {
        consume(.weeklyReview)
    }

    static func consumeMonthlyRethink() -> Bool {
        consume(.monthlyRethink)
    }

    private static func consume(_ target: PendingTarget) -> Bool {
        guard pendingTarget == target else { return false }
        pendingTarget = nil
        return true
    }

    /// Route a `.bloodMarkerKey` genome action bridge to Blood -> Tests and
    /// queue/notify the target marker key.
    static func routeToBloodMarker(
        _ key: String,
        userDefaults: UserDefaults = .standard,
        center: NotificationCenter = .default
    ) {
        userDefaults.set(BloodTab.tests.rawValue, forKey: BloodTab.selectedKey)
        pendingTarget = .bloodMarker(key)
        center.post(name: .navigateToPage, object: AppPage.blood)
        center.post(name: .focusBloodMarker, object: key)
    }

    /// Route a `.lifestyleField` genome action bridge: `.alcoholIntake` routes
    /// to Habits -> Alcohol tab; all other fields route to Lifestyle and
    /// queue/notify the field to scroll to.
    static func routeToLifestyleField(
        _ field: LifestyleField,
        center: NotificationCenter = .default
    ) {
        if field == .alcoholIntake {
            pendingTarget = .habitTab(.alcohol)
            center.post(name: .navigateToPage, object: AppPage.habits)
            center.post(name: .focusHabitTab, object: HabitTab.alcohol.rawValue)
        } else {
            pendingTarget = .lifestyleField(field)
            center.post(name: .navigateToPage, object: AppPage.lifestyle)
            center.post(name: .focusLifestyleField, object: field.rawValue)
        }
    }
}
