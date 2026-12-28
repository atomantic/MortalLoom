import os
import XCTest
@testable import MortalLoom

final class DataStoreRecoveryTests: XCTestCase {
    private func makeDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }

    private func existingData() -> AppData {
        var value = AppData.empty
        value.goals = [Goal(title: "Keep my history")]
        return value
    }

    private func malformedGoalFile(_ value: AppData) throws -> Data {
        let encoded = try JSONEncoder().encode(value)
        var doc = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        var goals = try XCTUnwrap(doc["goals"] as? [[String: Any]])
        goals[0]["id"] = "not-a-uuid"
        doc["goals"] = goals
        return try JSONSerialization.data(withJSONObject: doc)
    }

    func testMalformedExistingStoreNeverStartsFreshOrAcceptsWrites() async throws {
        let dir = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let local = dir.appendingPathComponent("local.json")
        let cloud = dir.appendingPathComponent("cloud.json")
        let corrupt = try malformedGoalFile(existingData())
        try corrupt.write(to: cloud)
        let store = DataStore(fixtureURLs: (local, cloud))

        // Other code may ask for data before the startup view does.
        _ = await store.getData()
        guard case .needsRecovery = await store.ensureLoaded() else {
            return XCTFail("An existing unreadable file must not start onboarding")
        }
        await store.upsertHealthMetric(HealthMetricEntry(date: "2026-11-26", steps: 80))
        let resetSaved = await store.save(.empty)
        XCTAssertFalse(resetSaved)
        XCTAssertEqual(try Data(contentsOf: cloud), corrupt)
        XCTAssertFalse(FileManager.default.fileExists(atPath: local.path))

        try JSONEncoder().encode(existingData()).write(to: cloud, options: .atomic)
        guard case .ready(let restored) = await store.ensureLoaded(retry: true) else {
            return XCTFail("Retry should succeed after the shared file is repaired")
        }
        XCTAssertEqual(restored.goals.first?.title, "Keep my history")
        XCTAssertTrue(restored.healthMetrics.isEmpty)
    }

    func testExplicitRecoveryValidatesBackupAndPreservesBothOriginals() async throws {
        let dir = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let local = dir.appendingPathComponent("local.json")
        let cloud = dir.appendingPathComponent("cloud.json")
        let good = try JSONEncoder().encode(existingData())
        let corrupt = try malformedGoalFile(existingData())
        try good.write(to: local)
        try corrupt.write(to: cloud)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 100)],
                                              ofItemAtPath: local.path)
        let store = DataStore(fixtureURLs: (local, cloud))
        guard case .needsRecovery = await store.ensureLoaded() else { return XCTFail("Expected recovery screen") }
        let invalidRestore = await store.recoverFromBackup(corrupt)
        XCTAssertFalse(invalidRestore)
        XCTAssertEqual(try Data(contentsOf: local), good)
        XCTAssertEqual(try Data(contentsOf: cloud), corrupt)

        let successfulRestore = await store.recoverFromBackup(good)
        XCTAssertTrue(successfulRestore)
        let folder = try XCTUnwrap(FileManager.default.contentsOfDirectory(
            at: dir.appendingPathComponent("Recovery Backups"), includingPropertiesForKeys: nil
        ).first)
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("Local.json")), good)
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("iCloud.json")), corrupt)
        XCTAssertEqual(try Data(contentsOf: cloud), good)
        guard case .ready(let data) = await store.ensureLoaded() else { return XCTFail("Expected restored data") }
        XCTAssertEqual(data.goals.first?.title, "Keep my history")
    }

    func testExplicitRecoveryCanOpenWhileItsOwnVerifiedUploadIsInFlight() async throws {
        let dir = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let local = dir.appendingPathComponent("local.json")
        let cloud = dir.appendingPathComponent("cloud.json")
        let uploading = dir.appendingPathComponent("uploading")
        let full = existingData()
        try malformedGoalFile(full).write(to: cloud)
        let store = DataStore(fixtureURLs: (local, cloud), fixtureCloudStatus: {
            FileManager.default.fileExists(atPath: uploading.path) ? .uploading : .current
        })
        guard case .needsRecovery = await store.ensureLoaded() else { return XCTFail("Expected recovery screen") }

        let didRestore = await store.recoverFromBackup(try JSONEncoder().encode(full))
        XCTAssertTrue(didRestore)
        try Data().write(to: uploading)

        guard case .ready(let result) = await store.ensureLoaded() else {
            return XCTFail("Do not return to the recovery screen while our exact recovered bytes are uploading")
        }
        XCTAssertEqual(result.goals.map(\.id), full.goals.map(\.id))
    }

    func testFreshStoreCanStartWithoutExistingFiles() async throws {
        let dir = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = DataStore(fixtureURLs: (dir.appendingPathComponent("local.json"),
                                           dir.appendingPathComponent("cloud.json")))
        guard case .ready(let empty) = await store.ensureLoaded() else {
            return XCTFail("Missing files on a fresh install are not a recovery error")
        }
        XCTAssertFalse(empty.hasUserData)
    }

    private func history(for cloud: URL) -> StoreSyncHistory {
        StoreSyncHistory(
            directory: cloud.deletingLastPathComponent().appendingPathComponent("MortalLoomSyncHistory"),
            scope: SharedStoreDocument.signature(Data(cloud.standardizedFileURL.path.utf8))
        )
    }

    /// What a device restore leaves: the local copy and its owner marker, with
    /// no sync history and no iCloud file listed yet.
    private func restoreDevice(_ value: AppData, local: URL, cloud: URL) throws -> Data {
        let bytes = try SharedStoreDocument.encoded(value)
        try bytes.write(to: local)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 100)],
                                              ofItemAtPath: local.path)
        let history = history(for: cloud)
        try Data(history.scope.utf8).write(to: StoreSyncHistory.ownerURL(forHistoryDirectory: history.directory))
        return bytes
    }

    func testRestoredCopyWaitsForICloudThenArchivesItselfBehindTheArrivingFile() async throws {
        let dir = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let local = dir.appendingPathComponent("local.json")
        let cloud = dir.appendingPathComponent("MortalLoom.json")
        var value = existingData()
        let restored = try restoreDevice(value, local: local, cloud: cloud)
        let store = DataStore(fixtureURLs: (local, cloud))

        guard case .needsRecovery = await store.ensureLoaded() else {
            return XCTFail("A restored copy must not open before iCloud delivers the file")
        }
        let reason = await store.currentRecoveryReason()
        XCTAssertEqual(reason, .missingCloudFile)
        let imported = await store.upsertHealthMetric(HealthMetricEntry(date: "2026-12-27", steps: 80))
        XCTAssertFalse(imported)
        let changedWhileMissing = await store.reloadIfNeeded()
        XCTAssertFalse(changedWhileMissing)
        guard case .needsRecovery = await store.ensureLoaded(retry: true) else {
            return XCTFail("Try Again must not open the restored copy")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: cloud.path))
        XCTAssertEqual(try Data(contentsOf: local), restored)

        value.goals[0].title = "Newer goal from iCloud"
        let remote = try SharedStoreDocument.encoded(value)
        try remote.write(to: cloud)
        let changed = await store.reloadIfNeeded()
        XCTAssertTrue(changed)
        guard case .ready(let opened) = await store.ensureLoaded() else { return XCTFail("Expected ready") }
        XCTAssertEqual(opened.goals.map(\.title), ["Newer goal from iCloud"])
        XCTAssertEqual(try Data(contentsOf: cloud), remote)
        XCTAssertEqual(try Data(contentsOf: local), remote)
        let archived = try history(for: cloud).snapshotURLs()
            .filter { $0.lastPathComponent.hasPrefix("UnpublishedLocalCopy-") }
            .map { try Data(contentsOf: $0) }
        XCTAssertEqual(archived, [restored])
    }

    func testRestoredCopyCanRecreateAFileThatNeverAppears() async throws {
        // An empty copy, as after Reset All Data, needs the same way out.
        for value in [existingData(), AppData.empty] {
            let dir = try makeDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let local = dir.appendingPathComponent("local.json")
            let cloud = dir.appendingPathComponent("MortalLoom.json")
            let restored = try restoreDevice(value, local: local, cloud: cloud)
            let store = DataStore(fixtureURLs: (local, cloud))
            guard case .needsRecovery = await store.ensureLoaded() else { return XCTFail("Expected to wait") }
            let offer = await store.recoveryOffer()
            XCTAssertEqual(offer, .restoredDeviceCopy)

            let unconfirmed = await store.recoverLastKnownGood(expecting: .lastVerified)
            XCTAssertFalse(unconfirmed)
            XCTAssertFalse(FileManager.default.fileExists(atPath: cloud.path))
            let created = await store.recoverLastKnownGood(expecting: .restoredDeviceCopy)
            XCTAssertTrue(created)
            XCTAssertEqual(try Data(contentsOf: cloud), restored)
            XCTAssertEqual(history(for: cloud).lastVerified(), restored)
            guard case .ready(let opened) = await store.ensureLoaded() else { return XCTFail("Expected ready") }
            XCTAssertEqual(opened.goals.map(\.id), value.goals.map(\.id))
        }
    }

    func testRestoringTheDeviceCopyNeverReplacesAFileThatReturned() async throws {
        let dir = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let local = dir.appendingPathComponent("local.json")
        let cloud = dir.appendingPathComponent("MortalLoom.json")
        let restored = try restoreDevice(existingData(), local: local, cloud: cloud)
        let store = DataStore(fixtureURLs: (local, cloud))
        guard case .needsRecovery = await store.ensureLoaded() else { return XCTFail("Expected to wait") }
        let returning = try SharedStoreDocument.encoded(existingData())
        try returning.write(to: cloud)

        let created = await store.recoverLastKnownGood(expecting: .restoredDeviceCopy)
        XCTAssertFalse(created)
        XCTAssertEqual(try Data(contentsOf: cloud), returning)
        XCTAssertEqual(try Data(contentsOf: local), restored)
    }

    func testUnverifiedDeviceCopyIsNeverOfferedAsTheLastVerifiedOne() async throws {
        let dir = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let local = dir.appendingPathComponent("local.json")
        let cloud = dir.appendingPathComponent("MortalLoom.json")
        _ = try restoreDevice(existingData(), local: local, cloud: cloud)
        let unreadable = try malformedGoalFile(existingData())
        try unreadable.write(to: cloud)
        let store = DataStore(fixtureURLs: (local, cloud))
        guard case .needsRecovery = await store.ensureLoaded() else { return XCTFail("Expected recovery screen") }

        let offer = await store.recoveryOffer()
        XCTAssertEqual(offer, .unverifiedDeviceCopy)
        let substituted = await store.recoverLastKnownGood(expecting: .lastVerified)
        XCTAssertFalse(substituted)
        XCTAssertEqual(try Data(contentsOf: cloud), unreadable)
    }

    func testUnfinishedFirstUploadIsNotMistakenForARestoredCopy() async throws {
        // A refused cloud write, then a launch that stopped after marking a
        // later edit but before writing it locally.
        for interrupted in [false, true] {
            let dir = try makeDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let local = dir.appendingPathComponent("local.json")
            let cloud = dir.appendingPathComponent("MortalLoom.json")
            let failing = DataStore(fixtureURLs: (local, cloud), writeCloudData: { _, _ in
                throw CocoaError(.fileWriteUnknown)
            })
            let saved = await failing.save(existingData())
            XCTAssertTrue(saved)
            XCTAssertFalse(FileManager.default.fileExists(atPath: cloud.path))
            let pending = try Data(contentsOf: local)
            if interrupted { try history(for: cloud).markPendingLocal(Data("never written".utf8)) }

            let restarted = DataStore(fixtureURLs: (local, cloud))
            guard case .ready = await restarted.ensureLoaded() else {
                return XCTFail("This device's own unfinished upload must stay editable")
            }
            _ = await restarted.reloadIfNeeded()
            if !interrupted {
                XCTAssertEqual(try Data(contentsOf: cloud), pending)
            }
        }
    }

    func testDocumentStatusDistinguishesLocalOnlyAndUnpublishedEditsWithoutWriting() async throws {
        let dir = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let local = dir.appendingPathComponent("local.json")
        let cloud = dir.appendingPathComponent("cloud.json")
        let bytes = try SharedStoreDocument.encoded(existingData())
        try bytes.write(to: local)
        let localStore = DataStore(fixtureURLs: (local, nil))
        let localStatus = await localStore.documentSyncStatus()
        XCTAssertEqual(localStatus, .localOnly)

        let store = DataStore(fixtureURLs: (local, cloud))
        _ = await store.getData()
        let unmarked = await store.documentSyncStatus()
        XCTAssertEqual(unmarked, .noCloudCopy)
        try history(for: cloud).markPendingLocal(bytes)
        let pending = await store.documentSyncStatus()
        XCTAssertEqual(pending, .pendingUpload)
        XCTAssertFalse(FileManager.default.fileExists(atPath: cloud.path))

        _ = await store.reloadIfNeeded()
        let published = try Data(contentsOf: cloud)
        let verified = await store.documentSyncStatus()
        XCTAssertEqual(verified, .verified(revision: String(SharedStoreDocument.signature(published).prefix(10))))
    }

    func testDocumentStatusReflectsDownloadAndRecoveryAfterVerification() async throws {
        let dir = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let local = dir.appendingPathComponent("local.json")
        let cloud = dir.appendingPathComponent("cloud.json")
        let downloading = dir.appendingPathComponent("downloading")
        let bytes = try SharedStoreDocument.encoded(existingData())
        try bytes.write(to: cloud)
        let store = DataStore(fixtureURLs: (local, cloud), fixtureCloudStatus: {
            FileManager.default.fileExists(atPath: downloading.path) ? .notDownloaded : .current
        })
        _ = await store.getData()
        try Data().write(to: downloading)
        let waiting = await store.documentSyncStatus()
        XCTAssertEqual(waiting, .waitingForDownload)

        try FileManager.default.removeItem(at: downloading)
        try Data("broken".utf8).write(to: cloud)
        _ = await store.reloadIfNeeded()
        let recovery = await store.documentSyncStatus()
        XCTAssertEqual(recovery, .recoveryRequired)
        XCTAssertEqual(try Data(contentsOf: local), bytes)
    }

    func testIndependentSameDayMetricInsertsMergeValuesAndKeepTheCloudMeasurement() throws {
        let day = "2026-12-10"
        let base = try SharedStoreDocument.encoded(AppData.empty)
        var remote = AppData.empty
        remote.healthMetrics = [HealthMetricEntry(date: day, steps: 4012)]
        var local = AppData.empty
        local.healthMetrics = [HealthMetricEntry(date: day, sleepHours: 7)]

        func merge(_ draft: AppData) throws -> [HealthMetricEntry] {
            let merged = try SharedStoreDocument.merge(
                base: base, local: SharedStoreDocument.encoded(draft), cloud: SharedStoreDocument.encoded(remote)
            )
            return try JSONDecoder().decode(AppData.self, from: merged).healthMetrics
        }

        let result = try merge(local)
        XCTAssertEqual(result.count, 1)
        XCTAssertEqual(result.first?.id, remote.healthMetrics.first?.id)
        XCTAssertEqual(result.first?.steps, 4012)
        XCTAssertEqual(result.first?.sleepHours, 7)
        local.healthMetrics[0].steps = 5500
        let differing = try merge(local)
        XCTAssertEqual(differing.map(\.steps), [4012])
        XCTAssertEqual(differing.map(\.sleepHours), [7])
    }

    /// A store opened with no iCloud account, after `value` synced to `cloud`.
    private func signedOutStore(syncing value: AppData, local: URL, cloud: URL) async throws -> DataStore {
        try SharedStoreDocument.encoded(value).write(to: cloud)
        _ = await DataStore(fixtureURLs: (local, cloud)).getData()
        return DataStore(fixtureURLs: (local, nil))
    }

    func testSignedOutEditsAreUploadedAndMergedWhenTheAccountReturns() async throws {
        for cloudAlsoChanged in [false, true] {
            let dir = try makeDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let local = dir.appendingPathComponent("local.json")
            let cloud = dir.appendingPathComponent("cloud.json")
            var value = existingData()
            let offline = try await signedOutStore(syncing: value, local: local, cloud: cloud)
            let first = await offline.addGoal(Goal(title: "Signed out"))
            let second = await offline.addGoal(Goal(title: "Still signed out"))
            XCTAssertTrue(first)
            XCTAssertTrue(second)
            var expected = ["Keep my history", "Signed out", "Still signed out"]
            if cloudAlsoChanged {
                value.goals.append(Goal(title: "On the Mac"))
                try SharedStoreDocument.encoded(value).write(to: cloud)
                expected.append("On the Mac")
            }

            let returned = DataStore(fixtureURLs: (local, cloud))
            _ = await returned.reloadIfNeeded()
            guard case .ready(let data) = await returned.ensureLoaded() else { return XCTFail("Expected ready") }
            XCTAssertEqual(data.goals.map(\.title).sorted(), expected.sorted())
            let published = try Data(contentsOf: cloud)
            XCTAssertEqual(try JSONDecoder().decode(AppData.self, from: published).goals.map(\.title).sorted(),
                           expected.sorted())
            XCTAssertEqual(try Data(contentsOf: local), published)
            XCTAssertEqual(history(for: cloud).lastVerified(), published)
            XCTAssertFalse(history(for: cloud).isPendingLocal(published))
        }
    }

    func testOverlappingSignedOutEditRequiresReviewAndKeepsBothCopies() async throws {
        let dir = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let local = dir.appendingPathComponent("local.json")
        let cloud = dir.appendingPathComponent("cloud.json")
        var value = existingData()
        let offline = try await signedOutStore(syncing: value, local: local, cloud: cloud)
        value.goals[0].title = "On this phone"
        let saved = await offline.save(value)
        XCTAssertTrue(saved)
        let edited = try Data(contentsOf: local)
        value.goals[0].title = "On the Mac"
        let remote = try SharedStoreDocument.encoded(value)
        try remote.write(to: cloud)

        let returned = DataStore(fixtureURLs: (local, cloud))
        _ = await returned.reloadIfNeeded()
        guard case .needsRecovery = await returned.ensureLoaded() else { return XCTFail("Expected review") }
        let reason = await returned.currentRecoveryReason()
        XCTAssertEqual(reason, .divergentEdits)
        XCTAssertEqual(try Data(contentsOf: local), edited)
        XCTAssertEqual(try Data(contentsOf: cloud), remote)
    }

    func testSignedOutReplacementAndLaterEditsNeverDeleteCloudData() async throws {
        for replacement in ["reset", "import", "restore"] {
            let dir = try makeDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let local = dir.appendingPathComponent("local.json")
            let cloud = dir.appendingPathComponent("cloud.json")
            let value = existingData()
            let offline = try await signedOutStore(syncing: value, local: local, cloud: cloud)
            let synced = try Data(contentsOf: cloud)
            let queued = await offline.addGoal(Goal(title: "Queued before the replacement"))
            XCTAssertTrue(queued)
            let pending = history(for: cloud)
            XCTAssertTrue(pending.isPendingLocal(try Data(contentsOf: local)))
            let marker = pending.directory.appendingPathComponent(pending.scope)
                .appendingPathComponent("PendingLocalRevision")
            XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))

            let empty = try SharedStoreDocument.encoded(AppData.empty)
            let replaced: Bool
            switch replacement {
            case "reset":
                replaced = await offline.resetAllData()
            case "import":
                replaced = await offline.importData(from: empty)
            default:
                let backup = dir.appendingPathComponent("backup.json")
                try empty.write(to: backup)
                replaced = await offline.restoreFromBackup(backup)
            }
            XCTAssertTrue(replaced, replacement)
            let edited = await offline.addGoal(Goal(title: "After the replacement"))
            XCTAssertTrue(edited)
            XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path), replacement)

            let returned = DataStore(fixtureURLs: (local, cloud))
            _ = await returned.reloadIfNeeded()
            guard case .ready(let data) = await returned.ensureLoaded() else { return XCTFail("Expected ready") }
            XCTAssertEqual(data.goals.map(\.id), value.goals.map(\.id), replacement)
            XCTAssertEqual(try Data(contentsOf: cloud), synced, replacement)
        }
    }

    func testSignedOutEditsNeverReachADifferentAccount() async throws {
        let dir = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let local = dir.appendingPathComponent("local.json")
        let cloud = dir.appendingPathComponent("cloud.json")
        let other = dir.appendingPathComponent("other.json")
        let offline = try await signedOutStore(syncing: existingData(), local: local, cloud: cloud)
        let synced = try Data(contentsOf: cloud)
        let saved = await offline.addGoal(Goal(title: "Signed out"))
        XCTAssertTrue(saved)
        let otherBytes = try SharedStoreDocument.encoded(AppData.empty)
        try otherBytes.write(to: other)

        let switched = DataStore(fixtureURLs: (local, other))
        _ = await switched.reloadIfNeeded()
        guard case .needsRecovery = await switched.ensureLoaded() else { return XCTFail("Expected account warning") }
        let reason = await switched.currentRecoveryReason()
        XCTAssertEqual(reason, .accountChanged)
        XCTAssertEqual(try Data(contentsOf: other), otherBytes)
        XCTAssertEqual(try Data(contentsOf: cloud), synced)
    }

    func testDifferentAccountCannotBrowseRestoreOrTakeOwnershipOfGenomeAndBackups() async throws {
        let f = try await makeGenomeFixture()
        defer { try? FileManager.default.removeItem(at: f.dir) }
        let fm = FileManager.default
        let device = f.local.deletingLastPathComponent()
        let owner = device.appendingPathComponent(StoreSyncHistory.ownerFilename)
        let originalOwner = try Data(contentsOf: owner)
        let original = try Data(contentsOf: f.local)
        let raw = try Data(contentsOf: f.localGenome)
        let folder = device.appendingPathComponent("Recovery Backups/first")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let recovery = folder.appendingPathComponent("Local.json")
        try original.write(to: recovery)
        let rolling = await f.store.backupCurrentFile(reason: "test")
        let backup = try XCTUnwrap(rolling)
        let listed = await f.store.listSyncRecoveryCopies()
        let previouslyListed = try XCTUnwrap(listed.first { $0.label == "Local before restore" }?.id)
        let exported = await f.store.exportSyncRecoveryCopy(previouslyListed)
        XCTAssertEqual(exported, original)

        let other = f.dir.appendingPathComponent("second-account/cloud.json")
        try fm.createDirectory(at: other.deletingLastPathComponent(), withIntermediateDirectories: true)
        let second = try SharedStoreDocument.encoded(existingData())
        try second.write(to: other)
        let switched = DataStore(fixtureURLs: (f.local, other))
        // Settings can ask for backups before the startup screen has loaded.
        let early = await switched.listSyncRecoveryCopies()
        XCTAssertTrue(early.isEmpty)
        guard case .needsRecovery = await switched.ensureLoaded() else { return XCTFail("Expected account warning") }
        let reason = await switched.currentRecoveryReason()
        XCTAssertEqual(reason, .accountChanged)
        let copies = await switched.listSyncRecoveryCopies(archiveCloudConflicts: true)
        let backups = await switched.listBackups()
        let stale = await switched.exportSyncRecoveryCopy(previouslyListed)
        let restored = await switched.recoverFromBackup(second)
        let rolledBack = await switched.restoreFromBackup(backup)
        let purged = await switched.purgeLocalBackupsAndRecoveryHistory()
        let genome = await switched.loadGenomeFile()
        XCTAssertTrue(copies.isEmpty)
        XCTAssertTrue(backups.isEmpty)
        XCTAssertNil(stale)
        XCTAssertFalse(restored)
        XCTAssertFalse(rolledBack)
        XCTAssertFalse(purged)
        XCTAssertNil(genome)
        XCTAssertEqual(try Data(contentsOf: owner), originalOwner)
        XCTAssertEqual(try Data(contentsOf: other), second)
        XCTAssertEqual(try Data(contentsOf: f.localGenome), raw)
        XCTAssertFalse(fm.fileExists(atPath: other.deletingLastPathComponent().appendingPathComponent("genome-raw.txt").path))
        for url in [f.local, f.cloud, backup, recovery] { XCTAssertEqual(try Data(contentsOf: url), original) }
        let reopened = DataStore(fixtureURLs: (f.local, f.cloud))
        let available = await reopened.loadGenomeFile()
        XCTAssertEqual(available, "raw genome")
    }

    func testRecoveryRechecksOwnerInsideCoordinatedAccess() async throws {
        let dir = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let local = dir.appendingPathComponent("local.json")
        let cloud = dir.appendingPathComponent("cloud.json")
        let history = history(for: cloud)
        let owner = StoreSyncHistory.ownerURL(forHistoryDirectory: history.directory)
        var full = existingData()
        full.goals += [Goal(title: "Second"), Goal(title: "Third")]
        let original = try SharedStoreDocument.encoded(full)
        let reduced = try SharedStoreDocument.encoded(AppData.empty)
        try original.write(to: local)
        try history.rememberCloud(original)
        try reduced.write(to: cloud)
        let changeOwner = dir.appendingPathComponent("switch")
        let foreign = Data("another-account".utf8)
        let store = DataStore(fixtureURLs: (local, cloud), fixtureCloudStatus: {
            if FileManager.default.fileExists(atPath: changeOwner.path) {
                try? foreign.write(to: owner, options: .atomic)
            }
            return .current
        })
        guard case .needsRecovery = await store.ensureLoaded() else { return XCTFail("Expected recovery") }
        let offer = await store.canAcceptCurrentCloudForRecovery()
        XCTAssertTrue(offer)
        let copies = await store.listSyncRecoveryCopies()
        let previouslyListed = try XCTUnwrap(copies.first?.id)
        try Data().write(to: changeOwner)
        let accepted = await store.acceptCurrentCloudForRecovery()
        XCTAssertFalse(accepted)
        let stale = await store.exportSyncRecoveryCopy(previouslyListed)
        XCTAssertNil(stale)
        try Data(history.scope.utf8).write(to: owner)
        let archived = await store.listSyncRecoveryCopies(archiveCloudConflicts: true)
        XCTAssertTrue(archived.isEmpty)
        XCTAssertFalse(history.snapshotURLs().contains { $0.lastPathComponent.hasPrefix("ReviewedCloudCopy-") })
        try Data(history.scope.utf8).write(to: owner)
        let recovered = await store.recoverFromBackup(original)
        XCTAssertFalse(recovered)
        XCTAssertEqual(try Data(contentsOf: owner), foreign)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("Recovery Backups").path))
        XCTAssertEqual(try Data(contentsOf: local), original)
        XCTAssertEqual(try Data(contentsOf: cloud), reduced)
        XCTAssertEqual(history.lastVerified(), original)
    }

    func testSavingWithoutEverUsingICloudCreatesNoSyncState() async throws {
        let dir = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let local = dir.appendingPathComponent("local.json")
        let store = DataStore(fixtureURLs: (local, nil))
        let added = await store.addGoal(Goal(title: "Local only"))
        let edited = await store.addGoal(Goal(title: "Second"))
        let reset = await store.resetAllData()
        XCTAssertTrue(added)
        XCTAssertTrue(edited)
        XCTAssertTrue(reset)
        let history = dir.appendingPathComponent("MortalLoomSyncHistory")
        XCTAssertFalse(FileManager.default.fileExists(atPath: history.path))
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: StoreSyncHistory.ownerURL(forHistoryDirectory: history).path))
    }

    func testPurgingHistoryWhileSignedOutKeepsEditsMergeable() async throws {
        let dir = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let local = dir.appendingPathComponent("local.json")
        let cloud = dir.appendingPathComponent("cloud.json")
        var value = existingData()
        let offline = try await signedOutStore(syncing: value, local: local, cloud: cloud)
        let foreignScope = history(for: cloud).directory.appendingPathComponent("foreign-account-scope")
        // Once on an unedited copy, once with an edit already queued.
        for title in ["First", "Second"] {
            try FileManager.default.createDirectory(at: foreignScope, withIntermediateDirectories: false)
            let purged = await offline.purgeLocalBackupsAndRecoveryHistory()
            XCTAssertTrue(purged)
            XCTAssertFalse(FileManager.default.fileExists(atPath: foreignScope.path))
            let saved = await offline.addGoal(Goal(title: title))
            XCTAssertTrue(saved)
        }
        // A copy that can't be read may still hold queued edits, so keep its state.
        let held = dir.appendingPathComponent("held.json")
        try FileManager.default.moveItem(at: local, to: held)
        try FileManager.default.createDirectory(at: local, withIntermediateDirectories: false)
        let blocked = await offline.purgeLocalBackupsAndRecoveryHistory()
        XCTAssertFalse(blocked)
        XCTAssertNotNil(history(for: cloud).lastVerified())
        try FileManager.default.removeItem(at: local)
        try FileManager.default.moveItem(at: held, to: local)
        value.goals.append(Goal(title: "On the Mac"))
        try SharedStoreDocument.encoded(value).write(to: cloud)

        let returned = DataStore(fixtureURLs: (local, cloud))
        _ = await returned.reloadIfNeeded()
        guard case .ready(let data) = await returned.ensureLoaded() else { return XCTFail("Expected ready") }
        XCTAssertEqual(data.goals.map(\.title).sorted(), ["First", "Keep my history", "On the Mac", "Second"])
    }

    func testUnreadableSyncHistoryRefusesSignedOutSavesAndPurges() async throws {
        let dir = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let local = dir.appendingPathComponent("local.json")
        let cloud = dir.appendingPathComponent("cloud.json")
        let offline = try await signedOutStore(syncing: existingData(), local: local, cloud: cloud)
        let queued = await offline.addGoal(Goal(title: "Queued"))
        XCTAssertTrue(queued)
        let pending = try Data(contentsOf: local)
        let history = history(for: cloud)
        let marker = history.directory.appendingPathComponent(history.scope)
            .appendingPathComponent("PendingLocalRevision")
        try FileManager.default.removeItem(at: marker)
        try FileManager.default.createDirectory(at: marker, withIntermediateDirectories: false)

        let purged = await offline.purgeLocalBackupsAndRecoveryHistory()
        XCTAssertFalse(purged)
        XCTAssertNotNil(history.lastVerified())
        let saved = await offline.addGoal(Goal(title: "Cannot be queued safely"))
        XCTAssertFalse(saved)
        let reason = await offline.currentRecoveryReason()
        XCTAssertEqual(reason, .historyUnavailable)
        XCTAssertEqual(try Data(contentsOf: local), pending)
    }

    func testColdReloadRetriesMarkedEditWithAndWithoutPreviousCloudFile() async throws {
        for hasBaseline in [false, true] {
            let dir = try makeDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let local = dir.appendingPathComponent("local.json")
            let cloud = dir.appendingPathComponent("cloud.json")
            let history = history(for: cloud)
            if hasBaseline {
                let baseline = try SharedStoreDocument.encoded(AppData.empty)
                try baseline.write(to: cloud)
                try history.rememberCloud(baseline)
            }
            let pending = try SharedStoreDocument.encoded(existingData())
            try pending.write(to: local)
            try history.markPendingLocal(pending)

            let store = DataStore(fixtureURLs: (local, cloud))
            let changed = await store.reloadIfNeeded()
            XCTAssertTrue(changed)
            let published = try Data(contentsOf: cloud)
            XCTAssertTrue(try SharedStoreDocument.sameContent(published, pending))
            XCTAssertEqual(history.lastVerified(), published)
            XCTAssertFalse(history.isPendingLocal(published))
            let repeated = await store.reloadIfNeeded()
            XCTAssertFalse(repeated)
        }
    }

    func testMissingCloudDoesNotUploadUnmarkedLocalOrRecreateVerifiedFile() async throws {
        let dir = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let local = dir.appendingPathComponent("local.json")
        let cloud = dir.appendingPathComponent("cloud.json")
        let bytes = try SharedStoreDocument.encoded(existingData())
        try bytes.write(to: local)
        let store = DataStore(fixtureURLs: (local, cloud))
        _ = await store.reloadIfNeeded()
        XCTAssertFalse(FileManager.default.fileExists(atPath: cloud.path))

        try bytes.write(to: cloud)
        let verified = DataStore(fixtureURLs: (local, cloud))
        _ = await verified.getData()
        XCTAssertEqual(history(for: cloud).lastVerified(), bytes)
        try history(for: cloud).markPendingLocal(bytes)
        try FileManager.default.removeItem(at: cloud)
        let changed = await verified.reloadIfNeeded()
        XCTAssertFalse(changed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: cloud.path))
        XCTAssertEqual(try Data(contentsOf: local), bytes)
    }

    func testMissingFileOpensVerifiedCopyAndReconcilesQueuedEditsAfterRelaunch() async throws {
        let dir = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let local = dir.appendingPathComponent("local.json")
        let cloud = dir.appendingPathComponent("MortalLoom.json")
        let numbered = dir.appendingPathComponent("MortalLoom 8.json")
        let initial = existingData()
        let base = try SharedStoreDocument.encoded(initial)
        try base.write(to: local)
        try history(for: cloud).rememberCloud(base)
        try SharedStoreDocument.encoded(AppData.empty).write(to: numbered)

        let store = DataStore(fixtureURLs: (local, cloud))
        guard case .usingLocal(.missingFile) = await store.ensureLoaded() else {
            return XCTFail("A rename must not strand a returning user on the waiting screen")
        }
        let opened = await store.getData()
        XCTAssertEqual(opened.goals.map(\.id), initial.goals.map(\.id))
        let saved = await store.addGoal(Goal(title: "On the phone"))
        XCTAssertTrue(saved)
        let reset = await store.resetAllData()
        let imported = await store.importData(from: base)
        XCTAssertFalse(reset)
        XCTAssertFalse(imported)
        let pending = try Data(contentsOf: local)
        XCTAssertTrue(history(for: cloud).isPendingLocal(pending))
        XCTAssertEqual(history(for: cloud).lastVerified(), base)

        let restarted = DataStore(fixtureURLs: (local, cloud))
        guard case .usingLocal(.missingFile) = await restarted.ensureLoaded() else {
            return XCTFail("A queued edit should survive a restart")
        }
        let waiting = await restarted.documentSyncStatus()
        XCTAssertEqual(waiting, .missingCloudFile)
        _ = await restarted.reloadIfNeeded()
        XCTAssertFalse(FileManager.default.fileExists(atPath: cloud.path))
        XCTAssertEqual(try Data(contentsOf: numbered), try SharedStoreDocument.encoded(AppData.empty))

        var remote = initial
        remote.goals[0].title = "Edited on Mac"
        try SharedStoreDocument.encoded(remote).write(to: cloud)
        let changed = await restarted.reloadIfNeeded()
        XCTAssertTrue(changed)
        guard case .ready(let merged) = await restarted.ensureLoaded() else {
            return XCTFail("Expected automatic reconciliation")
        }
        XCTAssertEqual(merged.goals.map(\.title), ["Edited on Mac", "On the phone"])
        let synced = try Data(contentsOf: cloud)
        XCTAssertEqual(try Data(contentsOf: local), synced)
        XCTAssertEqual(history(for: cloud).lastVerified(), synced)
        XCTAssertFalse(history(for: cloud).isPendingLocal(synced))
    }

    func testStalledCloudUsesOnlyVerifiedLocalBytesAndSignalsUnchangedReturn() async throws {
        for status in [DataStore.CloudStatus.downloaded, .notDownloaded, .uploading] {
            let dir = try makeDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let local = dir.appendingPathComponent("local.json")
            let cloud = dir.appendingPathComponent("cloud.json")
            let current = dir.appendingPathComponent("current")
            let base = try SharedStoreDocument.encoded(existingData())
            try base.write(to: cloud)
            try base.write(to: local)
            try history(for: cloud).rememberCloud(base)
            let store = DataStore(fixtureURLs: (local, cloud), fixtureCloudStatus: {
                FileManager.default.fileExists(atPath: current.path) ? .current : status
            })
            guard case .usingLocal(.updating) = await store.ensureLoaded() else {
                return XCTFail("Expected a local session while iCloud is busy")
            }
            let stillWaiting = await store.reloadIfNeeded()
            XCTAssertFalse(stillWaiting)
            try Data().write(to: current)
            let resumed = await store.reloadIfNeeded()
            XCTAssertTrue(resumed, "Even identical bytes must end the local session")
            guard case .ready = await store.ensureLoaded() else { return XCTFail("Expected ready") }
            let repeated = await store.reloadIfNeeded()
            XCTAssertFalse(repeated)
            XCTAssertEqual(try Data(contentsOf: cloud), base)
        }
    }

    func testFailedSecondOfflineSaveKeepsFirstEditPendingAndRefusesAConflictingReturn() async throws {
        let dir = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let local = dir.appendingPathComponent("local.json")
        let cloud = dir.appendingPathComponent("cloud.json")
        var value = existingData()
        let base = try SharedStoreDocument.encoded(value)
        try base.write(to: local)
        let history = history(for: cloud)
        try history.rememberCloud(base)
        let store = DataStore(fixtureURLs: (local, cloud))
        guard case .usingLocal = await store.ensureLoaded() else { return XCTFail("Expected local") }
        value.goals[0].title = "On this phone"
        let first = await store.save(value)
        XCTAssertTrue(first)
        let pending = try Data(contentsOf: local)
        let held = dir.appendingPathComponent("held.json")
        try FileManager.default.moveItem(at: local, to: held)
        try FileManager.default.createDirectory(at: local, withIntermediateDirectories: false)
        try Data().write(to: local.appendingPathComponent("prevent-replacement"))
        let second = await store.addGoal(Goal(title: "Should fail"))
        XCTAssertFalse(second)
        // A refused goal must not linger, or retrying from the open sheet would add it twice.
        let afterRefusal = await store.getData()
        XCTAssertFalse(afterRefusal.goals.contains { $0.title == "Should fail" })
        XCTAssertTrue(history.isPendingLocal(pending))
        try FileManager.default.removeItem(at: local)
        try FileManager.default.moveItem(at: held, to: local)

        let restarted = DataStore(fixtureURLs: (local, cloud))
        guard case .usingLocal = await restarted.ensureLoaded() else { return XCTFail("Expected pending") }
        value.goals[0].title = "On the Mac"
        let remote = try SharedStoreDocument.encoded(value)
        try remote.write(to: cloud)
        _ = await restarted.reloadIfNeeded()
        guard case .needsRecovery = await restarted.ensureLoaded() else { return XCTFail("Expected review") }
        let reason = await restarted.currentRecoveryReason()
        XCTAssertEqual(reason, .divergentEdits)
        XCTAssertEqual(try Data(contentsOf: local), pending)
        XCTAssertEqual(try Data(contentsOf: cloud), remote)
        XCTAssertTrue(history.isPendingLocal(pending))
    }

    func testUnmarkedDivergenceAndOtherAccountsCannotStartLocalSession() async throws {
        let dir = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let local = dir.appendingPathComponent("local.json")
        let cloud = dir.appendingPathComponent("cloud.json")
        let other = dir.appendingPathComponent("other.json")
        let base = try SharedStoreDocument.encoded(existingData())
        try history(for: cloud).rememberCloud(base)
        try SharedStoreDocument.encoded(AppData.empty).write(to: local)
        let store = DataStore(fixtureURLs: (local, cloud), fixtureCloudStatus: { .downloaded })
        guard case .waitingForCloud = await store.ensureLoaded() else {
            return XCTFail("An unmarked divergence must not become an editable baseline")
        }
        let saved = await store.save(existingData())
        XCTAssertFalse(saved)

        try base.write(to: local)
        let switched = DataStore(fixtureURLs: (local, other), fixtureCloudStatus: { .notDownloaded })
        guard case .needsRecovery = await switched.ensureLoaded() else {
            return XCTFail("Must not open another account's copy")
        }
        let reason = await switched.currentRecoveryReason()
        XCTAssertEqual(reason, .accountChanged)
    }

    func testNumberedCopiesAloneRequireReviewAndCannotReplaceAReturningFile() async throws {
        let dir = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let local = dir.appendingPathComponent("local.json")
        let cloud = dir.appendingPathComponent("MortalLoom.json")
        let numbered = dir.appendingPathComponent("MortalLoom 8.json")
        let bytes = try SharedStoreDocument.encoded(existingData())
        try bytes.write(to: numbered)
        try bytes.write(to: dir.appendingPathComponent("MortalLoom test.json"))
        let store = DataStore(fixtureURLs: (local, cloud))
        guard case .needsRecovery = await store.ensureLoaded() else {
            return XCTFail("Must not start fresh or pick a numbered copy automatically")
        }
        let reason = await store.currentRecoveryReason()
        XCTAssertEqual(reason, .missingCloudFile)
        let copies = await store.listSyncRecoveryCopies()
        XCTAssertEqual(copies.map(\.id), [numbered])
        let exported = await store.exportSyncRecoveryCopy(numbered)
        XCTAssertEqual(exported, bytes)
        XCTAssertFalse(FileManager.default.fileExists(atPath: cloud.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: local.path))
        let returning = try SharedStoreDocument.encoded(existingData())
        try returning.write(to: cloud)
        let restored = await store.recoverFromBackup(bytes)
        XCTAssertFalse(restored)
        XCTAssertEqual(try Data(contentsOf: cloud), returning)
        guard case .ready = await store.ensureLoaded(retry: true) else { return XCTFail("Expected ready") }
    }

    func testExplicitRecreationOnlyCreatesAnAbsentFileFromTheTrustedDeviceCopy() async throws {
        let dir = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let local = dir.appendingPathComponent("local.json")
        let cloud = dir.appendingPathComponent("cloud.json")
        let bytes = try SharedStoreDocument.encoded(existingData())
        try bytes.write(to: local)
        try history(for: cloud).rememberCloud(bytes)
        let store = DataStore(fixtureURLs: (local, cloud))
        guard case .usingLocal(.missingFile) = await store.ensureLoaded() else { return XCTFail("Expected local") }
        let returning = try SharedStoreDocument.encoded(existingData())
        try returning.write(to: cloud)
        let refused = await store.recreateMissingCloudFile()
        XCTAssertFalse(refused)
        XCTAssertEqual(try Data(contentsOf: cloud), returning)
        try FileManager.default.removeItem(at: cloud)
        let created = await store.recreateMissingCloudFile()
        XCTAssertTrue(created)
        XCTAssertEqual(try Data(contentsOf: cloud), bytes)
        let changed = await store.reloadIfNeeded()
        XCTAssertTrue(changed)
        guard case .ready = await store.ensureLoaded() else { return XCTFail("Expected ready") }
    }

    func testPendingFirstUploadRequiresReviewWhenNewerCloudHasNoCommonAncestor() async throws {
        let dir = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let local = dir.appendingPathComponent("local.json")
        let cloud = dir.appendingPathComponent("cloud.json")
        var draft = existingData()
        let pending = try SharedStoreDocument.encoded(draft)
        try pending.write(to: local)
        try history(for: cloud).markPendingLocal(pending)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 100)],
                                              ofItemAtPath: local.path)
        draft.goals[0].title = "Newer cloud goal"
        let remote = try SharedStoreDocument.encoded(draft)
        try remote.write(to: cloud)

        let store = DataStore(fixtureURLs: (local, cloud))
        guard case .needsRecovery = await store.ensureLoaded() else { return XCTFail("Expected review") }
        let reason = await store.currentRecoveryReason()
        XCTAssertEqual(reason, .divergentEdits)
        XCTAssertEqual(try Data(contentsOf: local), pending)
        XCTAssertEqual(try Data(contentsOf: cloud), remote)
    }

    func testDuplicateGoalAndMilestoneIDsCannotReplaceReadableStore() async throws {
        let dir = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let local = dir.appendingPathComponent("local.json")
        let bytes = try SharedStoreDocument.encoded(existingData())
        try bytes.write(to: local)
        let store = DataStore(fixtureURLs: (local, nil))
        let goal = Goal(title: "Repeated")
        let milestone = GoalMilestone(title: "Repeated milestone")
        for goals in [[goal, goal], [Goal(title: "One", milestones: [milestone, milestone])]] {
            var invalid = AppData.empty
            invalid.goals = goals
            let encoded = try SharedStoreDocument.encoded(invalid)
            XCTAssertThrowsError(try JSONDecoder().decode(AppData.self, from: encoded))
            let imported = await store.importData(from: encoded)
            let saved = await store.save(invalid)
            XCTAssertFalse(imported)
            XCTAssertFalse(saved)
            XCTAssertEqual(try Data(contentsOf: local), bytes)
        }
    }

    func testContractionDetectsErasedGenomeActionStatesWithProfileIntact() {
        var previous = AppData.empty
        previous.profile.birthDate = "1990-05-01"
        for index in 0..<15 {
            let key = GenomeActionState.key(rsid: "rs123", actionId: "action-\(index)")
            previous.genomeActionStates[key] = GenomeActionState(key: key)
        }

        var incoming = previous
        let removedKey = GenomeActionState.key(rsid: "rs123", actionId: "action-0")
        incoming.genomeActionStates.removeValue(forKey: removedKey)
        XCTAssertFalse(SharedStoreDocument.suspiciousContraction(previous: previous, incoming: incoming))

        incoming.genomeActionStates.removeAll()
        XCTAssertTrue(SharedStoreDocument.suspiciousContraction(previous: previous, incoming: incoming))
    }

    func testGenomeNotesOrActionStatesAloneAreRecoverable() async throws {
        var notes = AppData.empty
        notes.genomeVisitNotes = [VisitNote(findingKey: "sample", body: "Bring notes")]
        var actions = AppData.empty
        actions.genomeActionStates["sample"] = GenomeActionState(key: "sample")
        for backup in [notes, actions] {
            let dir = try makeDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let local = dir.appendingPathComponent("local.json")
            try Data("broken".utf8).write(to: local)
            let store = DataStore(fixtureURLs: (local, nil))
            guard case .needsRecovery = await store.ensureLoaded() else { return XCTFail("Expected recovery") }
            let recovered = await store.recoverFromBackup(try SharedStoreDocument.encoded(backup))
            XCTAssertTrue(recovered)
            let data = await store.getData()
            XCTAssertEqual(data.genomeVisitNotes, backup.genomeVisitNotes)
            XCTAssertEqual(data.genomeActionStates, backup.genomeActionStates)
        }
    }

    func testLegacyLocalDivergenceIsArchivedEvenWhenCloudIsNewer() async throws {
        let dir = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let local = dir.appendingPathComponent("local.json")
        let cloud = dir.appendingPathComponent("cloud.json")
        let draft = existingData()
        var remote = draft
        remote.goals[0].title = "A different revision"
        let original = try JSONEncoder().encode(draft)
        try original.write(to: local)
        try JSONEncoder().encode(remote).write(to: cloud)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 100)],
                                              ofItemAtPath: local.path)
        let store = DataStore(fixtureURLs: (local, cloud))
        guard case .ready(let data) = await store.ensureLoaded() else { return XCTFail("Expected cloud revision") }
        XCTAssertEqual(data.goals.first?.title, "A different revision")
        let copies = await store.listSyncRecoveryCopies()
        let earlier = try XCTUnwrap(copies.first { $0.label == "Earlier local copy" })
        let preserved = await store.exportSyncRecoveryCopy(earlier.id)
        XCTAssertEqual(preserved, original)
    }

    func testChangedMalformedCloudCannotBeOverwrittenBeforeWatcherRuns() async throws {
        let dir = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let local = dir.appendingPathComponent("local.json")
        let cloud = dir.appendingPathComponent("cloud.json")
        let good = try JSONEncoder().encode(existingData())
        try good.write(to: local)
        try good.write(to: cloud)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 100)],
                                              ofItemAtPath: local.path)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 200)],
                                              ofItemAtPath: cloud.path)
        let store = DataStore(fixtureURLs: (local, cloud))
        guard case .ready = await store.ensureLoaded() else { return XCTFail("Valid data should load") }

        let corrupt = try malformedGoalFile(existingData())
        try corrupt.write(to: cloud, options: .atomic)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 300)],
                                              ofItemAtPath: cloud.path)
        await store.upsertHealthMetric(HealthMetricEntry(date: "2026-11-26", steps: 80))
        guard case .needsRecovery = await store.ensureLoaded() else { return XCTFail("Expected write barrier") }
        XCTAssertEqual(try Data(contentsOf: cloud), corrupt)
        XCTAssertEqual(try Data(contentsOf: local), good)
        let inMemory = await store.getData()
        XCTAssertEqual(inMemory.goals.count, 1)
        XCTAssertTrue(inMemory.healthMetrics.isEmpty)
    }

    func testReadablePartialDownloadCannotBeSavedAndRetryUsesCurrentCloud() async throws {
        let dir = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let local = dir.appendingPathComponent("local.json")
        let cloud = dir.appendingPathComponent("cloud.json")
        let isCurrent = dir.appendingPathComponent("current")
        var partial = AppData.empty
        partial.healthMetrics = [HealthMetricEntry(date: "2026-11-25", steps: 100)]
        XCTAssertTrue(partial.hasUserData, "HealthKit alone made the broken snapshot look populated")
        let old = try JSONEncoder().encode(partial)
        try old.write(to: local)
        try old.write(to: cloud)
        let store = DataStore(fixtureURLs: (local, cloud), fixtureCloudStatus: {
            FileManager.default.fileExists(atPath: isCurrent.path) ? .current : .downloaded
        })

        let saved: Bool? = await store.mutate { data in
            data.healthMetrics.append(HealthMetricEntry(date: "2026-11-26", steps: 200))
            return (true, true)
        }
        XCTAssertNil(saved, "The stale download must not report a successful HealthKit write")
        XCTAssertEqual(try Data(contentsOf: local), old)
        XCTAssertEqual(try Data(contentsOf: cloud), old)

        var full = existingData()
        full.healthMetrics = partial.healthMetrics
        try JSONEncoder().encode(full).write(to: cloud, options: .atomic)
        try Data().write(to: isCurrent)
        guard case .ready(let restored) = await store.ensureLoaded(retry: true) else {
            return XCTFail("Full data should load once the download is current")
        }
        XCTAssertEqual(restored.goals.map(\.id), full.goals.map(\.id))
        await store.upsertHealthMetric(HealthMetricEntry(date: "2026-11-26", steps: 200))
        let persisted = try JSONDecoder().decode(AppData.self, from: Data(contentsOf: cloud))
        XCTAssertEqual(persisted.goals.map(\.id), full.goals.map(\.id))
        XCTAssertEqual(persisted.healthMetrics.count, 2)
    }

    func testHealthKitReappliesOnFullerCloudRevisionWithIdenticalTimestamp() async throws {
        let dir = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let local = dir.appendingPathComponent("local.json")
        let cloud = dir.appendingPathComponent("cloud.json")
        var partial = AppData.empty
        partial.healthMetrics = [HealthMetricEntry(date: "2026-11-25", steps: 10)]
        let old = try JSONEncoder().encode(partial)
        try old.write(to: local)
        try old.write(to: cloud)
        let stamp = Date(timeIntervalSince1970: 200)
        try FileManager.default.setAttributes([.modificationDate: stamp], ofItemAtPath: cloud.path)
        let store = DataStore(fixtureURLs: (local, cloud))
        guard case .ready(let current) = await store.ensureLoaded() else { return XCTFail("Expected readable store") }
        XCTAssertTrue(current.goals.isEmpty)

        var full = existingData()
        full.healthMetrics = partial.healthMetrics
        try JSONEncoder().encode(full).write(to: cloud, options: .atomic)
        try FileManager.default.setAttributes([.modificationDate: stamp], ofItemAtPath: cloud.path)
        let savedGoalCount: Int? = await store.mutate { data in
            data.healthMetrics.append(HealthMetricEntry(date: "2026-11-26", steps: 99))
            return (true, data.goals.count)
        }
        XCTAssertEqual(savedGoalCount, 1, "The mutation must run on the reconciled revision")
        for url in [local, cloud] {
            let result = try JSONDecoder().decode(AppData.self, from: Data(contentsOf: url))
            XCTAssertEqual(result.goals.map(\.id), full.goals.map(\.id))
            XCTAssertEqual(result.healthMetrics.map(\.date).sorted(), ["2026-11-25", "2026-11-26"])
        }
    }

    /// Two devices: separate local sandboxes, one iCloud file. The second
    /// keeps the old revision until it saves.
    private static func makeTwoDevices(in dir: URL, seeded value: AppData) async throws
        -> (cloud: URL, stale: DataStore, other: DataStore) {
        let cloud = dir.appendingPathComponent("cloud.json")
        try SharedStoreDocument.encoded(value).write(to: cloud)
        var stores: [DataStore] = []
        for name in ["phone", "tablet"] {
            let sandbox = dir.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: sandbox, withIntermediateDirectories: false)
            let store = DataStore(fixtureURLs: (sandbox.appendingPathComponent("local.json"), cloud))
            guard case .ready = await store.ensureLoaded() else { throw CocoaError(.fileReadUnknown) }
            stores.append(store)
        }
        return (cloud, stores[0], stores[1])
    }

