import Compression
import XCTest
import zlib
@testable import MortalLoom

final class ClinVarServiceTests: XCTestCase {

    // MARK: - Fixtures

    private let header = "#AlleleID\tType\tGeneSymbol\tClinicalSignificance\tRS# (dbSNP)\tReviewStatus\tAlternateAlleleVCF\tAssembly"

    private func row(_ rsid: Int, gene: String = "BRCA1") -> String {
        "\(rsid)\tsingle nucleotide variant\t\(gene)\tPathogenic\t\(rsid)\treviewed by expert panel\tA\tGRCh37"
    }

    /// Raw DEFLATE, which is what `COMPRESSION_ZLIB` produces.
    private func deflate(_ text: String) -> [UInt8] {
        let source = [UInt8](text.utf8)
        var destination = [UInt8](repeating: 0, count: source.count + 4096)
        let written = compression_encode_buffer(
            &destination, destination.count, source, source.count, nil, COMPRESSION_ZLIB)
        XCTAssertGreaterThan(written, 0)
        return Array(destination.prefix(written))
    }

    private func gzip(
        _ body: [UInt8],
        method: UInt8 = 8,
        flags: UInt8 = 0,
        fields: [UInt8] = [],
        trailer: [UInt8] = [UInt8](repeating: 0, count: 8)
    ) -> Data {
        let header: [UInt8] = [0x1f, 0x8b, method, flags, 0, 0, 0, 0, 0, 0xff]
        return Data(header + fields + body + trailer)
    }

    /// A complete member for `text`, with the CRC32 and length trailer it should have.
    private func gzip(_ text: String, flags: UInt8 = 0, fields: [UInt8] = []) -> Data {
        let source = [UInt8](text.utf8)
        let checksum = UInt32(crc32(0, source, uInt(source.count)))
        let trailer = [checksum, UInt32(source.count)].flatMap { word in
            (0..<4).map { UInt8(truncatingIfNeeded: word >> ($0 * 8)) }
        }
        return gzip(deflate(text), flags: flags, fields: fields, trailer: trailer)
    }

    private func index(_ data: Data, limits: ClinVarService.Limits = .init()) throws -> ClinVarIndex {
        try ClinVarService.streamDecompressAndBuildIndex(data, limits: limits) { _ in }
    }

    private func assertParseError(
        _ data: Data,
        limits: ClinVarService.Limits = .init(),
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertThrowsError(try index(data, limits: limits), file: file, line: line) { error in
            guard case ClinVarError.parseError = error else {
                return XCTFail("Unexpected error: \(error)", file: file, line: line)
            }
        }
    }

    // MARK: - Valid payloads

    func testIndexesValidGzipWithoutTrailingNewline() throws {
        let result = try index(gzip([header, row(1), row(2, gene: "APOE")].joined(separator: "\n")))

        XCTAssertEqual(Set(result.keys), ["rs1", "rs2"])
        XCTAssertEqual(result["rs2"]?.first?.gene, "APOE")
        XCTAssertEqual(result["rs2"]?.first?.reviewStars, 3)
    }

    func testSkipsAllOptionalHeaderFields() throws {
        let fields: [UInt8] = [2, 0, 0xAA, 0xBB]  // FEXTRA
            + Array("name".utf8) + [0]            // FNAME
            + Array("note".utf8) + [0]            // FCOMMENT
            + [0x12, 0x34]                        // FHCRC
        let data = gzip(header + "\n" + row(7) + "\n", flags: 0x1e, fields: fields)

        XCTAssertEqual(try index(data).keys.sorted(), ["rs7"])
    }

    func testIndexesDataSliceWithNonZeroStartIndex() throws {
        let padded = Data([0, 0, 0]) + gzip(header + "\n" + row(3) + "\n")

        XCTAssertEqual(try index(padded.dropFirst(3)).keys.sorted(), ["rs3"])
    }

    func testReassemblesLinesAndMultibyteCharactersAcrossChunks() throws {
        // Well past the 64KB decode chunk, with two-byte characters that straddle boundaries
        let gene = String(repeating: "é", count: 101)
        let rows = (1...2000).map { row($0, gene: gene) }
        let result = try index(gzip(([header] + rows).joined(separator: "\n")))

        XCTAssertEqual(result.count, 2000)
        XCTAssertTrue(result.values.allSatisfy { $0.first?.gene == gene })
    }

