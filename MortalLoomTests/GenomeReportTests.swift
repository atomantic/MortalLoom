import XCTest
import PDFKit
@testable import MortalLoom

// MARK: - GenomeReport Tests
//
// Covers the pure pre-/post-visit content builders (which sections appear, how
// findings/notes/drug-response variants map into blocks, talking-point dedup)
// and a smoke test that the Core Text renderer produces a parseable PDF.

final class GenomeReportTests: XCTestCase {

    // MARK: - Fixtures

    /// APOE ε4/ε4 finding — matches real library actions (cardio + genetic
    /// counselor), both of which carry doctor talking points, so the builder has
    /// real bullets/talking points to emit.
    private func apoeFinding() -> PriorityFinding {
        let apoe = APOEResult(
            haplotype: "\u{03B5}4/\u{03B5}4",
            frequency: "2%",
            riskMultiplier: "~12x",
            status: .majorConcern,
            implication: "Highest APOE Alzheimer's risk."
        )
        return PriorityFinding(
            id: "apoe",
            source: .apoe(apoe),
            score: 1.0,
            topAction: nil,
            actionCount: 0,
            stateCounts: ActionStateCounts(pending: 0, inProgress: 0, discussed: 0, done: 0)
        )
    }

    private func drugHit(rsid: String = "rs4244285",
                         gene: String = "CYP2C19",
                         condition: String = "clopidogrel response") -> ClinVarHit {
        ClinVarHit(
            rsid: rsid,
            genotype: "A/A",
            entry: ClinVarEntry(
                gene: gene,
                severity: "drug_response",
                conditions: [condition],
                reviewStars: 3,
                significance: "",
                submissions: 1, alt: "A"
            )
        )
    }

    private let date = Date(timeIntervalSince1970: 1_760_000_000) // fixed for determinism

    // MARK: - Pre-visit

    func testPrevisitIncludesAllThreeSections() {
        let content = GenomeReport.previsit(
            priorities: [apoeFinding()],
            clinvarHits: [drugHit()],
            date: date
        )
        XCTAssertEqual(content.title, "Doctor Visit Prep")
        let titles = content.sections.map(\.title)
        XCTAssertEqual(titles, ["Top Priorities", "Drug-Response Variants", "Questions for Your Doctor"])
    }

    func testPrevisitTopPrioritiesHasFindingHeaderAndActionBullets() {
        let content = GenomeReport.previsit(priorities: [apoeFinding()], clinvarHits: [], date: date)
        let blocks = content.sections.first { $0.title == "Top Priorities" }?.blocks ?? []

        guard case let .findingHeader(title, status, genotype) = blocks.first else {
            return XCTFail("expected a finding header first")
        }
        XCTAssertTrue(title.contains("APOE"))
        XCTAssertEqual(status, "Major Concern")
        XCTAssertEqual(genotype, "\u{03B5}4/\u{03B5}4")

        let bullets = blocks.filter { if case .bullet = $0 { return true } else { return false } }
        XCTAssertFalse(bullets.isEmpty, "expected curated action bullets for the finding")
    }

    func testPrevisitDedupesTalkingPoints() {
        // Two copies of the same finding must not double the talking points.
        let content = GenomeReport.previsit(
            priorities: [apoeFinding(), apoeFinding()],
            clinvarHits: [],
            date: date
        )
        let points = content.sections
            .first { $0.title == "Questions for Your Doctor" }?
            .blocks.compactMap { block -> String? in
                if case let .talkingPoint(text) = block { return text } else { return nil }
            } ?? []
        XCTAssertFalse(points.isEmpty)
        XCTAssertEqual(points.count, Set(points).count, "talking points should be deduped")
    }

    func testResolvedTalkingPointInterpolatesDrugResponseGeneAndCondition() {
        let hit = drugHit(rsid: "rs4244285", gene: "CYP2C19", condition: "clopidogrel response")
        let source = PriorityFindingSource.clinvar(hit)
        let actions = GenomePriorityEngine.actions(for: source)
        let points = actions.compactMap { $0.resolvedTalkingPoint(for: source) }

        XCTAssertFalse(points.isEmpty, "drug-response finding should match pharmacist talking point")
        for point in points {
            XCTAssertFalse(point.contains("[gene]"))
            XCTAssertFalse(point.contains("[medication]"))
        }
        XCTAssertTrue(points.contains {
            $0.contains("in CYP2C19.") && $0.contains("Before prescribing clopidogrel,")
        })
    }

