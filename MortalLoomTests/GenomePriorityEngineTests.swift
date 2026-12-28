import XCTest
@testable import MortalLoom

// MARK: - GenomePriorityEngine Tests
//
// Tests the pure-function priority ranker: severity/confidence/actionability/
// lifestyle/freshness scoring, dismissed/snoozed filtering, and the action
// lookup helpers (bucketActions / actions(for:)).

final class GenomePriorityEngineTests: XCTestCase {

    // MARK: - Fixtures

    /// Build a minimal CuratedMarker for tests — only the fields used by the
    /// priority engine are populated.
    private func curated(rsid: String,
                         gene: String = "GENE",
                         category: MarkerCategory = .longevity,
                         polarity: MarkerPolarity = .risk) -> CuratedMarker {
        CuratedMarker(
            rsid: rsid,
            gene: gene,
            name: "Test \(rsid)",
            category: category,
            description: "",
            implications: [:],
            rules: [],
            polarity: polarity
        )
    }

    private func markerResult(rsid: String,
                              status: GenomeMarkerStatus,
                              genotype: String? = nil,
                              polarity: MarkerPolarity = .risk) -> MarkerResult {
        MarkerResult(
            marker: curated(rsid: rsid, polarity: polarity),
            genotype: genotype,
            status: status,
            implication: ""
        )
    }

    private func clinvarHit(rsid: String,
                            severity: String,
                            stars: Int = 3,
                            condition: String = "test condition") -> ClinVarHit {
        ClinVarHit(
            rsid: rsid,
            genotype: "A/A",
            entry: ClinVarEntry(
                gene: "GENE",
                severity: severity,
                conditions: [condition],
                reviewStars: stars,
                significance: "",
                submissions: 1, alt: "A"
            )
        )
    }

    private func summary(_ results: [MarkerResult] = [], apoe: APOEResult? = nil) -> GenomeScanSummary {
        GenomeScanSummary(
            markerResults: results,
            apoeResult: apoe,
            scannedAt: Date()
        )
    }

    private func libraryAction(id: String,
                               rsid: String,
                               kind: GenomeActionKind = .lifestyle,
                               minStatus: GenomeMarkerStatus? = nil,
                               genotypes: [String]? = nil) -> GenomeAction {
        GenomeAction(
            id: id,
            kind: kind,
            title: "Test \(id)",
            detail: "",
            urgency: .soon,
            conditions: [GenomeActionCondition(rsid: rsid, genotypes: genotypes, minStatus: minStatus)],
            bridge: nil,
            citationIds: [],
            doctorTalkingPoint: nil
        )
    }

    // MARK: - severityScore

    func testSeverityScoreMarker() {
        XCTAssertEqual(GenomePriorityEngine.severityScore(for: .marker(markerResult(rsid: "rs1", status: .majorConcern))), 1.0)
        XCTAssertEqual(GenomePriorityEngine.severityScore(for: .marker(markerResult(rsid: "rs1", status: .concern))), 0.7)
        XCTAssertEqual(GenomePriorityEngine.severityScore(for: .marker(markerResult(rsid: "rs1", status: .beneficial))), 0.2)
        XCTAssertEqual(GenomePriorityEngine.severityScore(for: .marker(markerResult(rsid: "rs1", status: .typical))), 0.0)
    }

    func testSeverityScoreNeutralProtectiveMarkerIsZero() {
        // Protective-polarity concern = "lacks the beneficial allele" (baseline), not a finding.
        XCTAssertEqual(GenomePriorityEngine.severityScore(for: .marker(markerResult(rsid: "rs1", status: .concern, polarity: .protective))), 0.0)
        XCTAssertEqual(GenomePriorityEngine.severityScore(for: .marker(markerResult(rsid: "rs1", status: .majorConcern, polarity: .protective))), 0.0)
        // Beneficial protective markers still score.
        XCTAssertEqual(GenomePriorityEngine.severityScore(for: .marker(markerResult(rsid: "rs1", status: .beneficial, polarity: .protective))), 0.2)
    }

    func testSeverityScoreClinvar() {
        XCTAssertEqual(GenomePriorityEngine.severityScore(for: .clinvar(clinvarHit(rsid: "rs1", severity: "pathogenic"))), 1.0)
        XCTAssertEqual(GenomePriorityEngine.severityScore(for: .clinvar(clinvarHit(rsid: "rs1", severity: "risk_factor"))), 0.7)
        XCTAssertEqual(GenomePriorityEngine.severityScore(for: .clinvar(clinvarHit(rsid: "rs1", severity: "drug_response"))), 0.5)
        XCTAssertEqual(GenomePriorityEngine.severityScore(for: .clinvar(clinvarHit(rsid: "rs1", severity: "protective"))), 0.2)
        XCTAssertEqual(GenomePriorityEngine.severityScore(for: .clinvar(clinvarHit(rsid: "rs1", severity: "unknown"))), 0.0)
    }

    func testSeverityScoreApoe() {
        let major = APOEResult(haplotype: "ε4/ε4", frequency: "", riskMultiplier: "", status: .majorConcern, implication: "")
        let concern = APOEResult(haplotype: "ε3/ε4", frequency: "", riskMultiplier: "", status: .concern, implication: "")
        let beneficial = APOEResult(haplotype: "ε2/ε3", frequency: "", riskMultiplier: "", status: .beneficial, implication: "")
        let typical = APOEResult(haplotype: "ε3/ε3", frequency: "", riskMultiplier: "", status: .typical, implication: "")
        XCTAssertEqual(GenomePriorityEngine.severityScore(for: .apoe(major)), 1.0)
        XCTAssertEqual(GenomePriorityEngine.severityScore(for: .apoe(concern)), 0.7)
        XCTAssertEqual(GenomePriorityEngine.severityScore(for: .apoe(beneficial)), 0.2)
        XCTAssertEqual(GenomePriorityEngine.severityScore(for: .apoe(typical)), 0.0)
    }

    // MARK: - confidenceScore

    func testConfidenceScoreMarkerAndApoeFixed() {
        let m = PriorityFindingSource.marker(markerResult(rsid: "rs1", status: .concern))
        let a = APOEResult(haplotype: "ε4/ε4", frequency: "", riskMultiplier: "", status: .majorConcern, implication: "")
        XCTAssertEqual(GenomePriorityEngine.confidenceScore(for: m), 0.85)
        XCTAssertEqual(GenomePriorityEngine.confidenceScore(for: .apoe(a)), 0.85)
    }

