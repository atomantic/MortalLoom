import Foundation

struct AppData: Codable, Sendable {
    var profile: HealthProfile
    var alcoholDrinks: [AlcoholDrink]
    var alcoholPresets: [AlcoholPreset]
    var nicotineEntries: [NicotineEntry]
    var nicotinePresets: [NicotinePreset]
    var bloodTests: [BloodTest]
    var bloodDonations: [BloodDonation]
    var eyeExams: [EyeExam]
    var epigeneticTests: [EpigeneticTest]
    var bodyEntries: [BodyEntry]
    var healthMetrics: [HealthMetricEntry]
    /// Typed readings. `healthMetrics` blood pressure comes from Health imports
    /// (or predates this collection).
    var bloodPressureReadings: [BloodPressureReading]
    var goals: [Goal]
    var habits: [Habit]
    var genomeScanRecord: GenomeScanRecord?
    var saunaSessions: [SaunaSession]
    var saunaPresets: [SaunaPreset]
    /// Per-user, per-action state for genome findings. Keyed by
    /// `GenomeActionState.key(rsid:actionId:)`.
    var genomeActionStates: [String: GenomeActionState]
    /// Doctor-visit notes captured against individual genome findings.
    var genomeVisitNotes: [VisitNote]
    /// Synced deletion marker. Each genome import records the marker it saw.
    /// Milliseconds since 1970 keep legacy files comparable by modification date.
    var genomeDataRemovedAt: Int?
    /// Markers at or past this (year 2100) are ignored: later removals must exceed them.
    static let genomeRemovalMarkerLimit = 4_102_444_800_000

    static let empty = AppData(
        profile: HealthProfile(birthDate: nil, biologicalSex: nil, lifestyle: .default),
        alcoholDrinks: [],
        alcoholPresets: AlcoholPreset.defaults,
        nicotineEntries: [],
        nicotinePresets: NicotinePreset.defaults,
        bloodTests: [],
        bloodDonations: [],
        eyeExams: [],
        epigeneticTests: [],
        bodyEntries: [],
        healthMetrics: [],
        bloodPressureReadings: [],
        goals: [],
        habits: [],
        genomeScanRecord: nil,
        saunaSessions: [],
        saunaPresets: SaunaPreset.defaults,
        genomeActionStates: [:],
        genomeVisitNotes: []
    )

    init(profile: HealthProfile, alcoholDrinks: [AlcoholDrink], alcoholPresets: [AlcoholPreset],
         nicotineEntries: [NicotineEntry], nicotinePresets: [NicotinePreset],
         bloodTests: [BloodTest], bloodDonations: [BloodDonation],
         eyeExams: [EyeExam], epigeneticTests: [EpigeneticTest],
         bodyEntries: [BodyEntry] = [], healthMetrics: [HealthMetricEntry] = [],
         bloodPressureReadings: [BloodPressureReading] = [],
         goals: [Goal] = [], habits: [Habit] = [],
         genomeScanRecord: GenomeScanRecord? = nil,
         saunaSessions: [SaunaSession] = [], saunaPresets: [SaunaPreset] = SaunaPreset.defaults,
         genomeActionStates: [String: GenomeActionState] = [:],
         genomeVisitNotes: [VisitNote] = []) {
        self.profile = profile
        self.alcoholDrinks = alcoholDrinks
        self.alcoholPresets = alcoholPresets
        self.nicotineEntries = nicotineEntries
        self.nicotinePresets = nicotinePresets
        self.bloodTests = bloodTests
        self.bloodDonations = bloodDonations
        self.eyeExams = eyeExams
        self.epigeneticTests = epigeneticTests
        self.bodyEntries = bodyEntries
        self.healthMetrics = healthMetrics
        self.bloodPressureReadings = bloodPressureReadings
        self.goals = goals
        self.habits = habits
        self.genomeScanRecord = genomeScanRecord
        self.saunaSessions = saunaSessions
        self.saunaPresets = saunaPresets
        self.genomeActionStates = genomeActionStates
        self.genomeVisitNotes = genomeVisitNotes
    }

    /// Whether a stored profile or tracking history is present for startup or recovery.
    var hasUserData: Bool {
        profile.birthDate != nil
        || genomeScanRecord != nil
        || trackedCollectionCounts.contains { $0 > 0 }
    }

    /// Counts of tracked records used to detect unexpected data loss.
    var trackedCollectionCounts: [Int] {
        [goals.count, habits.count, bodyEntries.count, healthMetrics.count,
         alcoholDrinks.count, nicotineEntries.count, bloodTests.count,
         bloodDonations.count, saunaSessions.count, eyeExams.count,
         epigeneticTests.count, genomeVisitNotes.count, genomeActionStates.count,
         bloodPressureReadings.count]
    }

    /// Merge incoming samples by day, retaining the stored sample's ID.
    mutating func upsertHealthMetrics(_ entries: [HealthMetricEntry]) -> Bool {
        guard !entries.isEmpty else { return false }
        var indexByDate: [String: Int] = [:]
        for (index, entry) in healthMetrics.enumerated() {
            indexByDate[entry.date] = index
        }

        var changed = false
        for entry in entries {
            if let index = indexByDate[entry.date] {
                let previous = healthMetrics[index]
                healthMetrics[index].mergeFields(from: entry)
                if healthMetrics[index] != previous { changed = true }
            } else {
                indexByDate[entry.date] = healthMetrics.count
                healthMetrics.append(entry)
                changed = true
            }
        }
        return changed
    }

