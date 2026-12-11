import Foundation

struct BodyEntry: Codable, Sendable, Equatable, Identifiable {
    let id: UUID
    var date: String
    var weightLbs: Double?
    var bodyFatPct: Double?
    // A day may combine manual and HealthKit measurements. Missing flags
    // denote older or manual readings, which imports must leave intact.
    var weightFromHealthKit: Bool?
    var bodyFatFromHealthKit: Bool?

    init(id: UUID = UUID(), date: String, weightLbs: Double? = nil, bodyFatPct: Double? = nil) {
        self.id = id; self.date = date; self.weightLbs = weightLbs; self.bodyFatPct = bodyFatPct
    }

    /// Stored readings have day precision. On the same day, prefer manual
    /// measurements over HealthKit, and live samples over cached imports.
    static func latest(
        in entries: [BodyEntry], value: KeyPath<BodyEntry, Double?>, imported: KeyPath<BodyEntry, Bool?>,
        live: (value: Double, date: Date)?
    ) -> (value: Double, date: Date)? {
        var best = live
        var bestDay = live.map { DateFormatting.dateString($0.date) } ?? ""
        var hasManual = false
        for entry in entries where entry.date >= bestDay {
            guard let reading = entry[keyPath: value],
                  let date = DateFormatting.dateFromString(entry.date) else { continue }
            let manual = entry[keyPath: imported] != true
            if entry.date == bestDay && !manual && (hasManual || live != nil) { continue }
            best = (reading, date)
            bestDay = entry.date
            hasManual = manual
        }
        return best
    }
}
