import XCTest
@testable import MortalLoom

/// Two independent local stores sharing only a synthetic documents directory.
/// The fixtures can deliver a scan and its raw file in either order.
@MainActor
final class GenomeSyncTests: XCTestCase {
    private struct Pair {
        let root: URL
        let first: DataStore
        let second: DataStore
        let json: URL
        let cloudRaw: URL
        let localRaw: URL

        init() throws {
            let fm = FileManager.default
            let directory = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            root = directory
            let folders = ["first", "second", "cloud"].map { directory.appendingPathComponent($0) }
            for folder in folders { try fm.createDirectory(at: folder, withIntermediateDirectories: true) }
            json = folders[2].appendingPathComponent("MortalLoom.json")
            try SharedStoreDocument.encoded(AppData.empty).write(to: json)
            first = DataStore(fixtureURLs: (folders[0].appendingPathComponent("local.json"), json))
            second = DataStore(fixtureURLs: (folders[1].appendingPathComponent("local.json"), json))
            cloudRaw = folders[2].appendingPathComponent("genome-raw.txt")
            localRaw = folders[0].appendingPathComponent("genome-raw.txt")
        }
    }

    private func scan(_ label: String) -> GenomeScanRecord {
        // Equal dates are intentional. A timestamp alone cannot bind a file.
        GenomeScanRecord(scannedAt: Date(timeIntervalSince1970: 100),
                         apoeHaplotype: label, apoeStatus: nil, categoryRisks: [:],
                         rulesRevision: GenomeScanRecord.currentRulesRevision)
    }

    private func preparedPair() async throws -> Pair {
        let pair = try Pair()
        let result = await pair.first.saveGenomeFile("first DNA", removalMarker: nil, scan: scan("first"))
        XCTAssertEqual(result, .saved)
        let source = await pair.second.genomeSource()
        XCTAssertNotNil(source?.record?.importID)
        return pair
    }

