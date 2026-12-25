import Foundation
import os
import WidgetKit

private let widgetLogger = Logger(subsystem: "net.shadowpuppet.MeatSpaceTracker", category: "Widget")

enum WidgetBridge: Sendable {
    static let appGroupID = "group.net.shadowpuppet.MeatSpaceTracker"
    private static let ioQueue = DispatchQueue(
        label: "net.shadowpuppet.MeatSpaceTracker.widget-bridge",
        qos: .utility
    )

    struct WidgetGoal: Codable, Sendable {
        let title: String
        let targetDate: Date?
        let progressPercent: Double
        let isOverdue: Bool
        let needsCheckIn: Bool
        let category: String?
    }

    struct Snapshot: Codable, Sendable {
        let goals: [WidgetGoal]
        let activeCount: Int
        let overdueCount: Int
        let needsCheckInCount: Int
        let updatedAt: Date
        /// North Star goal title, if set. The widget uses this to frame
        /// the alignment score with the user's actual apex.
        let apexTitle: String?
        /// Current alignment score (0-100) derived from active standard
        /// descendants of the apex. Nil when the user has no apex or no
        /// standard goals to compute from.
        let alignmentScore: Double?
        /// One rotating reflection prompt surfaced on the widget so the
        /// user has a one-tap reflection entry point from the home screen.
        let todaysPrompt: String?
        /// Apex goal identifier used to build the widget tap-through URL
        /// `mortalloom://goal/<uuid>/reflect`. Nil when no apex is set.
        let apexGoalId: UUID?
    }

    static func makeSnapshot(data: AppData, now: Date = Date()) -> Snapshot {
        let activeGoals = data.goals.filter { $0.status == .active }

        // Single-pass hierarchy walk — parent goals inherit credit from
        // active descendants AND from linked habit completions so the
        // widget doesn't over-nag.
        let effectiveLatestDates = data.goals.effectiveLatestCheckInDates(habits: data.habits)
        var needsCheckInCount = 0
        var needsCheckInById: [UUID: Bool] = [:]
        for g in activeGoals {
            if g.isDeferred() { needsCheckInById[g.id] = false; continue }
            let days = DateFormatting.daysSince(effectiveLatestDates[g.id] ?? g.createdDate)
            let needs = days >= g.checkInIntervalDays
            needsCheckInById[g.id] = needs
            if needs { needsCheckInCount += 1 }
        }

        // Sort: overdue first, then by needsCheckIn, then by nearest target date
        let sorted = activeGoals.sorted { a, b in
            if a.isOverdue != b.isOverdue { return a.isOverdue }
            let aNeeds = needsCheckInById[a.id] ?? false
            let bNeeds = needsCheckInById[b.id] ?? false
            if aNeeds != bNeeds { return aNeeds }
            guard let aDate = a.targetDate, let bDate = b.targetDate else {
                return a.targetDate != nil
            }
            return aDate < bDate
        }

        let widgetGoals = sorted.prefix(5).map { goal in
            WidgetGoal(
                title: goal.title,
                targetDate: goal.targetDate.flatMap { DateFormatting.dateFromString($0) },
                progressPercent: goal.progressPercent,
                isOverdue: goal.isOverdue,
                needsCheckIn: needsCheckInById[goal.id] ?? false,
                category: goal.category?.rawValue
            )
        }

        let apex = data.goals.first { $0.goalType == .apex && $0.status == .active }
        let alignment: Double? = apex.flatMap {
            GoalEngine.alignmentScore(for: $0, in: data.goals, habits: data.habits)
        }

        // Rotating prompt for the widget — excludes any answered on the apex
        // in the last 5 check-ins so the user doesn't see the same question
        // repeatedly.
        let todaysPrompt = apex != nil ? ReflectionPrompts.nextPrompt(for: apex) : nil

        return Snapshot(
            goals: widgetGoals,
            activeCount: activeGoals.count,
            overdueCount: activeGoals.filter(\.isOverdue).count,
            needsCheckInCount: needsCheckInCount,
            updatedAt: now,
            apexTitle: apex?.title,
            alignmentScore: alignment,
            todaysPrompt: todaysPrompt,
            apexGoalId: apex?.id
        )
    }

    static func update(data: AppData) {
        #if os(iOS)
        ioQueue.async {
            guard let url = snapshotURL() else { return }
            writeSnapshot(data: data, to: url) {
                WidgetCenter.shared.reloadAllTimelines()
            }
        }
        #endif
    }

    /// Removes `widget-snapshot.json` synchronously on the serial I/O queue so
    /// any previously enqueued `update(data:)` finishes first and the file is
    /// guaranteed gone from disk before reset or account-switch cleanup returns.
    /// Returns false only if both deletion and the empty-snapshot fallback fail.
    @discardableResult
    static func clear() -> Bool {
        #if os(iOS)
        ioQueue.sync {
            guard let url = snapshotURL() else {
                widgetLogger.error("⚠️ WidgetBridge.clear could not resolve App Group container URL")
                return false
            }
            return removeSnapshot(at: url) {
                WidgetCenter.shared.reloadAllTimelines()
            }
        }
        #else
        return true
        #endif
    }

    static func enqueueUpdate(
        data: AppData,
        to url: URL,
        reload: @escaping @Sendable () -> Void
    ) {
        ioQueue.async {
            _ = writeSnapshot(data: data, to: url, reload: reload)
        }
    }

    @discardableResult
    static func clear(
        at url: URL,
        reload: @escaping @Sendable () -> Void
    ) -> Bool {
        ioQueue.sync {
            removeSnapshot(at: url, reload: reload)
        }
    }

    static func drainForTesting() {
        ioQueue.sync {}
    }

    private static func snapshotURL() -> URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupID)?
            .appendingPathComponent("widget-snapshot.json")
    }

    @discardableResult
    private static func writeSnapshot(
        data: AppData,
        to url: URL,
        reload: () -> Void
    ) -> Bool {
        let snapshot = makeSnapshot(data: data)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let encoded = try? encoder.encode(snapshot) else {
            widgetLogger.error("🧩 Failed to encode widget snapshot")
            return false
        }
        do {
            let writeOptions: Data.WritingOptions = [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
            try encoded.write(to: url, options: writeOptions)
            reload()
            return true
        } catch {
            widgetLogger.error("⚠️ WidgetBridge.update failed to write snapshot: \(error.localizedDescription, privacy: .private)")
            return false
        }
    }

    private static func removeSnapshot(at url: URL, reload: () -> Void) -> Bool {
        do {
            try FileManager.default.removeItem(at: url)
            reload()
            return true
        } catch let error as CocoaError where error.code == .fileNoSuchFile {
            // Already absent — still reload timelines.
            reload()
            return true
        } catch {
            widgetLogger.error("⚠️ WidgetBridge.clear failed to remove snapshot: \(error.localizedDescription, privacy: .private); overwriting with empty snapshot")
            // Fallback so prior goal titles do not remain on disk if unlink fails.
            return writeSnapshot(data: .empty, to: url, reload: reload)
        }
    }
}
