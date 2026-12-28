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

    /// A is the pancreatic cancer risk allele on the plus strand (PMID 20101243, 29422604).
    func testNR5A2RiskAlleleIsNotReportedAsProtective() throws {
        let marker = try XCTUnwrap(GenomeEngine.allCuratedMarkers.first { $0.rsid == "rs3790844" })
        XCTAssertEqual(GenomeEngine.classifyGenotype(marker: marker, rawGenotype: "AA"), .concern)
        XCTAssertEqual(GenomeEngine.classifyGenotype(marker: marker, rawGenotype: "GG"), .beneficial)
    }
}
