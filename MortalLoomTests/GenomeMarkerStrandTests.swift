import XCTest
@testable import MortalLoom

/// 23andMe and AncestryDNA raw files report the GRCh37 plus strand, so curated
/// rules written for the other strand never match a real file (#248).
final class GenomeMarkerStrandTests: XCTestCase {

    /// The two common GRCh37 plus-strand alleles of each curated `rs` marker
    /// (Ensembl GRCh37 REST, 1000 Genomes phase 3; dbSNP where it has no frequency).
    private let plusStrandAlleles: [String: String] = [
        "rs2802292": "GT", "rs2229765": "AG", "rs5882": "AG", "rs1042522": "CG", "rs1799945": "CG",
        "rs1800562": "AG", "rs1801133": "AG", "rs1801131": "GT", "rs4680": "AG", "rs819147": "CT",
        "rs73598374": "CT", "rs3745274": "GT", "rs4880": "AG", "rs1800795": "CG", "rs1800629": "AG",
        "rs6025": "CT", "rs1333049": "CG", "rs10455872": "AG", "rs1799963": "AG", "rs2228570": "AG",
        "rs7501331": "CT", "rs602662": "AG", "rs4588": "GT", "rs762551": "AC", "rs4244285": "AG",
        "rs1800566": "AG", "rs6265": "CT", "rs429358": "CT", "rs7412": "CT", "rs3865444": "AC",
        "rs3764650": "GT", "rs6656401": "AG", "rs11136000": "CT", "rs744373": "AG", "rs9349407": "CG",
        "rs3851179": "CT", "rs10948363": "AG", "rs983392": "AG", "rs1801260": "AG", "rs35333999": "CT",
        "rs2287161": "CG", "rs1815739": "CT", "rs4341": "CG", "rs1805007": "CT", "rs9939609": "AT",
        "rs7903146": "CT", "rs5219": "CT", "rs13266634": "CT", "rs4988235": "AG", "rs2187668": "CT",
        "rs2476601": "AG", "rs3184504": "CT", "rs965513": "AG", "rs225014": "CT", "rs1061170": "CT",
        "rs10490924": "GT", "rs6311": "CT", "rs4570625": "GT", "rs3736228": "CT", "rs1800012": "AC",
        "rs1065852": "AG", "rs4148323": "AG", "rs9923231": "CT", "rs1799853": "CT", "rs61764370": "AC",
        "rs2180439": "CT", "rs6746030": "AG", "rs11591147": "GT", "rs174547": "CT", "rs1205": "CT",
        "rs10936599": "CT", "rs4753426": "CT", "rs11209026": "AG", "rs2981582": "AG", "rs3803662": "AG",
        "rs889312": "AC", "rs13387042": "AG", "rs3817198": "CT", "rs10941679": "AG", "rs4973768": "CT",
        "rs1045485": "CG", "rs3814113": "CT", "rs6983267": "GT", "rs1447295": "AC", "rs10993994": "CT",
        "rs4430796": "AG", "rs1859962": "GT", "rs16901979": "AC", "rs4939827": "CT", "rs16892766": "AC",
        "rs3802842": "AC", "rs4779584": "CT", "rs1805008": "CT", "rs1408799": "CT", "rs1051730": "AG",
        "rs16969968": "AG", "rs8034191": "CT", "rs1495741": "AG", "rs9642880": "GT", "rs710521": "CT",
        "rs505922": "CT", "rs3790844": "AG", "rs4072037": "CT", "rs2736100": "AC", "rs2279744": "GT",
        "rs17879961": "AG", "rs944289": "CT", "rs966423": "CT"
    ]

    /// Markers with no plus-strand SNV to check against: 23andMe-internal
    /// insertion/deletion IDs, and an rsID absent from Ensembl.
    private let exceptions: Set<String> = ["i4000377", "i4000378", "i4000379", "rs57875989"]

