import Foundation

// MARK: - HabitEngine

/// Pure functions over `Habit` and `HabitCompletion`. No side effects, all
/// testable in isolation. Handles streak math, target-hit-rate, and the
/// alignment contribution a habit makes to its parent goal or pillar.
enum HabitEngine {

    // MARK: Period bucketing

    /// Today's calendar start (local timezone). Used as the anchor for
    /// all period calculations.
    private static func startOfDay(_ date: Date, calendar: Calendar = .current) -> Date {
        calendar.startOfDay(for: date)
    }

    /// Start of the ISO week containing `date` (Monday-anchored by default).
    /// Exposed internal so views that need to bucket dates by ISO week
    /// (Reflections streak header, Reports alignment trend) can share
    /// the same bucketing logic instead of re-deriving it.
    static func startOfWeek(_ date: Date, calendar: Calendar = .current) -> Date {
        var cal = calendar
        cal.firstWeekday = 2 // Monday
        let components = cal.dateComponents([.yearForWeekOfYear, .weekOfYear], from: date)
        return cal.date(from: components) ?? startOfDay(date, calendar: calendar)
    }

    /// Return the count of completions bucketed into the single period containing `date`.
    /// For daily cadence: all completions on that date.
    /// For weekly cadence: all completions in that ISO week.
    static func completionsInPeriod(
        _ habit: Habit,
        containing date: Date,
        calendar: Calendar = .current
    ) -> Int {
        PeriodCounts(habit, now: date, calendar: calendar).count(periodsAgo: 0)
    }

    /// Index each completion once. Each period then needs at most seven
    /// lookups, even when the habit has years of history.
    private struct PeriodCounts {
        let daysPerPeriod: Int
        private let firstDay: Date
        private let calendar: Calendar
        private let byDay: [String: Int]

        init(_ habit: Habit, now: Date, calendar: Calendar) {
            self.calendar = calendar
            let weekly = habit.cadence.period == .weekly
            daysPerPeriod = weekly ? 7 : 1
            firstDay = weekly ? HabitEngine.startOfWeek(now, calendar: calendar) : now
            byDay = habit.completions.reduce(into: [:]) { counts, completion in
                let previous = counts[completion.date, default: 0]
                counts[completion.date] = Self.add(previous, completion.count)
            }
        }

        // Decoded counts can bypass HabitCompletion's positive initializer.
        // Keep even an oversized imported count from trapping the whole view.
        private static func add(_ total: Int, _ count: Int) -> Int {
            total + min(max(count, 0), Int.max - total)
        }

        func count(periodsAgo: Int) -> Int {
            var total = 0
            for day in 0..<daysPerPeriod {
                let offset = day - periodsAgo * daysPerPeriod
                guard let date = calendar.date(byAdding: .day, value: offset, to: firstDay) else { continue }
                total = Self.add(total, byDay[DateFormatting.dateString(date), default: 0])
            }
            return total
        }
    }

    // MARK: Tracked periods

    /// The earlier of `createdDate` and the first logged completion.
    private static func trackingStart(_ habit: Habit) -> Date? {
        guard let created = DateFormatting.dateFromString(habit.createdDate) else { return nil }
        return habit.completions.reduce(created) { earliest, completion in
            guard completion.count > 0,
                  let date = DateFormatting.dateFromString(completion.date) else { return earliest }
            return min(earliest, date)
        }
    }

