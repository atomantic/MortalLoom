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

    /// Each export lands in its own session directory under the staging directory.
    private func sessionParent(_ url: URL) -> URL {
        url.deletingLastPathComponent().deletingLastPathComponent()
    }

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
        XCTAssertEqual(sessionParent(url).standardizedFileURL, directory.standardizedFileURL)
        XCTAssertEqual(try Data(contentsOf: url), payload)
    }

    func testStageKeepsHostileNamesInsideStagingDirectory() throws {
        for raw in ["../x.pdf", "", "/", ".."] {
            let url = try XCTUnwrap(PDFExportStaging.stage(payload, filename: raw, in: directory), "input: \(raw)")
            XCTAssertEqual(sessionParent(url).standardizedFileURL, directory.standardizedFileURL, "input: \(raw)")
        }
    }

    func testStagingKeepsEarlierExportsReadable() throws {
        let first = try XCTUnwrap(PDFExportStaging.stage(payload, filename: "first.pdf", in: directory))
        let second = try XCTUnwrap(PDFExportStaging.stage(payload, filename: "second.pdf", in: directory))
        XCTAssertEqual(try Data(contentsOf: first), payload)
        XCTAssertEqual(try Data(contentsOf: second), payload)

        PDFExportStaging.discard(second)
        XCTAssertEqual(try Data(contentsOf: first), payload)
        XCTAssertFalse(FileManager.default.fileExists(atPath: second.path))
    }

    func testSameFilenameExportsGetDistinctSessionPaths() throws {
        let first = try XCTUnwrap(PDFExportStaging.stage(payload, filename: "Same.pdf", in: directory))
        let second = try XCTUnwrap(PDFExportStaging.stage(payload, filename: "Same.pdf", in: directory))
        XCTAssertNotEqual(first, second)
        XCTAssertEqual(first.lastPathComponent, "Same.pdf")
    }

    func testDiscardRemovesOnlyItsOwnSession() throws {
        let url = try XCTUnwrap(PDFExportStaging.stage(payload, filename: "Mine.pdf", in: directory))
        // Stand-in for another live session.
        let kept = directory.appendingPathComponent("kept-session", isDirectory: true)
        try FileManager.default.createDirectory(at: kept, withIntermediateDirectories: true)
        try payload.write(to: kept.appendingPathComponent("Other.pdf"))

        PDFExportStaging.discard(url)

        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: kept.appendingPathComponent("Other.pdf").path))
    }

    func testStageRemovesOldSessionAndKeepsRecentOne() throws {
        let old = try XCTUnwrap(PDFExportStaging.stage(payload, filename: "old.pdf", in: directory))
        let oldSession = old.deletingLastPathComponent()
        let twoHoursAgo = Date().addingTimeInterval(-7200)
        try FileManager.default.setAttributes([.modificationDate: twoHoursAgo], ofItemAtPath: oldSession.path)
        let recent = try XCTUnwrap(PDFExportStaging.stage(payload, filename: "recent.pdf", in: directory))

        // The second stage runs the age purge: the two-hour-old session goes,
        // the session written moments ago stays.
        _ = try XCTUnwrap(PDFExportStaging.stage(payload, filename: "third.pdf", in: directory))

        XCTAssertFalse(FileManager.default.fileExists(atPath: oldSession.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: recent.path))
    }

    func testPurgeOldSessionsHonorsInjectedAge() throws {
        let staged = try XCTUnwrap(PDFExportStaging.stage(payload, filename: "a.pdf", in: directory))
        let session = staged.deletingLastPathComponent()
        let future = Date().addingTimeInterval(7200)

        PDFExportStaging.purgeOldSessions(in: directory, olderThan: 3600, now: future)

        XCTAssertFalse(FileManager.default.fileExists(atPath: session.path))
    }

    func testPurgeStaleRemovesOnlyTheStagingDirectory() throws {
        let sibling = directory.deletingLastPathComponent()
            .appendingPathComponent("pdf-export-sibling-\(UUID().uuidString).txt")
        try Data("keep".utf8).write(to: sibling)
        defer { try? FileManager.default.removeItem(at: sibling) }
        let staged = try XCTUnwrap(PDFExportStaging.stage(payload, filename: "a.pdf", in: directory))
        XCTAssertTrue(FileManager.default.fileExists(atPath: staged.path))

        PDFExportStaging.purgeStale(in: directory)

        XCTAssertFalse(FileManager.default.fileExists(atPath: staged.path))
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