#if os(iOS)
    @MainActor
    func testTwoDevicesImportingDifferentHealthValuesBothSaveAndTheLastImportWins() async throws {
        let day = "2026-12-27"
        var storedDay = existingData()
        storedDay.healthMetrics = [HealthMetricEntry(date: day, steps: 100)]
        let suite = "HealthKitTwoDevices-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let windowStart = try XCTUnwrap(DateFormatting.dateFromString(day))

        typealias Import = (metrics: [HealthMetricEntry], sleep: Double?)
        let cases: [(name: String, seed: AppData, first: Import, last: Import)] = [
            ("stored day", storedDay,
             ([HealthMetricEntry(date: day, steps: 850)], nil), ([HealthMetricEntry(date: day, steps: 900)], nil)),
            ("new day", existingData(),
             ([HealthMetricEntry(date: day, steps: 850)], nil), ([HealthMetricEntry(date: day, steps: 900)], nil)),
            ("average sleep", existingData(), ([], 6.4), ([], 6.9)),
        ]
        for item in cases {
            let dir = try makeDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let (cloud, stale, other) = try await Self.makeTwoDevices(in: dir, seeded: item.seed)
            let added = Goal(title: "Added on the other device")
            let addedSaved = await other.addGoal(added)
            XCTAssertTrue(addedSaved, item.name)

            func run(_ value: Import, into store: DataStore) async -> Bool? {
                await HealthKitSync.saveImport(value.metrics, avgSleep: value.sleep, weeklyMinutes: nil,
                                               windowStart: windowStart, store: store, defaults: defaults)
            }
            let first = await run(item.first, into: other)
            XCTAssertEqual(first, true, item.name)
            let last = await run(item.last, into: stale)
            XCTAssertEqual(last, true, item.name)
            _ = await other.reloadIfNeeded()

            let published = try JSONDecoder().decode(AppData.self, from: Data(contentsOf: cloud))
            let onStale = await stale.getData()
            let onOther = await other.getData()
            for result in [published, onStale, onOther] {
                XCTAssertEqual(result.goals.map(\.id), item.seed.goals.map(\.id) + [added.id], item.name)
                XCTAssertEqual(result.healthMetrics.map(\.steps), item.last.metrics.map(\.steps), item.name)
                if let sleep = item.last.sleep {
                    XCTAssertEqual(result.profile.lifestyle.sleepHoursPerNight, sleep, item.name)
                    XCTAssertEqual(result.profile.lifestyle.sleepHoursFromHealthKit, sleep, item.name)
                }
            }
            for store in [stale, other] {
                guard case .ready = await store.ensureLoaded() else { return XCTFail("\(item.name): locked") }
            }
        }
    }