    func testConfidenceScoreClinvarByStars() {
        XCTAssertEqual(GenomePriorityEngine.confidenceScore(for: .clinvar(clinvarHit(rsid: "rs1", severity: "pathogenic", stars: 4))), 1.0)
        XCTAssertEqual(GenomePriorityEngine.confidenceScore(for: .clinvar(clinvarHit(rsid: "rs1", severity: "pathogenic", stars: 5))), 1.0)
        XCTAssertEqual(GenomePriorityEngine.confidenceScore(for: .clinvar(clinvarHit(rsid: "rs1", severity: "pathogenic", stars: 3))), 0.85)
        XCTAssertEqual(GenomePriorityEngine.confidenceScore(for: .clinvar(clinvarHit(rsid: "rs1", severity: "pathogenic", stars: 2))), 0.7)
        XCTAssertEqual(GenomePriorityEngine.confidenceScore(for: .clinvar(clinvarHit(rsid: "rs1", severity: "pathogenic", stars: 1))), 0.6)
        XCTAssertEqual(GenomePriorityEngine.confidenceScore(for: .clinvar(clinvarHit(rsid: "rs1", severity: "pathogenic", stars: 0))), 0.5)
    }

    // MARK: - actionabilityScore

    func testActionabilityScoreEmptyActions() {
        XCTAssertEqual(GenomePriorityEngine.actionabilityScore(for: []), 0.6)
    }

    func testActionabilityScoreOnlyResearch() {
        let action = libraryAction(id: "research-1", rsid: "rs1", kind: .research)
        XCTAssertEqual(GenomePriorityEngine.actionabilityScore(for: [action]), 0.4)
    }

    func testActionabilityScoreContainsConcreteAction() {
        let research = libraryAction(id: "research-1", rsid: "rs1", kind: .research)
        let bloodTest = libraryAction(id: "blood-1", rsid: "rs1", kind: .bloodTest)
        XCTAssertEqual(GenomePriorityEngine.actionabilityScore(for: [research, bloodTest]), 1.0)
    }

    // MARK: - lifestyleAmplifier

    func testLifestyleAmplifierNilLifestyleNoEffect() {
        let source = PriorityFindingSource.marker(markerResult(rsid: "rs1333049", status: .concern))
        XCTAssertEqual(GenomePriorityEngine.lifestyleAmplifier(for: source, lifestyle: nil), 1.0)
    }

    func testLifestyleAmplifierApoeLowExerciseAmplifies() {
        let apoe = APOEResult(haplotype: "ε3/ε4", frequency: "", riskMultiplier: "", status: .concern, implication: "")
        var lifestyle = LifestyleData.default
        lifestyle.exerciseMinutesPerWeek = 30  // below WHO 150 target
        XCTAssertEqual(
            GenomePriorityEngine.lifestyleAmplifier(for: .apoe(apoe), lifestyle: lifestyle),
            1.4
        )
    }

    func testLifestyleAmplifierApoeAdequateExerciseNoBoost() {
        let apoe = APOEResult(haplotype: "ε3/ε4", frequency: "", riskMultiplier: "", status: .concern, implication: "")
        var lifestyle = LifestyleData.default
        lifestyle.exerciseMinutesPerWeek = 200
        XCTAssertEqual(
            GenomePriorityEngine.lifestyleAmplifier(for: .apoe(apoe), lifestyle: lifestyle),
            1.0
        )
    }

    func testLifestyleAmplifier9p21SmokerAmplifies() {
        let result = markerResult(rsid: "rs1333049", status: .concern)
        var lifestyle = LifestyleData.default
        lifestyle.smokingStatus = .current
        XCTAssertEqual(
            GenomePriorityEngine.lifestyleAmplifier(for: .marker(result), lifestyle: lifestyle),
            1.4
        )
    }

    func testLifestyleAmplifier9p21NonSmokerNoBoost() {
        let result = markerResult(rsid: "rs1333049", status: .concern)
        var lifestyle = LifestyleData.default
        lifestyle.smokingStatus = .never
        XCTAssertEqual(
            GenomePriorityEngine.lifestyleAmplifier(for: .marker(result), lifestyle: lifestyle),
            1.0
        )
    }

    func testLifestyleAmplifierClinvarUnchanged() {
        let hit = clinvarHit(rsid: "rs1", severity: "pathogenic")
        XCTAssertEqual(
            GenomePriorityEngine.lifestyleAmplifier(for: .clinvar(hit), lifestyle: LifestyleData.default),
            1.0
        )
    }

    // MARK: - freshnessScore

    func testFreshnessScoreEmptyState() {
        let counts = ActionStateCounts(pending: 0, inProgress: 0, discussed: 0, done: 0)
        XCTAssertEqual(GenomePriorityEngine.freshnessScore(stateCounts: counts), 1.0)
    }

    func testFreshnessScoreAllResolved() {
        let counts = ActionStateCounts(pending: 0, inProgress: 0, discussed: 1, done: 1)
        XCTAssertEqual(GenomePriorityEngine.freshnessScore(stateCounts: counts), 0.7)
    }

    func testFreshnessScoreInProgress() {
        let counts = ActionStateCounts(pending: 0, inProgress: 1, discussed: 0, done: 0)
        XCTAssertEqual(GenomePriorityEngine.freshnessScore(stateCounts: counts), 0.85)
    }

    func testFreshnessScoreSomePendingNotResolved() {
        let counts = ActionStateCounts(pending: 2, inProgress: 0, discussed: 0, done: 0)
        XCTAssertEqual(GenomePriorityEngine.freshnessScore(stateCounts: counts), 1.0)
    }

    // MARK: - bucketActions / actions(for:)

    func testBucketActionsIndexesByRsid() {
        let lib = [
            libraryAction(id: "a1", rsid: "rs1"),
            libraryAction(id: "a2", rsid: "rs1"),
            libraryAction(id: "a3", rsid: "rs2")
        ]
        let buckets = GenomePriorityEngine.bucketActions(lib)
        XCTAssertEqual(buckets.byRsid["rs1"]?.count, 2)
        XCTAssertEqual(buckets.byRsid["rs2"]?.count, 1)
        XCTAssertNil(buckets.byRsid["rs999"])
    }

