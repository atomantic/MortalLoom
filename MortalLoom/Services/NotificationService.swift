import Foundation
import UserNotifications
import os

private let notificationLogger = Logger(subsystem: "net.shadowpuppet.MeatSpaceTracker", category: "Notifications")

// MARK: - NotificationService

/// Thin wrapper around UNUserNotificationCenter for MortalLoom's notification
/// types:
///
/// 1. **Reflection-cadence reminders** — a plan of up to three repeating
///    local notifications (daily nudge, weekly review, monthly rethink), each
///    scheduled for the user's chosen time via `scheduleReflectionPlan`. Only
///    the weekly review is default-on; daily and monthly are opt-in.
/// 2. **Stagnation alerts** — one-shot notifications scheduled when a
///    stagnation signal fires for the first time. Each alert is scoped to a
///    specific goal and sent once until that goal recovers (`StagnationAlertPlan`).
///
/// All notifications are local (no server). The service respects the user's
/// opt-in state via UserDefaults keys so toggling Settings off stops the
/// affected reminders immediately.
@MainActor
final class NotificationService {
    static let shared = NotificationService()
    private init() {}

    /// The most recent signals passed to `reconcileStagnationAlerts`, replayed
    /// when alerts are switched on or delivery becomes allowed.
    private var latestSignals: [StagnationSignal]?
    /// Incremented whenever stagnation alerts are cleared (reset / account
    /// switch) so any queued or in-flight `reconcileStagnationAlerts` call
    /// aborts instead of re-adding prior-account alerts.
    private var reconciliationGeneration: UInt64 = 0
    /// Current generation token; callers that compute signals asynchronously
    /// before scheduling reconciliation can snapshot this token and pass it
    /// to `reconcileStagnationAlerts(_:generation:)` so stale batches from a
    /// cleared session are rejected.
    var currentReconciliationGeneration: UInt64 { reconciliationGeneration }
    /// Serializes stagnation reconciliations and clears across `await`
    /// suspension points so a clear never interleaves with a reconciliation.
    private var stagnationTask: Task<Void, Never>?

    // MARK: Keys

    // Daily nudge — a once-a-day reflection prompt at the chosen hour.
    static let dailyNudgeEnabledKey = "notifications.dailyNudgeEnabled"
    static let dailyNudgeHourKey = "notifications.dailyNudgeHour"            // 0–23

    static let weeklyReviewEnabledKey = "notifications.weeklyReviewEnabled"
    static let weeklyReviewWeekdayKey = "notifications.weeklyReviewWeekday"  // 1=Sun ... 7=Sat
    static let weeklyReviewHourKey = "notifications.weeklyReviewHour"        // 0–23

    // Monthly rethink — a once-a-month prompt on the chosen day-of-month.
    static let monthlyRethinkEnabledKey = "notifications.monthlyRethinkEnabled"
    static let monthlyRethinkDayKey = "notifications.monthlyRethinkDay"      // 1–28
    static let monthlyRethinkHourKey = "notifications.monthlyRethinkHour"    // 0–23

    static let stagnationAlertsEnabledKey = "notifications.stagnationAlertsEnabled"
    /// Identifiers of the stagnation alerts already sent for signals that are
    /// still active. Goal IDs and signal types only, never goal titles.
    private static let scheduledStagnationAlertsKey = "notifications.scheduledStagnationAlerts"

    /// Global default goal check-in interval (days). The "Follow my global
    /// cadence" button on GoalEditSheet snaps a goal's per-goal override back
    /// to this value, and new goals inherit it as their reminder cadence.
    nonisolated static let defaultCheckInIntervalKey = "reflection.defaultCheckInIntervalDays"

    /// The current global goal check-in default (days), falling back to 7 when
    /// unset. Single source of truth for reading `defaultCheckInIntervalKey`
    /// so the fallback lives in one place. `nonisolated` so non-async call
    /// sites (e.g. `GoalEditSheet.init`) can read it directly.
    nonisolated static var defaultCheckInInterval: Int {
        UserDefaults.standard.object(forKey: defaultCheckInIntervalKey) as? Int ?? 7
    }

