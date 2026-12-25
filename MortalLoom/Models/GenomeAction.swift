import Foundation

// MARK: - Genome Action

/// A specific actionable suggestion attached to a curated marker, ClinVar hit,
/// or APOE haplotype. Curated declaratively in `Engine/GenomeActionLibrary.swift`.
///
/// The `bridge` is the optional link from the action into the rest of the app —
/// tapping the action's primary CTA in the detail sheet routes through the bridge
/// (open the Add Habit sheet prefilled, jump to the Blood section, etc.).
struct GenomeAction: Sendable, Identifiable {
    let id: String
    let kind: GenomeActionKind
    let title: String
    let detail: String
    let urgency: GenomeActionUrgency
    let conditions: [GenomeActionCondition]
    let bridge: GenomeActionBridge?
    let citationIds: [String]
    let doctorTalkingPoint: String?

    /// Whether this action surfaces for a given marker result. A condition
    /// matches if it targets the same rsid AND (a) its `genotypes` allowlist
    /// contains the user's normalized genotype (or is nil = any genotype),
    /// AND (b) the user's status meets the condition's `minStatus` floor.
    func matches(rsid: String, genotype: String?, status: GenomeMarkerStatus) -> Bool {
        conditions.contains { cond in
            guard cond.rsid == rsid else { return false }
            if let minStatus = cond.minStatus {
                let order: [GenomeMarkerStatus: Int] = [
                    .notFound: -1, .typical: 0, .beneficial: 1,
                    .concern: 2, .majorConcern: 3
                ]
                guard (order[status] ?? -1) >= (order[minStatus] ?? -1) else { return false }
            }
            if let allowed = cond.genotypes {
                guard let g = genotype else { return false }
                let normalized = GenomeEngine.normalizeGenotype(g) ?? g
                return allowed.contains { (GenomeEngine.normalizeGenotype($0) ?? $0) == normalized }
            }
            return true
        }
    }

    /// Returns `doctorTalkingPoint` with `[gene]` and `[medication]` placeholders
    /// interpolated from `finding` (falling back to rsid and `"a new medication"`
    /// when metadata is missing or no medication name can be identified).
    func resolvedTalkingPoint(for finding: PriorityFindingSource) -> String? {
        guard let template = doctorTalkingPoint else { return nil }
        let gene: String
        let medication: String
        switch finding {
        case .clinvar(let hit):
            let trimmedGene = hit.entry.gene.trimmingCharacters(in: .whitespacesAndNewlines)
            gene = trimmedGene.isEmpty ? hit.rsid : trimmedGene
            medication = Self.resolvedMedication(from: hit.entry.conditions)
        case .marker(let result):
            let trimmedGene = result.marker.gene.trimmingCharacters(in: .whitespacesAndNewlines)
            gene = trimmedGene.isEmpty ? result.marker.rsid : trimmedGene
            medication = "a new medication"
        case .apoe(let apoe):
            gene = "APOE \(apoe.haplotype)"
            medication = "a new medication"
        }
        return template
            .replacingOccurrences(of: "[gene]", with: gene)
            .replacingOccurrences(of: "[medication]", with: medication)
    }

    /// Extract confirmed medication names from ClinVar drug-response condition
    /// labels (e.g. `"clopidogrel response"` -> `"clopidogrel"`), resolving known
    /// aliases before case-insensitive deduplication and formatting multiple
    /// medications as a disjunctive list. Falls back to `"a new medication"`.
    private static func resolvedMedication(from conditions: [String]) -> String {
        let suffixes = [" response", " sensitivity", " hypersensitivity", " toxicity"]
        var medications: [String] = []
        var seenCanonical: Set<String> = []
        for raw in conditions {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let lower = trimmed.lowercased()
            for suffix in suffixes where lower.hasSuffix(suffix) {
                let candidate = String(trimmed.dropLast(suffix.count))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let normalized = candidate.lowercased()
                let canonical = medicationAliases[normalized] ?? normalized
                if knownPharmacogenomicMedications.contains(canonical),
                   seenCanonical.insert(canonical).inserted {
                    medications.append(medicationAliases[normalized] != nil ? canonical : candidate)
                }
                break
            }
        }
        let orderedMedications = medications.sorted {
            $0.localizedCaseInsensitiveCompare($1) == .orderedAscending
        }
        return formatDisjunctiveList(orderedMedications) ?? "a new medication"
    }