    func testBucketActionsDeduplicatesActionWithRepeatedConditions() {
        // Action with two conditions both pointing at rs1 should appear once in the rs1 bucket.
        let action = GenomeAction(
            id: "a1",
            kind: .lifestyle,
            title: "",
            detail: "",
            urgency: .soon,
            conditions: [
                GenomeActionCondition(rsid: "rs1", minStatus: .concern),
                GenomeActionCondition(rsid: "rs1", minStatus: .majorConcern)
            ],
            bridge: nil,
            citationIds: [],
            doctorTalkingPoint: nil
        )
        let buckets = GenomePriorityEngine.bucketActions([action])
        XCTAssertEqual(buckets.byRsid["rs1"]?.count, 1)
    }

    func testActionsForMarkerFiltersByMinStatus() {
        let lib = [
            libraryAction(id: "a-concern", rsid: "rs1", minStatus: .concern),
            libraryAction(id: "a-major", rsid: "rs1", minStatus: .majorConcern)
        ]
        let bucket = GenomePriorityEngine.bucketActions(lib)
        let concernSource = PriorityFindingSource.marker(markerResult(rsid: "rs1", status: .concern))
        let majorSource = PriorityFindingSource.marker(markerResult(rsid: "rs1", status: .majorConcern))
        let concernActions = GenomePriorityEngine.actions(for: concernSource, bucketed: bucket)
        let majorActions = GenomePriorityEngine.actions(for: majorSource, bucketed: bucket)
        XCTAssertEqual(concernActions.map(\.id), ["a-concern"])  // major-only filtered out for concern
        XCTAssertEqual(Set(majorActions.map(\.id)), Set(["a-concern", "a-major"]))
        let baseline = markerResult(rsid: "rs1", status: .majorConcern, polarity: .protective)
        XCTAssertTrue(GenomePriorityEngine.actions(for: .marker(baseline), bucketed: bucket).isEmpty)
    }

    func testActionsForApoeFiltersByGenotype() {
        let action = libraryAction(id: "apoe-e4", rsid: "apoe", genotypes: ["ε3/ε4", "ε4/ε4"])
        let bucket = GenomePriorityEngine.bucketActions([action])
        let e4Carrier = APOEResult(haplotype: "ε3/ε4", frequency: "", riskMultiplier: "", status: .concern, implication: "")
        let e2 = APOEResult(haplotype: "ε2/ε3", frequency: "", riskMultiplier: "", status: .typical, implication: "")
        XCTAssertEqual(GenomePriorityEngine.actions(for: .apoe(e4Carrier), bucketed: bucket).count, 1)
        XCTAssertEqual(GenomePriorityEngine.actions(for: .apoe(e2), bucketed: bucket).count, 0)
    }

    func testActionsForClinvarMergesDirectAndGenericBuckets() {
        let direct = libraryAction(id: "direct", rsid: "rs999")
        let generic = libraryAction(id: "generic", rsid: "clinvar:pathogenic")
        let bucket = GenomePriorityEngine.bucketActions([direct, generic])
        let hit = clinvarHit(rsid: "rs999", severity: "pathogenic")
        let actions = GenomePriorityEngine.actions(for: .clinvar(hit), bucketed: bucket)
        XCTAssertEqual(Set(actions.map(\.id)), Set(["direct", "generic"]))
    }

    // MARK: - PriorityFindingSource computed properties

    func testFindingKeyMarker() {
        let s = PriorityFindingSource.marker(markerResult(rsid: "rs1234", status: .concern))
        XCTAssertEqual(s.findingKey, "rs1234")
        XCTAssertEqual(s.lookupRsid, "rs1234")
    }

    func testFindingKeyClinvarIncludesConditionWhenPresent() {
        let s = PriorityFindingSource.clinvar(clinvarHit(rsid: "rs1234", severity: "pathogenic", condition: "Some Condition"))
        XCTAssertEqual(s.findingKey, "rs1234:some condition")
        XCTAssertEqual(s.lookupRsid, "rs1234")
    }

    func testFindingKeyClinvarFallbackToRsidWhenConditionEmpty() {
        let hit = ClinVarHit(
            rsid: "rs1234",
            genotype: "A/A",
            entry: ClinVarEntry(gene: "G", severity: "pathogenic", conditions: [],
                                reviewStars: 3, significance: "", submissions: 1, alt: "A")
        )
        let s = PriorityFindingSource.clinvar(hit)
        XCTAssertEqual(s.findingKey, "rs1234")
    }

    func testFindingKeyApoeIsConstant() {
        let a = APOEResult(haplotype: "ε4/ε4", frequency: "", riskMultiplier: "", status: .majorConcern, implication: "")
        let s = PriorityFindingSource.apoe(a)
        XCTAssertEqual(s.findingKey, "apoe")
        XCTAssertEqual(s.lookupRsid, "apoe")
    }

    func testFindingTitlesAreNonEmpty() {
        XCTAssertFalse(PriorityFindingSource.marker(markerResult(rsid: "rs1", status: .concern)).title.isEmpty)
        XCTAssertFalse(PriorityFindingSource.clinvar(clinvarHit(rsid: "rs1", severity: "pathogenic")).title.isEmpty)
        let a = APOEResult(haplotype: "ε4/ε4", frequency: "", riskMultiplier: "", status: .majorConcern, implication: "")
        XCTAssertEqual(PriorityFindingSource.apoe(a).title, "APOE ε4/ε4")
    }

    func testFindingStatusLabels() {
        XCTAssertEqual(PriorityFindingSource.marker(markerResult(rsid: "rs1", status: .majorConcern)).statusLabel, "Major Concern")
        XCTAssertEqual(PriorityFindingSource.marker(markerResult(rsid: "rs1", status: .concern)).statusLabel, "Concern")
        XCTAssertEqual(PriorityFindingSource.marker(markerResult(rsid: "rs1", status: .beneficial)).statusLabel, "Beneficial")
        XCTAssertEqual(PriorityFindingSource.marker(markerResult(rsid: "rs1", status: .typical)).statusLabel, "Typical")
        XCTAssertEqual(PriorityFindingSource.marker(markerResult(rsid: "rs1", status: .notFound)).statusLabel, "Not Found")
    }

    func testFindingStatusLabelNeutralProtectiveMarker() {
        XCTAssertEqual(PriorityFindingSource.marker(markerResult(rsid: "rs1", status: .concern, polarity: .protective)).statusLabel, "No Benefit Variant")
        XCTAssertEqual(PriorityFindingSource.marker(markerResult(rsid: "rs1", status: .majorConcern, polarity: .protective)).statusLabel, "No Benefit Variant")
        XCTAssertEqual(PriorityFindingSource.marker(markerResult(rsid: "rs1", status: .beneficial, polarity: .protective)).statusLabel, "Beneficial")
        // Risk-polarity concerns keep their original labels.
        XCTAssertEqual(PriorityFindingSource.marker(markerResult(rsid: "rs1", status: .concern, polarity: .risk)).statusLabel, "Concern")
    }