    static let dailyNudgeIdentifier = "mortalloom.daily-nudge"
    static let weeklyReviewIdentifier = "mortalloom.weekly-review"
    static let monthlyRethinkIdentifier = "mortalloom.monthly-rethink"
    nonisolated static let stagnationPrefix = "mortalloom.stagnation."

    // MARK: Deep links

    /// `mortalloom://` URLs embedded in each reminder's `userInfo` so a tap
    /// routes through `NotificationDelegate` → `DeepLinkRouter` to the matching
    /// page / sheet. Kept as constants (rather than inlined at each call site)
    /// so they're round-trip-tested against the router in one place.
    nonisolated static let dailyNudgeDeepLink = "mortalloom://goals"
    nonisolated static let weeklyReviewDeepLink = "mortalloom://review/weekly"
    nonisolated static let monthlyRethinkDeepLink = "mortalloom://review/monthly"

    /// Per-goal `mortalloom://goal/<uuid>/reflect` link for a stagnation alert,
    /// so tapping it opens that goal's check-in sheet.
    nonisolated static func stagnationDeepLink(goalId: UUID) -> String {
        "mortalloom://goal/\(goalId.uuidString)/reflect"
    }

    // MARK: Authorization

    /// Request notification permission. Returns true if the user granted
    /// authorization (or had already granted). Safe to call repeatedly —
    /// iOS will only show the system prompt once.
    func requestAuthorization() async -> Bool {
        let center = UNUserNotificationCenter.current()
        do {
            let granted = try await center.requestAuthorization(options: [.alert, .sound, .badge])
            notificationLogger.info("🔔 auth granted: \(granted, privacy: .public)")
            NotificationCenter.default.post(name: .notificationAuthorizationDidChange, object: nil)
            return granted
        } catch {
            notificationLogger.error("🔔 auth error: \(error.localizedDescription, privacy: .private)")
            return false
        }
    }

    /// The system's current permission state. Never prompts.
    func authorizationStatus() async -> UNAuthorizationStatus {
        await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
    }

    /// True if the user currently has authorization (checked via the system).
    func isAuthorized() async -> Bool {
        NotificationPermissionNotice.allowsDelivery(await authorizationStatus())
    }

    /// Weekly review is default-on (matches the Settings @AppStorage default),
    /// so an unset key reads as true — `bool(forKey:)` would return false.
    var isWeeklyReviewEnabled: Bool {
        UserDefaults.standard.object(forKey: Self.weeklyReviewEnabledKey) as? Bool ?? true
    }

    // MARK: Reflection plan (daily / weekly / monthly)

    /// Register every enabled reflection-cadence reminder against its current
    /// pref. Each ritual is an independent `UNCalendarNotificationTrigger`
    /// keyed by a stable identifier, so toggling or retiming one never
    /// disturbs the others. Idempotent — each call clears and re-adds the
    /// single pending request for each ritual, so it's safe to run on every
    /// launch and after any settings change.
    func scheduleReflectionPlan() async {
        // Only (re)schedule when notifications are ALREADY authorized. This is
        // called at launch, where popping an unprompted system permission
        // dialog is exactly what the app avoids (the same reason the HealthKit
        // prompt is reserved for onboarding). An unauthorized user's reminders
        // aren't deliverable anyway, and the `set*` toggles request permission
        // when the user opts in — so without this guard the default-on weekly
        // review would be scheduled-but-undeliverable while Settings shows it
        // "on". Once the user grants permission, the next launch schedules it.
        guard await isAuthorized() else { return }

        // The three rituals are independent (distinct identifiers, no shared
        // state). This type is @MainActor, so the children don't run in true
        // parallel — but `async let` lets their notification-center `add`
        // awaits overlap (each suspension frees the actor for the next), so
        // launch isn't blocked on three fully-serial round-trips.
        async let daily: Void = scheduleDailyNudge()
        async let weekly: Void = scheduleWeeklyReviewReminder()
        async let monthly: Void = scheduleMonthlyRethinkReminder()
        _ = await (daily, weekly, monthly)

        // Read inside the serialized work, so a newer reconciliation queued
        // ahead of this one isn't overwritten by older signals.
        await enqueueStagnationWork { [self] in
            await replayLatestSignals()
        }
    }