    // MARK: - Row filters and merging

    /// The columns in the order NCBI publishes them, with unread ones between the needed ones.
    private let fullHeader = [
        "#AlleleID", "Type", "Name", "GeneSymbol", "ClinicalSignificance", "RS# (dbSNP)", "PhenotypeList",
        "Origin", "Assembly", "ReviewStatus", "NumberSubmitters", "VariationID", "ReferenceAlleleVCF",
        "AlternateAlleleVCF"
    ].joined(separator: "\t")

    private func fullRow(
        _ rsid: String,
        allele: Int,
        type: String = "single nucleotide variant",
        gene: String = "GENE",
        significance: String = "Pathogenic",
        phenotypes: String = "Alpha",
        origin: String = "germline",
        assembly: String = "GRCh37",
        review: String = "criteria provided, single submitter",
        submitters: Int = 1,
        ref: String = "G",
        alt: String = "A"
    ) -> String {
        [String(allele), type, "name", gene, significance, rsid, phenotypes, origin, assembly, review,
         String(submitters), "9", ref, alt]
            .joined(separator: "\t")
    }

    private func fullIndex(_ rows: [String]) throws -> ClinVarIndex {
        try index(gzip(([fullHeader] + rows).joined(separator: "\n")))
    }

    func testAppliesEveryRowFilter() throws {
        let kept = [
            fullRow("1", allele: 1),
            fullRow("rs2", allele: 2),
            fullRow("  3 ", allele: 3, type: " Single Nucleotide VARIANT ", gene: " APOE ", origin: " germline;somatic "),
            fullRow("\u{A0}4\u{3000}", allele: 4, type: "\u{A0}single nucleotide variant\u{A0}", assembly: "\u{2009}GRCh37\u{A0}"),
            fullRow("5", allele: 5, origin: "not provided"),
            fullRow("6", allele: 6, origin: "", alt: " T "),
            fullRow("7", allele: 7, significance: "Benign; DRUG RESPONSE"),
            fullRow("8", allele: 8, significance: "protective", phenotypes: "", review: "")
        ]
        let rejected = [
            fullRow("", allele: 20),
            fullRow("   ", allele: 21),
            fullRow("-1", allele: 22),
            fullRow(" - ", allele: 23),
            fullRow("10", allele: 24, type: "Deletion"),
            fullRow("11", allele: 25, type: "single nucleotide variants"),
            fullRow("12", allele: 26, significance: "Benign"),
            fullRow("13", allele: 27, significance: ""),
            fullRow("14", allele: 28, assembly: "NCBI36"),
            fullRow("15", allele: 29, assembly: "grch37"),
            fullRow("23", allele: 38, assembly: "GRCh38"),
            fullRow("24", allele: 39, assembly: ""),
            fullRow("16", allele: 30, origin: "somatic"),
            fullRow("17", allele: 31, origin: "\u{A0}somatic"),
            fullRow("18", allele: 32, origin: "germline\u{301}"),
            // No single letter to look for
            fullRow("19", allele: 33, alt: "na"),
            fullRow("20", allele: 34, alt: "Y"),
            fullRow("21", allele: 35, alt: "AT"),
            fullRow("22", allele: 36, alt: ""),
            // Ends before the letter column
            "37\tsingle nucleotide variant\tname\tGENE\tPathogenic\t23",
            ""
        ]
        let result = try fullIndex(rejected + kept)

        XCTAssertEqual(result.keys.sorted(), (1...8).map { "rs\($0)" })
        XCTAssertEqual(result["rs3"]?.first?.gene, "APOE")
        XCTAssertEqual(result["rs6"]?.first?.alt, "T")
        XCTAssertEqual(result["rs7"]?.first?.severity, "drug_response")
        XCTAssertEqual(result["rs7"]?.first?.significance, "Benign; DRUG RESPONSE")
        XCTAssertEqual(result["rs8"]?.first?.severity, "protective")
        XCTAssertEqual(result["rs8"]?.first?.conditions, [])
        XCTAssertEqual(result["rs8"]?.first?.reviewStars, 0)
    }