    func testFindingHashableEquality() {
        let s1 = PriorityFindingSource.marker(markerResult(rsid: "rs1", status: .concern))
        let s2 = PriorityFindingSource.marker(markerResult(rsid: "rs1", status: .majorConcern))
        // Equality is by findingKey (rsid for marker), so different statuses but same rsid are equal.
        XCTAssertEqual(s1, s2)
        let s3 = PriorityFindingSource.marker(markerResult(rsid: "rs2", status: .concern))
        XCTAssertNotEqual(s1, s3)
    }

    // MARK: - clinvarSeverityLabel

    func testClinvarSeverityLabels() {
        XCTAssertEqual(clinvarSeverityLabel("pathogenic"), "Pathogenic")
        XCTAssertEqual(clinvarSeverityLabel("drug_response"), "Drug Response")
        XCTAssertEqual(clinvarSeverityLabel("risk_factor"), "Risk Factor")
        XCTAssertEqual(clinvarSeverityLabel("protective"), "Protective")
        XCTAssertEqual(clinvarSeverityLabel("unknown"), "Unknown")
    }

    // MARK: - rank — high-level integration

    func testRankExcludesTypicalAndNotFoundResults() {
        let scan = summary([
            markerResult(rsid: "rs-a", status: .typical),
            markerResult(rsid: "rs-b", status: .notFound),
            markerResult(rsid: "rs-c", status: .concern)
        ])
        let ranked = GenomePriorityEngine.rank(
            summary: scan, clinvarHits: [], library: [], states: [:], lifestyle: nil
        )
        XCTAssertEqual(ranked.map(\.id), ["rs-c"])
    }

    func testRankExcludesBeneficialWithoutActions() {
        // beneficial markers only surface if there's a curated action for them
        let scan = summary([markerResult(rsid: "rs-x", status: .beneficial)])
        let ranked = GenomePriorityEngine.rank(
            summary: scan, clinvarHits: [], library: [], states: [:], lifestyle: nil
        )
        XCTAssertTrue(ranked.isEmpty)
    }

    func testRankIncludesBeneficialWhenActionExists() {
        let scan = summary([markerResult(rsid: "rs-x", status: .beneficial)])
        let lib = [libraryAction(id: "a1", rsid: "rs-x")]
        let ranked = GenomePriorityEngine.rank(
            summary: scan, clinvarHits: [], library: lib, states: [:], lifestyle: nil
        )
        XCTAssertEqual(ranked.count, 1)
    }

    func testRankClinvarIncludesOnlyActionableSeverities() {
        let hits = [
            clinvarHit(rsid: "rs-1", severity: "pathogenic"),
            clinvarHit(rsid: "rs-2", severity: "risk_factor"),
            clinvarHit(rsid: "rs-3", severity: "drug_response"),
            clinvarHit(rsid: "rs-4", severity: "protective"),
            clinvarHit(rsid: "rs-5", severity: "benign")
        ]
        let ranked = GenomePriorityEngine.rank(
            summary: summary(), clinvarHits: hits, library: [], states: [:], lifestyle: nil
        )
        // pathogenic + risk_factor + drug_response — protective + benign filtered out
        XCTAssertEqual(ranked.count, 3)
    }

    func testRankExcludesNeutralProtectiveConcerns() {
        let scan = summary([
            markerResult(rsid: "rs-p1", status: .concern, polarity: .protective),
            markerResult(rsid: "rs-p2", status: .majorConcern, polarity: .protective)
        ])
        let ranked = GenomePriorityEngine.rank(
            summary: scan, clinvarHits: [], library: [], states: [:], lifestyle: nil
        )
        XCTAssertTrue(ranked.isEmpty)
    }

    func testRankIncludesProtectiveBeneficialWhenActionExists() {
        let scan = summary([markerResult(rsid: "rs-p", status: .beneficial, polarity: .protective)])
        let lib = [libraryAction(id: "a1", rsid: "rs-p")]
        let ranked = GenomePriorityEngine.rank(
            summary: scan, clinvarHits: [], library: lib, states: [:], lifestyle: nil
        )
        XCTAssertEqual(ranked.map(\.id), ["rs-p"])
    }

    func testRankKeepsRiskConcernWhileExcludingNeutralProtective() {
        let scan = summary([
            markerResult(rsid: "rs-protective", status: .majorConcern, polarity: .protective),
            markerResult(rsid: "rs-risk", status: .concern, polarity: .risk)
        ])
        XCTAssertEqual(scan.statusCounts, [.typical: 1, .concern: 1])
        let record = GenomeScanRecord.from(scan)
        XCTAssertEqual(record.categoryRisks, [
            "longevity": .init(beneficial: 0, typical: 1, concern: 1, majorConcern: 0)
        ])
        XCTAssertEqual(DeathClockEngine.genomeAdjustment(record), -0.2)
        let ranked = GenomePriorityEngine.rank(
            summary: scan, clinvarHits: [], library: [], states: [:], lifestyle: nil
        )
        XCTAssertEqual(ranked.map(\.id), ["rs-risk"])
    }

    func testRankCapsAtMaxPriorities() {
        let many = (0..<20).map { markerResult(rsid: "rs-\($0)", status: .majorConcern) }
        let ranked = GenomePriorityEngine.rank(
            summary: summary(many), clinvarHits: [], library: [], states: [:], lifestyle: nil
        )
        XCTAssertEqual(ranked.count, GenomePriorityEngine.maxPriorities)
    }

    func testRankSortsBySeverityDescending() {
        let scan = summary([
            markerResult(rsid: "rs-low", status: .concern),
            markerResult(rsid: "rs-high", status: .majorConcern)
        ])
        let ranked = GenomePriorityEngine.rank(
            summary: scan, clinvarHits: [], library: [], states: [:], lifestyle: nil
        )
        XCTAssertEqual(ranked.first?.id, "rs-high")
        XCTAssertGreaterThan(ranked[0].score, ranked[1].score)
    }