    /// Daily nudge — fires every day at the configured hour (default 9am).
    func scheduleDailyNudge() async {
        let defaults = UserDefaults.standard
        let hour = defaults.object(forKey: Self.dailyNudgeHourKey) as? Int ?? 9
        await scheduleCalendarReminder(
            enabled: defaults.bool(forKey: Self.dailyNudgeEnabledKey),
            identifier: Self.dailyNudgeIdentifier,
            title: "Daily Nudge",
            body: ReflectionPrompts.dailyNudge,
            components: ReflectionPlan.dailyComponents(hour: hour),
            deepLink: Self.dailyNudgeDeepLink,
            logLabel: "daily nudge hour=\(hour)"
        )
    }

    /// Weekly review — fires on the configured weekday + hour (default Sunday
    /// 6pm). Replaces any existing reminder so settings changes take effect
    /// immediately. No-op if the user has opted out.
    func scheduleWeeklyReviewReminder() async {
        let defaults = UserDefaults.standard
        let weekday = defaults.object(forKey: Self.weeklyReviewWeekdayKey) as? Int ?? 1
        let hour = defaults.object(forKey: Self.weeklyReviewHourKey) as? Int ?? 18
        await scheduleCalendarReminder(
            enabled: isWeeklyReviewEnabled,
            identifier: Self.weeklyReviewIdentifier,
            title: "Weekly Review",
            body: "5 minutes to reset alignment and plan the week.",
            components: ReflectionPlan.weeklyComponents(weekday: weekday, hour: hour),
            deepLink: Self.weeklyReviewDeepLink,
            logLabel: "weekly review weekday=\(weekday) hour=\(hour)"
        )
    }

    /// Monthly rethink — fires on the configured day-of-month + hour (default
    /// the 1st at 6pm). Day is clamped to 1…28 so it fires every month.
    func scheduleMonthlyRethinkReminder() async {
        let defaults = UserDefaults.standard
        let day = defaults.object(forKey: Self.monthlyRethinkDayKey) as? Int ?? 1
        let hour = defaults.object(forKey: Self.monthlyRethinkHourKey) as? Int ?? 18
        await scheduleCalendarReminder(
            enabled: defaults.bool(forKey: Self.monthlyRethinkEnabledKey),
            identifier: Self.monthlyRethinkIdentifier,
            title: "Monthly Rethink",
            body: "Step back and reassess your goals for the month ahead.",
            components: ReflectionPlan.monthlyComponents(day: day, hour: hour),
            deepLink: Self.monthlyRethinkDeepLink,
            logLabel: "monthly rethink day=\(day) hour=\(hour)"
        )
    }

    /// Shared scheduler for every plan-based reminder. Clears the existing
    /// pending request for `identifier`, then (if enabled) registers a single
    /// repeating calendar trigger built from `components`.
    private func scheduleCalendarReminder(
        enabled: Bool,
        identifier: String,
        title: String,
        body: String,
        components: DateComponents,
        deepLink: String,
        logLabel: String
    ) async {
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: [identifier])
        guard enabled else { return }

        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        content.userInfo[NotificationDelegate.deepLinkUserInfoKey] = deepLink

