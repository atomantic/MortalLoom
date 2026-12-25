import Foundation

struct WidgetGoal: Codable, Sendable {
    let title: String
    let targetDate: Date?
    let progressPercent: Double
    let isOverdue: Bool
    let needsCheckIn: Bool
    let category: String?
}

struct WidgetSnapshot: Codable, Sendable {
    let goals: [WidgetGoal]
    let activeCount: Int
    let overdueCount: Int
    let needsCheckInCount: Int
    let healthScore: Double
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

    // Back-compat decoder: older snapshot files (written by pre-alignment
    // builds) don't have the new fields. Default them to nil. Never encode
    // personal healthScore — no widget renders it.
    private enum CodingKeys: String, CodingKey {
        case goals, activeCount, overdueCount, needsCheckInCount, updatedAt
        case apexTitle, alignmentScore, todaysPrompt, apexGoalId
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        goals = try c.decode([WidgetGoal].self, forKey: .goals)
        activeCount = try c.decode(Int.self, forKey: .activeCount)
        overdueCount = try c.decode(Int.self, forKey: .overdueCount)
        needsCheckInCount = try c.decode(Int.self, forKey: .needsCheckInCount)
        // Ignore any legacy healthScore persisted by pre-#168 builds.
        healthScore = 0
        updatedAt = try c.decode(Date.self, forKey: .updatedAt)
        apexTitle = try c.decodeIfPresent(String.self, forKey: .apexTitle)
        alignmentScore = try c.decodeIfPresent(Double.self, forKey: .alignmentScore)
        todaysPrompt = try c.decodeIfPresent(String.self, forKey: .todaysPrompt)
        apexGoalId = try c.decodeIfPresent(UUID.self, forKey: .apexGoalId)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(goals, forKey: .goals)
        try c.encode(activeCount, forKey: .activeCount)
        try c.encode(overdueCount, forKey: .overdueCount)
        try c.encode(needsCheckInCount, forKey: .needsCheckInCount)
        try c.encode(updatedAt, forKey: .updatedAt)
        try c.encodeIfPresent(apexTitle, forKey: .apexTitle)
        try c.encodeIfPresent(alignmentScore, forKey: .alignmentScore)
        try c.encodeIfPresent(todaysPrompt, forKey: .todaysPrompt)
        try c.encodeIfPresent(apexGoalId, forKey: .apexGoalId)
    }

    // Explicit init so the placeholder can construct one.
    init(
        goals: [WidgetGoal],
        activeCount: Int,
        overdueCount: Int,
        needsCheckInCount: Int,
        healthScore: Double = 0,
        updatedAt: Date,
        apexTitle: String? = nil,
        alignmentScore: Double? = nil,
        todaysPrompt: String? = nil,
        apexGoalId: UUID? = nil
    ) {
        self.goals = goals
        self.activeCount = activeCount
        self.overdueCount = overdueCount
        self.needsCheckInCount = needsCheckInCount
        self.healthScore = healthScore
        self.updatedAt = updatedAt
        self.apexTitle = apexTitle
        self.alignmentScore = alignmentScore
        self.todaysPrompt = todaysPrompt
        self.apexGoalId = apexGoalId
    }
}

enum WidgetSnapshotStore {
    static let appGroupID = "group.net.shadowpuppet.MeatSpaceTracker"
    static let fileName = "widget-snapshot.json"

    static func fileURL() -> URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupID)?
            .appendingPathComponent(fileName)
    }

    static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}