    private static func formatDisjunctiveList(_ items: [String]) -> String? {
        switch items.count {
        case 0: nil
        case 1: items[0]
        case 2: "\(items[0]) or \(items[1])"
        default: "\(items.dropLast().joined(separator: ", ")), or \(items[items.count - 1])"
        }
    }

    private static let medicationAliases: [String: String] = [
        "5-fluorouracil": "fluorouracil",
        "5-fu": "fluorouracil",
        "6-mercaptopurine": "mercaptopurine",
        "6-mp": "mercaptopurine",
        "6-thioguanine": "thioguanine",
        "6-tg": "thioguanine"
    ]

    private static let knownPharmacogenomicMedications: Set<String> = [
        "abacavir", "acenocoumarol", "allopurinol", "amitriptyline", "aripiprazole",
        "atazanavir", "atomoxetine", "atorvastatin", "azathioprine",
        "capecitabine", "carbamazepine", "celecoxib", "cisplatin", "citalopram",
        "clomipramine", "clopidogrel", "codeine",
        "dapsone", "daunorubicin", "desflurane", "doxepin", "doxorubicin",
        "efavirenz", "eliglustat", "enflurane", "escitalopram",
        "fluorouracil", "fluoxetine", "flurbiprofen", "fluvastatin", "fluvoxamine",
        "haloperidol", "halothane", "hydralazine", "hydrocodone",
        "ibuprofen", "imipramine", "irinotecan", "isoflurane", "isoniazid", "ivacaftor",
        "lansoprazole", "lovastatin",
        "meloxicam", "mercaptopurine", "methotrexate", "metoprolol", "morphine",
        "nortriptyline",
        "omeprazole", "ondansetron", "oxcarbazepine", "oxycodone",
        "pantoprazole", "paroxetine", "phenprocoumon", "phenytoin", "pimozide",
        "piroxicam", "prasugrel", "pravastatin", "primaquine", "propranolol",
        "rasburicase", "risperidone", "rosuvastatin",
        "sertraline", "sevoflurane", "simvastatin", "siponimod", "succinylcholine",
        "tacrolimus", "tafenoquine", "tamoxifen", "thioguanine", "ticagrelor",
        "tramadol", "trimipramine",
        "venlafaxine", "voriconazole", "vortioxetine",
        "warfarin",
        "zuclopenthixol"
    ]
}

enum GenomeActionKind: String, Sendable, Codable {
    case bloodTest
    case screening
    case habit
    case lifestyle
    case supplement
    case doctorConsult
    case partnerScreen
    case research

    var label: String {
        switch self {
        case .bloodTest: "Blood test"
        case .screening: "Screening"
        case .habit: "Habit"
        case .lifestyle: "Lifestyle"
        case .supplement: "Supplement"
        case .doctorConsult: "Doctor consult"
        case .partnerScreen: "Partner screening"
        case .research: "Research"
        }
    }

    var icon: String {
        switch self {
        case .bloodTest: "drop.fill"
        case .screening: "stethoscope"
        case .habit: "checkmark.circle"
        case .lifestyle: "figure.walk"
        case .supplement: "pills.fill"
        case .doctorConsult: "person.crop.circle.badge.questionmark"
        case .partnerScreen: "person.2.fill"
        case .research: "book.fill"
        }
    }
}

enum GenomeActionUrgency: String, Sendable, Codable {
    case routine
    case soon
    case prompt

    var label: String {
        switch self {
        case .routine: "Routine"
        case .soon: "Soon"
        case .prompt: "Prompt"
        }
    }
}

/// Predicate that gates when a `GenomeAction` is surfaced for a given finding.
/// `genotypes == nil` means "any non-typical status for this rsid". Otherwise
/// the user's normalized genotype must appear in the list. `minStatus` lets a
/// concern-level action surface for both `.concern` and `.majorConcern`.
struct GenomeActionCondition: Sendable {
    let rsid: String
    let genotypes: [String]?
    let minStatus: GenomeMarkerStatus?

    init(rsid: String, genotypes: [String]? = nil, minStatus: GenomeMarkerStatus? = nil) {
        self.rsid = rsid
        self.genotypes = genotypes
        self.minStatus = minStatus
    }
}