    /// Remove stored sleep from days that turned out to have none, but only
    /// where it equals what those days' samples used to add up to: anything
    /// else came from data this device can't see. A merge can't do this, since
    /// it keeps the old value when the new one is missing.
    mutating func clearSleep(matching legacyHours: [String: Double]) -> Bool {
        var changed = false
        for index in healthMetrics.indices {
            guard let hours = legacyHours[healthMetrics[index].date],
                  let stored = healthMetrics[index].sleepHours, abs(stored - hours) < 0.01 else { continue }
            let previous = healthMetrics[index]
            healthMetrics[index].sleepHours = nil
            healthMetrics[index].sleepDeepHours = nil
            healthMetrics[index].sleepRemHours = nil
            healthMetrics[index].sleepCoreHours = nil
            healthMetrics[index].sleepStagesRecorded = nil
            if healthMetrics[index] != previous { changed = true }
        }
        return changed
    }

    // Check the whole document: two valid edits can make goals each other's
    // parent after a merge. Include inactive goals because they can reopen.
    var goalValidationError: String? {
        guard Set(goals.map(\.id)).count == goals.count, goals.allSatisfy({
            Set($0.milestones.map(\.id)).count == $0.milestones.count
        }) else { return "Duplicate goal or milestone identifier" }
        return goals.parentLinks.hasCycle ? "Cycle in goal parent relationships" : nil
    }

    // Support decoding files saved before newer fields were added
    enum CodingKeys: String, CodingKey {
        case profile, alcoholDrinks, alcoholPresets, nicotineEntries, nicotinePresets
        case bloodTests, bloodDonations, eyeExams, epigeneticTests, bodyEntries, healthMetrics, goals, habits
        case genomeScanRecord, saunaSessions, saunaPresets
        case genomeActionStates, genomeVisitNotes, genomeDataRemovedAt
        case bloodPressureReadings
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        profile = try c.decode(HealthProfile.self, forKey: .profile)
        alcoholDrinks = try c.decode([AlcoholDrink].self, forKey: .alcoholDrinks)
        alcoholPresets = try c.decode([AlcoholPreset].self, forKey: .alcoholPresets)
        nicotineEntries = try c.decode([NicotineEntry].self, forKey: .nicotineEntries)
        nicotinePresets = try c.decode([NicotinePreset].self, forKey: .nicotinePresets)
        bloodTests = try c.decode([BloodTest].self, forKey: .bloodTests)
        bloodDonations = try c.decodeIfPresent([BloodDonation].self, forKey: .bloodDonations) ?? []
        eyeExams = try c.decode([EyeExam].self, forKey: .eyeExams)
        epigeneticTests = try c.decode([EpigeneticTest].self, forKey: .epigeneticTests)
        bodyEntries = try c.decodeIfPresent([BodyEntry].self, forKey: .bodyEntries) ?? []
        healthMetrics = HealthMetricEntry.deduplicatedByDate(
            try c.decodeIfPresent([HealthMetricEntry].self, forKey: .healthMetrics) ?? []
        )
        bloodPressureReadings = try c.decodeIfPresent([BloodPressureReading].self, forKey: .bloodPressureReadings) ?? []
        goals = try c.decodeIfPresent([Goal].self, forKey: .goals) ?? []
        habits = try c.decodeIfPresent([Habit].self, forKey: .habits) ?? []
        genomeScanRecord = try c.decodeIfPresent(GenomeScanRecord.self, forKey: .genomeScanRecord)
        saunaSessions = try c.decodeIfPresent([SaunaSession].self, forKey: .saunaSessions) ?? []
        saunaPresets = try c.decodeIfPresent([SaunaPreset].self, forKey: .saunaPresets) ?? SaunaPreset.defaults
        genomeActionStates = try c.decodeIfPresent([String: GenomeActionState].self, forKey: .genomeActionStates) ?? [:]
        genomeVisitNotes = try c.decodeIfPresent([VisitNote].self, forKey: .genomeVisitNotes) ?? []
        genomeDataRemovedAt = try c.decodeIfPresent(Int.self, forKey: .genomeDataRemovedAt)
            .flatMap { $0 < Self.genomeRemovalMarkerLimit ? $0 : nil }
        if let goalValidationError {
            throw DecodingError.dataCorruptedError(forKey: .goals, in: c, debugDescription: goalValidationError)
        }
        guard Int(exactly: Double(profile.lifestyle.exerciseMinutesPerWeek)) != nil else {
            throw DecodingError.dataCorruptedError(forKey: .profile, in: c,
                                                   debugDescription: "Unrepresentable weekly exercise time")
        }
        guard (100...500).contains(profile.levTargetAge) else {
            throw DecodingError.dataCorruptedError(forKey: .profile, in: c,
                                                   debugDescription: "Invalid LEV target age")
        }
    }
}