    func testRankFiltersOutAllDismissedFindings() {
        let scan = summary([markerResult(rsid: "rs-x", status: .majorConcern)])
        let lib = [libraryAction(id: "a1", rsid: "rs-x")]
        let dismissed = GenomeActionState(
            key: GenomeActionState.key(rsid: "rs-x", actionId: "a1"),
            status: .dismissed
        )
        let states = [dismissed.key: dismissed]
        let ranked = GenomePriorityEngine.rank(
            summary: scan, clinvarHits: [], library: lib, states: states, lifestyle: nil
        )
        XCTAssertTrue(ranked.isEmpty)
    }

    func testRankFiltersOutSnoozedFindingsWithinWindow() {
        let scan = summary([markerResult(rsid: "rs-x", status: .majorConcern)])
        let lib = [libraryAction(id: "a1", rsid: "rs-x")]
        let snoozed = GenomeActionState(
            key: GenomeActionState.key(rsid: "rs-x", actionId: "a1"),
            status: .snoozed,
            updatedAt: "2026-01-01"
        )
        let states = [snoozed.key: snoozed]
        let day179 = Calendar.current.date(byAdding: .day, value: GenomePriorityEngine.snoozeDays - 1,
                                           to: DateFormatting.dateFromString("2026-01-01")!)!
        let ranked = GenomePriorityEngine.rank(
            summary: scan, clinvarHits: [], library: lib, states: states, lifestyle: nil, today: day179
        )
        XCTAssertTrue(ranked.isEmpty)
    }

    func testRankRestoresSnoozedFindingWithActionsWhenSnoozeExpiresUsingToday() {
        let scan = summary([markerResult(rsid: "rs-x", status: .majorConcern)])
        let lib = [libraryAction(id: "a1", rsid: "rs-x")]
        let snoozed = GenomeActionState(
            key: GenomeActionState.key(rsid: "rs-x", actionId: "a1"),
            status: .snoozed,
            updatedAt: "2026-01-01"
        )
        let states = [snoozed.key: snoozed]
        let baseDate = DateFormatting.dateFromString("2026-01-01")!
        let day179 = Calendar.current.date(byAdding: .day, value: GenomePriorityEngine.snoozeDays - 1, to: baseDate)!
        let day180 = Calendar.current.date(byAdding: .day, value: GenomePriorityEngine.snoozeDays, to: baseDate)!

        XCTAssertTrue(
            GenomePriorityEngine.rank(
                summary: scan, clinvarHits: [], library: lib, states: states, lifestyle: nil, today: day179
            ).isEmpty
        )
        let expiredRanked = GenomePriorityEngine.rank(
            summary: scan, clinvarHits: [], library: lib, states: states, lifestyle: nil, today: day180
        )
        XCTAssertEqual(expiredRanked.map(\.id), ["rs-x"])
    }

    func testRankFiltersAndRestoresActionlessDismissedFindingViaSentinel() {
        let marker = markerResult(rsid: "rs-no-actions", status: .majorConcern)
        let scan = summary([marker])
        let source = PriorityFindingSource.marker(marker)
        let sentinelKey = GenomeActionState.sentinelKey(for: source.findingKey)
        var states = [
            sentinelKey: GenomeActionState(key: sentinelKey, status: .dismissed, updatedAt: "2026-01-01")
        ]

        XCTAssertEqual(
            GenomePriorityEngine.hiddenState(for: source, actions: [], states: states),
            .dismissed
        )
        XCTAssertTrue(
            GenomePriorityEngine.rank(
                summary: scan, clinvarHits: [], library: [], states: states, lifestyle: nil
            ).isEmpty
        )

        // Restoring removes the sentinel entry and returns the finding to priorities.
        states.removeValue(forKey: sentinelKey)
        XCTAssertNil(GenomePriorityEngine.hiddenState(for: source, actions: [], states: states))
        XCTAssertEqual(
            GenomePriorityEngine.rank(
                summary: scan, clinvarHits: [], library: [], states: states, lifestyle: nil
            ).map(\.id),
            ["rs-no-actions"]
        )
    }

    func testRankFiltersActionlessSnoozedFindingAndExpiresDeterministicallyWithToday() {
        let marker = markerResult(rsid: "rs-no-actions", status: .concern)
        let scan = summary([marker])
        let source = PriorityFindingSource.marker(marker)
        let sentinelKey = GenomeActionState.sentinelKey(for: source.findingKey)
        let states = [
            sentinelKey: GenomeActionState(key: sentinelKey, status: .snoozed, updatedAt: "2026-01-01")
        ]
        let baseDate = DateFormatting.dateFromString("2026-01-01")!
        let day179 = Calendar.current.date(byAdding: .day, value: GenomePriorityEngine.snoozeDays - 1, to: baseDate)!
        let day180 = Calendar.current.date(byAdding: .day, value: GenomePriorityEngine.snoozeDays, to: baseDate)!

        XCTAssertEqual(
            GenomePriorityEngine.hiddenState(for: source, actions: [], states: states, today: day179),
            .snoozed(daysRemaining: 1)
        )
        XCTAssertTrue(
            GenomePriorityEngine.rank(
                summary: scan, clinvarHits: [], library: [], states: states, lifestyle: nil, today: day179
            ).isEmpty
        )

        XCTAssertNil(
            GenomePriorityEngine.hiddenState(for: source, actions: [], states: states, today: day180)
        )
        XCTAssertEqual(
            GenomePriorityEngine.rank(
                summary: scan, clinvarHits: [], library: [], states: states, lifestyle: nil, today: day180
            ).map(\.id),
            ["rs-no-actions"]
        )
    }

    func testRankFiltersAndRestoresActionlessClinVarRiskFactorViaSentinel() {
        let hit = clinvarHit(rsid: "rs-rf", severity: "risk_factor", condition: "Atrial Fibrillation")
        let source = PriorityFindingSource.clinvar(hit)
        let sentinelKey = GenomeActionState.sentinelKey(for: source.findingKey)
        var states = [
            sentinelKey: GenomeActionState(key: sentinelKey, status: .dismissed, updatedAt: "2026-01-01")
        ]

        XCTAssertTrue(
            GenomePriorityEngine.rank(
                summary: summary(), clinvarHits: [hit], library: [], states: states, lifestyle: nil
            ).isEmpty
        )

        states.removeValue(forKey: sentinelKey)
        XCTAssertEqual(
            GenomePriorityEngine.rank(
                summary: summary(), clinvarHits: [hit], library: [], states: states, lifestyle: nil
            ).map(\.id),
            [source.findingKey]
        )
    }

