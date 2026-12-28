import Compression
import XCTest
import zlib
@testable import MortalLoom

final class ClinVarServiceTests: XCTestCase {

    // MARK: - Fixtures

    private let header = "#AlleleID\tType\tGeneSymbol\tClinicalSignificance\tRS# (dbSNP)\tReviewStatus"

    private func row(_ rsid: Int, gene: String = "BRCA1") -> String {
        "1\tsingle nucleotide variant\t\(gene)\tPathogenic\t\(rsid)\treviewed by expert panel"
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

    private func index(_ data: Data, limits: ClinVarService.Limits = .init()) throws -> [String: ClinVarEntry] {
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
        XCTAssertEqual(result["rs2"]?.gene, "APOE")
        XCTAssertEqual(result["rs2"]?.reviewStars, 3)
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
        XCTAssertTrue(result.values.allSatisfy { $0.gene == gene })
    }

    // MARK: - Row filters and merging

    /// The columns in the order NCBI publishes them, with unread ones between the needed ones.
    private let fullHeader = [
        "#AlleleID", "Type", "Name", "GeneSymbol", "ClinicalSignificance", "RS# (dbSNP)", "PhenotypeList",
        "Origin", "Assembly", "ReviewStatus", "VariationID"
    ].joined(separator: "\t")

    private func fullRow(
        _ rsid: String,
        type: String = "single nucleotide variant",
        gene: String = "GENE",
        significance: String = "Pathogenic",
        phenotypes: String = "Alpha",
        origin: String = "germline",
        assembly: String = "GRCh38",
        review: String = "criteria provided, single submitter"
    ) -> String {
        ["1", type, "name", gene, significance, rsid, phenotypes, origin, assembly, review, "9"]
            .joined(separator: "\t")
    }

    func testAppliesEveryRowFilter() throws {
        let kept = [
            fullRow("1"),
            fullRow("rs2"),
            fullRow("  3 ", type: " Single Nucleotide VARIANT ", gene: " APOE ", origin: " germline;somatic "),
            fullRow("\u{A0}4\u{3000}", type: "\u{A0}single nucleotide variant\u{A0}", assembly: "\u{2009}GRCh37"),
            fullRow("5", origin: "not provided", assembly: ""),
            fullRow("6", origin: ""),
            fullRow("7", significance: "Benign; DRUG RESPONSE"),
            // Ends right after the last column the filters need
            "1\tsingle nucleotide variant\tname\tGENE\tprotective\t8"
        ]
        let rejected = [
            fullRow(""),
            fullRow("   "),
            fullRow("-1"),
            fullRow(" - "),
            fullRow("10", type: "Deletion"),
            fullRow("11", type: "single nucleotide variants"),
            fullRow("12", significance: "Benign"),
            fullRow("13", significance: ""),
            fullRow("14", assembly: "NCBI36"),
            fullRow("15", assembly: "grch38"),
            fullRow("16", origin: "somatic"),
            fullRow("17", origin: "\u{A0}somatic"),
            fullRow("18", origin: "germline\u{301}"),
            "1\tsingle nucleotide variant\tname\tGENE\tPathogenic",
            ""
        ]
        let result = try index(gzip(([fullHeader] + rejected + kept).joined(separator: "\n")))

        XCTAssertEqual(result.keys.sorted(), (1...8).map { "rs\($0)" })
        XCTAssertEqual(result["rs3"]?.gene, "APOE")
        XCTAssertEqual(result["rs7"]?.severity, "drug_response")
        XCTAssertEqual(result["rs7"]?.significance, "Benign; DRUG RESPONSE")
        XCTAssertEqual(result["rs8"]?.severity, "protective")
        XCTAssertEqual(result["rs8"]?.conditions, [])
        XCTAssertEqual(result["rs8"]?.reviewStars, 0)
    }

    func testDelimiterWithACombiningMarkDoesNotSplitConditions() throws {
        let row = fullRow("1", phenotypes: "Alpha|\u{301}Beta;Gamma")
        let result = try index(gzip(fullHeader + "\n" + row))

        XCTAssertEqual(result["rs1"]?.conditions.sorted(), ["Alpha|\u{301}Beta", "Gamma"])
    }

    func testMergesDuplicateRsids() throws {
        let expert = "reviewed by expert panel"
        let rows = [
            // A later pathogenic row wins over a better reviewed risk factor
            fullRow("1", gene: "OLD", significance: "risk factor", phenotypes: "Alpha|not provided", review: expert),
            fullRow("1", gene: "", phenotypes: " Beta ;not specified", assembly: "GRCh37"),
            // A pathogenic entry ignores later rows that are not
            fullRow("2", gene: "KEEP"),
            fullRow("2", gene: "DROP", significance: "risk factor", phenotypes: "Beta", review: expert),
            // Fewer stars are ignored, unless the row is pathogenic
            fullRow("3", significance: "association", review: expert),
            fullRow("3", significance: "affects", phenotypes: "Beta"),
            // Equal or more stars merge, taking the newer gene and significance
            fullRow("4", significance: "association"),
            fullRow("4", gene: "NEW", significance: "affects", phenotypes: "Beta", review: expert)
        ]
        let result = try index(gzip(([fullHeader] + rows).joined(separator: "\n")))
        let summary = result.mapValues { entry in
            [entry.gene, entry.severity, entry.conditions.sorted().joined(separator: "+"),
             String(entry.reviewStars), entry.significance, String(entry.submissions)]
        }

        XCTAssertEqual(summary, [
            "rs1": ["OLD", "pathogenic", "Alpha+Beta", "3", "Pathogenic", "2"],
            "rs2": ["KEEP", "pathogenic", "Alpha", "1", "Pathogenic", "1"],
            "rs3": ["GENE", "risk_factor", "Alpha", "3", "association", "1"],
            "rs4": ["NEW", "risk_factor", "Alpha+Beta", "3", "affects", "2"]
        ])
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
}