/// How the action's primary CTA routes the user. The view layer interprets the
/// bridge — see `GenomeDetailSheet`.
enum GenomeActionBridge: Sendable {
    case habitTemplate(HabitTemplate)
    case goalTemplate(GoalTemplate)
    case bloodMarkerKey(String)
    case lifestyleField(LifestyleField)
    case external(URL)
}

/// Prefill payload for the existing AddHabit flow when accepting a genome action.
struct HabitTemplate: Sendable, Identifiable {
    let title: String
    let detail: String
    let icon: String
    let category: HabitCategory
    let kind: HabitKind
    let cadence: HabitCadence

    /// Stable identity derived from the unique `title` so SwiftUI's
    /// `.sheet(item:)` can use it. Templates are immutable and unique within
    /// the action library — title collision would already break the library.
    var id: String { title }
}

/// Prefill payload for the existing AddGoal flow when accepting a genome action.
struct GoalTemplate: Sendable, Identifiable {
    let title: String
    let notes: String
    let category: GoalCategory
    let horizon: GoalHorizon

    /// Stable identity derived from the unique `title` so SwiftUI's
    /// `.sheet(item:)` can present it. Mirrors `HabitTemplate`'s pattern.
    var id: String { title }
}

/// Lifestyle data field reference for actions that ask the user to change one
/// specific lifestyle input. The Lifestyle view scrolls to the matching row.
enum LifestyleField: String, Sendable {
    case smokingStatus
    case exerciseMinutesPerWeek
    case sleepHoursPerNight
    case dietQuality
    case stressLevel
    case bmi
    /// Alcohol is tracked via `AlcoholDrink` entries, not `LifestyleData` —
    /// linking via this case routes to the Habits alcohol tab.
    case alcoholIntake
}

// MARK: - Action State

/// Per-user, per-action persistent state. Keyed by `"<rsid>:<actionId>"` in
/// `AppData.genomeActionStates`.
struct GenomeActionState: Sendable, Codable, Equatable {
    let key: String
    var status: GenomeActionStatus
    var updatedAt: String
    var note: String?
    var linkedGoalId: UUID?
    var linkedHabitId: UUID?
    var linkedVisitNoteId: UUID?

    init(
        key: String,
        status: GenomeActionStatus = .pending,
        updatedAt: String = DateFormatting.todayString(),
        note: String? = nil,
        linkedGoalId: UUID? = nil,
        linkedHabitId: UUID? = nil,
        linkedVisitNoteId: UUID? = nil
    ) {
        self.key = key
        self.status = status
        self.updatedAt = updatedAt
        self.note = note
        self.linkedGoalId = linkedGoalId
        self.linkedHabitId = linkedHabitId
        self.linkedVisitNoteId = linkedVisitNoteId
    }

    /// Sentinel action ID used to record finding-level snooze/dismiss state,
    /// including for findings that have no curated actions in `GenomeActionLibrary`.
    static let findingSentinelActionId = "_finding"

    /// Compose the storage key used in `AppData.genomeActionStates`.
    static func key(rsid: String, actionId: String) -> String {
        "\(rsid):\(actionId)"
    }

    /// Compose the finding-level sentinel storage key for a finding's `findingKey`.
    static func sentinelKey(for findingKey: String) -> String {
        key(rsid: findingKey, actionId: findingSentinelActionId)
    }

    /// Is this state effectively "done with this for now" (excluded from the
    /// pending priorities flow)? `discussed` and `done` count; `inProgress`
    /// does not (still surfaces with lower freshness so user can come back).
    var isResolved: Bool {
        status == .discussed || status == .done
    }
}

enum GenomeActionStatus: String, Sendable, Codable, Equatable {
    case pending
    case inProgress = "in_progress"
    case discussed
    case done
    case snoozed
    case dismissed
}

// MARK: - Genetic Evidence (provenance on Habits/Goals)

/// Marks a Habit or Goal as having been suggested by a genome finding. Renders
/// as a "🧬 Suggested by your DNA" banner on the habit/goal detail view.
struct GeneticEvidence: Sendable, Codable, Equatable {
    let rsid: String
    let gene: String
    let reason: String
    let actionId: String
}