    func testResolvedTalkingPointIgnoresNonMedicationAdditionalConditions() {
        let hit = ClinVarHit(
            rsid: "rs4244285",
            genotype: "A/A",
            entry: ClinVarEntry(
                gene: "CYP2C19",
                severity: "drug_response",
                conditions: [
                    "clopidogrel response",
                    "Clopidogrel sensitivity",
                    "non-celiac gluten sensitivity",
                    "Acute coronary syndrome",
                    "not provided"
                ],
                reviewStars: 3,
                significance: "",
                submissions: 1, alt: "A"
            )
        )
        let source = PriorityFindingSource.clinvar(hit)
        let points = GenomePriorityEngine.actions(for: source)
            .compactMap { $0.resolvedTalkingPoint(for: source) }

        XCTAssertTrue(points.contains {
            $0.contains("Before prescribing clopidogrel,") && !$0.contains("Clopidogrel")
        })
        for point in points {
            XCTAssertFalse(point.contains("non-celiac gluten"))
            XCTAssertFalse(point.contains("Acute coronary syndrome"))
            XCTAssertFalse(point.contains("not provided"))
        }
    }

    func testResolvedTalkingPointResolvesAliasesAndFormatsMultipleMedications() {
        let aliasOnlyHit = ClinVarHit(
            rsid: "rs3918290",
            genotype: "C/T",
            entry: ClinVarEntry(
                gene: "DPYD",
                severity: "drug_response",
                conditions: ["5-fluorouracil response"],
                reviewStars: 3,
                significance: "",
                submissions: 1, alt: "T"
            )
        )
        let aliasOnlySource = PriorityFindingSource.clinvar(aliasOnlyHit)
        let aliasOnlyPoints = GenomePriorityEngine.actions(for: aliasOnlySource)
            .compactMap { $0.resolvedTalkingPoint(for: aliasOnlySource) }
        XCTAssertTrue(aliasOnlyPoints.contains {
            $0.contains("in DPYD.") && $0.contains("Before prescribing fluorouracil,")
        })

        let aliasHit = ClinVarHit(
            rsid: "rs3918290",
            genotype: "C/T",
            entry: ClinVarEntry(
                gene: "DPYD",
                severity: "drug_response",
                conditions: ["5-fluorouracil response", "fluorouracil toxicity"],
                reviewStars: 3,
                significance: "",
                submissions: 1, alt: "T"
            )
        )
        let aliasSource = PriorityFindingSource.clinvar(aliasHit)
        let aliasPoints = GenomePriorityEngine.actions(for: aliasSource)
            .compactMap { $0.resolvedTalkingPoint(for: aliasSource) }
        XCTAssertTrue(aliasPoints.contains {
            $0.contains("in DPYD.") && $0.contains("Before prescribing fluorouracil,")
        })

        let multiHit = ClinVarHit(
            rsid: "rs4244285",
            genotype: "A/A",
            entry: ClinVarEntry(
                gene: "CYP2C19",
                severity: "drug_response",
                conditions: ["clopidogrel response", "omeprazole response"],
                reviewStars: 3,
                significance: "",
                submissions: 1, alt: "A"
            )
        )
        let multiSource = PriorityFindingSource.clinvar(multiHit)
        let multiPoints = GenomePriorityEngine.actions(for: multiSource)
            .compactMap { $0.resolvedTalkingPoint(for: multiSource) }
        XCTAssertTrue(multiPoints.contains {
            $0.contains("Before prescribing clopidogrel or omeprazole,")
        })
    }

    func testResolvedTalkingPointFallsBackWhenGeneAndConditionMissing() {
        let hit = ClinVarHit(
            rsid: "rs9999999",
            genotype: "G/G",
            entry: ClinVarEntry(
                gene: "",
                severity: "drug_response",
                conditions: [],
                reviewStars: 2,
                significance: "",
                submissions: 1, alt: "G"
            )
        )
        let source = PriorityFindingSource.clinvar(hit)
        let actions = GenomePriorityEngine.actions(for: source)
        let points = actions.compactMap { $0.resolvedTalkingPoint(for: source) }

        XCTAssertFalse(points.isEmpty)
        for point in points {
            XCTAssertFalse(point.contains("[gene]"))
            XCTAssertFalse(point.contains("[medication]"))
        }
        XCTAssertTrue(points.contains {
            $0.contains("in rs9999999.") && $0.contains("Before prescribing a new medication,")
        })
    }