    func testClassifiesBySignificanceTerms() throws {
        let cases: [(significance: String, severity: String?)] = [
            ("Conflicting classifications of pathogenicity", nil),
            ("Pathogenic", "pathogenic"),
            ("Likely pathogenic", "pathogenic"),
            ("Pathogenic/Likely pathogenic", "pathogenic"),
            ("Pathogenic, low penetrance", "pathogenic"),
            ("Likely pathogenic, low penetrance", "pathogenic"),
            ("Pathogenic; risk factor", "pathogenic"),
            ("Conflicting classifications of pathogenicity; risk factor", "risk_factor"),
            ("risk factor", "risk_factor"),
            ("association", "risk_factor"),
            ("Affects", "risk_factor"),
            ("drug response", "drug_response"),
            ("protective", "protective"),
            ("association not found", nil),
            ("Benign", nil),
            ("Uncertain significance", nil)
        ]

        for testCase in cases {
            let result = try fullIndex([
                fullRow("1", allele: 1, significance: testCase.significance),
                fullRow("2", allele: 2)  // so an unindexed case still leaves a valid file
            ])

            XCTAssertEqual(result["rs1"]?.first?.severity, testCase.severity, testCase.significance)
        }
    }

    func testDelimiterWithACombiningMarkDoesNotSplitConditions() throws {
        let result = try fullIndex([fullRow("1", allele: 1, phenotypes: "Alpha|\u{301}Beta;Gamma")])

        XCTAssertEqual(result["rs1"]?.first?.conditions, ["Alpha|\u{301}Beta", "Gamma"])
    }

    func testKeepsOneWholeRecordOfTheSameChange() throws {
        let expert = "reviewed by expert panel"
        let result = try fullIndex([
            // A pathogenic record wins over a better reviewed risk factor
            fullRow("1", allele: 1, significance: "risk factor", phenotypes: "Beta", review: expert),
            fullRow("1", allele: 2, phenotypes: " Alpha ;not specified", submitters: 7),
            // Otherwise more stars win
            fullRow("2", allele: 3, significance: "association"),
            fullRow("2", allele: 4, significance: "affects", phenotypes: "Beta|not provided", review: expert, submitters: 3),
            fullRow("2", allele: 5, significance: "protective", phenotypes: "Gamma")
        ])
        let summary = result.mapValues { entries in
            entries.map { entry in
                [entry.severity, entry.conditions.joined(separator: "+"),
                 String(entry.reviewStars), String(entry.submissions ?? -1)]
            }
        }

        XCTAssertEqual(summary, [
            "rs1": [["pathogenic", "Alpha", "1", "7"]],
            "rs2": [["risk_factor", "Beta", "3", "3"]]
        ])
    }

    // MARK: - From the file to a person's genome

    /// Through the saved JSON, as the app reads it back.
    private func scan(_ rows: [String], genotypes: [String: String]) throws -> [ClinVarHit] {
        let saved = try JSONEncoder().encode(fullIndex(rows))
        let loaded = try XCTUnwrap(GenomeEngine.parseClinVarIndex(data: saved))
        let variants = genotypes.map { GenomeVariant(rsID: $0.key, chromosome: "7", position: "1", genotype: $0.value) }
        return GenomeEngine.scanClinVar(variants: variants, index: loaded)
    }

    /// Both assembly rows of CFTR G551D, as NCBI lists them.
    private var cysticFibrosisRows: [String] {
        ["GRCh37", "GRCh38"].map {
            fullRow("75527207", allele: 22160, gene: "CFTR", phenotypes: "Cystic fibrosis",
                    assembly: $0, review: "practice guideline", submitters: 32)
        }
    }

    func testReportsAVariantOnlyWhenTheReadingCarriesIt() throws {
        let cases: [(genotype: String, shown: String?, copies: Int)] = [
            ("GG", nil, 0),
            ("AG", "A/G", 1),
            ("ga", "G/A", 1),
            ("A/A", "A/A", 2),
            ("A", "A", 1),
            ("G", nil, 0),
            ("--", nil, 0),
            ("00", nil, 0),
            ("DI", nil, 0),
            ("A-", nil, 0),
            ("AGA", nil, 0),
            // A third letter beside the classified one is another variant at the same site
            ("AT", "A/T", 1),
            ("CC", nil, 0)
        ]

        for testCase in cases {
            let hits = try scan(cysticFibrosisRows, genotypes: ["rs75527207": testCase.genotype])

            XCTAssertEqual(hits.map(\.genotype), testCase.shown.map { [$0] } ?? [], testCase.genotype)
            XCTAssertEqual(hits.first?.copies ?? 0, testCase.copies, testCase.genotype)
        }
    }