    /// The published risk (or otherwise less favorable) allele of each marker on
    /// the plus strand, with the PubMed ID that reports it (#249).
    private let riskAlleles: [String: (allele: Character, pmid: Int)] = [
        "rs2802292": ("T", 18765803), "rs2229765": ("G", 12843179), "rs5882": ("A", 14559957), "rs1799945": ("G", 8696333),
        "rs1800562": ("A", 8696333), "rs1801133": ("A", 7647779), "rs1801131": ("G", 9545395), "rs3745274": ("T", 11470993),
        "rs1800795": ("C", 34595552), "rs1800629": ("A", 9096369), "rs6025": ("T", 8164741), "rs1333049": ("C", 17554300),
        "rs10455872": ("G", 20032323), "rs1799963": ("A", 8916933), "rs2228570": ("A", 9169350), "rs7501331": ("T", 19103647),
        "rs602662": ("G", 28334792), "rs4588": ("T", 20541252), "rs762551": ("C", 16522833), "rs4244285": ("A", 8195181),
        "rs1800566": ("A", 9000600), "rs6265": ("T", 12553913), "rs429358": ("C", 8346443), "rs7412": ("C", 7920638),
        "rs3865444": ("C", 21460841), "rs3764650": ("G", 21460840), "rs6656401": ("A", 19734903), "rs11136000": ("C", 19734902),
        "rs744373": ("G", 20460622), "rs9349407": ("C", 21460841), "rs3851179": ("C", 19734902), "rs10948363": ("G", 24162737),
        "rs983392": ("A", 24162737), "rs1801260": ("G", 9779516), "rs35333999": ("T", 26955885), "rs1815739": ("T", 12879365),
        "rs1805007": ("T", 11511307), "rs9939609": ("A", 17434869), "rs7903146": ("T", 16415884), "rs5219": ("T", 12540637),
        "rs13266634": ("C", 17293876), "rs4988235": ("G", 11788828), "rs2187668": ("T", 17558408), "rs2476601": ("A", 15004560),
        "rs3184504": ("T", 17554260), "rs965513": ("A", 19198613), "rs225014": ("C", 19190113), "rs1061170": ("C", 15761122),
        "rs10490924": ("T", 16174643), "rs3736228": ("T", 18455228), "rs1800012": ("A", 8841196), "rs1065852": ("A", 2211621),
        "rs4148323": ("A", 7715297), "rs9923231": ("T", 15930419), "rs1799853": ("T", 8004131), "rs61764370": ("C", 18922928),
        "rs2180439": ("T", 18849994), "rs6746030": ("A", 20212137), "rs11591147": ("G", 16554528), "rs174547": ("C", 19148276),
        "rs1205": ("C", 15897982), "rs10936599": ("T", 23535734), "rs4753426": ("C", 26345809), "rs11209026": ("G", 17068223),
        "rs2981582": ("A", 17529967), "rs3803662": ("A", 17529974), "rs889312": ("C", 17529967), "rs13387042": ("A", 17529974),
        "rs3817198": ("C", 17529967), "rs10941679": ("G", 18438407), "rs4973768": ("T", 19330027), "rs1045485": ("G", 17293864),
        "rs3814113": ("T", 19648919), "rs6983267": ("G", 17401363), "rs1447295": ("A", 16682969), "rs10993994": ("T", 18264097),
        "rs4430796": ("A", 17603485), "rs1859962": ("G", 17603485), "rs16901979": ("A", 17401366), "rs4939827": ("T", 17934461),
        "rs16892766": ("C", 18372905), "rs3802842": ("C", 18372901), "rs4779584": ("T", 18084292), "rs1805008": ("T", 11511307),
        "rs1408799": ("C", 18488027), "rs1051730": ("A", 18385739), "rs16969968": ("A", 18385738), "rs8034191": ("C", 18385738),
        "rs1495741": ("A", 20739907), "rs9642880": ("T", 18794855), "rs710521": ("T", 18794855), "rs505922": ("C", 19648918),
        "rs3790844": ("A", 20101243), "rs4072037": ("T", 20729852), "rs2736100": ("C", 19578367), "rs2279744": ("G", 15550242),
        "rs17879961": ("G", 15239132), "rs944289": ("T", 19198613), "rs966423": ("C", 22267200)
    ]

    /// Markers with no settled direction. Their ratings are not checked.
    private let unsettledDirection: Set<String> = [
        // Indels, or (rs57875989) a repeat: no single-base risk allele.
        "i4000377", "i4000378", "i4000379", "rs57875989",
        // The better or worse allele depends on context or heterozygotes rate best.
        "rs4680", "rs4880", "rs4341",
        // Published findings conflict.
        "rs1042522", "rs6311", "rs4570625",
        // No source settles a direction (#286). rs2287161 is a C/G variant, so
        // a study's letters cannot be placed on the plus strand from the name.
        "rs819147", "rs2287161",
        // No source found for the rated effect.
        "rs73598374"
    ]

    func testEveryCuratedMarkerHasCheckedAlleles() {
        let curated = Set(GenomeEngine.allCuratedMarkers.map(\.rsid))
        XCTAssertEqual(curated, Set(plusStrandAlleles.keys).union(exceptions))
    }

