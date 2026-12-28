import Foundation

/// Lightweight, Codable summary of a genome scan for persistence in AppData.
/// Captures per-category risk counts and APOE haplotype so the longevity engine
/// can apply genome-based life expectancy adjustments without re-scanning.
struct GenomeScanRecord: Codable, Sendable, Equatable {
    /// When the genome was scanned. A recount under newer rules keeps it.
    var scannedAt: Date
    let apoeHaplotype: String?
    let apoeStatus: GenomeMarkerStatus?
    let categoryRisks: [String: CategoryRisk]
    /// Revision of the curated marker rules that produced the counts; `nil`
    /// for records saved before revisions were tracked.
    var rulesRevision: Int?

    /// Generated once per import. The matching raw file can arrive before
    /// or after this record. Records from older releases have no identifier.
    var importID: UUID?

    /// Bump whenever classification or scoring changes so saved counts are redone.
    /// Revision 4 counts the absence of a protective allele as typical.
    static let currentRulesRevision = 4

    /// `scannedAt` of a record whose genome file has since been replaced. It
    /// is older than any real scan, so the next one is saved even if its
    /// findings match, also after an app restart.
    static let awaitingRescan = Date(timeIntervalSince1970: 0)

    struct CategoryRisk: Codable, Sendable, Equatable {
        let beneficial: Int
        let typical: Int
        let concern: Int
        let majorConcern: Int
    }

    /// Whether both records hold the same findings. `scannedAt` is ignored:
    /// rescanning an unchanged genome must not count as a change.
    func hasSameResults(as other: GenomeScanRecord) -> Bool {
        apoeHaplotype == other.apoeHaplotype
            && apoeStatus == other.apoeStatus
            && categoryRisks == other.categoryRisks
    }

    /// Build a GenomeScanRecord from a live GenomeScanSummary.
    static func from(_ summary: GenomeScanSummary) -> GenomeScanRecord {
        var risks: [String: CategoryRisk] = [:]

        // Persist the same scores as the scan summary, omitting missing markers.
        var categoryBuckets: [String: [GenomeMarkerStatus: Int]] = [:]
        for result in summary.markerResults where result.status != .notFound {
            let key = result.marker.category.rawValue
            categoryBuckets[key, default: [:]][result.scoringStatus, default: 0] += 1
        }

        for (category, counts) in categoryBuckets {
            risks[category] = CategoryRisk(
                beneficial: counts[.beneficial] ?? 0,
                typical: counts[.typical] ?? 0,
                concern: counts[.concern] ?? 0,
                majorConcern: counts[.majorConcern] ?? 0
            )
        }

        return GenomeScanRecord(
            scannedAt: summary.scannedAt,
            apoeHaplotype: summary.apoeResult?.haplotype,
            apoeStatus: summary.apoeResult?.status,
            categoryRisks: risks,
            rulesRevision: currentRulesRevision
        )
    }
}