    func testAVariantListedOncePerAssemblyShowsTheSubmitterCount() throws {
        let hits = try scan(cysticFibrosisRows, genotypes: ["rs75527207": "AA"])

        XCTAssertEqual(hits.map(\.entry.submissions), [32])
        XCTAssertEqual(hits.first?.copiesLabel, "2 copies of A")
    }

    func testTakesTheLetterFromTheGRCh37Row() throws {
        // Strand differs between assemblies
        let grch37 = fullRow("74315323", allele: 1, assembly: "GRCh37", ref: "G", alt: "T")
        let grch38 = fullRow("74315323", allele: 1, assembly: "GRCh38", ref: "C", alt: "A")

        for rows in [[grch37, grch38], [grch38, grch37]] {
            XCTAssertEqual(try scan(rows, genotypes: ["rs74315323": "GT"]).map(\.entry.alt), ["T"])
            XCTAssertTrue(try scan(rows, genotypes: ["rs74315323": "CC"]).isEmpty)
            XCTAssertTrue(try scan(rows, genotypes: ["rs74315323": "AG"]).isEmpty)
        }
        // With no GRCh37 letter there is nothing safe to match
        for unusable in [[grch38], [fullRow("74315323", allele: 1, alt: "na"), grch38]] {
            XCTAssertEqual(try fullIndex(unusable + [fullRow("1", allele: 2)]).keys.sorted(), ["rs1"])
        }
    }

    func testKeepsAVariantThatTheReferenceGenomeItselfCarries() throws {
        // Factor V Leiden: GRCh37's reference letter is the variant
        let rows = [
            fullRow("6025", allele: 1, assembly: "GRCh37", ref: "T", alt: "T"),
            fullRow("6025", allele: 1, assembly: "GRCh38", ref: "C", alt: "T")
        ]

        XCTAssertTrue(try scan(rows, genotypes: ["rs6025": "CC"]).isEmpty)
        XCTAssertEqual(try scan(rows, genotypes: ["rs6025": "CT"]).map(\.copies), [1])
    }

    func testTwoLettersAtOneRsidStaySeparate() throws {
        let rows = [
            fullRow("5", allele: 1, phenotypes: "Alpha", review: "reviewed by expert panel", alt: "A"),
            fullRow("5", allele: 2, significance: "drug response", phenotypes: "Beta", alt: "T"),
            fullRow("6", allele: 3, phenotypes: "Same", alt: "A"),
            fullRow("6", allele: 4, phenotypes: "Same", alt: "T")
        ]
        let summary: (ClinVarHit) -> [String] = {
            [$0.entry.alt, $0.entry.severity, String($0.entry.reviewStars), $0.entry.conditions.joined()]
        }

        let one = try scan(rows, genotypes: ["rs5": "GT"])
        XCTAssertEqual(one.map(summary), [["T", "drug_response", "1", "Beta"]])
        XCTAssertEqual(one.map { PriorityFindingSource.clinvar($0).findingKey }, ["rs5:beta#T"])
        // A letter alone at its rsid keeps the plain key
        let alone = try scan(cysticFibrosisRows, genotypes: ["rs75527207": "AG"])
        XCTAssertEqual(alone.map { PriorityFindingSource.clinvar($0).findingKey }, ["rs75527207:cystic fibrosis"])

        let both = try scan(rows, genotypes: ["rs5": "AT"])
        XCTAssertEqual(both.map(summary), [["A", "pathogenic", "3", "Alpha"], ["T", "drug_response", "1", "Beta"]])

        // The same condition for both letters must still give two distinct finding keys
        let sameCondition = try scan(rows, genotypes: ["rs6": "AT"])
        XCTAssertEqual(sameCondition.map { PriorityFindingSource.clinvar($0).findingKey }.sorted(),
                       ["rs6:same#A", "rs6:same#T"])
        // Each letter keeps its key whatever the other copy is, so saved dismissals do not move
        for (genotype, key) in [("GA", "rs6:same#A"), ("GT", "rs6:same#T")] {
            let hits = try scan(rows, genotypes: ["rs6": genotype])
            XCTAssertEqual(hits.map { PriorityFindingSource.clinvar($0).findingKey }, [key])
        }
    }