    func testRankIncludesApoeWhenNotTypical() {
        let apoe = APOEResult(haplotype: "ε4/ε4", frequency: "", riskMultiplier: "",
                              status: .majorConcern, implication: "")
        let ranked = GenomePriorityEngine.rank(
            summary: summary(apoe: apoe), clinvarHits: [], library: [], states: [:], lifestyle: nil
        )
        XCTAssertEqual(ranked.first?.id, "apoe")
    }

    func testRankExcludesApoeTypical() {
        let apoe = APOEResult(haplotype: "ε3/ε3", frequency: "", riskMultiplier: "",
                              status: .typical, implication: "")
        let ranked = GenomePriorityEngine.rank(
            summary: summary(apoe: apoe), clinvarHits: [], library: [], states: [:], lifestyle: nil
        )
        XCTAssertTrue(ranked.isEmpty)
    }

    func testRankReportsAccurateActionCount() {
        let scan = summary([markerResult(rsid: "rs-x", status: .concern)])
        let lib = [
            libraryAction(id: "a1", rsid: "rs-x"),
            libraryAction(id: "a2", rsid: "rs-x", kind: .bloodTest)
        ]
        let ranked = GenomePriorityEngine.rank(
            summary: scan, clinvarHits: [], library: lib, states: [:], lifestyle: nil
        )
        XCTAssertEqual(ranked.first?.actionCount, 2)
    }

    func testRankConvenienceActionsLookupOverload() {
        // Convenience overload that buckets on demand should give same results as bucketed call
        let lib = [libraryAction(id: "a", rsid: "rs1", minStatus: .concern)]
        let source = PriorityFindingSource.marker(markerResult(rsid: "rs1", status: .concern))
        let direct = GenomePriorityEngine.actions(for: source, in: lib)
        XCTAssertEqual(direct.count, 1)
        XCTAssertEqual(direct.first?.id, "a")
    }

    // MARK: - Constants

    func testEngineConstantsAreReasonable() {
        XCTAssertGreaterThan(GenomePriorityEngine.maxPriorities, 0)
        XCTAssertGreaterThan(GenomePriorityEngine.snoozeDays, 0)
    }
}

// MARK: - Overview Genome Priority Refresh & Sex Filtering Tests

@MainActor
final class OverviewGenomePriorityTests: XCTestCase {

    private func makeMarkerResult(
        rsid: String,
        gene: String,
        category: MarkerCategory,
        status: GenomeMarkerStatus = .majorConcern
    ) -> MarkerResult {
        MarkerResult(
            marker: CuratedMarker(
                rsid: rsid,
                gene: gene,
                name: "\(gene) risk",
                category: category,
                description: "",
                implications: [:],
                rules: [],
                polarity: .risk
            ),
            genotype: "AT",
            status: status,
            implication: "Elevated risk"
        )
    }

    private func makeClinVarHit(
        rsid: String,
        gene: String,
        condition: String,
        severity: String = "pathogenic"
    ) -> ClinVarHit {
        ClinVarHit(
            rsid: rsid,
            genotype: "AG",
            entry: ClinVarEntry(
                gene: gene,
                severity: severity,
                conditions: [condition],
                reviewStars: 4,
                significance: "Pathogenic",
                submissions: 3, alt: "G"
            )
        )
    }

    private func makeBaseAppData(
        sex: BiologicalSex? = .male,
        scannedAt: Date = Date(timeIntervalSince1970: 1_700_000_000)
    ) -> AppData {
        var data = AppData.empty
        data.profile.birthDate = "1985-06-15"
        data.profile.biologicalSex = sex
        data.profile.lifestyle = LifestyleData(
            smokingStatus: .never,
            exerciseMinutesPerWeek: 200,
            sleepHoursPerNight: 7.5,
            dietQuality: .excellent,
            stressLevel: .low,
            bmi: 22.0
        )
        data.genomeScanRecord = GenomeScanRecord(
            scannedAt: scannedAt,
            apoeHaplotype: "\u{03B5}3/\u{03B5}4",
            apoeStatus: .concern,
            categoryRisks: [:],
            rulesRevision: GenomeScanRecord.currentRulesRevision
        )
        return data
    }

    func testOverviewRankFiltersOppositeSexMarkersAndClinVarThemes() {
        let breastMarker = makeMarkerResult(rsid: "rs80357906", gene: "BRCA1", category: .cancerBreast)
        let prostateMarker = makeMarkerResult(rsid: "rs138213197", gene: "HOXB13", category: .cancerProstate)
        let summary = GenomeScanSummary(
            markerResults: [breastMarker, prostateMarker],
            apoeResult: nil,
            scannedAt: Date()
        )
        let filtered = SexFilter.male.filter(summary: summary, clinvarHits: [])
        XCTAssertEqual(filtered.summary.statusCounts, [.majorConcern: 1])
        let breastHit = makeClinVarHit(rsid: "rs111111", gene: "BRCA2", condition: "Hereditary breast and ovarian cancer syndrome")
        let prostateHit = makeClinVarHit(rsid: "rs222222", gene: "HOXB13", condition: "Hereditary prostate cancer")

        let malePriorities = OverviewViewModel.rankGenomePriorities(
            summary: summary,
            clinvarHits: [breastHit, prostateHit],
            biologicalSex: .male,
            actionStates: [:],
            lifestyle: .default
        )
        let maleKeys = Set(malePriorities.map(\.source.findingKey))
        XCTAssertFalse(maleKeys.contains("rs80357906"), "Male profile should exclude breast/ovarian marker")
        XCTAssertFalse(maleKeys.contains(PriorityFindingSource.clinvar(breastHit).findingKey), "Male profile should exclude breast/ovarian ClinVar theme")
        XCTAssertTrue(maleKeys.contains("rs138213197"), "Male profile should retain prostate marker")
        XCTAssertTrue(maleKeys.contains(PriorityFindingSource.clinvar(prostateHit).findingKey), "Male profile should retain prostate ClinVar theme")

        let femalePriorities = OverviewViewModel.rankGenomePriorities(
            summary: summary,
            clinvarHits: [breastHit, prostateHit],
            biologicalSex: .female,
            actionStates: [:],
            lifestyle: .default
        )
        let femaleKeys = Set(femalePriorities.map(\.source.findingKey))
        XCTAssertTrue(femaleKeys.contains("rs80357906"), "Female profile should retain breast/ovarian marker")
        XCTAssertTrue(femaleKeys.contains(PriorityFindingSource.clinvar(breastHit).findingKey), "Female profile should retain breast/ovarian ClinVar theme")
        XCTAssertFalse(femaleKeys.contains("rs138213197"), "Female profile should exclude prostate marker")
        XCTAssertFalse(femaleKeys.contains(PriorityFindingSource.clinvar(prostateHit).findingKey), "Female profile should exclude prostate ClinVar theme")
    }