    func testRulesCoverExactlyThePlusStrandGenotypes() {
        for marker in GenomeEngine.allCuratedMarkers {
            guard let alleles = plusStrandAlleles[marker.rsid] else { continue }
            let pair = alleles.map(String.init)
            var statuses: [String: Set<GenomeMarkerStatus>] = [:]
            for rule in marker.rules {
                for genotype in rule.genotypes {
                    let key = GenomeEngine.normalizeGenotype(genotype) ?? "unreadable"
                    statuses[key, default: []].insert(rule.status)
                }
            }
            XCTAssertTrue(statuses.values.allSatisfy { $0.count == 1 }, marker.rsid)
            let ruled = Set(statuses.keys)
            let expected = Set([pair[0] + pair[0], pair[0] + pair[1], pair[1] + pair[1]]
                .compactMap(GenomeEngine.normalizeGenotype))
            XCTAssertEqual(ruled, expected, marker.rsid)
        }
    }

    func testResultTextNamesOnlyPlusStrandLetters() {
        for marker in GenomeEngine.allCuratedMarkers {
            guard let alleles = plusStrandAlleles[marker.rsid] else { continue }
            for text in marker.implications.values {
                for match in text.matches(of: /\b([ACGT])\/([ACGT])\b/) {
                    XCTAssertTrue(alleles.contains(String(match.1)) && alleles.contains(String(match.2)),
                                  "\(marker.rsid) names \(match.0)")
                }
            }
        }
    }

    func testMTHFRHomozygousVariantSurfacesItsAction() throws {
        let marker = try XCTUnwrap(GenomeEngine.allCuratedMarkers.first { $0.rsid == "rs1801133" })
        XCTAssertEqual(GenomeEngine.classifyGenotype(marker: marker, rawGenotype: "GG"), .beneficial)
        XCTAssertEqual(GenomeEngine.classifyGenotype(marker: marker, rawGenotype: "AG"), .concern)
        XCTAssertEqual(GenomeEngine.classifyGenotype(marker: marker, rawGenotype: "AA"), .majorConcern)

        let result = try XCTUnwrap(GenomeEngine.scanMarkersWithLookup(
            lookup: ["rs1801133": "AA"], markers: [marker]).first)
        let actions = GenomePriorityEngine.actions(for: .marker(result)).map(\.id)
        XCTAssertTrue(actions.contains("mthfr-c677t-tt-doctor"))
    }

    private func scanGenotypes(_ genotypes: [String: String]) -> GenomeScanSummary {
        let variants = genotypes.map {
            GenomeVariant(rsID: $0.key, chromosome: "", position: "", genotype: $0.value)
        }
        return GenomeEngine.fullScan(variants: variants, markers: GenomeEngine.allCuratedMarkers)
    }

    func testAbsentProtectiveAllelesAreTypicalForScanTotalsAndClock() throws {
        let scan = scanGenotypes([
            "rs2802292": "TT", "rs2229765": "GG", "rs5882": "AA",
            "rs7412": "CC", "rs3851179": "CC", "rs983392": "AA"
        ])
        XCTAssertEqual(scan.statusCounts, [.typical: 6, .notFound: GenomeEngine.allCuratedMarkers.count - 6])

        // The detail sheet can still distinguish a missing benefit from other typical results.
        let foxo3 = try XCTUnwrap(scan.markerResults.first { $0.marker.rsid == "rs2802292" })
        XCTAssertEqual(PriorityFindingSource.marker(foxo3).statusLabel, "No Benefit Variant")
        XCTAssertEqual(foxo3.implication, foxo3.marker.implications[.concern])

        let record = GenomeScanRecord.from(scan)
        let baseline = GenomeScanRecord.CategoryRisk(beneficial: 0, typical: 3, concern: 0, majorConcern: 0)
        XCTAssertEqual(record.categoryRisks, ["longevity": baseline, "cognitive_decline": baseline])
        XCTAssertGreaterThan(record.rulesRevision ?? 0, 3)
        XCTAssertEqual(DeathClockEngine.genomeAdjustment(record), 0)
    }

    func testMixedScanKeepsProtectiveBenefitsAndRiskConcerns() {
        let scan = scanGenotypes([
            "rs2802292": "GG", "rs2229765": "AA", "rs5882": "AA",
            "rs6025": "TT", "rs10455872": "AG"
        ])
        XCTAssertEqual(scan.statusCounts, [
            .beneficial: 2, .typical: 1, .concern: 1, .majorConcern: 1,
            .notFound: GenomeEngine.allCuratedMarkers.count - 5
        ])
        let record = GenomeScanRecord.from(scan)
        XCTAssertEqual(record.categoryRisks, [
            "longevity": .init(beneficial: 2, typical: 1, concern: 0, majorConcern: 0),
            "cardiovascular": .init(beneficial: 0, typical: 0, concern: 1, majorConcern: 1)
        ])
        XCTAssertEqual(DeathClockEngine.genomeAdjustment(record), -0.4)
        let ranked = GenomePriorityEngine.rank(
            summary: scan, clinvarHits: [], library: [], states: [:], lifestyle: nil
        )
        XCTAssertEqual(ranked.map(\.id), ["rs6025", "rs10455872"])
    }

