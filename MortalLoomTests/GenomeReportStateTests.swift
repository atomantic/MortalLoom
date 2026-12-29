import PDFKit
import XCTest
@testable import MortalLoom

/// All genomes and index matches are in memory. No store, iCloud or network access.
@MainActor
final class GenomeReportStateTests: XCTestCase {
    private let original = GenomeParser.parse("# build 37\nrs101\t1\t1\tAA\nrs102\t1\t2\tAT\nrs103\t1\t3\tAA")
    private let replacement = GenomeParser.parse("rs429358\t19\t1\tCC\nrs7412\t19\t2\tCC")
    private let key = ClinVarService.IndexKey(syncedAt: "first", path: "fixture", modifiedAt: nil, size: nil)

    private var matcher: GenomeViewModel.ClinVarMatcher {
        func entry(_ gene: String, stars: Int) -> ClinVarEntry {
            ClinVarEntry(gene: gene, severity: "drug_response", conditions: ["test response"],
                         reviewStars: stars, significance: "", submissions: 1, alt: "A")
        }
        let index = ["rs101": [entry("ALPHA", stars: 4)], "rs102": [entry("BETA", stars: 2)],
                     "rs103": [entry("BRCA2", stars: 4)]]
        return { variants, _ in (GenomeEngine.scanClinVar(variants: variants, index: index), true) }
    }

    private func loadOriginal() async -> GenomeViewModel {
        let vm = GenomeViewModel()
        vm.requestFinding(forKey: "rs101")
        vm.replaceGenome(with: original)
        vm.applyMarkerScan(GenomeEngine.fullScan(variants: original.variants, markers: []))
        await vm.runClinVarScan(key: key, match: matcher)?.value
        return vm
    }

    private func exportedText(_ vm: GenomeViewModel) throws -> String {
        vm.exportPrevisitPDF()
        let data = try XCTUnwrap(vm.pdfExport?.data)
        return try XCTUnwrap(PDFDocument(data: data)?.string)
    }

    func testReplacementClearsFindingsAndQueuedReportBeforeTheNextScan() async throws {
        let vm = await loadOriginal()
        XCTAssertEqual(vm.selectedFinding?.lookupRsid, "rs101", "Initial deep links must survive loading")
        vm.setSexFilter(.male)
        vm.toggleMinimumStars(2)
        vm.expandedCategories = [.cognitive]
        vm.expandedThemes = [.drugResponse]
        vm.themeDisplayLimits = [.drugResponse: 40]
        vm.showingVisitMode = true
        vm.requestFinding(forKey: "apoe")
        XCTAssertTrue(try exportedText(vm).contains("ALPHA"))

        vm.replaceGenome(with: replacement)

        XCTAssertEqual(vm.genomeVariants, replacement.variants)
        XCTAssertNil(vm.genomeBuild)
        XCTAssertNil(vm.scanSummary)
        XCTAssertNil(vm.selectedFinding)
        XCTAssertNil(vm.resolveFinding(forKey: "rs101"))
        XCTAssertFalse(vm.showingVisitMode)
        XCTAssertTrue(vm.clinvarHits.isEmpty)
        XCTAssertTrue(vm.topPriorities.isEmpty)
        XCTAssertEqual(vm.totalPriorityCandidates, 0)
        XCTAssertTrue(vm.expandedCategories.isEmpty)
        XCTAssertTrue(vm.expandedThemes.isEmpty)
        XCTAssertTrue(vm.themeDisplayLimits.isEmpty)
        XCTAssertEqual(vm.minimumStars, 2)
        XCTAssertEqual(vm.sexFilter, .male)
        XCTAssertNil(vm.pdfExport)
        vm.exportPrevisitPDF()
        XCTAssertNil(vm.pdfExport)

        vm.applyMarkerScan(GenomeEngine.fullScan(variants: replacement.variants, markers: []))
        XCTAssertNil(vm.selectedFinding, "A deferred request for the previous genome must expire")
        await vm.runClinVarScan(key: key, match: { _, _ in (nil, true) })?.value
        XCTAssertTrue(vm.clinvarLoadFailed)
        XCTAssertEqual(vm.topPriorities.map(\.id), ["apoe"])
        let report = try exportedText(vm)
        XCTAssertTrue(report.contains("APOE"))
        XCTAssertFalse(report.contains("ALPHA"))
    }

    func testIndexRefreshRemovesStaleMatchesEvenIfUnreadableAndAllowsRetry() async throws {
        let vm = await loadOriginal()
        XCTAssertTrue(try exportedText(vm).contains("ALPHA"))
        var updatedKey = key
        updatedKey.syncedAt = "second"
        let scan = vm.runClinVarScan(key: updatedKey) { _, _ in (nil, true) }
        XCTAssertTrue(vm.isScanningClinVar)
        XCTAssertNil(vm.selectedFinding)
        XCTAssertTrue(vm.clinvarHits.isEmpty)
        XCTAssertTrue(vm.topPriorities.isEmpty)
        XCTAssertNil(vm.pdfExport)
        await scan?.value
        XCTAssertFalse(vm.isScanningClinVar)
        XCTAssertTrue(vm.clinvarLoadFailed)
        XCTAssertNil(vm.resolveFinding(forKey: "rs101"))

        await vm.runClinVarScan(key: updatedKey, match: matcher)?.value
        XCTAssertFalse(vm.clinvarLoadFailed)
        XCTAssertEqual(vm.clinvarHits.count, 3)
    }

    func testReplacementCancelsPendingMatchesEvenForSameIndex() async {
        let vm = GenomeViewModel()
        vm.replaceGenome(with: original)
        let previous = vm.runClinVarScan(key: key, match: matcher)
        // The previous task cannot publish on the main actor before this replacement.
        vm.replaceGenome(with: replacement)
        let current = vm.runClinVarScan(key: key, match: matcher)
        await previous?.value
        await current?.value
        XCTAssertEqual(previous?.isCancelled, true)
        XCTAssertTrue(vm.clinvarHits.isEmpty)
        XCTAssertFalse(vm.isScanningClinVar)
    }

    func testBothFiltersAffectPrioritiesCandidateCountAndEntirePDF() async throws {
        let vm = await loadOriginal()
        XCTAssertEqual(vm.totalPriorityCandidates, 2)
        XCTAssertTrue(try exportedText(vm).contains("BRCA2"))
        vm.setSexFilter(.male)
        XCTAssertNil(vm.pdfExport)
        XCTAssertEqual(vm.topPriorities.map(\.source.lookupRsid), ["rs101"])
        XCTAssertEqual(vm.totalPriorityCandidates, 1)
        let filtered = try exportedText(vm)
        XCTAssertTrue(filtered.contains("ALPHA"))
        XCTAssertFalse(filtered.contains("BRCA2"))
        XCTAssertFalse(filtered.contains("BETA"))

        vm.toggleMinimumStars(2)
        XCTAssertNil(vm.pdfExport)
        XCTAssertEqual(vm.totalPriorityCandidates, 2)
        XCTAssertTrue(try exportedText(vm).contains("BETA"))
        vm.toggleMinimumStars(4)
        XCTAssertNil(vm.pdfExport)
        XCTAssertEqual(vm.totalPriorityCandidates, 1)
        XCTAssertFalse(try exportedText(vm).contains("BETA"))
    }
}