        let trigger = UNCalendarNotificationTrigger(dateMatching: components, repeats: true)
        let request = UNNotificationRequest(identifier: identifier, content: content, trigger: trigger)
        do {
            try await center.add(request)
            notificationLogger.info("🔔 scheduled \(logLabel, privacy: .public)")
        } catch {
            notificationLogger.error("🔔 failed to schedule \(logLabel, privacy: .public): \(error.localizedDescription, privacy: .private)")
        }
    }

    /// Convenience to toggle the daily nudge on/off. Persists the choice and
    /// re-schedules (or clears) in one call.
    func setDailyNudgeEnabled(_ enabled: Bool) async {
        UserDefaults.standard.set(enabled, forKey: Self.dailyNudgeEnabledKey)
        if enabled {
            _ = await requestAuthorization()
        }
        await scheduleDailyNudge()
    }

    /// Convenience to toggle weekly-review reminders on/off. Persists the
    /// choice and re-schedules (or clears) in one call.
    func setWeeklyReviewEnabled(_ enabled: Bool) async {
        UserDefaults.standard.set(enabled, forKey: Self.weeklyReviewEnabledKey)
        if enabled {
            _ = await requestAuthorization()
        }
        await scheduleWeeklyReviewReminder()
    }

    /// Convenience to toggle the monthly rethink on/off. Persists the choice
    /// and re-schedules (or clears) in one call.
    func setMonthlyRethinkEnabled(_ enabled: Bool) async {
        UserDefaults.standard.set(enabled, forKey: Self.monthlyRethinkEnabledKey)
        if enabled {
            _ = await requestAuthorization()
        }
        await scheduleMonthlyRethinkReminder()
    }

    // MARK: Stagnation alerts

    /// Reconcile stagnation notifications. Each signal with a goalId is sent
    /// once per goal and signal type, across launches, until it stops firing.
    /// Pending notifications whose signals are no longer firing (the user fixed
    /// the problem or muted it) are cancelled.
    ///
    /// Called after any goal/habit state change that might affect signals.
    /// Idempotent — safe to call repeatedly.
    func reconcileStagnationAlerts(_ signals: [StagnationSignal], generation expectedGeneration: UInt64? = nil) async {
        let generation = expectedGeneration ?? reconciliationGeneration
        guard generation == reconciliationGeneration else { return }
        await enqueueStagnationWork { [self] in
            await applyStagnationSignals(signals, generation: generation)
        }
    }

    /// Call only from `enqueueStagnationWork`, so that a newer reconciliation
    /// queued ahead of the replay isn't overwritten by older signals.
    private func replayLatestSignals() async {
        guard let latestSignals else { return }
        await applyStagnationSignals(latestSignals, generation: reconciliationGeneration)
    }

    /// Body of `reconcileStagnationAlerts`. Call only from `enqueueStagnationWork`.
    private func applyStagnationSignals(_ signals: [StagnationSignal], generation: UInt64) async {
        guard generation == reconciliationGeneration else { return }
        latestSignals = signals
        let defaults = UserDefaults.standard
        guard defaults.bool(forKey: Self.stagnationAlertsEnabledKey) else {
            await removeStagnationAlerts()
            return
        }

        let pending = await pendingStagnationIds()
        guard generation == reconciliationGeneration else { return }
        let plan = StagnationAlertPlan.resolve(
            signals: signals,
            sent: Set(defaults.stringArray(forKey: Self.scheduledStagnationAlertsKey) ?? []),
            pending: pending
        )
        if !plan.cancel.isEmpty {
            UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: plan.cancel)
        }
        var sent = plan.sent
        defaults.set(sent.sorted(), forKey: Self.scheduledStagnationAlertsKey)

        guard !plan.schedule.isEmpty else { return }
        let authorized = await isAuthorized()
        guard authorized else { return }
        for alert in plan.schedule {
            guard generation == reconciliationGeneration else { return }
            let added = await scheduleStagnationAlert(alert.signal, id: alert.id, generation: generation)
            if added {
                sent.insert(alert.id)
                defaults.set(sent.sorted(), forKey: Self.scheduledStagnationAlertsKey)
            }
        }
    }

    private func pendingStagnationIds() async -> [String] {
        await UNUserNotificationCenter.current().pendingNotificationRequests()
            .map(\.identifier)
            .filter { $0.hasPrefix(Self.stagnationPrefix) }
    }

    /// Cancel pending stagnation alerts and forget which ones were sent.
    private func removeStagnationAlerts() async {
        UserDefaults.standard.removeObject(forKey: Self.scheduledStagnationAlertsKey)
        let ids = await pendingStagnationIds()
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: ids)
    }

    /// True if the alert was registered and is still wanted.
    private func scheduleStagnationAlert(_ signal: StagnationSignal, id: String, generation: UInt64) async -> Bool {
        let content = UNMutableNotificationContent()
        content.title = signal.title
        content.body = signal.detail
        content.sound = .default
        content.subtitle = signal.suggestedPrompt
        // Tapping a stagnation alert opens the affected goal's check-in sheet.
        if let goalId = signal.goalId {
            content.userInfo[NotificationDelegate.deepLinkUserInfoKey] = Self.stagnationDeepLink(goalId: goalId)
        }

        // Fire once 15 minutes from now so we don't blast the user
        // immediately on app launch.
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: 900, repeats: false)
        let request = UNNotificationRequest(identifier: id, content: content, trigger: trigger)
        do {
            try await UNUserNotificationCenter.current().add(request)
            if generation != reconciliationGeneration {
                // A reset or account switch occurred while `add` was in flight;
                // immediately remove the stale alert we just registered.
                UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [id])
                return false
            }
            return true
        } catch {
            notificationLogger.error("🔔 failed to schedule stagnation alert: \(error.localizedDescription, privacy: .private)")
            return false
        }
    }

    /// Convenience to toggle stagnation alerts on/off. Disabling clears pending
    /// ones; enabling sends the current alerts again.
    func setStagnationAlertsEnabled(_ enabled: Bool) async {
        UserDefaults.standard.set(enabled, forKey: Self.stagnationAlertsEnabledKey)
        if enabled {
            _ = await requestAuthorization()
            await enqueueStagnationWork { [self] in
                await replayLatestSignals()
            }
        } else {
            await enqueueStagnationWork { [self] in
                await removeStagnationAlerts()
            }
        }
    }

    /// Cancel all pending stagnation alerts (which embed verbatim goal and
    /// pillar titles), forget which were sent, and remove all delivered
    /// notifications from Notification Center. Called on Reset All Data and
    /// iCloud account switches so deleted or prior-account titles do not linger.
    func clearGoalAndDeliveredNotifications() async {
        reconciliationGeneration &+= 1
        latestSignals = nil
        UserDefaults.standard.removeObject(forKey: Self.scheduledStagnationAlertsKey)
        await enqueueStagnationWork { [self] in
            latestSignals = nil
            await removeStagnationAlerts()
            UNUserNotificationCenter.current().removeAllDeliveredNotifications()
        }
    }

    private func enqueueStagnationWork(_ operation: @escaping @MainActor () async -> Void) async {
        let previous = stagnationTask
        let task = Task { @MainActor in
            await previous?.value
            await operation()
        }
        stagnationTask = task
        await task.value
    }
}