    func testPrevisitPreservesDistinctDrugResponseTalkingPoints() {
        let finding1 = PriorityFinding(
            id: "rs4244285:clopidogrel response",
            source: .clinvar(drugHit(rsid: "rs4244285", gene: "CYP2C19", condition: "clopidogrel response")),
            score: 0.9,
            topAction: nil,
            actionCount: 0,
            stateCounts: ActionStateCounts(pending: 0, inProgress: 0, discussed: 0, done: 0)
        )
        let finding2 = PriorityFinding(
            id: "rs4149056:simvastatin response",
            source: .clinvar(drugHit(rsid: "rs4149056", gene: "SLCO1B1", condition: "simvastatin response")),
            score: 0.8,
            topAction: nil,
            actionCount: 0,
            stateCounts: ActionStateCounts(pending: 0, inProgress: 0, discussed: 0, done: 0)
        )
        let content = GenomeReport.previsit(
            priorities: [finding1, finding2],
            clinvarHits: [],
            date: date
        )
        let points = content.sections
            .first { $0.title == "Questions for Your Doctor" }?
            .blocks.compactMap { block -> String? in
                if case let .talkingPoint(text) = block { return text } else { return nil }
            } ?? []

        XCTAssertEqual(points.count, 2)
        XCTAssertTrue(points.contains { $0.contains("in CYP2C19.") && $0.contains("Before prescribing clopidogrel,") })
        XCTAssertTrue(points.contains { $0.contains("in SLCO1B1.") && $0.contains("Before prescribing simvastatin,") })
        for point in points {
            XCTAssertFalse(point.contains("[gene]"))
            XCTAssertFalse(point.contains("[medication]"))
        }
    }

    func testPrevisitDeduplicatesDrugResponseTalkingPointsCaseInsensitively() throws {
        let source1 = PriorityFindingSource.clinvar(drugHit(rsid: "rs4244285", gene: "cyp2c19", condition: "clopidogrel response"))
        let source2 = PriorityFindingSource.clinvar(drugHit(rsid: "rs4986893", gene: "CYP2C19", condition: "Clopidogrel response"))

        let resolved1 = try XCTUnwrap(GenomePriorityEngine.actions(for: source1).compactMap { $0.resolvedTalkingPoint(for: source1) }.first)
        let resolved2 = try XCTUnwrap(GenomePriorityEngine.actions(for: source2).compactMap { $0.resolvedTalkingPoint(for: source2) }.first)
        XCTAssertNotEqual(resolved1, resolved2, "Precondition: resolved talking points must differ in case")
        XCTAssertEqual(resolved1.lowercased(), resolved2.lowercased(), "Precondition: resolved talking points must match case-insensitively")

        let finding1 = PriorityFinding(
            id: "rs4244285:clopidogrel response",
            source: source1,
            score: 0.9,
            topAction: nil,
            actionCount: 0,
            stateCounts: ActionStateCounts(pending: 0, inProgress: 0, discussed: 0, done: 0)
        )
        let finding2 = PriorityFinding(
            id: "rs4986893:Clopidogrel response",
            source: source2,
            score: 0.85,
            topAction: nil,
            actionCount: 0,
            stateCounts: ActionStateCounts(pending: 0, inProgress: 0, discussed: 0, done: 0)
        )

        let content = GenomeReport.previsit(
            priorities: [finding1, finding2],
            clinvarHits: [],
            date: date
        )
        let points = content.sections
            .first { $0.title == "Questions for Your Doctor" }?
            .blocks.compactMap { block -> String? in
                if case let .talkingPoint(text) = block { return text } else { return nil }
            } ?? []

        XCTAssertEqual(points.count, 1)
        let first = try XCTUnwrap(points.first)
        XCTAssertEqual(first, resolved1, "Should preserve the first talking point's exact display text")
    }