    func testOverviewViewModelRefreshesPrioritiesOnActionStateLifestyleAndSexChanges() {
        let scannedAt = Date(timeIntervalSince1970: 1_700_000_000)
        let apoe = APOEResult(
            haplotype: "\u{03B5}3/\u{03B5}4",
            frequency: "~25%",
            riskMultiplier: "2-3x",
            status: .concern,
            implication: "One APOE4 copy"
        )
        let breastMarker = makeMarkerResult(rsid: "rs80357906", gene: "BRCA1", category: .cancerBreast)
        let prostateMarker = makeMarkerResult(rsid: "rs138213197", gene: "HOXB13", category: .cancerProstate)
        let summary = GenomeScanSummary(
            markerResults: [breastMarker, prostateMarker],
            apoeResult: apoe,
            scannedAt: scannedAt
        )

        var data = makeBaseAppData(sex: .male, scannedAt: scannedAt)
        let vm = OverviewViewModel(loadClinVarSyncedAt: { nil })
        vm.applyGenomeScan(
            summary: summary,
            clinvarHits: [],
            scannedAt: scannedAt,
            clinvarSyncedAt: nil
        )
        vm.apply(data: data)

        // Initial male state: APOE recommendation present with findingKey, breast marker excluded.
        let initialApoeRec = vm.cachedRecommendations.first(where: { $0.targetGenomeFindingKey == "apoe" })
        XCTAssertNotNil(initialApoeRec)
        XCTAssertEqual(initialApoeRec?.targetGenomeTab, .genome)
        let initialApoeScore = vm.cachedGenomePriorities.first(where: { $0.source.findingKey == "apoe" })?.score ?? 0
        XCTAssertFalse(vm.cachedGenomePriorities.contains(where: { $0.source.findingKey == "rs80357906" }))
        XCTAssertTrue(vm.cachedGenomePriorities.contains(where: { $0.source.findingKey == "rs138213197" }))

        // 1. Accepting an APOE action (.inProgress) hides it from Overview recommendations without scannedAt changing.
        guard let topApoeAction = vm.cachedGenomePriorities.first(where: { $0.source.findingKey == "apoe" })?.topAction else {
            XCTFail("Expected APOE top action")
            return
        }
        let inProgressKey = GenomeActionState.key(rsid: "apoe", actionId: topApoeAction.id)
        data.genomeActionStates[inProgressKey] = GenomeActionState(
            key: inProgressKey,
            status: .inProgress
        )
        vm.apply(data: data)
        XCTAssertNil(
            vm.cachedRecommendations.first(where: { $0.targetGenomeFindingKey == "apoe" }),
            "Accepted (.inProgress) DNA finding should drop from Overview recommendations immediately"
        )

        // 2. Dismissing all APOE actions removes APOE from cachedGenomePriorities without scannedAt changing.
        let apoeActions = GenomePriorityEngine.actions(for: .apoe(apoe))
        for action in apoeActions {
            let key = GenomeActionState.key(rsid: "apoe", actionId: action.id)
            data.genomeActionStates[key] = GenomeActionState(
                key: key,
                status: .dismissed
            )
        }
        vm.apply(data: data)
        XCTAssertFalse(
            vm.cachedGenomePriorities.contains(where: { $0.source.findingKey == "apoe" }),
            "Dismissed DNA finding should drop from cachedGenomePriorities immediately"
        )

        // 3. Clearing action states and lowering exercise below WHO target amplifies APOE score.
        data.genomeActionStates = [:]
        data.profile.lifestyle.exerciseMinutesPerWeek = 30
        vm.apply(data: data)
        let amplifiedScore = vm.cachedGenomePriorities.first(where: { $0.source.findingKey == "apoe" })?.score ?? 0
        XCTAssertGreaterThan(amplifiedScore, initialApoeScore, "Lower exercise should amplify APOE ε4 priority score")

        // 4. Switching biologicalSex to female immediately swaps breast/prostate priorities.
        data.profile.biologicalSex = .female
        vm.apply(data: data)
        XCTAssertTrue(vm.cachedGenomePriorities.contains(where: { $0.source.findingKey == "rs80357906" }))
        XCTAssertFalse(vm.cachedGenomePriorities.contains(where: { $0.source.findingKey == "rs138213197" }))

        // 5. Updating cached ClinVar hits surfaces new ClinVar-derived recommendations immediately.
        let clinvarHit = makeClinVarHit(rsid: "rs999999", gene: "LDLR", condition: "Familial Hypercholesterolemia")
        vm.applyGenomeScan(
            summary: summary,
            clinvarHits: [clinvarHit],
            scannedAt: scannedAt,
            clinvarSyncedAt: "2026-12-25T21:00:00Z"
        )
        let clinvarFindingKey = PriorityFindingSource.clinvar(clinvarHit).findingKey
        XCTAssertNotNil(
            vm.cachedRecommendations.first(where: { $0.targetGenomeFindingKey == clinvarFindingKey }),
            "Synced ClinVar hit should surface in Overview recommendations with its findingKey"
        )
    }