    // MARK: - Old-format index

    func testAnIndexWithoutLettersIsNotUsedAndAsksForANewDownload() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        XCTAssertNil(ClinVarService.getStatus(local: directory, cloud: nil).outdated)

        let oldIndex = Data(#"{"rs1":{"g":"G","s":"pathogenic","c":[],"r":4,"x":"Pathogenic","n":2}}"#.utf8)
        try oldIndex.write(to: directory.appendingPathComponent("clinvar-index.json"))
        try Data(#"{"synced":true,"variantCount":1}"#.utf8)
            .write(to: directory.appendingPathComponent("clinvar-meta.json"))
        let status = ClinVarService.getStatus(local: directory, cloud: nil)

        XCTAssertFalse(status.synced)
        XCTAssertEqual(status.outdated, true)
        XCTAssertNil(ClinVarService.loadIndex(local: directory, cloud: nil))
        XCTAssertNil(GenomeEngine.parseClinVarIndex(data: oldIndex))
    }

    func testAnIndexThatLabeledConflictsPathogenicAsksForANewDownload() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        // A well-formed index, so only its file name can keep it from loading
        let index = try JSONEncoder().encode(fullIndex([fullRow("1", allele: 1)]))
        XCTAssertNotNil(GenomeEngine.parseClinVarIndex(data: index))
        try index.write(to: directory.appendingPathComponent("clinvar-index-v2.json"))
        try Data(#"{"synced":true,"variantCount":1}"#.utf8)
            .write(to: directory.appendingPathComponent("clinvar-meta-v2.json"))

        XCTAssertEqual(ClinVarService.getStatus(local: directory, cloud: nil).outdated, true)
        XCTAssertNil(ClinVarService.loadIndex(local: directory, cloud: nil))
    }

    func testAFileWithoutTheLetterColumnIsRejected() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let oldHeader = "#AlleleID\tType\tClinicalSignificance\tRS# (dbSNP)"
        try gzip(oldHeader + "\n1\tsingle nucleotide variant\tPathogenic\t1").write(to: file)
        let response = try XCTUnwrap(HTTPURLResponse(url: file, statusCode: 200, httpVersion: nil, headerFields: nil))

        XCTAssertThrowsError(try ClinVarService.indexDownload(at: file, response: response) { _ in }) {
            guard case ClinVarError.parseError = $0 else { return XCTFail("\($0)") }
        }
    }

    // MARK: - Malformed payloads

    func testRejectsInvalidMagicAndMethod() {
        var badMagic = gzip(deflate(header))
        badMagic[0] = 0x50

        assertParseError(badMagic)
        assertParseError(gzip(deflate(header), method: 7))
        assertParseError(Data())
    }

    func testRejectsReservedFlagBits() {
        assertParseError(gzip(header + "\n" + row(1) + "\n", flags: 0x20))
    }

    func testRejectsOversizedExtraField() {
        assertParseError(gzip([UInt8](repeating: 1, count: 16), flags: 0x04, fields: [0xff, 0x00]))
    }

    func testRejectsUnterminatedNameAndComment() {
        let unterminated = [UInt8](repeating: 0x61, count: 16)

        // The zeroed trailer must not count as the terminator
        assertParseError(gzip(unterminated, flags: 0x08))
        assertParseError(gzip(unterminated, flags: 0x10))
    }

    func testRejectsHeaderCRCPastTrailer() {
        // FNAME consumes everything up to one byte before the trailer
        let fields = [UInt8](repeating: 0x61, count: 10) + [0, 1]

        assertParseError(gzip([], flags: 0x0a, fields: fields))
    }

    func testRejectsHeaderThatLeavesNoDeflateBytes() {
        assertParseError(gzip([], flags: 0x08, fields: [UInt8](repeating: 0x61, count: 10) + [0]))
    }

    func testRejectsTruncatedDeflateStream() {
        let body = deflate(([header] + (1...200).map { row($0) }).joined(separator: "\n"))

        assertParseError(gzip(Array(body.prefix(body.count / 2))))
    }

    func testRejectsEveryTruncationOfAFullHeaderPayload() {
        let fields: [UInt8] = [1, 0, 9] + [0x61, 0] + [0x62, 0] + [1, 2]
        let data = gzip(header + "\n" + row(1), flags: 0x1e, fields: fields)

        for length in 0..<(data.count - 8) {
            assertParseError(data.prefix(length))
        }
    }

