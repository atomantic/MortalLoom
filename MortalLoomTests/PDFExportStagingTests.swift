import XCTest
@testable import MortalLoom

/// Covers the staging helper behind the iOS share sheet. Every test uses its own
/// UUID-named directory under the temp dir, so nothing races on `pdf-exports/`.
final class PDFExportStagingTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("pdf-export-tests-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private let payload = Data("%PDF-1.4 test".utf8)

    func testSafeFilenameKeepsPlainNames() {
        XCTAssertEqual(PDFExportStaging.safeFilename("GenomeReport.pdf"), "GenomeReport.pdf")
    }

    func testSafeFilenameStripsTraversalToBasename() {
        XCTAssertEqual(PDFExportStaging.safeFilename("../x.pdf"), "x.pdf")
        XCTAssertEqual(PDFExportStaging.safeFilename("a/b/c.pdf"), "c.pdf")
    }

    func testSafeFilenameFallsBackForDegenerateNames() {
        for raw in ["", "/", "..", ".", "x/.."] {
            XCTAssertEqual(PDFExportStaging.safeFilename(raw), PDFExportStaging.fallbackFilename, "input: \(raw)")
        }
    }

    func testStageWritesInsideInjectedDirectory() throws {
        let url = try XCTUnwrap(PDFExportStaging.stage(payload, filename: "Report.pdf", in: directory))
        XCTAssertEqual(url.deletingLastPathComponent().standardizedFileURL, directory.standardizedFileURL)
        XCTAssertEqual(try Data(contentsOf: url), payload)
    }

    func testStageKeepsHostileNamesInsideStagingDirectory() throws {
        for raw in ["../x.pdf", "", "/", ".."] {
            let url = try XCTUnwrap(PDFExportStaging.stage(payload, filename: raw, in: directory), "input: \(raw)")
            XCTAssertEqual(url.deletingLastPathComponent().standardizedFileURL, directory.standardizedFileURL, "input: \(raw)")
        }
    }

    func testStageReplacesStaleExports() throws {
        let stale = directory.appendingPathComponent("old.pdf")
        _ = PDFExportStaging.stage(payload, filename: "old.pdf", in: directory)
        XCTAssertTrue(FileManager.default.fileExists(atPath: stale.path))
        _ = PDFExportStaging.stage(payload, filename: "new.pdf", in: directory)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stale.path))
    }

    func testPurgeStaleRemovesOnlyTheStagingDirectory() throws {
        let sibling = directory.deletingLastPathComponent()
            .appendingPathComponent("pdf-export-sibling-\(UUID().uuidString).txt")
        try Data("keep".utf8).write(to: sibling)
        defer { try? FileManager.default.removeItem(at: sibling) }
        _ = PDFExportStaging.stage(payload, filename: "a.pdf", in: directory)

        PDFExportStaging.purgeStale(in: directory)

        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: sibling.path))
    }

    func testWriteOptionsRequestCompleteUnlessOpenProtection() {
        XCTAssertTrue(PDFExportStaging.writeOptions.contains(.atomic))
        XCTAssertTrue(PDFExportStaging.writeOptions.contains(.completeFileProtectionUnlessOpen))
    }

    /// Proves the protection class only where the platform reports it. The
    /// iOS Simulator may return nil here, in which case this check is skipped
    /// and only the options constant above is verified.
    func testStagedFileReportsProtectionWhenPlatformExposesIt() throws {
        let url = try XCTUnwrap(PDFExportStaging.stage(payload, filename: "p.pdf", in: directory))
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        guard let protection = attrs[.protectionKey] as? FileProtectionType else {
            throw XCTSkip("Platform did not report a file protection attribute")
        }
        XCTAssertEqual(protection, .completeUnlessOpen)
    }
}
