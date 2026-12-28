import Foundation

/// One typed blood pressure reading. Kept apart from `HealthMetricEntry`,
/// which holds a single daily value that Health imports overwrite.
struct BloodPressureReading: Codable, Sendable, Equatable, Identifiable {
    let id: UUID
    var date: String // "YYYY-MM-DD"
    var time: String? // "HH:mm", 24-hour
    var systolic: Double  // mmHg
    var diastolic: Double // mmHg

    init(id: UUID = UUID(), date: String, time: String? = nil, systolic: Double, diastolic: Double) {
        self.id = id
        self.date = date
        self.time = time
        self.systolic = systolic
        self.diastolic = diastolic
    }

    /// Oldest first. A reading without a time sorts at the start of its day.
    static func chronological(_ readings: [Self]) -> [Self] {
        readings.enumerated().sorted {
            ($0.element.date, $0.element.time ?? "", $0.offset) < ($1.element.date, $1.element.time ?? "", $1.offset)
        }.map(\.element)
    }

    /// The reading's day and time as a point on the timeline.
    var timestamp: Date? {
        guard let day = DateFormatting.dateFromString(date) else { return nil }
        let parts = (time ?? "").split(separator: ":").compactMap { Int($0) }
        guard parts.count == 2 else { return day }
        return Calendar.current.date(bySettingHour: parts[0], minute: parts[1], second: 0, of: day) ?? day
    }

    static func timeString(_ date: Date) -> String {
        let parts = Calendar.current.dateComponents([.hour, .minute], from: date)
        return String(format: "%02d:%02d", parts.hour ?? 0, parts.minute ?? 0)
    }
}