    /// A is the pancreatic cancer risk allele on the plus strand (PMID 20101243, 29422604).
    func testNR5A2RiskAlleleIsNotReportedAsProtective() throws {
        let marker = try XCTUnwrap(GenomeEngine.allCuratedMarkers.first { $0.rsid == "rs3790844" })
        XCTAssertEqual(GenomeEngine.classifyGenotype(marker: marker, rawGenotype: "AA"), .concern)
        XCTAssertEqual(GenomeEngine.classifyGenotype(marker: marker, rawGenotype: "GG"), .beneficial)
    }

    func testEveryCuratedMarkerHasADirectionOrIsAKnownException() {
        let curated = Set(GenomeEngine.allCuratedMarkers.map(\.rsid))
        XCTAssertTrue(unsettledDirection.isDisjoint(with: riskAlleles.keys))
        XCTAssertEqual(curated, unsettledDirection.union(riskAlleles.keys))
    }

    func testRiskAlleleGenotypeIsRatedWorst() throws {
        let severity: [GenomeMarkerStatus: Int] = [.beneficial: 0, .typical: 1, .concern: 2, .majorConcern: 3]
        for marker in GenomeEngine.allCuratedMarkers {
            guard let risk = riskAlleles[marker.rsid]?.allele else { continue }
            let alleles = try XCTUnwrap(plusStrandAlleles[marker.rsid], marker.rsid)
            XCTAssertTrue(alleles.contains(risk), marker.rsid)
            let other = try XCTUnwrap(alleles.first { $0 != risk }, marker.rsid)
            func rank(_ first: Character, _ second: Character) throws -> Int {
                let status = GenomeEngine.classifyGenotype(marker: marker, rawGenotype: String([first, second]))
                return try XCTUnwrap(severity[status], marker.rsid)
            }
            let worst = try rank(risk, risk)
            let middle = try rank(risk, other)
            let best = try rank(other, other)
            XCTAssertGreaterThan(worst, best, marker.rsid)
            XCTAssertGreaterThanOrEqual(middle, best, marker.rsid)
            XCTAssertLessThanOrEqual(middle, worst, marker.rsid)
        }
    }

    func testMarkersWithNoSettledEffectAreNotRatedInEitherDirection() throws {
        let cases = [
            "rs4570625": ["GG", "GT", "TG", "TT"], "rs819147": ["CC", "CT", "TC", "TT"],
            "rs2287161": ["CC", "CG", "GC", "GG"], "rs57875989": ["AA", "AG", "GG", "DD", "DI", "II"]
        ]
        for (rsid, genotypes) in cases {
            let marker = try XCTUnwrap(GenomeEngine.allCuratedMarkers.first { $0.rsid == rsid })
            XCTAssertEqual(Set(marker.implications.keys), [.typical], rsid)
            for genotype in genotypes {
                XCTAssertEqual(GenomeEngine.classifyGenotype(marker: marker, rawGenotype: genotype), .typical,
                               "\(rsid) \(genotype)")
            }
        }
    }

    /// 23andMe reports indels as D (shorter allele) and I (longer), so the
    /// non-carrier result is II for a deletion marker and DD for an insertion.
    func testBRCAFounderNonCarrierResultIsNotFlagged() throws {
        // Raw 23andMe genotypes, classified the way imported files are.
        for (rsid, nonCarrier) in [("i4000377", "II"), ("i4000378", "DD"), ("i4000379", "II")] {
            let marker = try XCTUnwrap(GenomeEngine.allCuratedMarkers.first { $0.rsid == rsid })
            XCTAssertEqual(GenomeEngine.classifyGenotype(marker: marker, rawGenotype: nonCarrier), .beneficial, rsid)
            XCTAssertEqual(GenomeEngine.classifyGenotype(marker: marker, rawGenotype: "DI"), .majorConcern, rsid)
        }
    }

    func testCeliacRiskIsFlaggedForTheTAlleleOnly() throws {
        let marker = try XCTUnwrap(GenomeEngine.allCuratedMarkers.first { $0.rsid == "rs2187668" })
        XCTAssertEqual(GenomeEngine.classifyGenotype(marker: marker, rawGenotype: "CC"), .beneficial)
        XCTAssertEqual(GenomeEngine.classifyGenotype(marker: marker, rawGenotype: "TT"), .concern)
    }
}
