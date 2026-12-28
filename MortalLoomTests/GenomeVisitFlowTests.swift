import XCTest
@testable import MortalLoom

// MARK: - GenomeVisitFlow Tests
//
// Tests the pure navigation + note-construction helpers that drive Genome
// Visit Mode (`GenomeVisitModeView`): "Save & Next" sequencing, the
// last/position indicators, and the draft→`VisitNote` trimming rules.

final class GenomeVisitFlowTests: XCTestCase {

    private let order = ["rs1", "rs2", "rs3"]

    // MARK: - nextKey

    func testNextKeyAdvancesThroughOrder() {
        XCTAssertEqual(GenomeVisitFlow.nextKey(after: "rs1", in: order), "rs2")
        XCTAssertEqual(GenomeVisitFlow.nextKey(after: "rs2", in: order), "rs3")
    }

    func testNextKeyReturnsNilOnLast() {
        XCTAssertNil(GenomeVisitFlow.nextKey(after: "rs3", in: order))
    }

    func testNextKeyReturnsNilForMissingOrEmpty() {
        XCTAssertNil(GenomeVisitFlow.nextKey(after: "nope", in: order))
        XCTAssertNil(GenomeVisitFlow.nextKey(after: nil, in: order))
        XCTAssertNil(GenomeVisitFlow.nextKey(after: "rs1", in: []))
    }

    // MARK: - isLast / position

    func testIsLast() {
        XCTAssertTrue(GenomeVisitFlow.isLast("rs3", in: order))
        XCTAssertFalse(GenomeVisitFlow.isLast("rs2", in: order))
        XCTAssertFalse(GenomeVisitFlow.isLast(nil, in: order))
        XCTAssertFalse(GenomeVisitFlow.isLast("missing", in: order))
    }

    func testPositionIsOneBased() {
        XCTAssertEqual(GenomeVisitFlow.position(of: "rs1", in: order), 1)
        XCTAssertEqual(GenomeVisitFlow.position(of: "rs3", in: order), 3)
        XCTAssertEqual(GenomeVisitFlow.position(of: "missing", in: order), 0)
        XCTAssertEqual(GenomeVisitFlow.position(of: nil, in: order), 0)
    }

    // MARK: - makeNote

    func testMakeNoteTrimsAndPopulatesFields() {
        let note = GenomeVisitFlow.makeNote(
            date: Date(timeIntervalSince1970: 0),
            providerLabel: "  Dr. Patel  ",
            findingKey: "rs1",
            body: "  Discussed APOE risk.  ",
            followUp: "  Recheck in 3 months  "
        )
        XCTAssertNotNil(note)
        XCTAssertEqual(note?.findingKey, "rs1")
        XCTAssertEqual(note?.providerLabel, "Dr. Patel")
        XCTAssertEqual(note?.body, "Discussed APOE risk.")
        XCTAssertEqual(note?.followUp, "Recheck in 3 months")
    }

    func testMakeNoteReturnsNilForBlankBody() {
        XCTAssertNil(GenomeVisitFlow.makeNote(
            date: Date(),
            providerLabel: "Dr. Patel",
            findingKey: "rs1",
            body: "   \n  ",
            followUp: "something"
        ))
    }

    func testMakeNoteNilsEmptyOptionalFields() {
        let note = GenomeVisitFlow.makeNote(
            date: Date(),
            providerLabel: "  \n ",
            findingKey: "rs1",
            body: "Body text",
            followUp: "  \n "
        )
        XCTAssertNotNil(note)
        XCTAssertNil(note?.providerLabel)
        XCTAssertNil(note?.followUp)
    }
}

// MARK: - Genome File Import Parsing

final class GenomeFileImportTests: XCTestCase {
    private let row = "rs429358\t19\t45411941\tCT\n"

    private func failure(for data: Data) -> String? {
        if case .failed(let message) = GenomeViewModel.parseGenomeFile(data) { return message }
        return nil
    }

    func testZipFileIsRejected() {
        XCTAssertEqual(failure(for: Data([0x50, 0x4B, 0x03, 0x04]))?.hasPrefix("This appears to be a .zip file."), true)
    }

    func testFileWithoutVariantsIsRejected() {
        XCTAssertEqual(failure(for: Data("not a genome".utf8))?.hasPrefix("No valid variants found."), true)
    }

    func testByteOrderMarkIsStripped() {
        guard case .parsed(let content, let result) = GenomeViewModel.parseGenomeFile(Data(("\u{FEFF}" + row).utf8)) else {
            return XCTFail("Expected a parsed file")
        }
        XCTAssertEqual(content, row)
        XCTAssertEqual(result.variants.map(\.rsID), ["rs429358"])
    }
}
