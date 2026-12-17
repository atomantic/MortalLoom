import XCTest
@testable import MortalLoom

final class RenamedCloudDocumentTests: XCTestCase {
    private struct Folder {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        var local: URL { url.appendingPathComponent("local.json") }
        var main: URL { url.appendingPathComponent("MortalLoom.json") }
        var copy: URL { url.appendingPathComponent("MortalLoom 8.json") }
        var other: URL { url.appendingPathComponent("MortalLoom 2.json") }
        var history: StoreSyncHistory {
            StoreSyncHistory(directory: url.appendingPathComponent("MortalLoomSyncHistory"),
                             scope: SharedStoreDocument.signature(Data(main.standardizedFileURL.path.utf8)))
        }
        func store(delay: Duration = .zero) -> DataStore {
            DataStore(fixtureURLs: (local, main), renameGracePeriod: delay)
        }
    }

    private func folder() throws -> Folder {
        let folder = Folder()
        let url = folder.url
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: url) }
        return folder
    }

    private func document(_ title: String = "Original") throws -> Data {
        var value = AppData.empty
        value.goals = [Goal(title: title)]
        let encoded = try SharedStoreDocument.encoded(value)
        var fields = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        fields["unknownField"] = "keep-me"
        return try JSONSerialization.data(withJSONObject: fields)
    }

    func testColdLaunchRepairsRenamedMainAmongOlderCopiesAndKeepsOpaqueFields() async throws {
        let f = try folder()
        let bytes = try document()
        let older = try document("Earlier")
        try older.write(to: f.other)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 10)], ofItemAtPath: f.other.path)
        try bytes.write(to: f.main)
        _ = await f.store().ensureLoaded()
        try FileManager.default.moveItem(at: f.main, to: f.copy)
        let store = f.store()
        guard case .usingLocal = await store.ensureLoaded() else { return XCTFail("Expected local session") }
        let changed = await store.reloadIfNeeded()
        XCTAssertTrue(changed)
        guard case .ready = await store.ensureLoaded() else { return XCTFail("Didn't resume") }
        XCTAssertEqual(try Data(contentsOf: f.main), bytes)
        XCTAssertEqual(try Data(contentsOf: f.copy), bytes)
        XCTAssertEqual(try Data(contentsOf: f.other), older)
        let repeated = await store.reloadIfNeeded()
        XCTAssertFalse(repeated)
    }

    func testWarmRenameQueuesAnEditAndPublishesItAfterRepair() async throws {
        let f = try folder()
        let bytes = try document()
        try bytes.write(to: f.main)
        let store = f.store()
        _ = await store.ensureLoaded()
        try FileManager.default.moveItem(at: f.main, to: f.copy)
        let saved = await store.addGoal(Goal(title: "Queued"))
        XCTAssertTrue(saved)
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.main.path))
        XCTAssertTrue(f.history.isPendingLocal(try Data(contentsOf: f.local)))
        _ = await store.reloadIfNeeded()
        guard case .ready(let opened) = await store.ensureLoaded() else { return XCTFail("Expected ready") }
        XCTAssertEqual(opened.goals.map(\.title), ["Original", "Queued"])
        let result = try Data(contentsOf: f.main)
        XCTAssertEqual(result, try Data(contentsOf: f.local))
        XCTAssertFalse(f.history.isPendingLocal(result))
        XCTAssertEqual(try Data(contentsOf: f.copy), bytes)
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: result) as? [String: Any])
        XCTAssertEqual(fields["unknownField"] as? String, "keep-me")
    }

    func testOldDuplicateBesideHealthyDocumentCannotReplayAfterDeletion() async throws {
        let f = try folder()
        let bytes = try document()
        try bytes.write(to: f.main)
        try bytes.write(to: f.copy)
        _ = await f.store().ensureLoaded()
        try FileManager.default.removeItem(at: f.main)
        let relaunched = f.store()
        _ = await relaunched.reloadIfNeeded()
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.main.path))
        XCTAssertEqual(try Data(contentsOf: f.local), bytes)
        let review = await relaunched.reviewNumberedCopy(f.copy)
        XCTAssertNotNil(review, "An older copy remains available for explicit review")
    }

    func testRepairDoesNotRepeatIfMainDisappearsAgain() async throws {
        let f = try folder()
        let bytes = try document()
        try bytes.write(to: f.local)
        try f.history.rememberCloud(bytes)
        try bytes.write(to: f.copy)
        _ = await f.store().reloadIfNeeded()
        XCTAssertEqual(try Data(contentsOf: f.main), bytes)
        try FileManager.default.removeItem(at: f.main)
        _ = await f.store().reloadIfNeeded()
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.main.path))
    }

    func testWaitingDeviceResumesAfterRepairByAnotherDevice() async throws {
        let f = try folder()
        let bytes = try document()
        try bytes.write(to: f.copy)
        let store = f.store()
        guard case .needsRecovery = await store.ensureLoaded() else { return XCTFail("Expected review") }
        try bytes.write(to: f.main)
        let changed = await store.reloadIfNeeded()
        XCTAssertTrue(changed)
        guard case .ready = await store.ensureLoaded() else { return XCTFail("Should resume without a tap") }
        XCTAssertEqual(try Data(contentsOf: f.local), bytes)
    }

    func testGracePeriodLetsTheCanonicalFileReturn() async throws {
        let f = try folder()
        let bytes = try document()
        try bytes.write(to: f.main)
        let store = f.store(delay: .seconds(60))
        _ = await store.ensureLoaded()
        try FileManager.default.moveItem(at: f.main, to: f.copy)
        _ = await store.reloadIfNeeded()
        guard case .usingLocal(.missingFile) = await store.ensureLoaded() else { return XCTFail("Not detected") }
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.main.path))
        let newer = try document("Returning")
        try newer.write(to: f.main)
        _ = await store.reloadIfNeeded()
        guard case .ready(let value) = await store.ensureLoaded() else { return XCTFail("Expected ready") }
        XCTAssertEqual(value.goals.first?.title, "Returning")
        XCTAssertEqual(try Data(contentsOf: f.main), newer)
        XCTAssertThrowsError(try RenamedCloudDocument.create(bytes, at: f.main))
        XCTAssertEqual(try Data(contentsOf: f.main), newer)
    }

    func testDoesNotGuessWhenNewerOrTiedSiblingDiffers() async throws {
        for offset in [0.0, 10.0] {
            let f = try folder()
            let bytes = try document()
            try bytes.write(to: f.local)
            try f.history.rememberCloud(bytes)
            try bytes.write(to: f.copy)
            try document("Different").write(to: f.other)
            for (url, time) in [(f.copy, 100.0), (f.other, 100 + offset)] {
                try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: time)], ofItemAtPath: url.path)
            }
            let store = f.store()
            _ = await store.reloadIfNeeded()
            XCTAssertFalse(FileManager.default.fileExists(atPath: f.main.path))
            XCTAssertEqual(try Data(contentsOf: f.local), bytes)
        }
    }

    func testUnverifiedDeviceCanReviewAndUseACopyWithoutExportOrImport() async throws {
        let f = try folder()
        try document().write(to: f.copy)
        let store = f.store()
        _ = await store.ensureLoaded()
        _ = await store.reloadIfNeeded()
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.main.path))
        guard let review = await store.reviewNumberedCopy(f.copy) else { return XCTFail("Expected preview") }
        XCTAssertEqual(review.goals, 1)
        let changed = try document("Updated")
        try changed.write(to: f.copy, options: .atomic)
        let stale = await store.useNumberedCopy(review)
        XCTAssertFalse(stale)
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.main.path))
        guard let latest = await store.reviewNumberedCopy(f.copy) else { return XCTFail("Expected new preview") }
        let chosen = await store.useNumberedCopy(latest)
        XCTAssertTrue(chosen)
        _ = await store.reloadIfNeeded()
        guard case .ready(let value) = await store.ensureLoaded() else { return XCTFail("Didn't resume") }
        XCTAssertEqual(value.goals.first?.title, "Updated")
        XCTAssertEqual(try Data(contentsOf: f.main), changed)
        XCTAssertEqual(try Data(contentsOf: f.copy), changed)
    }

    func testRejectsSymlinksCorruptionAndAccountChanges() async throws {
        let f = try folder()
        let bytes = try document()
        try bytes.write(to: f.local)
        try f.history.rememberCloud(bytes)
        try FileManager.default.createSymbolicLink(at: f.copy, withDestinationURL: f.local)
        let store = f.store()
        _ = await store.reloadIfNeeded()
        let link = await store.reviewNumberedCopy(f.copy)
        XCTAssertNil(link)
        try FileManager.default.removeItem(at: f.copy)
        try Data("broken".utf8).write(to: f.copy)
        let invalid = await store.reviewNumberedCopy(f.copy)
        XCTAssertNil(invalid)
        try bytes.write(to: f.copy)
        guard let review = await store.reviewNumberedCopy(f.copy) else { return XCTFail("No preview") }
        try StoreSyncHistory(directory: f.history.directory, scope: "other").rememberCloud(bytes)
        let accepted = await store.useNumberedCopy(review)
        XCTAssertFalse(accepted)
        _ = await store.reloadIfNeeded()
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.main.path))
    }
}