    func testRejectsMismatchedTrailerAndTrailingBytes() {
        let valid = gzip(header + "\n" + row(1) + "\n")
        var badChecksum = valid
        badChecksum[valid.count - 8] ^= 1
        var badLength = valid
        badLength[valid.count - 4] ^= 1

        assertParseError(badChecksum)
        assertParseError(badLength)
        assertParseError(valid + gzip(header + "\n" + row(2) + "\n"))  // second member
        assertParseError(valid + Data([0]))
    }

    // MARK: - Limits

    func testRejectsOverLimitIndexEntries() throws {
        let data = gzip([header, row(1), row(2)].joined(separator: "\n"))

        XCTAssertEqual(try index(data, limits: .init(maxIndexEntries: 2)).count, 2)
        assertParseError(data, limits: .init(maxIndexEntries: 1))
    }

    func testRejectsOverLongLines() throws {
        let limits = ClinVarService.Limits(maxLineBytes: 128)

        for newline in ["", "\n"] {
            let atLimit = header + "\n" + String(repeating: "a", count: 128) + newline
            let overLimit = header + "\n" + String(repeating: "a", count: 129) + newline

            XCTAssertNoThrow(try index(gzip(atLimit), limits: limits))
            assertParseError(gzip(overLimit), limits: limits)
        }
    }

    func testRejectsOverLimitDecompressedSize() throws {
        let text = header + "\n" + row(1) + "\n"
        let data = gzip(text)
        let size = text.utf8.count

        XCTAssertEqual(try index(data, limits: .init(maxDecompressedBytes: size)).count, 1)
        assertParseError(data, limits: .init(maxDecompressedBytes: size - 1))
    }

    // MARK: - Downloaded file

    func testDownloadedFileIsDeletedOnSuccessAndFailure() throws {
        let valid = gzip(header + "\n" + row(1) + "\n")
        let cases: [(data: Data, status: Int, limits: ClinVarService.Limits, succeeds: Bool)] = [
            (valid, 200, .init(), true),
            (valid, 500, .init(), false),
            (valid, 200, .init(maxDownloadBytes: valid.count - 1), false),
            (gzip(header + "\n"), 200, .init(), false),
            (gzip("Unexpected\tColumns\n" + row(1) + "\n"), 200, .init(), false),
            (Data("not gzip".utf8), 200, .init(), false)
        ]

        for testCase in cases {
            let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try testCase.data.write(to: file)
            let response = try XCTUnwrap(HTTPURLResponse(
                url: file, statusCode: testCase.status, httpVersion: nil, headerFields: nil))

            let result = Result {
                try ClinVarService.indexDownload(
                    at: file, response: response, limits: testCase.limits) { _ in }
            }

            XCTAssertEqual((try? result.get()) != nil, testCase.succeeds)
            XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        }
    }

    // MARK: - Change detection

    func testNeedsScanOnlyWhenTheIndexIsNeitherMatchedNorBeingRead() {
        let old = ClinVarService.IndexKey(syncedAt: "a", path: "/i", modifiedAt: nil, size: 1)
        var new = old
        new.size = 2

        XCTAssertTrue(ClinVarService.needsScan(current: old, matched: nil, scanning: nil))
        XCTAssertFalse(ClinVarService.needsScan(current: old, matched: old, scanning: nil))
        XCTAssertFalse(ClinVarService.needsScan(current: old, matched: nil, scanning: old))
        XCTAssertTrue(ClinVarService.needsScan(current: new, matched: old, scanning: nil))
        // The running scan will replace the matches, even if they are current now.
        XCTAssertTrue(ClinVarService.needsScan(current: old, matched: old, scanning: new))
    }

    func testIndexKeyChangesWhenOnlyTheIndexFileChanges() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("clinvar-index-v3.json")
        func key() -> ClinVarService.IndexKey {
            ClinVarService.indexKey(syncedAt: "same", local: directory, cloud: nil)
        }

        try Data("{}".utf8).write(to: file)
        let first = key()
        XCTAssertEqual(key(), first)

        try Data("{ }".utf8).write(to: file)
        XCTAssertNotEqual(key(), first)
    }
}