#endif

    func testConflictingProfileFormOnAStaleDeviceReportsConflictWithoutRecovery() async throws {
        let dir = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (cloud, stale, other) = try await Self.makeTwoDevices(in: dir, seeded: existingData())
        let original = await stale.getData().profile
        var theirs = original
        theirs.birthDate = "1980-01-01"
        let theirResult = await other.saveProfile(theirs, replacing: original)
        XCTAssertEqual(theirResult, .saved)
        let published = try Data(contentsOf: cloud)

        var mine = original
        mine.birthDate = "1990-01-01"
        let result = await stale.saveProfile(mine, replacing: original)
        XCTAssertEqual(result, .conflict)
        XCTAssertEqual(try Data(contentsOf: cloud), published)
        guard case .ready(let data) = await stale.ensureLoaded() else { return XCTFail("Must not lock") }
        XCTAssertEqual(data.profile.birthDate, theirs.birthDate)
    }

    func testReplayableChangeStillBlocksOnSuspiciousCloudReduction() async throws {
        let dir = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let local = dir.appendingPathComponent("local.json")
        let cloud = dir.appendingPathComponent("cloud.json")
        var full = AppData.empty
        full.goals = [Goal(title: "One"), Goal(title: "Two"), Goal(title: "Three")]
        let base = try SharedStoreDocument.encoded(full)
        try base.write(to: cloud)
        let store = DataStore(fixtureURLs: (local, cloud))
        guard case .ready = await store.ensureLoaded() else { return XCTFail("Expected readable store") }
        let reduced = try SharedStoreDocument.encoded(AppData.empty)
        try reduced.write(to: cloud)

        let saved: Bool? = await store.mutate { data in
            _ = data.upsertHealthMetrics([HealthMetricEntry(date: "2026-12-27", steps: 900)])
            return (true, true)
        }
        XCTAssertNil(saved)
        let reason = await store.currentRecoveryReason()
        XCTAssertEqual(reason, .unexpectedReduction)
        XCTAssertEqual(try Data(contentsOf: cloud), reduced)
        XCTAssertEqual(try Data(contentsOf: local), base)
    }

    func testReplayableChangeStillBlocksWhenAnUnpublishedEditConflictsWithTheCloud() async throws {
        let dir = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let local = dir.appendingPathComponent("local.json")
        let cloud = dir.appendingPathComponent("cloud.json")
        var full = existingData()
        try SharedStoreDocument.encoded(full).write(to: cloud)
        let store = DataStore(fixtureURLs: (local, cloud), writeCloudData: { _, _ in
            throw CocoaError(.fileWriteUnknown)
        })
        guard case .ready = await store.ensureLoaded() else { return XCTFail("Expected readable store") }
        full.goals[0].title = "Edited here"
        let kept = await store.save(full)
        XCTAssertTrue(kept)
        let pending = try Data(contentsOf: local)
        full.goals[0].title = "Edited elsewhere"
        let remote = try SharedStoreDocument.encoded(full)
        try remote.write(to: cloud)

        let saved: Bool? = await store.mutate { data in
            _ = data.upsertHealthMetrics([HealthMetricEntry(date: "2026-12-27", steps: 900)])
            return (true, true)
        }
        XCTAssertNil(saved)
        let reason = await store.currentRecoveryReason()
        XCTAssertEqual(reason, .divergentEdits)
        XCTAssertEqual(try Data(contentsOf: cloud), remote)
        XCTAssertEqual(try Data(contentsOf: local), pending)
    }

    func testConflictAppearingAfterLoadBlocksBothWrites() async throws {
        let dir = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let local = dir.appendingPathComponent("local.json")
        let cloud = dir.appendingPathComponent("cloud.json")
        let conflict = dir.appendingPathComponent("conflict")
        let old = try JSONEncoder().encode(existingData())
        try old.write(to: local)
        try old.write(to: cloud)
        let store = DataStore(fixtureURLs: (local, cloud), fixtureCloudStatus: {
            FileManager.default.fileExists(atPath: conflict.path) ? .conflicted : .current
        }, fixtureConflictVersions: {
            [DataStore.ConflictVersion(url: conflict) { XCTFail("The conflict must stay unresolved") }]
        })
        guard case .ready = await store.ensureLoaded() else { return XCTFail("Expected readable store") }

        try SharedStoreDocument.encoded(AppData.empty).write(to: conflict)
        let saved: Bool? = await store.mutate { data in
            data.goals.removeAll()
            return (true, true)
        }
        XCTAssertNil(saved)
        XCTAssertEqual(try Data(contentsOf: local), old)
        XCTAssertEqual(try Data(contentsOf: cloud), old)
        guard case .needsRecovery = await store.ensureLoaded() else { return XCTFail("Conflict must surface") }
    }

    func testFreshAndLocalOnlyStoresRemainWritable() async throws {
        let dir = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let goal = Goal(title: "New store")
        for hasCloud in [false, true] {
            let local = dir.appendingPathComponent("local-\(hasCloud).json")
            let cloud = hasCloud ? dir.appendingPathComponent("cloud.json") : nil
            let store = DataStore(fixtureURLs: (local, cloud))
            guard case .ready(let data) = await store.ensureLoaded() else { return XCTFail("Fresh store blocked") }
            XCTAssertFalse(data.hasUserData)
            await store.addGoal(goal)
            let localData = try JSONDecoder().decode(AppData.self, from: Data(contentsOf: local))
            XCTAssertEqual(localData.goals.map(\.id), [goal.id])
            if let cloud { XCTAssertEqual(try Data(contentsOf: cloud), try Data(contentsOf: local)) }
        }
    }

    func testImportAndResetAreIntentionalReplacementsWithCloudBackup() async throws {
        let dir = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let local = dir.appendingPathComponent("local.json")
        let cloud = dir.appendingPathComponent("cloud.json")
        let old = try JSONEncoder().encode(existingData())
        try old.write(to: cloud)
        let store = DataStore(fixtureURLs: (local, cloud))
        guard case .ready = await store.ensureLoaded() else { return XCTFail("Expected readable store") }

        var imported = AppData.empty
        imported.goals = [Goal(title: "Imported goal")]
        let importedOK = await store.importData(from: try JSONEncoder().encode(imported))
        XCTAssertTrue(importedOK)
        let installed = try Data(contentsOf: cloud)
        XCTAssertEqual(try JSONDecoder().decode(AppData.self, from: installed).goals.map(\.id), imported.goals.map(\.id))
        let resetOK = await store.resetAllData()
        XCTAssertTrue(resetOK)
        XCTAssertFalse(try JSONDecoder().decode(AppData.self, from: Data(contentsOf: cloud)).hasUserData)
        let backups = await store.listBackups()
        let snapshots = try backups.map { try Data(contentsOf: $0) }
        XCTAssertTrue(snapshots.contains(old), "Import must preserve the old cloud bytes even without a local mirror")
        XCTAssertTrue(snapshots.contains(installed), "Reset must preserve the imported bytes")
    }

    func testNativeEditsKeepOpaquePortOSFieldsButDeletionRemovesTheWholeGoal() async throws {
        let dir = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let local = dir.appendingPathComponent("local.json")
        let cloud = dir.appendingPathComponent("cloud.json")
        var full = existingData()
        full.goals[0].milestones = [GoalMilestone(title: "Shared milestone")]
        let value = try JSONEncoder().encode(full)
        var raw = try XCTUnwrap(JSONSerialization.jsonObject(with: value) as? [String: Any])
        var goals = try XCTUnwrap(raw["goals"] as? [[String: Any]])
        var milestones = try XCTUnwrap(goals[0]["milestones"] as? [[String: Any]])
        milestones[0]["futureNotes"] = ["origin": "PortOS"]
        goals[0]["milestones"] = milestones
        goals[0]["timeBlockConfig"] = ["minutes": 45]
        goals[0]["id"] = full.goals[0].id.uuidString.lowercased()
        raw["goals"] = goals
        raw["unknownFutureSection"] = ["remember": true, "counter": UInt64.max]
        try JSONSerialization.data(withJSONObject: raw).write(to: cloud)
        let writer = DataStore(fixtureURLs: (local, cloud))
        guard case .ready(let initial) = await writer.ensureLoaded() else { return XCTFail("Expected valid snapshot") }
        var changed = initial.goals[0]
        changed.title = "Edited from the native app"
        changed.milestones[0].completed = true
        await writer.updateGoal(changed, replacing: initial.goals[0])
        let edited = try Data(contentsOf: cloud)
        let doc = try XCTUnwrap(JSONSerialization.jsonObject(with: edited) as? [String: Any])
        let editedGoal = try XCTUnwrap((doc["goals"] as? [[String: Any]])?.first)
        XCTAssertEqual(editedGoal["timeBlockConfig"] as? [String: Int], ["minutes": 45])
        XCTAssertEqual(editedGoal["id"] as? String, full.goals[0].id.uuidString.lowercased())
        let milestone = try XCTUnwrap((editedGoal["milestones"] as? [[String: Any]])?.first)
        XCTAssertEqual(milestone["futureNotes"] as? [String: String], ["origin": "PortOS"])
        let future = try XCTUnwrap(doc["unknownFutureSection"] as? [String: Any])
        XCTAssertEqual(future["remember"] as? Bool, true)
        XCTAssertEqual((future["counter"] as? NSNumber)?.uint64Value, UInt64.max)
        await writer.removeGoal(id: full.goals[0].id)
        let removed = try JSONDecoder().decode(AppData.self, from: Data(contentsOf: cloud))
        XCTAssertTrue(removed.goals.isEmpty)
        let reopened = DataStore(fixtureURLs: (local, cloud))
        guard case .ready(let afterReopen) = await reopened.ensureLoaded() else { return XCTFail("Legitimate delete must reopen") }
        XCTAssertTrue(afterReopen.goals.isEmpty)
    }

    func testSaveKeepsRawMetricRowsUnlessMetricsChange() async throws {
        let dir = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let local = dir.appendingPathComponent("local.json")
        let cloud = dir.appendingPathComponent("cloud.json")
        let value = try SharedStoreDocument.encoded(existingData())
        var raw = try XCTUnwrap(JSONSerialization.jsonObject(with: value) as? [String: Any])
        raw["healthMetrics"] = [
            ["id": UUID().uuidString, "date": "2026-11-25", "steps": 100, "futureSensor": ["source": "PortOS"]],
            ["id": UUID().uuidString, "date": "2026-11-25", "hrv": 42, "futureScore": 7]
        ]
        try JSONSerialization.data(withJSONObject: raw).write(to: cloud)
        let store = DataStore(fixtureURLs: (local, cloud))
        guard case .ready = await store.ensureLoaded() else { return XCTFail("Expected valid snapshot") }
        func storedRows() throws -> [[String: Any]] {
            let doc = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: cloud)) as? [String: Any])
            return try XCTUnwrap(doc["healthMetrics"] as? [[String: Any]])
        }

        let drinkSaved = await store.addAlcoholDrink(AlcoholDrink(name: "Beer", oz: 12, abv: 5, date: "2026-11-26"))
        XCTAssertTrue(drinkSaved)
        var rows = try storedRows()
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?["steps"] as? Int, 100)
        XCTAssertEqual(rows.first?["hrv"] as? Int, 42)
        XCTAssertEqual(rows.first?["futureSensor"] as? [String: String], ["source": "PortOS"])
        XCTAssertEqual(rows.first?["futureScore"] as? Int, 7)

        let metricSaved = await store.upsertHealthMetric(HealthMetricEntry(date: "2026-11-25", steps: 250))
        XCTAssertTrue(metricSaved)
        rows = try storedRows()
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?["steps"] as? Int, 250)
        XCTAssertEqual(rows.first?["futureScore"] as? Int, 7)
    }

    func testPartialCurrentCloudAfterRestartCannotReplaceLastGood() async throws {
        let dir = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let local = dir.appendingPathComponent("local.json")
        let cloud = dir.appendingPathComponent("cloud.json")
        var full = existingData()
        full.goals += [Goal(title: "Second"), Goal(title: "Third")]
        full.healthMetrics = [HealthMetricEntry(date: "2026-11-26", steps: 80)]
        let good = try JSONEncoder().encode(full)
        try good.write(to: cloud)
        let first = DataStore(fixtureURLs: (local, cloud))
        guard case .ready = await first.ensureLoaded() else { return XCTFail("Expected valid snapshot") }

        var partial = AppData.empty
        partial.healthMetrics = full.healthMetrics
        let reduced = try JSONEncoder().encode(partial)
        try reduced.write(to: cloud)
        let restarted = DataStore(fixtureURLs: (local, cloud))
        guard case .needsRecovery = await restarted.ensureLoaded() else { return XCTFail("Unexpected shrink must block") }
        let reason = await restarted.currentRecoveryReason()
        XCTAssertEqual(reason, .unexpectedReduction)
        let attempted = await restarted.save(partial)
        XCTAssertFalse(attempted)
        XCTAssertEqual(try Data(contentsOf: local), good)
        XCTAssertEqual(try Data(contentsOf: cloud), reduced)
        let restored = await restarted.recoverLastKnownGood(expecting: .lastVerified)
        XCTAssertTrue(restored)
        XCTAssertEqual(try Data(contentsOf: cloud), good)
    }

    func testConfirmedResetHasExactPreimageAndDoesNotReviveOldRows() async throws {
        let dir = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let cloud = dir.appendingPathComponent("cloud.json")
        let leftDir = dir.appendingPathComponent("left")
        let rightDir = dir.appendingPathComponent("right")
        for folder in [leftDir, rightDir] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        }
        let left = leftDir.appendingPathComponent("local.json")
        let right = rightDir.appendingPathComponent("local.json")
        var full = existingData()
        full.goals += [Goal(title: "Second"), Goal(title: "Third")]
        let good = try JSONEncoder().encode(full)
        try good.write(to: cloud)
        let one = DataStore(fixtureURLs: (left, cloud))
        let two = DataStore(fixtureURLs: (right, cloud))
        guard case .ready = await one.ensureLoaded(), case .ready = await two.ensureLoaded() else {
            return XCTFail("Both clients should have the same preimage")
        }
        let reset = await one.resetAllData()
        XCTAssertTrue(reset)
        let bytes = try Data(contentsOf: cloud)
        XCTAssertTrue(SharedStoreDocument.isExplicitReplacement(bytes, of: good))
        XCTAssertFalse(SharedStoreDocument.isExplicitReplacement(bytes, of: Data()))
        let reopened = DataStore(fixtureURLs: (right, cloud))
        guard case .ready(let afterReset) = await reopened.ensureLoaded() else { return XCTFail("Confirmed reset should converge") }
        XCTAssertFalse(afterReset.hasUserData)
        XCTAssertEqual(try Data(contentsOf: right), bytes)
    }

    private struct GenomeFixture {
        let dir: URL
        let local: URL
        let cloud: URL
        let localGenome: URL
        let cloudGenome: URL
        let store: DataStore
        let record = GenomeScanRecord(scannedAt: Date(timeIntervalSince1970: 0), apoeHaplotype: "e3/e4",
                                      apoeStatus: nil, categoryRisks: [:])
    }

    private func makeGenomeFixture() async throws -> GenomeFixture {
        let dir = try makeDirectory()
        let localDir = dir.appendingPathComponent("device")
        let cloudDir = dir.appendingPathComponent("container")
        for folder in [localDir, cloudDir] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        }
        let local = localDir.appendingPathComponent("local.json")
        let cloud = cloudDir.appendingPathComponent("cloud.json")
        var initial = existingData()
        initial.genomeVisitNotes = [VisitNote(findingKey: "rs123", body: "Keep my note")]
        try JSONEncoder().encode(initial).write(to: cloud)
        let fixture = GenomeFixture(dir: dir, local: local, cloud: cloud,
                                    localGenome: localDir.appendingPathComponent("genome-raw.txt"),
                                    cloudGenome: cloudDir.appendingPathComponent("genome-raw.txt"),
                                    store: DataStore(fixtureURLs: (local, cloud)))
        guard case .ready = await fixture.store.ensureLoaded() else { throw CocoaError(.fileReadCorruptFile) }
        await fixture.store.saveGenomeFile("raw genome", removalMarker: nil)
        let saved = await fixture.store.saveGenomeScanRecord(fixture.record, removalMarker: nil)
        XCTAssertTrue(saved)
        return fixture
    }

    private func assertNoGenomeFiles(_ f: GenomeFixture, file: StaticString = #filePath, line: UInt = #line) async {
        for url in [f.localGenome, f.cloudGenome] {
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path), url.path, file: file, line: line)
        }
        let content = await f.store.loadGenomeFile()
        XCTAssertNil(content, file: file, line: line)
    }

    func testClearGenomeDataErasesBothCopiesAndRefusesALateScan() async throws {
        let f = try await makeGenomeFixture()
        defer { try? FileManager.default.removeItem(at: f.dir) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.localGenome.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.cloudGenome.path))

        let result = await f.store.clearGenomeData()
        XCTAssertEqual(result, .removed)
        await assertNoGenomeFiles(f)
        let late = await f.store.saveGenomeScanRecord(f.record, removalMarker: nil)
        XCTAssertFalse(late)
        let published = try JSONDecoder().decode(AppData.self, from: Data(contentsOf: f.cloud))
        XCTAssertNil(published.genomeScanRecord)
        XCTAssertEqual(published.goals.map(\.title), ["Keep my history"])
        XCTAssertEqual(published.genomeVisitNotes.map(\.body), ["Keep my note"])

        // Importing again right away must not be mistaken for the old file.
        let marker = await f.store.getData().genomeDataRemovedAt
        await f.store.saveGenomeFile("second import", removalMarker: marker)
        let content = await f.store.loadGenomeFile()
        XCTAssertEqual(content, "second import")
    }

    func testGenomeScanStampFollowsImportsAndRemoval() async throws {
        let f = try await makeGenomeFixture()
        defer { try? FileManager.default.removeItem(at: f.dir) }
        let first = await f.store.genomeScanStamp(for: f.record.scannedAt)
        XCTAssertNotNil(first)
        let again = await f.store.genomeScanStamp(for: f.record.scannedAt)
        XCTAssertEqual(again, first)
        let other = await f.store.genomeScanStamp(for: Date(timeIntervalSince1970: 1))
        XCTAssertNil(other)

        await f.store.saveGenomeFile("second import", removalMarker: nil)
        let replaced = await f.store.genomeScanStamp(for: f.record.scannedAt)
        XCTAssertNotEqual(replaced, first)

        // Another device's file arriving does not go through this store.
        try Data("a later import from elsewhere".utf8).write(to: f.cloudGenome)
        let arrived = await f.store.genomeScanStamp(for: f.record.scannedAt)
        XCTAssertNotEqual(arrived, replaced)

        _ = await f.store.clearGenomeData()
        let removed = await f.store.genomeScanStamp(for: f.record.scannedAt)
        XCTAssertNil(removed)
    }

    func testResetErasesBothGenomeCopies() async throws {
        let f = try await makeGenomeFixture()
        defer { try? FileManager.default.removeItem(at: f.dir) }
        let reset = await f.store.resetAllData()
        XCTAssertTrue(reset)
        await assertNoGenomeFiles(f)
    }

    func testUndownloadedCloudGenomeCountsAsPresentAndIsStillDeleted() async throws {
        let f = try await makeGenomeFixture()
        defer { try? FileManager.default.removeItem(at: f.dir) }
        try FileManager.default.removeItem(at: f.localGenome)
        try FileManager.default.removeItem(at: f.cloudGenome)
        let placeholder = f.cloudGenome.deletingLastPathComponent().appendingPathComponent(".genome-raw.txt.icloud")
        try Data("placeholder".utf8).write(to: placeholder)
        let present = await f.store.hasGenomeFile()
        XCTAssertTrue(present)

        let result = await f.store.clearGenomeData()
        XCTAssertEqual(result, .removed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: placeholder.path))
        let remaining = await f.store.hasGenomeFile()
        XCTAssertFalse(remaining)
    }

    func testFailedCloudDeletionIsReportedIgnoredAndRetried() async throws {
        let f = try await makeGenomeFixture()
        defer {
            try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: f.cloudGenome.path)
            try? FileManager.default.removeItem(at: f.dir)
        }
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: f.cloudGenome.path)

        let result = await f.store.clearGenomeData()
        XCTAssertEqual(result, .fileRemains)
        let reset = await f.store.resetAllData()
        XCTAssertFalse(reset)
        let relaunched = DataStore(fixtureURLs: (f.local, f.cloud))
        let content = await relaunched.loadGenomeFile()
        XCTAssertNil(content, "A surviving file must not bring the scan back")

        try FileManager.default.setAttributes([.immutable: false], ofItemAtPath: f.cloudGenome.path)
        _ = await relaunched.ensureLoaded()
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.cloudGenome.path))
    }

    func testDeletionSyncedFromAnotherDeviceRemovesTheLocalCopy() async throws {
        let f = try await makeGenomeFixture()
        defer { try? FileManager.default.removeItem(at: f.dir) }
        let otherDir = f.dir.appendingPathComponent("other")
        try FileManager.default.createDirectory(at: otherDir, withIntermediateDirectories: false)
        let other = DataStore(fixtureURLs: (otherDir.appendingPathComponent("local.json"), f.cloud))
        let result = await other.clearGenomeData()
        XCTAssertEqual(result, .removed)
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.localGenome.path))

        let changed = await f.store.reloadIfNeeded()
        XCTAssertTrue(changed)
        await assertNoGenomeFiles(f)
    }

    func testSyncedDeletionRejectsFutureDatedImportAndLateCloudUpload() async throws {
        let f = try await makeGenomeFixture()
        defer { try? FileManager.default.removeItem(at: f.dir) }
        let offline = try Data(contentsOf: f.localGenome)
        let otherDir = f.dir.appendingPathComponent("other")
        try FileManager.default.createDirectory(at: otherDir, withIntermediateDirectories: false)
        let other = DataStore(fixtureURLs: (otherDir.appendingPathComponent("local.json"), f.cloud))
        let result = await other.clearGenomeData()
        XCTAssertEqual(result, .removed)

        try offline.write(to: f.cloudGenome)
        for url in [f.localGenome, f.cloudGenome] {
            try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(3600)],
                                                  ofItemAtPath: url.path)
        }
        let changed = await f.store.reloadIfNeeded()
        XCTAssertTrue(changed)
        await assertNoGenomeFiles(f)
        let record = await f.store.getData().genomeScanRecord
        XCTAssertNil(record)
    }

    func testReimportSurvivesOldDatesAndFailedStaleCopyDeletion() async throws {
        let f = try await makeGenomeFixture()
        defer { try? FileManager.default.removeItem(at: f.dir) }
        let stale = try Data(contentsOf: f.localGenome)
        let result = await f.store.clearGenomeData()
        XCTAssertEqual(result, .removed)
        let marker = await f.store.getData().genomeDataRemovedAt
        let raw = "# build 37\nrs123\t1\t42\tAA\n"
        let saved = await f.store.saveGenomeFile(raw, removalMarker: marker)
        XCTAssertEqual(saved, .saved)
        for url in [f.localGenome, f.cloudGenome] {
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1)],
                                                  ofItemAtPath: url.path)
        }
        let relaunched = DataStore(fixtureURLs: (f.local, f.cloud))
        let content = await relaunched.loadGenomeFile()
        XCTAssertEqual(content, raw)
        for url in [f.localGenome, f.cloudGenome] {
            XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        }

        // A failed deletion of a stale, apparently newer copy must not mask
        // the valid reimport or return stale DNA.
        try stale.write(to: f.localGenome)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(60)],
                                              ofItemAtPath: f.localGenome.path)
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: f.localGenome.path)
        defer { try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: f.localGenome.path) }
        let current = await relaunched.loadGenomeFile()
        XCTAssertEqual(current, raw)
    }

    func testTaggedCopiesCannotAdvanceTheDeletionClock() async throws {
        let f = try await makeGenomeFixture()
        defer { try? FileManager.default.removeItem(at: f.dir) }
        let future = Date().addingTimeInterval(86400)
        for url in [f.localGenome, f.cloudGenome] {
            try FileManager.default.setAttributes([.modificationDate: future], ofItemAtPath: url.path)
        }
        let cleared = await f.store.clearGenomeData()
        XCTAssertEqual(cleared, .removed)
        let marker = await f.store.getData().genomeDataRemovedAt
        XCTAssertLessThan(try XCTUnwrap(marker), Int(future.timeIntervalSince1970 * 1000))
        await assertNoGenomeFiles(f)
    }

    func testLegacyGenomeStillUsesModificationDate() async throws {
        let f = try await makeGenomeFixture()
        defer { try? FileManager.default.removeItem(at: f.dir) }
        let result = await f.store.clearGenomeData()
        XCTAssertEqual(result, .removed)
        try Data("old".utf8).write(to: f.localGenome)
        try Data("new".utf8).write(to: f.cloudGenome)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1)],
                                              ofItemAtPath: f.localGenome.path)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(60)],
                                              ofItemAtPath: f.cloudGenome.path)
        let content = await f.store.loadGenomeFile()
        XCTAssertEqual(content, "new")
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.localGenome.path))
    }

    func testRemoveAndResetDeleteNumberedGenomesAndPlaceholdersOnly() async throws {
        for reset in [false, true] {
            let f = try await makeGenomeFixture()
            defer { try? FileManager.default.removeItem(at: f.dir) }
            let folders = [f.localGenome, f.cloudGenome].map { $0.deletingLastPathComponent() }
            let conflicts = folders.flatMap { folder in
                ["genome-raw 2.txt", ".genome-raw 12.txt.icloud"].map { folder.appendingPathComponent($0) }
            }
            let unrelated = folders.flatMap { folder in
                ["genome-raw notes.txt", "genome-raw 2.csv", "other 2.txt"].map { folder.appendingPathComponent($0) }
            }
            for url in conflicts { try Data().write(to: url) }
            for url in unrelated { try Data("fixture".utf8).write(to: url) }
            for url in [f.localGenome, f.cloudGenome] { try FileManager.default.removeItem(at: url) }
            let visible = await f.store.hasGenomeFile()
            XCTAssertTrue(visible)
            if reset {
                let success = await f.store.resetAllData()
                XCTAssertTrue(success)
            } else {
                let result = await f.store.clearGenomeData()
                XCTAssertEqual(result, .removed)
            }
            for url in conflicts { XCTAssertFalse(FileManager.default.fileExists(atPath: url.path)) }
            for url in unrelated { XCTAssertEqual(try Data(contentsOf: url), Data("fixture".utf8)) }
            let remaining = await f.store.hasGenomeFile()
            XCTAssertFalse(remaining)
        }
    }

    func testCloudConflictDeletionStaysVisibleWhileContainerIsUnavailable() async throws {
        let f = try await makeGenomeFixture()
        defer { try? FileManager.default.removeItem(at: f.dir) }
        let container = f.cloud.deletingLastPathComponent()
        let offline = f.dir.appendingPathComponent("offline")
        let conflict = container.appendingPathComponent("genome-raw 2.txt")
        try FileManager.default.copyItem(at: f.cloudGenome, to: conflict)
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: conflict.path)
        defer {
            try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: conflict.path)
            try? FileManager.default.setAttributes([.immutable: false],
                                                  ofItemAtPath: offline.appendingPathComponent(conflict.lastPathComponent).path)
        }
        let result = await f.store.clearGenomeData()
        XCTAssertEqual(result, .fileRemains)
        await assertNoGenomeFiles(f)
        try FileManager.default.moveItem(at: container, to: offline)
        let retryVisible = await f.store.hasGenomeFile()
        XCTAssertTrue(retryVisible)
        try FileManager.default.moveItem(at: offline, to: container)
        try FileManager.default.setAttributes([.immutable: false], ofItemAtPath: conflict.path)
        _ = await f.store.reloadIfNeeded()
        XCTAssertFalse(FileManager.default.fileExists(atPath: conflict.path))
        let remaining = await f.store.hasGenomeFile()
        XCTAssertFalse(remaining)
    }

    func testChangedOwnerBlocksGenomeAccessAfterLoad() async throws {
        let f = try await makeGenomeFixture()
        defer { try? FileManager.default.removeItem(at: f.dir) }
        let original = try Data(contentsOf: f.localGenome)
        let owner = f.local.deletingLastPathComponent().appendingPathComponent(StoreSyncHistory.ownerFilename)
        try Data("different-account".utf8).write(to: owner)
        let read = await f.store.loadGenomeFile()
        let saved = await f.store.saveGenomeFile("new", removalMarker: nil)
        XCTAssertNil(read)
        XCTAssertEqual(saved, .failed)
        for url in [f.localGenome, f.cloudGenome] {
            XCTAssertEqual(try Data(contentsOf: url), original)
        }
    }

    func testMergeDropsAScanThatHasNotSeenTheDeletion() throws {
        var scanned = AppData.empty
        scanned.genomeScanRecord = GenomeScanRecord(scannedAt: Date(timeIntervalSince1970: 0),
                                                    apoeHaplotype: "e3/e4", apoeStatus: nil, categoryRisks: [:])
        var deleted = AppData.empty
        deleted.genomeDataRemovedAt = 2
        var bogus = scanned
        bogus.genomeDataRemovedAt = Int.max
        let guarded = try SharedStoreDocument.merge(base: SharedStoreDocument.encoded(AppData.empty),
                                                    local: SharedStoreDocument.encoded(bogus),
                                                    cloud: SharedStoreDocument.encoded(deleted))
        XCTAssertNil(try JSONDecoder().decode(AppData.self, from: guarded).genomeScanRecord)

        // Both against a base with no scan, and one with an earlier scan.
        for base in [AppData.empty, scanned] {
            for (local, cloud) in [(scanned, deleted), (deleted, scanned)] {
                let bytes = try SharedStoreDocument.merge(base: SharedStoreDocument.encoded(base),
                                                          local: SharedStoreDocument.encoded(local),
                                                          cloud: SharedStoreDocument.encoded(cloud))
                let merged = try JSONDecoder().decode(AppData.self, from: bytes)
                XCTAssertNil(merged.genomeScanRecord)
                XCTAssertEqual(merged.genomeDataRemovedAt, 2)
            }
        }
    }

    func testMergeKeepsTheLaterOfTwoScansWithoutAConflict() throws {
        func data(at time: TimeInterval, revision: Int? = nil) -> AppData {
            var data = AppData.empty
            data.genomeScanRecord = GenomeScanRecord(scannedAt: Date(timeIntervalSince1970: time),
                                                     apoeHaplotype: nil, apoeStatus: nil,
                                                     categoryRisks: [:], rulesRevision: revision)
            return data
        }
        let base = data(at: 0), earlier = data(at: 10), later = data(at: 20)
        let recounted = data(at: 20, revision: 1)
        for (winner, local, cloud) in [(later, earlier, later), (later, later, earlier),
                                       (recounted, recounted, later), (recounted, later, recounted)] {
            let bytes = try SharedStoreDocument.merge(base: SharedStoreDocument.encoded(base),
                                                      local: SharedStoreDocument.encoded(local),
                                                      cloud: SharedStoreDocument.encoded(cloud))
            let merged = try JSONDecoder().decode(AppData.self, from: bytes)
            XCTAssertEqual(merged.genomeScanRecord?.scannedAt, winner.genomeScanRecord?.scannedAt)
            XCTAssertEqual(merged.genomeScanRecord?.rulesRevision, winner.genomeScanRecord?.rulesRevision)
        }
    }

    func testRecountDoesNotReplaceAScanSavedSinceItStarted() async throws {
        let f = try await makeGenomeFixture()
        defer { try? FileManager.default.removeItem(at: f.dir) }
        func record(at time: TimeInterval, revision: Int? = nil) -> GenomeScanRecord {
            GenomeScanRecord(scannedAt: Date(timeIntervalSince1970: time), apoeHaplotype: nil,
                             apoeStatus: nil, categoryRisks: [:], rulesRevision: revision)
        }
        let marker = await f.store.getData().genomeDataRemovedAt
        _ = await f.store.saveGenomeScanRecord(record(at: 20), removalMarker: marker)
        let saved = await f.store.saveGenomeScanRecord(record(at: 30), removalMarker: marker,
                                                       replacing: record(at: 10))
        XCTAssertFalse(saved)
        _ = await f.store.saveGenomeScanRecord(record(at: 20, revision: 1), removalMarker: marker)
        let recountedTwice = await f.store.saveGenomeScanRecord(record(at: 20), removalMarker: marker,
                                                                replacing: record(at: 20))
        XCTAssertFalse(recountedTwice)
        let current = await f.store.getData().genomeScanRecord
        XCTAssertEqual(current?.scannedAt, record(at: 20).scannedAt)
    }

    func testRescanWithUnchangedResultsDoesNotRewriteTheDataFile() async throws {
        let f = try await makeGenomeFixture()
        defer { try? FileManager.default.removeItem(at: f.dir) }
        func record(at time: TimeInterval, haplotype: String? = "e3/e4",
                    revision: Int? = nil) -> GenomeScanRecord {
            GenomeScanRecord(scannedAt: Date(timeIntervalSince1970: time), apoeHaplotype: haplotype,
                             apoeStatus: nil, categoryRisks: [:], rulesRevision: revision)
        }
        let marker = await f.store.getData().genomeDataRemovedAt
        _ = await f.store.saveGenomeScanRecord(record(at: 20), removalMarker: marker)
        let before = try Data(contentsOf: f.cloud)

        let skipped = await f.store.saveGenomeScanRecord(record(at: 30), removalMarker: marker,
                                                         onlyIfResultsChanged: true)
        XCTAssertTrue(skipped)
        XCTAssertEqual(try Data(contentsOf: f.cloud), before)

        _ = await f.store.saveGenomeScanRecord(record(at: 35, revision: 1), removalMarker: marker,
                                               onlyIfResultsChanged: true)
        let recounted = await f.store.getData().genomeScanRecord
        XCTAssertEqual(recounted?.rulesRevision, 1)
        XCTAssertEqual(recounted?.scannedAt, Date(timeIntervalSince1970: 20))

        _ = await f.store.saveGenomeScanRecord(record(at: 40, haplotype: "e3/e3"), removalMarker: marker,
                                               onlyIfResultsChanged: true)
        let changed = await f.store.getData().genomeScanRecord
        XCTAssertEqual(changed?.scannedAt, Date(timeIntervalSince1970: 40))

        // A new genome file is re-recorded even when its findings match.
        await f.store.saveGenomeFile("new import", removalMarker: marker)
        _ = await f.store.saveGenomeScanRecord(record(at: 50, haplotype: "e3/e3"), removalMarker: marker,
                                               onlyIfResultsChanged: true)
        let reimported = await f.store.getData().genomeScanRecord
        XCTAssertEqual(reimported?.scannedAt, Date(timeIntervalSince1970: 50))
    }

    func testImportingAnOlderExportKeepsTheDeletion() async throws {
        let f = try await makeGenomeFixture()
        defer { try? FileManager.default.removeItem(at: f.dir) }
        let older = try Data(contentsOf: f.cloud)
        let cleared = await f.store.clearGenomeData()
        XCTAssertEqual(cleared, .removed)
        let marker = await f.store.getData().genomeDataRemovedAt
        let imported = await f.store.importData(from: older)
        XCTAssertTrue(imported)
        let after = await f.store.getData()
        XCTAssertEqual(after.genomeDataRemovedAt, marker)
        XCTAssertNil(after.genomeScanRecord, "The export's scan came from the deleted file")

        var bogus = try JSONDecoder().decode(AppData.self, from: older)
        bogus.genomeDataRemovedAt = Int.max
        let importedBogus = await f.store.importData(from: try JSONEncoder().encode(bogus))
        XCTAssertTrue(importedBogus)
        let final = await f.store.getData()
        XCTAssertEqual(final.genomeDataRemovedAt, marker)
        XCTAssertNil(final.genomeScanRecord)
    }

    func testExplicitReplacementKeepsNewestGenomeDeletionFromLocalHistoryOrCloud() async throws {
        for (onDevice, verified, remote) in [(30, 20, 10), (10, 30, 20), (10, 20, 30)] {
            let dir = try makeDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let local = dir.appendingPathComponent("local.json")
            let cloud = dir.appendingPathComponent("cloud.json")
            let raw = dir.appendingPathComponent("genome-raw.txt")
            let history = history(for: cloud)
            var backup = existingData()
            backup.genomeScanRecord = GenomeScanRecord(scannedAt: .distantPast, apoeHaplotype: "e3/e4",
                                                       apoeStatus: nil, categoryRisks: [:])
            let old = try SharedStoreDocument.encoded(backup)
            var full = existingData()
            full.goals += (1...12).map { Goal(title: "Extra \($0)") }
            full.genomeDataRemovedAt = verified
            try history.rememberCloud(SharedStoreDocument.encoded(full))
            full.genomeDataRemovedAt = onDevice
            // An invalid goal doesn't make the deletion marker unreadable.
            let damaged = try malformedGoalFile(full)
            try damaged.write(to: local)
            full.genomeDataRemovedAt = remote
            let current = try SharedStoreDocument.encoded(full)
            try current.write(to: cloud)
            try Data("# MortalLoom genomeDataRemovedAt=0\nstale".utf8).write(to: raw)
            let store = DataStore(fixtureURLs: (local, cloud))
            guard case .needsRecovery = await store.ensureLoaded() else { return XCTFail("Expected recovery") }
            let recovered = await store.recoverFromBackup(old)
            XCTAssertTrue(recovered)
            let bytes = try Data(contentsOf: cloud)
            XCTAssertTrue(SharedStoreDocument.isExplicitReplacement(bytes, of: current))
            XCTAssertEqual(try Data(contentsOf: local), bytes)
            XCTAssertEqual(history.lastVerified(), bytes)
            guard case .ready(let value) = await store.ensureLoaded() else { return XCTFail("Expected restored data") }
            XCTAssertEqual(value.goals.map(\.id), backup.goals.map(\.id))
            XCTAssertEqual(value.genomeDataRemovedAt, 30)
            XCTAssertNil(value.genomeScanRecord)
            XCTAssertFalse(FileManager.default.fileExists(atPath: raw.path))
            let copies = await store.listSyncRecoveryCopies()
            let originals = try copies.filter { $0.label.hasSuffix("before restore") }.map { try Data(contentsOf: $0.id) }
            XCTAssertEqual(Set(originals), [damaged, current])
        }
    }

    func testLocalOnlyRecoveryHonorsDeletionAndAllowsASubsequentImport() async throws {
        let dir = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let local = dir.appendingPathComponent("local.json")
        var deleted = existingData()
        deleted.genomeDataRemovedAt = 42
        try malformedGoalFile(deleted).write(to: local)
        var backup = existingData()
        backup.genomeScanRecord = GenomeScanRecord(scannedAt: .distantPast, apoeHaplotype: "e3/e4",
                                                   apoeStatus: nil, categoryRisks: [:])
        let store = DataStore(fixtureURLs: (local, nil))
        guard case .needsRecovery = await store.ensureLoaded() else { return XCTFail("Expected recovery") }
        var onlyScan = AppData.empty
        onlyScan.genomeScanRecord = backup.genomeScanRecord
        let emptyReplacement = await store.recoverFromBackup(try SharedStoreDocument.encoded(onlyScan))
        XCTAssertFalse(emptyReplacement, "A removed scan alone cannot authorize erasing the rest of the store")
        let restored = await store.recoverFromBackup(try SharedStoreDocument.encoded(backup))
        XCTAssertTrue(restored)
        let relaunched = DataStore(fixtureURLs: (local, nil))
        guard case .ready(let value) = await relaunched.ensureLoaded() else { return XCTFail("Expected local copy") }
        XCTAssertEqual(value.genomeDataRemovedAt, 42)
        XCTAssertNil(value.genomeScanRecord)
        let imported = await relaunched.saveGenomeFile("new import", removalMarker: 42)
        XCTAssertEqual(imported, .saved)
        let content = await relaunched.loadGenomeFile()
        XCTAssertEqual(content, "new import")
    }

    func testChoosingCurrentCloudQueuesTheLocalGenomeDeletionWithoutRevivingAnEarlierScan() async throws {
        let f = try await makeGenomeFixture()
        defer { try? FileManager.default.removeItem(at: f.dir) }
        var older = await f.store.getData()
        older.goals = []
        let stale = try SharedStoreDocument.encoded(older)
        let raw = try Data(contentsOf: f.localGenome)
        let cleared = await f.store.clearGenomeData()
        XCTAssertEqual(cleared, .removed)
        var deleted = await f.store.getData()
        deleted.goals += [Goal(title: "Second"), Goal(title: "Third")]
        let saved = await f.store.save(deleted)
        XCTAssertTrue(saved)
        let marker = try XCTUnwrap(deleted.genomeDataRemovedAt)
        try stale.write(to: f.cloud)
        try raw.write(to: f.localGenome)
        let reviewing = DataStore(fixtureURLs: (f.local, f.cloud))
        guard case .needsRecovery = await reviewing.ensureLoaded() else { return XCTFail("Expected review") }
        let offered = await reviewing.canAcceptCurrentCloudForRecovery()
        XCTAssertTrue(offered)
        let accepted = await reviewing.acceptCurrentCloudForRecovery()
        XCTAssertTrue(accepted)
        XCTAssertEqual(try Data(contentsOf: f.cloud), stale, "Acceptance leaves the reviewed cloud revision intact")
        let pending = await reviewing.documentSyncStatus()
        XCTAssertEqual(pending, .pendingUpload)
        let reopened = DataStore(fixtureURLs: (f.local, f.cloud))
        guard case .ready(let chosen) = await reopened.ensureLoaded() else { return XCTFail("Expected chosen copy") }
        XCTAssertTrue(chosen.goals.isEmpty)
        XCTAssertEqual(chosen.genomeDataRemovedAt, marker)
        XCTAssertNil(chosen.genomeScanRecord)
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.localGenome.path))
        _ = await reopened.reloadIfNeeded()
        let synced = try JSONDecoder().decode(AppData.self, from: Data(contentsOf: f.cloud))
        XCTAssertEqual(synced.genomeDataRemovedAt, marker)
        XCTAssertNil(synced.genomeScanRecord)
    }

    func testNumberedCloudRecoveryDoesNotUndoAGenomeDeletion() async throws {
        let dir = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let local = dir.appendingPathComponent("local.json")
        let cloud = dir.appendingPathComponent("MortalLoom.json")
        let numbered = dir.appendingPathComponent("MortalLoom 8.json")
        var original = existingData()
        original.genomeScanRecord = GenomeScanRecord(scannedAt: .distantPast, apoeHaplotype: "e3/e4",
                                                     apoeStatus: nil, categoryRisks: [:])
        let stale = try SharedStoreDocument.encoded(original)
        try stale.write(to: numbered)
        original.genomeScanRecord = nil
        original.genomeDataRemovedAt = 11
        let deleted = try SharedStoreDocument.encoded(original)
        try history(for: cloud).rememberCloud(deleted)
        try deleted.write(to: local)
        let store = DataStore(fixtureURLs: (local, cloud))
        guard case .usingLocal(.missingFile) = await store.ensureLoaded() else { return XCTFail("Expected local copy") }
        guard let review = await store.reviewNumberedCopy(numbered) else { return XCTFail("Expected preview") }
        let chosen = await store.useNumberedCopy(review)
        XCTAssertTrue(chosen)
        let result = try JSONDecoder().decode(AppData.self, from: Data(contentsOf: cloud))
        XCTAssertEqual(result.genomeDataRemovedAt, 11)
        XCTAssertNil(result.genomeScanRecord)
        XCTAssertEqual(try Data(contentsOf: numbered), stale, "The reviewed source is preserved verbatim")
    }

    func testGenomeImportReportsWhenNoCopyWasWritten() async throws {
        let dir = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        // A directory where the file belongs makes the write fail.
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("genome-raw.txt"),
                                                withIntermediateDirectories: false)
        let store = DataStore(fixtureURLs: (dir.appendingPathComponent("local.json"), nil))
        let written = await store.saveGenomeFile("raw genome", removalMarker: nil)
        XCTAssertEqual(written, .failed)
    }

    func testImportStartedBeforeAResetIsRefused() async throws {
        let f = try await makeGenomeFixture()
        defer { try? FileManager.default.removeItem(at: f.dir) }
        let reset = await f.store.resetAllData()
        XCTAssertTrue(reset)
        let written = await f.store.saveGenomeFile("queued import", removalMarker: nil)
        XCTAssertEqual(written, .superseded)
        await assertNoGenomeFiles(f)
    }

    func testDeletionSparesANewerCloudImport() async throws {
        let f = try await makeGenomeFixture()
        defer { try? FileManager.default.removeItem(at: f.dir) }
        let cleared = await f.store.clearGenomeData()
        XCTAssertEqual(cleared, .removed)
        // Another device imports after seeing the marker, before the delete.
        try Data("other device".utf8).write(to: f.cloudGenome)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(60)],
                                              ofItemAtPath: f.cloudGenome.path)
        let deleted = await f.store.deleteGenomeFile()
        XCTAssertTrue(deleted)
        let content = await f.store.loadGenomeFile()
        XCTAssertEqual(content, "other device")
    }

    func testDeletionMarkerStaysReadableAtItsLimit() async throws {
        let f = try await makeGenomeFixture()
        defer { try? FileManager.default.removeItem(at: f.dir) }
        let last = AppData.genomeRemovalMarkerLimit - 1
        var edited = await f.store.getData()
        edited.genomeDataRemovedAt = last
        let saved = await f.store.save(edited)
        XCTAssertTrue(saved)
        let cleared = await f.store.clearGenomeData()
        XCTAssertEqual(cleared, .removed)
        let published = try JSONDecoder().decode(AppData.self, from: Data(contentsOf: f.cloud))
        XCTAssertEqual(published.genomeDataRemovedAt, last)
    }

    func testRecoveryBlockedStoreKeepsGenomeFiles() async throws {
        let f = try await makeGenomeFixture()
        defer { try? FileManager.default.removeItem(at: f.dir) }
        let original = try Data(contentsOf: f.localGenome)
        try malformedGoalFile(existingData()).write(to: f.cloud)
        let blocked = DataStore(fixtureURLs: (f.local, f.cloud))
        let read = await blocked.loadGenomeFile()
        let saved = await blocked.saveGenomeFile("new", removalMarker: nil)
        XCTAssertNil(read)
        XCTAssertEqual(saved, .failed)
        let cleared = await blocked.clearGenomeData()
        let reset = await blocked.resetAllData()
        XCTAssertEqual(cleared, .refused)
        XCTAssertFalse(reset)
        for url in [f.localGenome, f.cloudGenome] {
            XCTAssertEqual(try Data(contentsOf: url), original)
        }
    }

    func testGoalEditsMergeAcrossWritersAndDoNotResurrectDeletes() async throws {
        let dir = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let local = dir.appendingPathComponent("local.json")
        let cloud = dir.appendingPathComponent("cloud.json")
        let initial = Goal(title: "Original")
        let toDelete = Goal(title: "Delete from PortOS")
        var full = AppData.empty
        full.goals = [initial, toDelete]
        try JSONEncoder().encode(full).write(to: cloud)
        let native = DataStore(fixtureURLs: (local, cloud))
        guard case .ready = await native.ensureLoaded() else { return XCTFail("Expected readable store") }

        var portOS = full
        portOS.goals[0].title = "Edited from PortOS"
        portOS.goals.removeLast()
        let added = Goal(title: "Added from PortOS")
        portOS.goals.append(added)
        try JSONEncoder().encode(portOS).write(to: cloud, options: .atomic)

        var nativeDraft = initial
        nativeDraft.notes = "Edited from the native form"
        let refreshed = expectation(forNotification: .dataDidSync, object: nil) { notification in
            (notification.object as? DataStore) === native
        }
        await native.updateGoal(nativeDraft, replacing: initial)
        await fulfillment(of: [refreshed], timeout: 2)
        let echoed = await native.reloadIfNeeded()
        XCTAssertFalse(echoed, "A watcher echo should not trigger a second refresh")
        let result = try JSONDecoder().decode(AppData.self, from: Data(contentsOf: cloud))
        let merged = try XCTUnwrap(result.goals.first { $0.id == initial.id })
        XCTAssertEqual(merged.title, "Edited from PortOS")
        XCTAssertEqual(merged.notes, "Edited from the native form")
        XCTAssertEqual(Set(result.goals.map(\.id)), [initial.id, added.id])

        // If a form remains open while the watcher advances the actor
        // baseline, the form's own baseline still protects concurrent edits.
        var newest = result
        newest.goals[0].checkIns = [GoalCheckIn(progressPct: 75, note: "A newer check-in")]
        try JSONEncoder().encode(newest).write(to: cloud, options: .atomic)
        _ = await native.reloadIfNeeded()
        var staleForm = merged
        staleForm.notes = "A later note"
        await native.updateGoal(staleForm, replacing: merged)
        let later = try JSONDecoder().decode(AppData.self, from: Data(contentsOf: cloud))
        let laterGoal = try XCTUnwrap(later.goals.first { $0.id == initial.id })
        XCTAssertEqual(laterGoal.checkIns.first?.note, "A newer check-in")
        XCTAssertEqual(laterGoal.notes, "A later note")
    }

    func testStaleHabitFormKeepsCompletionsSyncedFromAnotherDevice() async throws {
        let dir = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let local = dir.appendingPathComponent("local.json")
        let cloud = dir.appendingPathComponent("cloud.json")
        let snapshot = Habit(name: "Meditate", completions: [HabitCompletion(date: "2026-01-01")])
        var full = AppData.empty
        full.habits = [snapshot]
        try JSONEncoder().encode(full).write(to: cloud)
        let native = DataStore(fixtureURLs: (local, cloud))
        guard case .ready = await native.ensureLoaded() else { return XCTFail("Expected readable store") }

        // The edit sheet opened with `snapshot`; meanwhile another device logs today.
        var remote = full
        let remoteCompletion = HabitCompletion(date: "2026-01-02")
        remote.habits[0].completions.append(remoteCompletion)
        try JSONEncoder().encode(remote).write(to: cloud, options: .atomic)
        _ = await native.reloadIfNeeded()

        var renamed = snapshot
        renamed.name = "Meditate 10m"
        await native.updateHabit(renamed, replacing: snapshot)

        let result = try JSONDecoder().decode(AppData.self, from: Data(contentsOf: cloud))
        let habit = try XCTUnwrap(result.habits.first { $0.id == snapshot.id })
        XCTAssertEqual(habit.name, "Meditate 10m")
        XCTAssertEqual(Set(habit.completions.map(\.id)), Set(snapshot.completions.map(\.id) + [remoteCompletion.id]))
    }

    func testStaleHabitFormDoesNotResurrectRemotelyDeletedHabit() async throws {
        let dir = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let local = dir.appendingPathComponent("local.json")
        let cloud = dir.appendingPathComponent("cloud.json")
        let snapshot = Habit(name: "Meditate")
        let keeper = Habit(name: "Walk")
        var full = AppData.empty
        full.habits = [snapshot, keeper]
        try JSONEncoder().encode(full).write(to: cloud)
        let native = DataStore(fixtureURLs: (local, cloud))
        guard case .ready = await native.ensureLoaded() else { return XCTFail("Expected readable store") }

        var remote = full
        remote.habits.removeAll { $0.id == snapshot.id }
        try JSONEncoder().encode(remote).write(to: cloud, options: .atomic)
        _ = await native.reloadIfNeeded()

        var renamed = snapshot
        renamed.name = "Stale rename"
        await native.updateHabit(renamed, replacing: snapshot)

        let result = try JSONDecoder().decode(AppData.self, from: Data(contentsOf: cloud))
        XCTAssertEqual(result.habits.map(\.id), [keeper.id])
    }

    func testStaleBloodTestFormKeepsRemotelyAddedMarkers() async throws {
        let dir = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let local = dir.appendingPathComponent("local.json")
        let cloud = dir.appendingPathComponent("cloud.json")
        let snapshot = BloodTest(date: "2026-01-01", markers: ["ldl": 90])
        var full = AppData.empty
        full.bloodTests = [snapshot]
        try JSONEncoder().encode(full).write(to: cloud)
        let native = DataStore(fixtureURLs: (local, cloud))
        guard case .ready = await native.ensureLoaded() else { return XCTFail("Expected readable store") }

        var remote = full
        remote.bloodTests[0].markers["hdl"] = 55
        try JSONEncoder().encode(remote).write(to: cloud, options: .atomic)
        _ = await native.reloadIfNeeded()

        var edited = snapshot
        edited.markers["ldl"] = 85
        await native.updateBloodTest(edited, replacing: snapshot)

        let result = try JSONDecoder().decode(AppData.self, from: Data(contentsOf: cloud))
        let test = try XCTUnwrap(result.bloodTests.first)
        XCTAssertEqual(test.markers["ldl"], 85)
        XCTAssertEqual(test.markers["hdl"], 55)
    }

    func testCompetingSameFieldEditsKeepBothCopiesAndRequireRecovery() async throws {
        let dir = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let local = dir.appendingPathComponent("local.json")
        let cloud = dir.appendingPathComponent("cloud.json")
        let full = existingData()
        let base = try JSONEncoder().encode(full)
        try base.write(to: cloud)
        let native = DataStore(fixtureURLs: (local, cloud))
        guard case .ready = await native.ensureLoaded() else { return XCTFail("Expected readable store") }
        var portOS = full
        portOS.goals[0].title = "PortOS title"
        let remote = try JSONEncoder().encode(portOS)
        try remote.write(to: cloud)
        var draft = full
        draft.goals[0].title = "Native title"
        let saved = await native.save(draft)
        XCTAssertFalse(saved)
        XCTAssertEqual(try Data(contentsOf: cloud), remote)
        XCTAssertEqual(try Data(contentsOf: local), base)
        let reason = await native.currentRecoveryReason()
        XCTAssertEqual(reason, .divergentEdits)
        let reviewed = await native.canAcceptCurrentCloudForRecovery()
        XCTAssertTrue(reviewed)
        let accepted = await native.acceptCurrentCloudForRecovery()
        XCTAssertTrue(accepted)
        let ready = await native.getData()
        XCTAssertEqual(ready.goals.first?.title, "PortOS title")
        let history = dir.appendingPathComponent("MortalLoomSyncHistory")
        let scope = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: history, includingPropertiesForKeys: nil)
            .first { $0.lastPathComponent != "LocalCopyOwner" })
        let pending = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: scope, includingPropertiesForKeys: nil)
            .first { $0.lastPathComponent.hasPrefix("ConflictingEdit-") })
        let preserved = try JSONDecoder().decode(AppData.self, from: Data(contentsOf: pending))
        XCTAssertEqual(preserved.goals.first?.title, "Native title")
        let recoveryCopies = await native.listSyncRecoveryCopies()
        XCTAssertTrue(recoveryCopies.contains { $0.id == pending && $0.label == "Conflicting local edit" })
        let exported = await native.exportSyncRecoveryCopy(pending)
        XCTAssertEqual(exported, try Data(contentsOf: pending))
        let cannotExportOthers = await native.exportSyncRecoveryCopy(cloud)
        XCTAssertNil(cannotExportOthers)

        // An earlier listing is no authority to follow a replacement link.
        try FileManager.default.removeItem(at: pending)
        try FileManager.default.createSymbolicLink(at: pending, withDestinationURL: cloud)
        let redirected = await native.exportSyncRecoveryCopy(pending)
        XCTAssertNil(redirected)
    }

    func testMutationWrappersReportRefusedWritesWhileICloudIsDownloading() async throws {
        let dir = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let local = dir.appendingPathComponent("local.json")
        let cloud = dir.appendingPathComponent("cloud.json")
        let downloading = dir.appendingPathComponent("downloading")
        let old = try JSONEncoder().encode(existingData())
        try old.write(to: local)
        try old.write(to: cloud)
        let store = DataStore(fixtureURLs: (local, cloud), fixtureCloudStatus: {
            FileManager.default.fileExists(atPath: downloading.path) ? .notDownloaded : .current
        })
        guard case .ready = await store.ensureLoaded() else { return XCTFail("Expected readable store") }

        // The cloud copy is still downloading: the write is refused and the
        // wrapper must say so, so forms keep the user's input.
        try Data().write(to: downloading)
        let drink = AlcoholDrink(name: "Beer", oz: 12, abv: 5, count: 1, date: "2026-01-01")
        let refused = await store.addAlcoholDrink(drink)
        XCTAssertFalse(refused)
        XCTAssertEqual(try Data(contentsOf: cloud), old)
        let refusedGoalUpdate = await store.updateGoal(Goal(title: "Missing"), replacing: Goal(title: "Missing"))
        XCTAssertFalse(refusedGoalUpdate)

        try FileManager.default.removeItem(at: downloading)
        let committed = await store.addAlcoholDrink(drink)
        XCTAssertTrue(committed)
        let data = await store.getData()
        XCTAssertEqual(data.alcoholDrinks.map(\.id), [drink.id])
    }

    func testPurgeLocalBackupsAndRecoveryHistoryRemovesSnapshotsAndPreservesActiveSync() async throws {
        let dir = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let local = dir.appendingPathComponent("local.json")
        let cloud = dir.appendingPathComponent("cloud.json")
        let fm = FileManager.default

        let initial = existingData()
        let initialBytes = try SharedStoreDocument.encoded(initial)
        try initialBytes.write(to: cloud)
        let store = DataStore(fixtureURLs: (local, cloud))
        guard case .ready = await store.ensureLoaded() else { return XCTFail("Expected readable store") }

        // Save a second revision so PreviousVerifiedCloud.json is populated.
        let added = await store.addGoal(Goal(title: "Second goal"))
        XCTAssertTrue(added)

        // Create rolling backups in backups/.
        let backupURL = await store.backupCurrentFile(reason: "reset")
        XCTAssertNotNil(backupURL)

        // Create archived candidate snapshots across all preserved prefixes.
        let syncHist = history(for: cloud)
        for prefix in ["ConflictingEdit", "ArchivedCloudConflict", "ReviewedCloudCopy",
                       "UnpublishedLocalCopy", "LocalBeforeCloudAcceptance"] {
            try syncHist.preserveCandidate(initialBytes, as: prefix)
        }

        // Create a foreign account scope folder and a Recovery Backups folder.
        let historyRoot = dir.appendingPathComponent("MortalLoomSyncHistory", isDirectory: true)
        let foreignScope = historyRoot.appendingPathComponent("foreign-account-scope", isDirectory: true)
        try fm.createDirectory(at: foreignScope, withIntermediateDirectories: true)
        try initialBytes.write(to: foreignScope.appendingPathComponent("LastVerifiedCloud.json"))

        let recoveryDir = dir.appendingPathComponent("Recovery Backups", isDirectory: true)
        let recoveryFolder = recoveryDir.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: recoveryFolder, withIntermediateDirectories: true)
        try initialBytes.write(to: recoveryFolder.appendingPathComponent("Local.json"))

        let activeScopeDir = historyRoot.appendingPathComponent(syncHist.scope, isDirectory: true)
        XCTAssertTrue(fm.fileExists(atPath: activeScopeDir.appendingPathComponent("PreviousVerifiedCloud.json").path))

        let purged = await store.purgeLocalBackupsAndRecoveryHistory()
        XCTAssertTrue(purged)

        // Backups, Recovery Backups, foreign scope, and archived snapshots are gone.
        XCTAssertFalse(fm.fileExists(atPath: dir.appendingPathComponent("backups").path))
        XCTAssertFalse(fm.fileExists(atPath: recoveryDir.path))
        XCTAssertFalse(fm.fileExists(atPath: foreignScope.path))
        let backupsAfter = await store.listBackups()
        XCTAssertTrue(backupsAfter.isEmpty)

        let remainingInScope = try fm.contentsOfDirectory(at: activeScopeDir, includingPropertiesForKeys: nil)
            .map(\.lastPathComponent)
        XCTAssertTrue(remainingInScope.contains("LastVerifiedCloud.json"))
        XCTAssertFalse(remainingInScope.contains("PreviousVerifiedCloud.json"))
        XCTAssertFalse(remainingInScope.contains { name in
            ["ConflictingEdit-", "ArchivedCloudConflict-", "ReviewedCloudCopy-",
             "UnpublishedLocalCopy-", "LocalBeforeCloudAcceptance-"].contains { name.hasPrefix($0) }
        })
        let ownerMarker = StoreSyncHistory.ownerURL(forHistoryDirectory: historyRoot)
        XCTAssertTrue(fm.fileExists(atPath: ownerMarker.path))
        XCTAssertNotEqual(try ownerMarker.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)

        // Active iCloud sync remains healthy and writable.
        guard case .ready = await store.ensureLoaded() else { return XCTFail("Active sync should remain ready") }
        let thirdGoal = Goal(title: "After purge")
        let savedAfterPurge = await store.addGoal(thirdGoal)
        XCTAssertTrue(savedAfterPurge)

        let reopened = DataStore(fixtureURLs: (local, cloud))
        guard case .ready(let reopenedData) = await reopened.ensureLoaded() else {
            return XCTFail("Reopened store should remain ready after purge")
        }
        XCTAssertTrue(reopenedData.goals.contains { $0.id == thirdGoal.id })
    }

    func testPurgeLocalBackupsPreservesLocalCopyOwnerWhenNoICloudAccountIsActive() async throws {
        let dir = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let local = dir.appendingPathComponent("local.json")
        let fm = FileManager.default

        let bytes = try SharedStoreDocument.encoded(existingData())
        try bytes.write(to: local)
        let store = DataStore(fixtureURLs: (local, nil))
        guard case .ready = await store.ensureLoaded() else { return XCTFail("Expected local-only store") }

        let historyRoot = dir.appendingPathComponent("MortalLoomSyncHistory", isDirectory: true)
        let oldScope = historyRoot.appendingPathComponent("old-scope", isDirectory: true)
        let legacyOwnerMarker = historyRoot.appendingPathComponent("LocalCopyOwner")
        let migratedOwnerMarker = StoreSyncHistory.ownerURL(forHistoryDirectory: historyRoot)
        try fm.createDirectory(at: oldScope, withIntermediateDirectories: true)
        try bytes.write(to: oldScope.appendingPathComponent("LastVerifiedCloud.json"))
        try Data("prior-account-scope".utf8).write(to: legacyOwnerMarker)
        _ = await store.backupCurrentFile(reason: "reset")

        let purged = await store.purgeLocalBackupsAndRecoveryHistory()
        XCTAssertTrue(purged)
        XCTAssertFalse(fm.fileExists(atPath: dir.appendingPathComponent("backups").path))
        XCTAssertFalse(fm.fileExists(atPath: historyRoot.path))
        XCTAssertTrue(fm.fileExists(atPath: migratedOwnerMarker.path), "LocalCopyOwner must be migrated and survive signed-out purge")
        XCTAssertEqual(try String(contentsOf: migratedOwnerMarker, encoding: .utf8), "prior-account-scope")
        XCTAssertNotEqual(try migratedOwnerMarker.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
    }

    func testPreExistingSnapshotDirectoriesAreHardenedOnStoreOpen() async throws {
        let dir = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let local = dir.appendingPathComponent("local.json")
        let fm = FileManager.default

        let seededDirs = [
            dir.appendingPathComponent("backups", isDirectory: true),
            dir.appendingPathComponent("Recovery Backups", isDirectory: true),
            dir.appendingPathComponent("MortalLoomSyncHistory", isDirectory: true),
        ]
        for folder in seededDirs {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
            var mutable = folder
            var values = URLResourceValues()
            values.isExcludedFromBackup = false
            try mutable.setResourceValues(values)
        }

        let store = DataStore(fixtureURLs: (local, nil))
        guard case .ready = await store.ensureLoaded() else { return XCTFail("Expected ready store") }

        for folder in seededDirs {
            let values = try folder.resourceValues(forKeys: [.isExcludedFromBackupKey])
            XCTAssertEqual(values.isExcludedFromBackup, true, "Expected pre-existing \(folder.lastPathComponent) to be excluded from backup")
            let perms = (try fm.attributesOfItem(atPath: folder.path)[.posixPermissions] as? NSNumber)?.intValue
            XCTAssertEqual(perms, 0o700, "Expected pre-existing \(folder.lastPathComponent) to be tightened to 0o700")
        }
    }

    func testFailedRecoveryRemovesEmptyFolderAndPrunesNonEmptyFailedFolder() async throws {
        let dir = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let local = dir.appendingPathComponent("local.json")
        let cloud = dir.appendingPathComponent("cloud.json")
        let fm = FileManager.default

        let good = try SharedStoreDocument.encoded(existingData())
        let corrupt = try malformedGoalFile(existingData())
        try corrupt.write(to: cloud)

        let recoveryDir = dir.appendingPathComponent("Recovery Backups", isDirectory: true)
        try fm.createDirectory(at: recoveryDir, withIntermediateDirectories: true)
        var seededFolders: [URL] = []
        for index in 0..<10 {
            let folder = recoveryDir.appendingPathComponent("seeded-\(index)", isDirectory: true)
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            try good.write(to: folder.appendingPathComponent("Local.json"))
            try fm.setAttributes(
                [.modificationDate: Date(timeIntervalSince1970: 1_000 + Double(index) * 10)],
                ofItemAtPath: folder.path
            )
            seededFolders.append(folder)
        }

        // Force failure after Local.json is absent (so folder is empty) by reporting cloud as notDownloaded.
        let downloading = dir.appendingPathComponent("downloading")
        let store = DataStore(fixtureURLs: (local, cloud), fixtureCloudStatus: {
            FileManager.default.fileExists(atPath: downloading.path) ? .notDownloaded : .current
        })
        guard case .needsRecovery = await store.ensureLoaded() else { return XCTFail("Expected recovery screen") }

        // Empty failed recovery folder should be removed without disturbing seeded backups.
        try Data().write(to: downloading)
        let failedEmpty = await store.recoverFromBackup(good)
        XCTAssertFalse(failedEmpty)
        let afterEmptyFailure = try fm.contentsOfDirectory(at: recoveryDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
        XCTAssertEqual(Set(afterEmptyFailure.map(\.lastPathComponent)), Set(seededFolders.map(\.lastPathComponent)))

        // Repeated failed recovery with a duplicate Local.json should deduplicate
        // without evicting any distinct seeded backups.
        try good.write(to: local)
        let failedDuplicate = await store.recoverFromBackup(good)
        XCTAssertFalse(failedDuplicate)
        let afterDuplicateFailure = try fm.contentsOfDirectory(at: recoveryDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
        XCTAssertEqual(Set(afterDuplicateFailure.map(\.lastPathComponent)), Set(seededFolders.map(\.lastPathComponent)))

        // Non-empty failed recovery with a distinct Local.json should stay while pruning oldest to stay at 10.
        var distinct = existingData()
        distinct.goals.append(Goal(title: "Distinct local edit"))
        try SharedStoreDocument.encoded(distinct).write(to: local)
        let failedWithDistinctLocal = await store.recoverFromBackup(good)
        XCTAssertFalse(failedWithDistinctLocal)
        let afterNonEmptyFailure = try fm.contentsOfDirectory(at: recoveryDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
        XCTAssertEqual(afterNonEmptyFailure.count, 10)
        XCTAssertFalse(fm.fileExists(atPath: seededFolders[0].path), "Oldest seeded folder should be pruned to stay within cap")
    }

    func testRecoveryBackupsPruneBeyondCapOfTen() async throws {
        let dir = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let local = dir.appendingPathComponent("local.json")
        let cloud = dir.appendingPathComponent("cloud.json")
        let fm = FileManager.default

        let good = try SharedStoreDocument.encoded(existingData())
        let corrupt = try malformedGoalFile(existingData())
        try good.write(to: local)
        try corrupt.write(to: cloud)

        let recoveryDir = dir.appendingPathComponent("Recovery Backups", isDirectory: true)
        try fm.createDirectory(at: recoveryDir, withIntermediateDirectories: true)
        var seededFolders: [URL] = []
        for index in 0..<11 {
            let folder = recoveryDir.appendingPathComponent("seeded-\(index)", isDirectory: true)
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            try good.write(to: folder.appendingPathComponent("Local.json"))
            try fm.setAttributes(
                [.modificationDate: Date(timeIntervalSince1970: 1_000 + Double(index) * 10)],
                ofItemAtPath: folder.path
            )
            seededFolders.append(folder)
        }
        // Seed newer empty folders (as left by failed recoveries in earlier versions)
        // to verify they are cleaned up without displacing usable recovery copies.
        var emptyFolders: [URL] = []
        for index in 0..<3 {
            let emptyFolder = recoveryDir.appendingPathComponent("empty-\(index)", isDirectory: true)
            try fm.createDirectory(at: emptyFolder, withIntermediateDirectories: true)
            try fm.setAttributes(
                [.modificationDate: Date(timeIntervalSince1970: 5_000 + Double(index) * 10)],
                ofItemAtPath: emptyFolder.path
            )
            emptyFolders.append(emptyFolder)
        }

        // Seed a newer folder containing only a non-restorable artifact and another
        // containing only malformed Local.json to verify neither counts toward the
        // retention cap or evicts usable backups.
        let artifactFolder = recoveryDir.appendingPathComponent("artifact-nonrestorable", isDirectory: true)
        try fm.createDirectory(at: artifactFolder, withIntermediateDirectories: true)
        try Data("diagnostic".utf8).write(to: artifactFolder.appendingPathComponent("notes.txt"))
        try fm.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: 6_000)],
            ofItemAtPath: artifactFolder.path
        )
        let corruptFolder = recoveryDir.appendingPathComponent("corrupt-local", isDirectory: true)
        try fm.createDirectory(at: corruptFolder, withIntermediateDirectories: true)
        try corrupt.write(to: corruptFolder.appendingPathComponent("Local.json"))
        try fm.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: 6_100)],
            ofItemAtPath: corruptFolder.path
        )

        let store = DataStore(fixtureURLs: (local, cloud))
        guard case .needsRecovery = await store.ensureLoaded() else { return XCTFail("Expected recovery screen") }
        let recovered = await store.recoverFromBackup(good)
        XCTAssertTrue(recovered)

        let remaining = try fm.contentsOfDirectory(at: recoveryDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
        XCTAssertEqual(remaining.count, 12, "10 restorable folders plus the 2 non-restorable folders should remain")
        XCTAssertTrue(fm.fileExists(atPath: artifactFolder.path))
        XCTAssertTrue(fm.fileExists(atPath: corruptFolder.path))
        for emptyFolder in emptyFolders {
            XCTAssertFalse(fm.fileExists(atPath: emptyFolder.path), "Empty folders must be removed without displacing usable copies")
        }
        XCTAssertFalse(fm.fileExists(atPath: seededFolders[0].path))
        XCTAssertFalse(fm.fileExists(atPath: seededFolders[1].path))
        for folder in seededFolders[2...] {
            XCTAssertTrue(fm.fileExists(atPath: folder.path))
        }
    }

    func testLocalSnapshotDirectoriesAreExcludedFromBackupWithOwnerOnlyPermissions() async throws {
        let dir = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let local = dir.appendingPathComponent("local.json")
        let cloud = dir.appendingPathComponent("cloud.json")
        let fm = FileManager.default

        let good = try SharedStoreDocument.encoded(existingData())
        let corrupt = try malformedGoalFile(existingData())
        try good.write(to: local)
        try corrupt.write(to: cloud)

        let store = DataStore(fixtureURLs: (local, cloud))
        guard case .needsRecovery = await store.ensureLoaded() else { return XCTFail("Expected recovery screen") }
        let recovered = await store.recoverFromBackup(good)
        XCTAssertTrue(recovered)
        guard case .ready = await store.ensureLoaded() else { return XCTFail("Expected ready after recovery") }
        let backedUp = await store.backupCurrentFile(reason: "test")
        XCTAssertNotNil(backedUp)

        let directories = [
            dir.appendingPathComponent("backups", isDirectory: true),
            dir.appendingPathComponent("Recovery Backups", isDirectory: true),
            dir.appendingPathComponent("MortalLoomSyncHistory", isDirectory: true),
        ]
        for directory in directories {
            XCTAssertTrue(fm.fileExists(atPath: directory.path), "Expected \(directory.lastPathComponent) to exist")
            let values = try directory.resourceValues(forKeys: [.isExcludedFromBackupKey])
            XCTAssertEqual(values.isExcludedFromBackup, true, "Expected \(directory.lastPathComponent) to be excluded from backup")
            let perms = (try fm.attributesOfItem(atPath: directory.path)[.posixPermissions] as? NSNumber)?.intValue
            XCTAssertEqual(perms, 0o700, "Expected \(directory.lastPathComponent) to have 0o700 permissions")
        }
    }


    func testLegacyDuplicateDateHealthMetricsSelfHealOnSaveAndPreserveExtensions() async throws {
        let dir = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let local = dir.appendingPathComponent("local.json")
        let cloud = dir.appendingPathComponent("cloud.json")

        let firstID = UUID()
        let secondID = UUID()
        let baseBytes = try JSONEncoder().encode(existingData())
        var doc = try XCTUnwrap(JSONSerialization.jsonObject(with: baseBytes) as? [String: Any])
        doc["healthMetrics"] = [
            [
                "id": firstID.uuidString,
                "date": "2026-04-01",
                "steps": 5000,
                "portOSOrigin": "legacy-import"
            ],
            [
                "id": secondID.uuidString,
                "date": "2026-04-01",
                "steps": NSNull(),
                "hrv": 62,
                "portOSDevice": "apple-watch"
            ]
        ]
        let legacyBytes = try JSONSerialization.data(withJSONObject: doc)
        try legacyBytes.write(to: cloud)

        let store = DataStore(fixtureURLs: (local, cloud))
        guard case .ready(let loaded) = await store.ensureLoaded() else {
            return XCTFail("Expected legacy duplicate-date file to load cleanly")
        }
        XCTAssertEqual(loaded.healthMetrics.count, 1)
        XCTAssertEqual(loaded.healthMetrics.first?.id, firstID)
        XCTAssertEqual(loaded.healthMetrics.first?.steps, 5000)
        XCTAssertEqual(loaded.healthMetrics.first?.hrv, 62)

        let saved = await store.upsertHealthMetric(HealthMetricEntry(date: "2026-04-02", steps: 8500))
        XCTAssertTrue(saved)
        guard case .ready = await store.ensureLoaded() else {
            return XCTFail("Expected store to stay ready without entering recovery")
        }
        let recoveryReason = await store.currentRecoveryReason()
        XCTAssertNotEqual(recoveryReason, .divergentEdits)

        let savedDoc = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: cloud)) as? [String: Any])
        let savedMetrics = try XCTUnwrap(savedDoc["healthMetrics"] as? [[String: Any]])
        XCTAssertEqual(savedMetrics.count, 2)

        let healedRow = try XCTUnwrap(savedMetrics.first { ($0["date"] as? String) == "2026-04-01" })
        XCTAssertEqual(healedRow["id"] as? String, firstID.uuidString)
        XCTAssertEqual(healedRow["steps"] as? Double, 5000)
        XCTAssertEqual(healedRow["hrv"] as? Double, 62)
        XCTAssertEqual(healedRow["portOSOrigin"] as? String, "legacy-import")
        XCTAssertEqual(healedRow["portOSDevice"] as? String, "apple-watch")

        let addedRow = try XCTUnwrap(savedMetrics.first { ($0["date"] as? String) == "2026-04-02" })
        XCTAssertEqual(addedRow["steps"] as? Double, 8500)
    }

    func testLegacyDuplicateDateHealthMetricsSelfHealOnUnrelatedSave() async throws {
        let dir = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let local = dir.appendingPathComponent("local.json")
        let cloud = dir.appendingPathComponent("cloud.json")

        let firstID = UUID()
        let secondID = UUID()
        let baseBytes = try JSONEncoder().encode(existingData())
        var doc = try XCTUnwrap(JSONSerialization.jsonObject(with: baseBytes) as? [String: Any])
        doc["healthMetrics"] = [
            [
                "id": firstID.uuidString,
                "date": "2026-04-01",
                "steps": 5000,
                "portOSOrigin": "legacy-import"
            ],
            [
                "id": secondID.uuidString,
                "date": "2026-04-01",
                "hrv": 62,
                "portOSDevice": "apple-watch"
            ]
        ]
        try JSONSerialization.data(withJSONObject: doc).write(to: cloud)

        let store = DataStore(fixtureURLs: (local, cloud))
        guard case .ready = await store.ensureLoaded() else {
            return XCTFail("Expected legacy duplicate-date file to load cleanly")
        }

        // Save an unrelated profile change without touching healthMetrics.
        var updated = await store.getData()
        updated.profile.countdownMode = .lev
        let saved = await store.save(updated)
        XCTAssertTrue(saved)
        guard case .ready = await store.ensureLoaded() else {
            return XCTFail("Expected store to remain ready after unrelated save")
        }

        let savedDoc = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: cloud)) as? [String: Any])
        let savedMetrics = try XCTUnwrap(savedDoc["healthMetrics"] as? [[String: Any]])
        XCTAssertEqual(savedMetrics.count, 1)
        let healedRow = try XCTUnwrap(savedMetrics.first)
        XCTAssertEqual(healedRow["id"] as? String, firstID.uuidString)
        XCTAssertEqual(healedRow["date"] as? String, "2026-04-01")
        XCTAssertEqual(healedRow["steps"] as? Double, 5000)
        XCTAssertEqual(healedRow["hrv"] as? Double, 62)
        XCTAssertEqual(healedRow["portOSOrigin"] as? String, "legacy-import")
        XCTAssertEqual(healedRow["portOSDevice"] as? String, "apple-watch")
    }

    func testUnrelatedSaveKeepsConflictingLegacyHealthMetricRowsIntact() async throws {
        let dir = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let local = dir.appendingPathComponent("local.json")
        let cloud = dir.appendingPathComponent("cloud.json")

        let baseBytes = try JSONEncoder().encode(existingData())
        var doc = try XCTUnwrap(JSONSerialization.jsonObject(with: baseBytes) as? [String: Any])
        doc["healthMetrics"] = [
            [
                "id": UUID().uuidString,
                "date": "2026-04-01",
                "steps": 5000,
                "portOSNote": "first"
            ],
            [
                "id": UUID().uuidString,
                "date": "2026-04-01",
                "hrv": 62,
                "portOSNote": "second"
            ]
        ]
        try JSONSerialization.data(withJSONObject: doc).write(to: cloud)

        let store = DataStore(fixtureURLs: (local, cloud))
        guard case .ready = await store.ensureLoaded() else {
            return XCTFail("Expected store to load cleanly")
        }

        var updated = await store.getData()
        updated.profile.countdownMode = .lev
        let saved = await store.save(updated)
        XCTAssertTrue(saved)

        let savedDoc = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: cloud)) as? [String: Any])
        let savedMetrics = try XCTUnwrap(savedDoc["healthMetrics"] as? [[String: Any]])
        XCTAssertEqual(savedMetrics.count, 2)
        XCTAssertEqual(savedMetrics.compactMap { $0["portOSNote"] as? String }, ["first", "second"])
    }

    func testRebasedSaveAdvancesCloudBaselineWhenCloudWriteFails() async throws {
        let dir = try makeDirectory()
        let fm = FileManager.default
        let cloudDir = dir.appendingPathComponent("cloud", isDirectory: true)
        try fm.createDirectory(at: cloudDir, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: dir) }
        let local = dir.appendingPathComponent("local.json")
        let cloud = cloudDir.appendingPathComponent("cloud.json")
        let syncHistory = StoreSyncHistory(
            directory: dir.appendingPathComponent("MortalLoomSyncHistory", isDirectory: true),
            scope: SharedStoreDocument.signature(Data(cloud.standardizedFileURL.path.utf8))
        )

        let initial = existingData()
        let baseBytes = try SharedStoreDocument.encoded(initial)
        try baseBytes.write(to: cloud)

        let failCloudWrites = OSAllocatedUnfairLock<Bool>(initialState: false)
        let store = DataStore(
            fixtureURLs: (local, cloud),
            writeCloudData: { data, url in
                if failCloudWrites.withLock({ $0 }) {
                    throw CocoaError(.fileWriteNoPermission)
                }
                try data.write(to: url, options: [.atomic, .completeFileProtectionUnlessOpen])
            }
        )
        guard case .ready = await store.ensureLoaded() else {
            return XCTFail("Expected initial store to load cleanly")
        }

        // Another device publishes a newer revision modifying goal[0].title.
        var remote = initial
        remote.goals[0].title = "Updated remotely"
        let remoteBytes = try SharedStoreDocument.encoded(remote)
        try remoteBytes.write(to: cloud, options: .atomic)

        // Fail cloud writes at the write boundary while keeping coordinated read and local persistence working.
        failCloudWrites.withLock { $0 = true }

        // A non-conflicting local edit rebases on remoteBytes, persists locally, and fails the cloud write.
        var localEdit = initial
        localEdit.profile.countdownMode = .lev
        let rebasedSaved = await store.save(localEdit)
        XCTAssertTrue(rebasedSaved)
        XCTAssertEqual(try Data(contentsOf: cloud), remoteBytes)
        XCTAssertEqual(syncHistory.lastVerified(), remoteBytes)
        XCTAssertTrue(syncHistory.isPendingLocal(try Data(contentsOf: local)))

        let afterRebase = await store.getData()
        XCTAssertEqual(afterRebase.goals.first?.title, "Updated remotely")
        XCTAssertEqual(afterRebase.profile.countdownMode, .lev)

        // 1. Editing the field modified by remoteBytes must succeed without triggering .divergentEdits.
        var followUp = afterRebase
        followUp.goals[0].title = "Edited after rebase"
        let followUpSaved = await store.save(followUp)
        XCTAssertTrue(followUpSaved)
        guard case .ready(let afterFollowUp) = await store.ensureLoaded() else {
            return XCTFail("Editing a rebased remote field must not trigger recovery")
        }
        XCTAssertEqual(afterFollowUp.goals.first?.title, "Edited after rebase")

        // 2. Entering cloudWait (.missingFile) before the upload retries must still allow offline saves.
        failCloudWrites.withLock { $0 = false }
        let parkedCloud = dir.appendingPathComponent("parked-cloud.json")
        try fm.moveItem(at: cloud, to: parkedCloud)
        _ = await store.reloadIfNeeded()
        guard case .usingLocal(.missingFile) = await store.ensureLoaded() else {
            return XCTFail("Expected cloudWait (.missingFile) when cloud file is absent")
        }
        let offlineSaved = await store.addGoal(Goal(title: "Offline edit during cloudWait"))
        XCTAssertTrue(offlineSaved)

        // 3. Once the cloud path is writable again, reloadIfNeeded() reconciles cleanly.
        try fm.moveItem(at: parkedCloud, to: cloud)
        let reconciled = await store.reloadIfNeeded()
        XCTAssertTrue(reconciled)
        guard case .ready(let finalData) = await store.ensureLoaded() else {
            return XCTFail("Expected clean reconciliation once cloud is writable again")
        }
        XCTAssertEqual(finalData.goals.map(\.title), ["Edited after rebase", "Offline edit during cloudWait"])
        XCTAssertEqual(finalData.profile.countdownMode, .lev)
        let published = try Data(contentsOf: cloud)
        XCTAssertEqual(try Data(contentsOf: local), published)
        XCTAssertEqual(syncHistory.lastVerified(), published)
        XCTAssertFalse(syncHistory.isPendingLocal(published))
    }

}