    /// Number of periods (days or ISO weeks) the habit has existed for,
    /// counting the one containing `now`, so periods before it are not scored
    /// as misses. Starts at the earlier of `createdDate` and the first logged
    /// completion, since users can log past days. Returns nil (no limit) when
    /// `createdDate` cannot be parsed; never less than 1.
    static func trackedPeriods(
        _ habit: Habit,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> Int? {
        guard let first = trackingStart(habit) else { return nil }
        let weekly = habit.cadence.period == .weekly
        // Compare noons: where DST skips midnight a day can start at 1 a.m.,
        // and the difference to the next midnight would then be zero days.
        func periodStart(_ date: Date) -> Date {
            let start = weekly ? startOfWeek(date, calendar: calendar) : startOfDay(date, calendar: calendar)
            return calendar.date(bySettingHour: 12, minute: 0, second: 0, of: start) ?? start
        }
        let days = calendar.dateComponents([.day], from: periodStart(first), to: periodStart(now)).day ?? 0
        return max(1, days / (weekly ? 7 : 1) + 1)
    }

    // MARK: Undo selection

    /// The most recently logged completion (last appended) dated `dateStr`
    /// ("yyyy-MM-dd"), or nil if that day has none.
    static func latestCompletion(_ habit: Habit, onDate dateStr: String) -> HabitCompletion? {
        habit.completions.last { $0.date == dateStr }
    }

    /// The most recently logged completion in the period (day or ISO week)
    /// containing `date`, or nil if the period has none. Backs "Undo last check-off".
    static func latestCompletionInPeriod(
        _ habit: Habit,
        containing date: Date,
        calendar: Calendar = .current
    ) -> HabitCompletion? {
        switch habit.cadence.period {
        case .daily:
            return latestCompletion(habit, onDate: DateFormatting.dateString(date))
        case .weekly:
            let weekStart = startOfWeek(date, calendar: calendar)
            guard let weekEnd = calendar.date(byAdding: .day, value: 7, to: weekStart) else {
                return nil
            }
            return habit.completions.last { c in
                guard let d = DateFormatting.dateFromString(c.date) else { return false }
                return d >= weekStart && d < weekEnd
            }
        }
    }

    // MARK: Streaks

    /// Current streak: how many consecutive periods (ending today or this week)
    /// the habit has hit its target. A period that exactly hits or exceeds
    /// the target counts. A missed period breaks the streak immediately.
    ///
    /// Returns 0 if today/this-period hasn't been hit yet — this is
    /// intentional so the streak reflects committed progress, not hope.
    static func currentStreak(
        _ habit: Habit,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> Int {
        let target = habit.cadence.target
        guard target > 0 else { return 0 }
        let counts = PeriodCounts(habit, now: now, calendar: calendar)
        // Each hit requires at least one completion in a distinct period.
        var streak = 0
        while streak < habit.completions.count && counts.count(periodsAgo: streak) >= target {
            streak += 1
        }
        return streak
    }

    // MARK: Target-hit rate

    /// Percentage of expected periods hit over the last `windowDays`, limited
    /// to the periods the habit has been tracked.
    /// Returns 0.0–100.0. Used as the habit's alignment contribution.
    ///
    /// Example: a daily habit (target 1) over 14 days with 10 hits → ~71%.
    /// A weekly habit that hits its target in 3 of 4 weeks scores 75% over
    /// 28 days. A partial week in the requested window counts as one period.
    static func targetHitRate(
        _ habit: Habit,
        windowDays: Int = 30,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> Double {
        guard windowDays > 0 else { return 0 }
        let target = habit.cadence.target
        guard target > 0 else { return 0 }

        let counts = PeriodCounts(habit, now: now, calendar: calendar)
        let windowPeriods = 1 + (windowDays - 1) / counts.daysPerPeriod
        let tracked = trackedPeriods(habit, now: now, calendar: calendar)
        let periods = min(windowPeriods, tracked ?? windowPeriods)
        var hits = 0
        for offset in 0..<periods where counts.count(periodsAgo: offset) >= target {
            hits += 1
        }
        return Double(hits) / Double(periods) * 100
    }

    // MARK: Alignment contribution

    /// A habit's contribution to its parent goal/pillar's alignment score.
    /// For positive habits, this is the target-hit rate over a 30-day window.
    /// For negative habits (break a bad habit), a completion means a successful
    /// avoidance period, so the same calculation applies symmetrically.
    ///
    /// Returns 0–100.
    static func alignmentContribution(
        _ habit: Habit,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> Double {
        guard habit.isActive else { return 0 }
        return targetHitRate(habit, windowDays: 30, now: now, calendar: calendar)
    }

    // MARK: Stagnation

    /// True when the habit has missed its cadence for `consecutiveMisses` full
    /// periods in a row and has not met it in the current one. Periods before
    /// the habit was tracked never count. Used by StagnationEngine to raise
    /// habit-level alerts.
    static func isStagnant(
        _ habit: Habit,
        consecutiveMisses: Int = 3,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> Bool {
        guard habit.isActive, consecutiveMisses > 0 else { return false }
        let target = habit.cadence.target
        if let start = trackingStart(habit),
           let tracked = trackedPeriods(habit, now: now, calendar: calendar) {
            // A week joined partway through is not a full missed week.
            let partial = habit.cadence.period == .weekly
                && !calendar.isDate(start, inSameDayAs: startOfWeek(start, calendar: calendar))
            if tracked <= consecutiveMisses + (partial ? 1 : 0) { return false }
        }

        let counts = PeriodCounts(habit, now: now, calendar: calendar)
        return (0...consecutiveMisses).allSatisfy { counts.count(periodsAgo: $0) < target }
    }
}