    func testPrevisitDrugResponseListsHitAndGenotype() {
        let content = GenomeReport.previsit(priorities: [], clinvarHits: [drugHit()], date: date)
        let blocks = content.sections.first { $0.title == "Drug-Response Variants" }?.blocks ?? []
        let header = blocks.compactMap { block -> (String, String, String?)? in
            if case let .findingHeader(t, s, g) = block { return (t, s, g) } else { return nil }
        }.first
        XCTAssertEqual(header?.1, "Drug Response")
        XCTAssertEqual(header?.2, "A/A \u{00B7} 2 copies of A")
        XCTAssertTrue(header?.0.contains("CYP2C19") ?? false)
    }

    func testPrevisitDropsEmptySections() {
        let content = GenomeReport.previsit(priorities: [], clinvarHits: [], date: date)
        XCTAssertTrue(content.sections.isEmpty)
        XCTAssertEqual(content.title, "Doctor Visit Prep")
        XCTAssertTrue(content.meta.contains(GenomeReport.disclaimer))
    }

    // MARK: - Post-visit

    func testPostvisitMapsNotesToFindingTitlesAndKeepsFollowUp() {
        let note = VisitNote(
            date: "2026-06-13",
            providerLabel: "Dr. Chen",
            findingKey: "apoe",
            body: "Discussed neuroprotective cardio plan.",
            followUp: "Order ApoB panel."
        )
        let content = GenomeReport.postvisit(
            findings: [apoeFinding().source],
            clinvarHits: [drugHit()],
            notes: [note],
            date: date,
            provider: "Dr. Chen"
        )
        XCTAssertEqual(content.title, "Doctor Visit Summary")
        XCTAssertTrue(content.meta.contains { $0.contains("Dr. Chen") })

        let titles = content.sections.map(\.title)
        XCTAssertEqual(titles, ["Findings Reviewed", "Visit Notes", "Drug-Response Variants"])

        let noteBlocks = content.sections.first { $0.title == "Visit Notes" }?.blocks ?? []
        guard case let .note(finding, _, provider, body, followUp) = noteBlocks.first else {
            return XCTFail("expected a note block")
        }
        XCTAssertTrue(finding.contains("APOE"), "note should map findingKey -> finding title")
        XCTAssertEqual(provider, "Dr. Chen")
        XCTAssertEqual(body, "Discussed neuroprotective cardio plan.")
        XCTAssertEqual(followUp, "Order ApoB panel.")
    }

    func testPostvisitOmitsNotesSectionWhenNoNotes() {
        let content = GenomeReport.postvisit(
            findings: [apoeFinding().source],
            clinvarHits: [],
            notes: [],
            date: date,
            provider: nil
        )
        XCTAssertEqual(content.sections.map(\.title), ["Findings Reviewed"])
        XCTAssertFalse(content.meta.contains { $0.hasPrefix("Provider:") })
    }

    // MARK: - Filename

    func testFilenameEncodesPrefixAndDate() {
        let name = GenomeReport.filename(prefix: "VisitPrep", date: date)
        XCTAssertTrue(name.hasPrefix("MortalLoom-VisitPrep-"))
        XCTAssertTrue(name.hasSuffix(".pdf"))
        XCTAssertTrue(name.contains(DateFormatting.dateString(date)))
    }

    // MARK: - Renderer smoke test

    func testPdfDataIsParseablePDF() {
        let content = GenomeReport.previsit(
            priorities: [apoeFinding()],
            clinvarHits: [drugHit()],
            date: date
        )
        let data = GenomeReport.pdfData(for: content)
        XCTAssertFalse(data.isEmpty)
        let doc = PDFDocument(data: data)
        XCTAssertNotNil(doc, "renderer should emit a parseable PDF")
        XCTAssertGreaterThanOrEqual(doc?.pageCount ?? 0, 1)
    }

    func testPdfDataPaginatesLongReports() {
        // Many findings + notes should spill onto more than one page.
        let findings = Array(repeating: apoeFinding(), count: 12)
        let notes = (0..<12).map { i in
            VisitNote(date: "2026-06-13", providerLabel: "Dr. Chen", findingKey: "apoe",
                      body: String(repeating: "Detailed discussion notes. ", count: 20),
                      followUp: "Follow up item \(i).")
        }
        let content = GenomeReport.postvisit(
            findings: findings.map(\.source),
            clinvarHits: [drugHit()],
            notes: notes,
            date: date,
            provider: "Dr. Chen"
        )
        let doc = PDFDocument(data: GenomeReport.pdfData(for: content))
        XCTAssertGreaterThanOrEqual(doc?.pageCount ?? 0, 2)
    }
}
