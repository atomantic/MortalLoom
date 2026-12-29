import Foundation

// MARK: - Alcohol Risk Level

enum AlcoholRisk: String, Sendable {
    case low, moderate, high
}

// MARK: - SubstanceEngine

enum SubstanceEngine {

    // MARK: - Generic helpers

    /// Average per calendar day from the first entry through today, inclusive.
    /// Ignore future entries and count days without entries as zero.
    static func allTimeAverage<T>(
        items: [T],
        date: KeyPath<T, String>,
        value: (T) -> Double,
        now: Date = Date()
    ) -> Double {
        guard !items.isEmpty else { return 0 }
        let today = DateFormatting.dateString(now)
        var earliest = today
        var total = 0.0
        for item in items {
            let day = item[keyPath: date]
            guard day <= today else { continue }
            earliest = min(earliest, day)
            total += value(item)
        }
        // Count local dates even where a daylight saving change skips midnight.
        let calendar = Calendar(identifier: .gregorian)
        guard let firstDate = DateFormatting.dateFromString(earliest),
              let firstDay = calendar.ordinality(of: .day, in: .era, for: firstDate),
              let lastDay = calendar.ordinality(of: .day, in: .era, for: now),
              firstDay <= lastDay else { return 0 }
        return total / Double(lastDay - firstDay + 1)
    }

    /// The `days` calendar dates that end today. Today counts, so a 7-day window
    /// reaches back six days. The minimum window is today alone.
    static func window(days: Int, now: Date = Date()) -> ClosedRange<String> {
        DateFormatting.dateString(daysAgo: max(1, days) - 1, from: now)...DateFormatting.dateString(now)
    }

    /// Average per-day value over the trailing `days` window. Each item exposes a
    /// `"yyyy-MM-dd"` date string and a numeric value; the divisor is the window
    /// span (not the entry count), matching the alcohol/nicotine/sauna rolling
    /// stats that previously duplicated this arithmetic three times.
    static func rollingAverage<T>(
        items: [T],
        days: Int,
        date: KeyPath<T, String>,
        value: (T) -> Double,
        now: Date = Date()
    ) -> Double {
        let dates = window(days: days, now: now)
        let total = items.filter { dates.contains($0[keyPath: date]) }.reduce(0.0) { $0 + value($1) }
        return total / Double(max(1, days))
    }

    // MARK: - Alcohol

    static func rollingAverageGrams(drinks: [AlcoholDrink], days: Int, now: Date = Date()) -> Double {
        rollingAverage(items: drinks, days: days, date: \.date, value: { $0.gramsAlcohol }, now: now)
    }

    static func weeklyTotalStandardDrinks(drinks: [AlcoholDrink], now: Date = Date()) -> Double {
        let dates = window(days: 7, now: now)
        return drinks.filter { dates.contains($0.date) }.reduce(0.0) { $0 + $1.standardDrinks }
    }

    static func allTimeAverageGrams(drinks: [AlcoholDrink], now: Date = Date()) -> Double {
        allTimeAverage(items: drinks, date: \.date, value: { $0.gramsAlcohol }, now: now)
    }

    static func alcoholRisk(drinks: [AlcoholDrink], sex: BiologicalSex?, now: Date = Date()) -> AlcoholRisk {
        let dates = window(days: 7, now: now)
        let recentDrinks = drinks.filter { dates.contains($0.date) }

        // Round away binary floating-point noise so a total of exactly N standard
        // drinks doesn't compare as just over or under N.
        func rounded(_ value: Double) -> Double { (value * 1_000_000).rounded() / 1_000_000 }

        let weeklyStd = rounded(recentDrinks.reduce(0.0) { $0 + $1.standardDrinks })
        let grouped = Dictionary(grouping: recentDrinks, by: \.date)
        let dailyMax = rounded(grouped.values.map { dayDrinks in
            dayDrinks.reduce(0.0) { $0 + $1.standardDrinks }
        }.max() ?? 0)

        let isFemale = sex == .female
        // Moderate drinking per day (Dietary Guidelines for Americans 2020–2025).
        let dailyThreshold: Double = isFemale ? 1.0 : 2.0
        // NIAAA heavy drinking: at least this many on any day or per week.
        let heavyDaily: Double = isFemale ? 4.0 : 5.0
        let heavyWeekly: Double = isFemale ? 8.0 : 15.0
        let weeklyThreshold: Double = isFemale ? 7.0 : 14.0

        if weeklyStd >= heavyWeekly || dailyMax >= heavyDaily {
            return .high
        } else if weeklyStd > weeklyThreshold * 0.7 || dailyMax > dailyThreshold {
            return .moderate
        }
        return .low
    }

    // MARK: - Nicotine

    static func rollingAverageMg(entries: [NicotineEntry], days: Int, now: Date = Date()) -> Double {
        rollingAverage(items: entries, days: days, date: \.date, value: { $0.totalMg }, now: now)
    }

    static func weeklyTotalMg(entries: [NicotineEntry], now: Date = Date()) -> Double {
        let dates = window(days: 7, now: now)
        return entries.filter { dates.contains($0.date) }.reduce(0.0) { $0 + $1.totalMg }
    }

    static func allTimeAverageMg(entries: [NicotineEntry], now: Date = Date()) -> Double {
        allTimeAverage(items: entries, date: \.date, value: { $0.totalMg }, now: now)
    }

    // MARK: - Sauna

    static func rollingAverageMinutes(sessions: [SaunaSession], days: Int, now: Date = Date()) -> Double {
        rollingAverage(items: sessions, days: days, date: \.date, value: { Double($0.durationMinutes) }, now: now)
    }

    static func weeklyTotalMinutes(sessions: [SaunaSession], now: Date = Date()) -> Int {
        let dates = window(days: 7, now: now)
        return sessions.filter { dates.contains($0.date) }.reduce(0) { $0 + $1.durationMinutes }
    }

    static func weeklySessionCount(sessions: [SaunaSession], now: Date = Date()) -> Int {
        let dates = window(days: 7, now: now)
        return sessions.filter { dates.contains($0.date) }.count
    }
}