    func testStaleClinVarStatusProbeDoesNotCancelNewerScan() async {
        let scannedAt = Date(timeIntervalSince1970: 1_700_000_000)
        let summary = GenomeScanSummary(
            markerResults: [],
            apoeResult: nil,
            scannedAt: scannedAt
        )
        let clinvarHit = makeClinVarHit(rsid: "rs999999", gene: "LDLR", condition: "Familial Hypercholesterolemia")
        let syncedAt = "2026-12-25T21:00:00Z"

        actor ProbeCoordinator {
            var cleanedUp = false
            var probeCount = 0
            var autoProbeFinished = false
            var autoProbeFinishedContinuation: CheckedContinuation<Bool, Never>?
            var staleProbeContinuation: CheckedContinuation<String?, Never>?
            var staleProbeRegisteredContinuation: CheckedContinuation<Bool, Never>?
            var scanContinuation: CheckedContinuation<OverviewViewModel.GenomeScanResult?, Never>?
            var scanStartedContinuation: CheckedContinuation<Bool, Never>?

            func nextProbe() async -> String? {
                if cleanedUp { return nil }
                probeCount += 1
                if probeCount == 1 {
                    autoProbeFinished = true
                    autoProbeFinishedContinuation?.resume(returning: true)
                    autoProbeFinishedContinuation = nil
                    return nil
                }
                if probeCount == 2 {
                    return await withCheckedContinuation { continuation in
                        if cleanedUp {
                            continuation.resume(returning: nil)
                        } else {
                            staleProbeContinuation = continuation
                            staleProbeRegisteredContinuation?.resume(returning: true)
                            staleProbeRegisteredContinuation = nil
                        }
                    }
                }
                return "2026-12-25T21:00:00Z"
            }

            func waitForAutoProbeFinished(timeoutSeconds: UInt64 = 5) async -> Bool {
                if autoProbeFinished { return true }
                let timeoutTask = Task {
                    try? await Task.sleep(nanoseconds: timeoutSeconds * 1_000_000_000)
                    self.timeoutAutoProbeWait()
                }
                defer { timeoutTask.cancel() }
                return await withCheckedContinuation { continuation in
                    if autoProbeFinished {
                        continuation.resume(returning: true)
                    } else {
                        autoProbeFinishedContinuation = continuation
                    }
                }
            }

            private func timeoutAutoProbeWait() {
                autoProbeFinishedContinuation?.resume(returning: false)
                autoProbeFinishedContinuation = nil
            }

            func waitForStaleProbeRegistered(timeoutSeconds: UInt64 = 5) async -> Bool {
                if staleProbeContinuation != nil { return true }
                let timeoutTask = Task {
                    try? await Task.sleep(nanoseconds: timeoutSeconds * 1_000_000_000)
                    self.timeoutStaleProbeWait()
                }
                defer { timeoutTask.cancel() }
                return await withCheckedContinuation { continuation in
                    if staleProbeContinuation != nil {
                        continuation.resume(returning: true)
                    } else {
                        staleProbeRegisteredContinuation = continuation
                    }
                }
            }

            private func timeoutStaleProbeWait() {
                staleProbeRegisteredContinuation?.resume(returning: false)
                staleProbeRegisteredContinuation = nil
            }

            func resumeStaleProbeWithNil() {
                staleProbeContinuation?.resume(returning: nil)
                staleProbeContinuation = nil
            }

            func runScan() async -> OverviewViewModel.GenomeScanResult? {
                if cleanedUp { return nil }
                scanStartedContinuation?.resume(returning: true)
                scanStartedContinuation = nil
                return await withCheckedContinuation { continuation in
                    if cleanedUp {
                        continuation.resume(returning: nil)
                    } else {
                        scanContinuation = continuation
                    }
                }
            }

            func waitForScanStarted(timeoutSeconds: UInt64 = 5) async -> Bool {
                if scanContinuation != nil { return true }
                let timeoutTask = Task {
                    try? await Task.sleep(nanoseconds: timeoutSeconds * 1_000_000_000)
                    self.timeoutScanWait()
                }
                defer { timeoutTask.cancel() }
                return await withCheckedContinuation { continuation in
                    if scanContinuation != nil {
                        continuation.resume(returning: true)
                    } else {
                        scanStartedContinuation = continuation
                    }
                }
            }

            private func timeoutScanWait() {
                scanStartedContinuation?.resume(returning: false)
                scanStartedContinuation = nil
            }

            func finishScan(with result: OverviewViewModel.GenomeScanResult) {
                scanContinuation?.resume(returning: result)
                scanContinuation = nil
            }

            func releasePendingContinuations() {
                cleanedUp = true
                autoProbeFinishedContinuation?.resume(returning: false)
                autoProbeFinishedContinuation = nil
                staleProbeRegisteredContinuation?.resume(returning: false)
                staleProbeRegisteredContinuation = nil
                scanStartedContinuation?.resume(returning: false)
                scanStartedContinuation = nil
                staleProbeContinuation?.resume(returning: nil)
                staleProbeContinuation = nil
                scanContinuation?.resume(returning: nil)
                scanContinuation = nil
            }
        }

        let coordinator = ProbeCoordinator()
        let vm = OverviewViewModel(
            loadClinVarSyncedAt: { await coordinator.nextProbe() },
            runGenomeScan: { _, _, _ in await coordinator.runScan() }
        )

        let data = makeBaseAppData(sex: .male, scannedAt: scannedAt)
        // Seed curated-only cache with no ClinVar synced BEFORE calling `apply(data:)`
        // so the automatic nil-status probe sees a matching cache and cannot start a scan.
        vm.applyGenomeScan(
            summary: summary,
            clinvarHits: [],
            scannedAt: scannedAt,
            clinvarSyncedAt: nil
        )
        vm.apply(data: data)
        guard await coordinator.waitForAutoProbeFinished() else {
            await coordinator.releasePendingContinuations()
            return XCTFail("Timed out waiting for automatic ClinVar status probe to finish")
        }

        // Probe 2 starts (simulating pre-sync status returning nil) and suspends.
        let staleProbeTask = Task { @MainActor in
            await vm.loadGenomeInputsIfNeeded()
        }
        guard await coordinator.waitForStaleProbeRegistered() else {
            await coordinator.releasePendingContinuations()
            await staleProbeTask.value
            return XCTFail("Timed out waiting for stale ClinVar status probe to register")
        }

        // Probe 3 starts after ClinVar syncs, returns syncedAt immediately, and kicks off the scan.
        let newerProbeTask = Task { @MainActor in
            await vm.loadGenomeInputsIfNeeded()
        }
        guard await coordinator.waitForScanStarted() else {
            await coordinator.releasePendingContinuations()
            await staleProbeTask.value
            await newerProbeTask.value
            return XCTFail("Timed out waiting for newer ClinVar scan to start")
        }

        // Probe 2 now finishes late with `nil` — must be discarded instead of cancelling Probe 3's scan.
        await coordinator.resumeStaleProbeWithNil()
        await staleProbeTask.value

        // Probe 3's scan finishes and commits the ClinVar finding.
        await coordinator.finishScan(with: (summary, [clinvarHit], syncedAt))
        await newerProbeTask.value
        await vm.waitForInFlightGenomeLoad()
        await coordinator.releasePendingContinuations()

        let expectedKey = PriorityFindingSource.clinvar(clinvarHit).findingKey
        XCTAssertNotNil(
            vm.cachedRecommendations.first(where: { $0.targetGenomeFindingKey == expectedKey }),
            "Newer ClinVar scan should still commit even when an older status probe completes last"
        )
    }
}