// MARK: - StagnationAlertPlan

/// Pure scheduling decision for stagnation alerts, so each one is sent once
/// per stall rather than once per launch.
struct StagnationAlertPlan {
    /// Pending identifiers whose signals no longer fire.
    let cancel: [String]
    /// Identifiers already sent (or pending) whose signals still fire. Ones
    /// that recovered are dropped, so a later stall alerts again.
    let sent: Set<String>
    /// Alerts to add, one per identifier.
    let schedule: [(id: String, signal: StagnationSignal)]

    static func resolve(signals: [StagnationSignal], sent: Set<String>, pending: [String]) -> Self {
        let active = signals.filter { $0.goalId != nil }.map { (id: identifier(for: $0), signal: $0) }
        let activeIds = Set(active.map(\.id))
        let stillSent = sent.union(pending).intersection(activeIds)
        var covered = stillSent
        return Self(
            cancel: pending.filter { !activeIds.contains($0) },
            sent: stillSent,
            schedule: active.filter { covered.insert($0.id).inserted }
        )
    }

    /// Stable across launches: the goal ID plus the signal type. `signal.title`
    /// is a fixed category label ("Check-in overdue"), not the goal's title.
    static func identifier(for signal: StagnationSignal) -> String {
        let goalSegment = signal.goalId?.uuidString ?? "global"
        let typeKey = signal.title
            .lowercased()
            .replacingOccurrences(of: " ", with: "-")
            .filter { $0.isLetter || $0 == "-" }
        return "\(NotificationService.stagnationPrefix)\(goalSegment).\(typeKey)"
    }
}

// MARK: - Permission notice