    func testSummaryBeforeRawWaitsForMatchingImportAndRefreshesOnFileArrival() async throws {
        let pair = try await preparedPair()
        defer { try? FileManager.default.removeItem(at: pair.root) }
        let firstStamp = await pair.first.genomeScanStamp(for: scan("first").scannedAt)
        let replaced = await pair.second.saveGenomeFile("second DNA", removalMarker: nil, scan: scan("second"))
        XCTAssertEqual(replaced, .saved)
        let incoming = try Data(contentsOf: pair.cloudRaw)
        let placeholder = pair.cloudRaw.deletingLastPathComponent().appendingPathComponent(".genome-raw.txt.icloud")
        try FileManager.default.removeItem(at: pair.cloudRaw)
        try Data().write(to: placeholder)
        let changed = await pair.first.reloadIfNeeded()
        XCTAssertTrue(changed)
        let pending = await pair.first.loadGenomeFile()
        XCTAssertNil(pending, "An earlier local import does not belong to the newly delivered record")
        let page = GenomeViewModel()
        page.replaceGenome(with: GenomeParser.parse("rs101\t1\t1\tAA"))
        await page.load(from: pair.first)
        XCTAssertTrue(page.hasUnloadedScan)
        XCTAssertTrue(page.allGenomeVariants.isEmpty)
        let currentStamp = await pair.first.genomeScanStamp(for: scan("second").scannedAt)
        XCTAssertNotEqual(currentStamp?.importID, firstStamp?.importID)
        let json = try Data(contentsOf: pair.json)
        try FileManager.default.removeItem(at: placeholder)
        try incoming.write(to: pair.cloudRaw)
        let arrived = await pair.first.reloadIfNeeded()
        XCTAssertTrue(arrived, "A raw-only event must wake the waiting UI")
        let again = await pair.first.reloadIfNeeded()
        XCTAssertFalse(again, "Unchanged files should not trigger a refresh loop")
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(30)],
                                               ofItemAtPath: pair.localRaw.path)
        let result = await pair.first.loadGenomeFile()
        XCTAssertEqual(result, "second DNA", "Matching identity wins even over a newer local timestamp")
        XCTAssertEqual(try Data(contentsOf: pair.json), json)
    }

    func testRawBeforeSummaryCannotBeReadAsThePreviousImport() async throws {
        let pair = try await preparedPair()
        defer { try? FileManager.default.removeItem(at: pair.root) }
        let before = try Data(contentsOf: pair.json)
        let replaced = await pair.second.saveGenomeFile("second DNA", removalMarker: nil, scan: scan("second"))
        XCTAssertEqual(replaced, .saved)
        let after = try Data(contentsOf: pair.json)
        try before.write(to: pair.json)
        let existing = await pair.first.loadGenomeFile()
        XCTAssertEqual(existing, "first DNA")
        try FileManager.default.removeItem(at: pair.localRaw)
        let mismatched = await pair.first.loadGenomeFile()
        XCTAssertNil(mismatched)
        try after.write(to: pair.json)
        _ = await pair.first.reloadIfNeeded()
        let matched = await pair.first.loadGenomeFile()
        XCTAssertEqual(matched, "second DNA")
    }

    func testLateRescanAndLateImportLoseToAReplacementDuringSave() async throws {
        let pair = try await preparedPair()
        defer { try? FileManager.default.removeItem(at: pair.root) }
        let initial = await pair.first.genomeSource()
        let original = try XCTUnwrap(initial)
        let changed = await pair.second.saveGenomeFile("second DNA", removalMarker: nil, scan: scan("second"))
        XCTAssertEqual(changed, .saved)
        let after = try Data(contentsOf: pair.json)
        var late = scan("late")
        late.scannedAt = Date()
        // No reload in between. The store only learns about the new
        // import when its coordinated save discovers a different JSON.
        let saved = await pair.first.saveGenomeScanRecord(late, removalMarker: nil, source: original)
        XCTAssertFalse(saved)
        let queued = await pair.first.saveGenomeFile("old", removalMarker: nil, source: original, scan: late)
        XCTAssertEqual(queued, .superseded)
        XCTAssertEqual(try Data(contentsOf: pair.json), after)
        let raw = await pair.first.loadGenomeFile()
        XCTAssertEqual(raw, "second DNA")
        let current = await pair.first.getData()
        XCTAssertEqual(current.genomeScanRecord?.apoeHaplotype, "second")
    }

    func testRemoteDeletionDuringImportPreventsRawWrite() async throws {
        let pair = try await preparedPair()
        defer { try? FileManager.default.removeItem(at: pair.root) }
        let initial = await pair.first.genomeSource()
        let removed = await pair.second.clearGenomeData()
        XCTAssertEqual(removed, .removed)
        let attempted = await pair.first.saveGenomeFile("queued", removalMarker: nil, source: initial, scan: scan("late"))
        XCTAssertEqual(attempted, .superseded)
        XCTAssertFalse(FileManager.default.fileExists(atPath: pair.cloudRaw.path))
        let raw = await pair.first.loadGenomeFile()
        XCTAssertNil(raw)
        XCTAssertFalse(FileManager.default.fileExists(atPath: pair.localRaw.path))
    }

    func testOfflineImportPublishesItsOwnFileOnlyAfterTheDocumentReturns() async throws {
        let pair = try await preparedPair()
        defer { try? FileManager.default.removeItem(at: pair.root) }
        let json = try Data(contentsOf: pair.json)
        let raw = try Data(contentsOf: pair.cloudRaw)
        try FileManager.default.removeItem(at: pair.json)
        _ = await pair.first.reloadIfNeeded()
        let queued = await pair.first.saveGenomeFile("offline", removalMarker: nil, scan: scan("new"))
        XCTAssertEqual(queued, .saved)
        XCTAssertEqual(try Data(contentsOf: pair.cloudRaw), raw, "Never publish DNA ahead of the new scan")
        let local = pair.localRaw.deletingLastPathComponent().appendingPathComponent("local.json")
        let reopened = DataStore(fixtureURLs: (local, pair.json))
        guard case .usingLocal = await reopened.ensureLoaded() else { return XCTFail("Expected a queued edit") }
        try json.write(to: pair.json)
        _ = await reopened.reloadIfNeeded()
        _ = await pair.second.reloadIfNeeded()
        let content = await pair.second.loadGenomeFile()
        XCTAssertEqual(content, "offline")
        let current = await pair.second.getData()
        XCTAssertEqual(current.genomeScanRecord?.apoeHaplotype, "new")
    }

    func testPendingImportCannotReviveAfterRemoteDeletion() async throws {
        let pair = try await preparedPair()
        defer { try? FileManager.default.removeItem(at: pair.root) }
        let json = try Data(contentsOf: pair.json)
        try FileManager.default.removeItem(at: pair.json)
        _ = await pair.first.reloadIfNeeded()
        let queued = await pair.first.saveGenomeFile("offline", removalMarker: nil, scan: scan("new"))
        XCTAssertEqual(queued, .saved)
        try json.write(to: pair.json)
        let removed = await pair.second.clearGenomeData()
        XCTAssertEqual(removed, .removed)
        _ = await pair.first.reloadIfNeeded()
        let content = await pair.first.loadGenomeFile()
        XCTAssertNil(content)
        XCTAssertFalse(FileManager.default.fileExists(atPath: pair.cloudRaw.path))
    }

    func testRecountOfPreviousImportCannotOutrankAReplacementOnASlowerClock() throws {
        var base = AppData.empty
        base.genomeScanRecord = scan("first")
        base.genomeScanRecord?.importID = UUID()
        var recount = base
        recount.genomeScanRecord?.rulesRevision = 5
        var replaced = base
        replaced.genomeScanRecord = scan("second")
        replaced.genomeScanRecord?.importID = UUID()
        replaced.genomeScanRecord?.scannedAt = Date(timeIntervalSince1970: 99)
        for (local, cloud) in [(recount, replaced), (replaced, recount)] {
            let combined = try SharedStoreDocument.merge(base: SharedStoreDocument.encoded(base),
                                                         local: SharedStoreDocument.encoded(local),
                                                         cloud: SharedStoreDocument.encoded(cloud))
            let result = try JSONDecoder().decode(AppData.self, from: combined)
            XCTAssertEqual(result.genomeScanRecord, replaced.genomeScanRecord)
        }
    }

    func testLegacySyncedScanCannotFallBackToUnidentifiedLocalDNA() async throws {
        let pair = try Pair()
        defer { try? FileManager.default.removeItem(at: pair.root) }
        var legacy = AppData.empty
        legacy.genomeScanRecord = scan("legacy")
        try SharedStoreDocument.encoded(legacy).write(to: pair.json)
        try Data("# MortalLoom genomeDataRemovedAt=0\nprevious import".utf8).write(to: pair.localRaw)
        let result = await pair.first.loadGenomeFile()
        XCTAssertNil(result)
        try Data("# MortalLoom genomeDataRemovedAt=0\nlegacy import".utf8).write(to: pair.cloudRaw)
        let cloud = await pair.first.loadGenomeFile()
        XCTAssertEqual(cloud, "legacy import")
    }
}