/// What Settings offers when a reminder is on but can't be delivered.
enum NotificationPermissionNotice: Equatable {
    /// Permission was never requested, so the system prompt is still available.
    case request
    /// Permission was refused; only system settings can change it.
    case openSettings

    static func allowsDelivery(_ status: UNAuthorizationStatus) -> Bool {
        status == .authorized || status == .provisional
    }

    static func resolve(anyReminderOn: Bool, status: UNAuthorizationStatus) -> Self? {
        guard anyReminderOn, !allowsDelivery(status) else { return nil }
        return status == .notDetermined ? .request : .openSettings
    }
}

extension Notification.Name {
    /// Posted after a permission request returns, so visible UI can re-read it.
    static let notificationAuthorizationDidChange = Notification.Name("notificationAuthorizationDidChange")
}

// MARK: - ReflectionPlan

/// Pure builders for the reflection-plan calendar triggers. Kept separate from
/// `NotificationService` (which is `@MainActor` and touches the notification
/// center) so the date-component math is unit-testable in isolation. Each
/// builder clamps its inputs to a range the calendar can always satisfy.
enum ReflectionPlan {
    /// Daily nudge: matches `hour` on every day → fires once per day.
    static func dailyComponents(hour: Int) -> DateComponents {
        var c = DateComponents()
        c.hour = clampHour(hour)
        c.minute = 0
        return c
    }

    /// Weekly review: matches `weekday` (1=Sun…7=Sat) + `hour` → fires weekly.
    static func weeklyComponents(weekday: Int, hour: Int) -> DateComponents {
        var c = DateComponents()
        c.weekday = clampWeekday(weekday)
        c.hour = clampHour(hour)
        c.minute = 0
        return c
    }

    /// Monthly rethink: matches `day`-of-month + `hour` → fires monthly. Day is
    /// clamped to 1…28 so the trigger fires in every month, February included
    /// (a `day` of 29–31 would silently skip months that lack that date).
    static func monthlyComponents(day: Int, hour: Int) -> DateComponents {
        var c = DateComponents()
        c.day = clampMonthDay(day)
        c.hour = clampHour(hour)
        c.minute = 0
        return c
    }

    static func clampHour(_ hour: Int) -> Int { min(23, max(0, hour)) }
    static func clampWeekday(_ weekday: Int) -> Int { min(7, max(1, weekday)) }
    static func clampMonthDay(_ day: Int) -> Int { min(28, max(1, day)) }
}

// MARK: - NotificationDelegate

/// Routes notification taps into the app's deep-link system. Each scheduled
/// notification carries a `mortalloom://` URL in its `userInfo`; on tap this
/// delegate parses it with `DeepLinkRouter` and replays the exact navigate +
/// `applySideEffects()` path the `onOpenURL` handlers use, so a tapped reminder
/// lands on the same page/sheet a widget tap or pasted URL would.
///
/// A class (not an actor or struct) because `UNUserNotificationCenterDelegate`
/// is an `@objc` protocol that requires an `NSObject` conformer — the same
/// framework constraint that makes `AppDelegate` a class. It holds no mutable
/// state (the singleton is immutable and its handlers hop to `@MainActor` for
/// the actual work), so `@unchecked Sendable` is safe.
final class NotificationDelegate: NSObject, UNUserNotificationCenterDelegate, @unchecked Sendable {
    static let shared = NotificationDelegate()
    private override init() { super.init() }

    /// `userInfo` key under which each notification stores its `mortalloom://`
    /// deep link. Single source of truth shared by the schedulers (which write
    /// it) and this delegate (which reads it).
    static let deepLinkUserInfoKey = "deepLinkURL"

    /// Show banners (and play sound) even while the app is foregrounded, so a
    /// reminder that fires while the user is in the app isn't silently dropped.
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }

    /// Handle a notification tap by routing its embedded deep link.
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        let userInfo = response.notification.request.content.userInfo
        guard let urlString = userInfo[Self.deepLinkUserInfoKey] as? String,
              let url = URL(string: urlString),
              let route = DeepLinkRouter.parse(url) else { return }
        await MainActor.run {
            NotificationCenter.default.post(name: .navigateToPage, object: route.targetPage)
            route.applySideEffects()
        }
    }
}
