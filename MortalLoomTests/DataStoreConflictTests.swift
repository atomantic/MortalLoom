import os
import XCTest
@testable import MortalLoom

/// Two stores with their own local and cloud folders stand in for two devices.
/// `deliverConflict` and `deliver` play the part of iCloud.
final class DataStoreConflictTests: XCTestCase {
    private struct CloudState {
        var status = DataStore.CloudStatus.current
        var isUploaded = true
        var failsWrites = false
    }

    private struct Device {
        let folder: URL
        let state = OSAllocatedUnfairLock(initialState: CloudState())
        let store: DataStore

        var local: URL { folder.appendingPathComponent("local.json") }
        var cloud: URL { folder.appendingPathComponent("cloud.json") }
        var history: StoreSyncHistory {
            StoreSyncHistory(directory: folder.appendingPathComponent("MortalLoomSyncHistory"),
                             scope: SharedStoreDocument.signature(Data(cloud.standardizedFileURL.path.utf8)))
        }

        init(folder: URL) throws {
            self.folder = folder
            try FileManager.default.createDirectory(at: folder.appendingPathComponent("versions"),
                                                    withIntermediateDirectories: true)
            store = Self.makeStore(folder: folder, state: state)
        }

        private static func makeStore(folder: URL, state: OSAllocatedUnfairLock<CloudState>) -> DataStore {
            let versions: @Sendable () -> [URL] = {
                ((try? FileManager.default.contentsOfDirectory(
                    at: folder.appendingPathComponent("versions"), includingPropertiesForKeys: nil)) ?? [])
            }
            return DataStore(
                fixtureURLs: (folder.appendingPathComponent("local.json"), folder.appendingPathComponent("cloud.json")),
                fixtureCloudStatus: { versions().isEmpty ? state.withLock { $0.status } : .conflicted },
                fixtureConflictVersions: {
                    versions().map { url in
                        DataStore.ConflictVersion(url: url) { try? FileManager.default.removeItem(at: url) }
                    }
                },
                fixtureIsUploaded: { versions().isEmpty && state.withLock { $0.isUploaded } },
                writeCloudData: { bytes, url in
                    if state.withLock({ $0.failsWrites }) { throw CocoaError(.fileWriteUnknown) }
                    try bytes.write(to: url, options: .atomic)
                })
        }

        func relaunched() -> DataStore { Self.makeStore(folder: folder, state: state) }
        func setStatus(_ value: DataStore.CloudStatus) { state.withLock { $0.status = value } }
        func setUploaded(_ value: Bool) { state.withLock { $0.isUploaded = value } }
        func cloudBytes() throws -> Data { try Data(contentsOf: cloud) }

        func deliverConflict(current: Data, others: [Data]) throws {
            try current.write(to: cloud, options: .atomic)
            for bytes in others {
                try bytes.write(to: folder.appendingPathComponent("versions/\(UUID().uuidString)"))
            }
        }

        /// iCloud delivers a settled revision, which other devices also have.
        func deliver(_ bytes: Data) throws {
            for url in try unresolved() { try FileManager.default.removeItem(at: url) }
            try bytes.write(to: cloud, options: .atomic)
            setUploaded(true)
        }

        func unresolved() throws -> [URL] {
            try FileManager.default.contentsOfDirectory(at: folder.appendingPathComponent("versions"),
                                                        includingPropertiesForKeys: nil)
        }

        func archivedConflicts() -> Set<Data> {
            Set(history.snapshotURLs().filter { $0.lastPathComponent.hasPrefix("ArchivedCloudConflict-") }
                .compactMap { try? Data(contentsOf: $0) })
        }
    }

    private let shared = Goal(title: "Shared")
    private let removable = Goal(title: "Removable")

    /// Both devices open the same uploaded revision.
    private func makeDevices() async throws -> (offline: Device, online: Device) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let offline = try Device(folder: root.appendingPathComponent("offline"))
        let online = try Device(folder: root.appendingPathComponent("online"))
        var start = AppData.empty
        start.goals = [shared, removable]
        let bytes = try SharedStoreDocument.encoded(start)
        for device in [offline, online] {
            try device.deliver(bytes)
            guard case .ready = await device.store.ensureLoaded() else {
                XCTFail("Expected a readable store")
                return (offline, online)
            }
        }
        offline.setUploaded(false)
        return (offline, online)
    }

    private func titles(_ store: DataStore) async -> Set<String> { Set(await store.getData().goals.map(\.title)) }

    private func assertRecovery(_ store: DataStore, _ expected: DataStore.RecoveryReason = .conflictingVersions,
                                file: StaticString = #filePath, line: UInt = #line) async {
        guard case .needsRecovery = await store.ensureLoaded() else {
            return XCTFail("Expected recovery", file: file, line: line)
        }
        let reason = await store.currentRecoveryReason()
        XCTAssertEqual(reason, expected, file: file, line: line)
    }

    private func rename(_ goal: Goal, to title: String, in store: DataStore) async {
        var edited = goal
        edited.title = title
        let saved = await store.updateGoal(edited, replacing: goal)
        XCTAssertTrue(saved)
    }

    func testSeparateEditsMergeOnTheOfflineDeviceAndQueueOnTheOther() async throws {
        let (offline, online) = try await makeDevices()
        for title in ["Offline 1", "Offline 2", "Offline 3"] { await offline.store.addGoal(Goal(title: title)) }
        await online.store.addGoal(Goal(title: "Online"))
        _ = await online.store.reloadIfNeeded()
        let ours = try offline.cloudBytes()
        let theirs = try online.cloudBytes()

        for ourVersionIsCurrent in [true, false] {
            // The device without the offline edit can't settle this. It keeps working.
            try online.deliverConflict(current: ourVersionIsCurrent ? ours : theirs,
                                       others: [ourVersionIsCurrent ? theirs : ours])
            let startedWaiting = await online.store.reloadIfNeeded()
            XCTAssertTrue(startedWaiting)
            guard case .usingLocal(.conflict) = await online.store.ensureLoaded() else { return XCTFail("Expected to wait") }
            XCTAssertEqual(try online.unresolved().count, 1)
            try online.deliver(theirs)
            _ = await online.store.reloadIfNeeded()
        }

        try online.deliverConflict(current: theirs, others: [ours])
        let queued = await online.store.addGoal(Goal(title: "Queued"))
        XCTAssertTrue(queued)
        XCTAssertEqual(try online.cloudBytes(), theirs)
        let status = await online.store.documentSyncStatus()
        XCTAssertEqual(status, .pendingUpload)

        try offline.deliverConflict(current: theirs, others: [ours])
        let merged = await offline.store.reloadIfNeeded()
        XCTAssertTrue(merged)
        guard case .ready = await offline.store.ensureLoaded() else { return XCTFail("Expected no recovery screen") }
        let combined: Set = ["Shared", "Removable", "Offline 1", "Offline 2", "Offline 3", "Online"]
        let offlineTitles = await titles(offline.store)
        XCTAssertEqual(offlineTitles, combined)
        XCTAssertTrue(try offline.unresolved().isEmpty)
        XCTAssertEqual(offline.archivedConflicts(), [ours, theirs])
        XCTAssertEqual(try Data(contentsOf: offline.local), try offline.cloudBytes())

        try online.deliver(offline.cloudBytes())
        let caughtUp = await online.store.reloadIfNeeded()
        XCTAssertTrue(caughtUp)
        guard case .ready = await online.store.ensureLoaded() else { return XCTFail("Expected the wait to end") }
        let onlineTitles = await titles(online.store)
        XCTAssertEqual(onlineTitles, combined.union(["Queued"]))
        let published = try JSONDecoder().decode(AppData.self, from: online.cloudBytes())
        XCTAssertEqual(Set(published.goals.map(\.title)), onlineTitles)
    }

    private enum SleepSource { case imported, typed }

    /// What a Health import saves for one day, plus average sleep from the
    /// import or from the Lifestyle form.
    private func saveHealthData(steps: Double, sleep: Double, from source: SleepSource, in store: DataStore) async {
        let imported: Bool? = await store.mutate { data in
            var day = HealthMetricEntry(date: "2026-12-27", steps: steps, bloodPressureSystolic: steps)
            day.recordImportedBloodPressure()
            _ = data.upsertHealthMetrics([day])
            if source == .imported { _ = data.profile.lifestyle.applyHealthImport(sleepHours: sleep) }
            return (true, true)
        }
        XCTAssertEqual(imported, true)
        guard source == .typed else { return }
        let original = await store.getData().profile
        var draft = original
        draft.lifestyle.sleepHoursPerNight = sleep
        let result = await store.saveProfile(draft, replacing: original)
        XCTAssertEqual(result, .saved)
    }

    /// Opens the last synced copy, so saves are queued until iCloud is current.
    private func relaunchedWhileDownloading(_ device: Device) async -> DataStore {
        device.setStatus(.notDownloaded)
        let store = device.relaunched()
        if case .usingLocal(.updating) = await store.ensureLoaded() {} else { XCTFail("Expected a local session") }
        return store
    }

    func testPendingHealthImportMergesWithADifferentImportInTheCloud() async throws {
        for relaunches in [false, true] {
            let (offline, online) = try await makeDevices()
            await saveHealthData(steps: 100, sleep: 6, from: .imported, in: online.store)
            try offline.deliver(online.cloudBytes())
            _ = await offline.store.reloadIfNeeded()

            let waiting = await relaunchedWhileDownloading(offline)
            await saveHealthData(steps: 850, sleep: 6.4, from: .imported, in: waiting)
            await waiting.addGoal(Goal(title: "Offline"))
            XCTAssertTrue(offline.history.isPendingLocal(try Data(contentsOf: offline.local)))
            await saveHealthData(steps: 900, sleep: 6.9, from: .imported, in: online.store)
            await online.store.addGoal(Goal(title: "Online"))

            try offline.deliver(online.cloudBytes())
            offline.setStatus(.current)
            let store = relaunches ? offline.relaunched() : waiting
            _ = await store.reloadIfNeeded()
            guard case .ready(let data) = await store.ensureLoaded() else { return XCTFail("Expected no recovery screen") }
            let published = try JSONDecoder().decode(AppData.self, from: offline.cloudBytes())
            for result in [data, published] {
                XCTAssertEqual(result.healthMetrics.map(\.steps), [900])
                XCTAssertEqual(result.healthMetrics.map(\.bloodPressureSystolic), [900])
                XCTAssertEqual(result.profile.lifestyle.sleepHoursPerNight, 6.9)
                XCTAssertEqual(Set(result.goals.map(\.title)), ["Shared", "Removable", "Offline", "Online"])
            }

            // The next import on this device saves its own values again.
            await saveHealthData(steps: 950, sleep: 6.4, from: .imported, in: store)
            let latest = try JSONDecoder().decode(AppData.self, from: offline.cloudBytes())
            XCTAssertEqual(latest.healthMetrics.map(\.steps), [950])
            XCTAssertEqual(latest.profile.lifestyle.sleepHoursPerNight, 6.4)
        }
    }

    func testImportsSavedAsAnICloudFileConflictMerge() async throws {
        let (offline, online) = try await makeDevices()
        await saveHealthData(steps: 850, sleep: 6.4, from: .imported, in: offline.store)
        await saveHealthData(steps: 900, sleep: 6.9, from: .imported, in: online.store)
        try offline.deliverConflict(current: online.cloudBytes(), others: [offline.cloudBytes()])

        _ = await offline.store.reloadIfNeeded()
        guard case .ready(let data) = await offline.store.ensureLoaded() else { return XCTFail("Expected a merge") }
        XCTAssertEqual(data.healthMetrics.map(\.steps), [900])
        XCTAssertEqual(data.profile.lifestyle.sleepHoursPerNight, 6.9)
    }

    func testPendingSleepFromAFormStillRequiresReviewAgainstAnImport() async throws {
        for (ours, theirs) in [(SleepSource.typed, SleepSource.imported), (.imported, .typed), (.typed, .typed)] {
            let (offline, online) = try await makeDevices()
            // The import this form value replaces also stored 6.4, so typing it
            // again must not pass for that import.
            await saveHealthData(steps: 100, sleep: 6.4, from: .imported, in: online.store)
            await saveHealthData(steps: 100, sleep: 6, from: .typed, in: online.store)
            try offline.deliver(online.cloudBytes())
            _ = await offline.store.reloadIfNeeded()

            let waiting = await relaunchedWhileDownloading(offline)
            await saveHealthData(steps: 850, sleep: 6.4, from: ours, in: waiting)
            await saveHealthData(steps: 900, sleep: 6.9, from: theirs, in: online.store)
            let pending = try Data(contentsOf: offline.local)
            let remote = try online.cloudBytes()

            try offline.deliver(remote)
            offline.setStatus(.current)
            _ = await waiting.reloadIfNeeded()
            await assertRecovery(waiting, .divergentEdits)
            XCTAssertEqual(try Data(contentsOf: offline.local), pending)
            XCTAssertEqual(try offline.cloudBytes(), remote)
        }
    }

    func testDeletionsOnEitherDeviceSurviveAMergeAtLaunch() async throws {
        for deletedOffline in [true, false] {
            let (offline, online) = try await makeDevices()
            await offline.store.addGoal(Goal(title: "Offline"))
            await online.store.addGoal(Goal(title: "Online"))
            let deleted = await (deletedOffline ? offline : online).store.removeGoal(id: removable.id)
            XCTAssertTrue(deleted)
            try offline.deliverConflict(current: offline.cloudBytes(), others: [online.cloudBytes()])

            let relaunched = offline.relaunched()
            guard case .ready = await relaunched.ensureLoaded() else { return XCTFail("Expected a merge") }
            let result = await titles(relaunched)
            XCTAssertEqual(result, ["Shared", "Offline", "Online"])
        }
    }

    func testOppositeReparentingEditsLeaveBothConflictVersionsIntact() async throws {
        let (offline, online) = try await makeDevices()
        var first = shared
        first.parentId = removable.id
        var second = removable
        second.parentId = shared.id
        let savedFirst = await offline.store.updateGoal(first, replacing: shared)
        let savedSecond = await online.store.updateGoal(second, replacing: removable)
        XCTAssertTrue(savedFirst)
        XCTAssertTrue(savedSecond)
        let ours = try offline.cloudBytes()
        let theirs = try online.cloudBytes()
        try offline.deliverConflict(current: theirs, others: [ours])

        _ = await offline.store.reloadIfNeeded()
        await assertRecovery(offline.store)
        XCTAssertEqual(offline.archivedConflicts(), [ours, theirs])
        XCTAssertEqual(try offline.unresolved().count, 1)
        XCTAssertEqual(try Data(contentsOf: offline.local), ours)
        XCTAssertEqual(try offline.cloudBytes(), theirs)
    }

    func testSaveCannotRebaseAReparentingEditIntoACycle() async throws {
        let (offline, online) = try await makeDevices()
        let original = try Data(contentsOf: offline.local)
        var first = shared
        first.parentId = removable.id
        let published = await online.store.updateGoal(first, replacing: shared)
        XCTAssertTrue(published)
        let remote = try online.cloudBytes()
        try offline.deliver(remote)

        // This form still sees the original two roots when it saves.
        var second = removable
        second.parentId = shared.id
        let saved = await offline.store.updateGoal(second, replacing: removable)
        XCTAssertFalse(saved)
        await assertRecovery(offline.store, .divergentEdits)
        XCTAssertEqual(try Data(contentsOf: offline.local), original)
        XCTAssertEqual(try offline.cloudBytes(), remote)
    }

    func testCyclicGoalDocumentsCannotReplaceAReadableStore() async throws {
        let (device, _) = try await makeDevices()
        let original = try device.cloudBytes()
        var selfParent = shared
        selfParent.parentId = shared.id
        var first = shared
        first.parentId = removable.id
        let third = Goal(title: "Archived", status: .abandoned, parentId: shared.id)
        var second = removable
        second.parentId = third.id

        for goals in [[selfParent], [first, second, third]] {
            var invalid = AppData.empty
            invalid.goals = goals
            let bytes = try SharedStoreDocument.encoded(invalid)
            XCTAssertThrowsError(try JSONDecoder().decode(AppData.self, from: bytes)) { error in
                guard case DecodingError.dataCorrupted(let context) = error else {
                    return XCTFail("Expected a corrupted goal hierarchy")
                }
                XCTAssertEqual(context.codingPath.last?.stringValue, "goals")
            }
            let imported = await device.store.importData(from: bytes)
            let saved = await device.store.save(invalid)
            XCTAssertFalse(imported)
            XCTAssertFalse(saved)
            XCTAssertEqual(try Data(contentsOf: device.local), original)
            XCTAssertEqual(try device.cloudBytes(), original)
        }
    }

    func testOverlappingEditsOpenRecoveryWithBothVersionsArchived() async throws {
        let (offline, online) = try await makeDevices()
        await rename(shared, to: "Phone", in: offline.store)
        await rename(shared, to: "Mac", in: online.store)
        let ours = try offline.cloudBytes()
        let theirs = try online.cloudBytes()
        try offline.deliverConflict(current: theirs, others: [ours])

        _ = await offline.store.reloadIfNeeded()
        await assertRecovery(offline.store)
        XCTAssertEqual(offline.archivedConflicts(), [ours, theirs])
        XCTAssertEqual(try offline.cloudBytes(), theirs)
        XCTAssertEqual(try Data(contentsOf: offline.local), ours)
        XCTAssertEqual(try offline.unresolved().count, 1)

        let offered = await offline.store.canAcceptCurrentCloudForRecovery()
        XCTAssertTrue(offered)
        let accepted = await offline.store.acceptCurrentCloudForRecovery()
        XCTAssertTrue(accepted)
        XCTAssertTrue(try offline.unresolved().isEmpty)
        XCTAssertEqual(try offline.cloudBytes(), theirs)
        guard case .ready = await offline.store.ensureLoaded() else { return XCTFail("Expected the chosen copy") }
        let result = await titles(offline.store)
        XCTAssertEqual(result, ["Mac", "Removable"])
        XCTAssertEqual(offline.archivedConflicts(), [ours, theirs])
    }

    func testConflictRecoveryEndsWhenAnotherDeviceSettlesIt() async throws {
        let (offline, online) = try await makeDevices()
        await rename(shared, to: "Phone", in: offline.store)
        await rename(shared, to: "Mac", in: online.store)
        try offline.deliverConflict(current: online.cloudBytes(), others: [offline.cloudBytes()])
        _ = await offline.store.reloadIfNeeded()
        await assertRecovery(offline.store)

        let stillBlocked = await offline.store.reloadIfNeeded()
        XCTAssertFalse(stillBlocked)
        try offline.deliver(online.cloudBytes())
        let recovered = await offline.store.reloadIfNeeded()
        XCTAssertTrue(recovered)
        guard case .ready = await offline.store.ensureLoaded() else { return XCTFail("Expected recovery to end") }
        let result = await titles(offline.store)
        XCTAssertEqual(result, ["Mac", "Removable"])
    }

    func testSeveralVersionsOrAMissingBaseRequireReview() async throws {
        let (offline, online) = try await makeDevices()
        await offline.store.addGoal(Goal(title: "Offline"))
        await online.store.addGoal(Goal(title: "Online"))
        let first = try online.cloudBytes()
        await online.store.addGoal(Goal(title: "Another"))
        try offline.deliverConflict(current: offline.cloudBytes(), others: [first, online.cloudBytes()])
        _ = await offline.store.reloadIfNeeded()
        await assertRecovery(offline.store)
        XCTAssertEqual(offline.archivedConflicts().count, 3)

        let (other, peer) = try await makeDevices()
        await other.store.addGoal(Goal(title: "Offline"))
        await peer.store.addGoal(Goal(title: "Online"))
        try FileManager.default.removeItem(at: other.folder.appendingPathComponent(
            "MortalLoomSyncHistory/\(other.history.scope)/LastUploadedCloud.json"))
        try other.deliverConflict(current: other.cloudBytes(), others: [peer.cloudBytes()])
        _ = await other.store.reloadIfNeeded()
        await assertRecovery(other.store)
    }

    /// The last upload isn't always shared. If the other device went offline
    /// before it, records it never saw must not look like deletions.
    func testBothDevicesOfflineNeverTreatsUnseenRecordsAsDeleted() async throws {
        let (phone, mac) = try await makeDevices()
        mac.setUploaded(false)
        await mac.store.addGoal(Goal(title: "Mac offline"))
        await phone.store.addGoal(Goal(title: "Uploaded before going offline"))
        phone.setUploaded(true)
        _ = await phone.store.reloadIfNeeded()
        phone.setUploaded(false)
        await phone.store.addGoal(Goal(title: "Phone offline"))
        let phoneBytes = try phone.cloudBytes()
        let macBytes = try mac.cloudBytes()

        try phone.deliverConflict(current: phoneBytes, others: [macBytes])
        _ = await phone.store.reloadIfNeeded()
        await assertRecovery(phone.store)
        XCTAssertEqual(try phone.cloudBytes(), phoneBytes)

        // The Mac still has the revision both started from.
        try mac.deliverConflict(current: phoneBytes, others: [macBytes])
        let merged = await mac.store.reloadIfNeeded()
        XCTAssertTrue(merged)
        try phone.deliver(mac.cloudBytes())
        let recovered = await phone.store.reloadIfNeeded()
        XCTAssertTrue(recovered)
        for store in [phone.store, mac.store] {
            let result = await titles(store)
            XCTAssertEqual(result, ["Shared", "Removable", "Mac offline", "Uploaded before going offline", "Phone offline"])
        }
    }

    /// An upload this device never saw confirmed can be the real base. Using
    /// the older snapshot would bring back what the other device deleted.
    func testUnrecordedUploadIsNotReplacedByAnOlderBase() async throws {
        let (offline, online) = try await makeDevices()
        let late = Goal(title: "Uploaded unnoticed")
        await offline.store.addGoal(late)
        try online.deliver(offline.cloudBytes())
        _ = await online.store.reloadIfNeeded()
        let deleted = await online.store.removeGoal(id: late.id)
        XCTAssertTrue(deleted)
        await offline.store.addGoal(Goal(title: "Offline"))
        try offline.deliverConflict(current: offline.cloudBytes(), others: [online.cloudBytes()])
        _ = await offline.store.reloadIfNeeded()
        await assertRecovery(offline.store)
    }

    func testVersionFromAWriterWithoutLineageRequiresReview() async throws {
        let (offline, online) = try await makeDevices()
        await offline.store.addGoal(Goal(title: "Offline"))
        await online.store.addGoal(Goal(title: "Online"))
        let unmarked = try SharedStoreDocument.withoutReplacementMarker(online.cloudBytes())
        try offline.deliverConflict(current: unmarked, others: [offline.cloudBytes()])
        _ = await offline.store.reloadIfNeeded()
        await assertRecovery(offline.store)
    }

    func testLargeReductionInTheOtherVersionStillPauses() async throws {
        let (offline, online) = try await makeDevices()
        var full = await offline.store.getData()
        full.goals += (1...10).map { Goal(title: "Goal \($0)") }
        let bytes = try SharedStoreDocument.encoded(full)
        for device in [offline, online] {
            try device.deliver(bytes)
            _ = await device.store.reloadIfNeeded()
        }
        offline.setUploaded(false)
        await offline.store.addGoal(Goal(title: "Offline"))
        for goal in full.goals { await online.store.removeGoal(id: goal.id) }
        let ours = try offline.cloudBytes()
        try offline.deliverConflict(current: ours, others: [online.cloudBytes()])
        _ = await offline.store.reloadIfNeeded()
        await assertRecovery(offline.store, .unexpectedReduction)
        XCTAssertEqual(try offline.cloudBytes(), ours)
        XCTAssertEqual(offline.archivedConflicts().count, 2)
    }

    func testEditDuringAConflictIsQueuedAndMerged() async throws {
        let (offline, online) = try await makeDevices()
        await offline.store.addGoal(Goal(title: "Offline"))
        await online.store.addGoal(Goal(title: "Online"))
        let theirs = try online.cloudBytes()
        try offline.deliverConflict(current: theirs, others: [offline.cloudBytes()])
        let saved = await offline.store.addGoal(Goal(title: "During"))
        XCTAssertTrue(saved)
        XCTAssertEqual(try offline.cloudBytes(), theirs)
        let imported = await offline.store.importData(from: try SharedStoreDocument.encoded(AppData.empty))
        XCTAssertFalse(imported)

        let merged = await offline.store.reloadIfNeeded()
        XCTAssertTrue(merged)
        let result = await titles(offline.store)
        XCTAssertEqual(result, ["Shared", "Removable", "Offline", "Online", "During"])
    }

    func testFailedOrInterruptedMergeKeepsTheConflictAndFinishesLater() async throws {
        let (offline, online) = try await makeDevices()
        await offline.store.addGoal(Goal(title: "Offline"))
        await online.store.addGoal(Goal(title: "Online"))
        let ours = try offline.cloudBytes()
        let theirs = try online.cloudBytes()
        try offline.deliverConflict(current: theirs, others: [ours])
        offline.state.withLock { $0.failsWrites = true }
        _ = await offline.store.reloadIfNeeded()
        XCTAssertEqual(try offline.cloudBytes(), theirs)
        XCTAssertEqual(try offline.unresolved().count, 1)
        guard case .usingLocal(.conflict) = await offline.store.ensureLoaded() else { return XCTFail("Expected to wait") }

        // The merged copy is durable here. Pretend the app stopped right after
        // it also reached iCloud, before the conflict was marked resolved.
        let merged = try Data(contentsOf: offline.local)
        XCTAssertTrue(offline.history.isPendingLocal(merged))
        try merged.write(to: offline.cloud, options: .atomic)
        let relaunched = offline.relaunched()
        guard case .ready = await relaunched.ensureLoaded() else { return XCTFail("Expected the merge to finish") }
        XCTAssertEqual(try offline.cloudBytes(), merged)
        XCTAssertTrue(try offline.unresolved().isEmpty)
        let result = await titles(relaunched)
        XCTAssertEqual(result, ["Shared", "Removable", "Offline", "Online"])
    }

    func testFailedSaveAfterAFailedMergeKeepsEarlierEditsPending() async throws {
        let (offline, online) = try await makeDevices()
        await offline.store.addGoal(Goal(title: "Offline"))
        await online.store.addGoal(Goal(title: "Online"))
        try offline.deliverConflict(current: online.cloudBytes(), others: [offline.cloudBytes()])
        await offline.store.addGoal(Goal(title: "Queued"))
        offline.state.withLock { $0.failsWrites = true }
        _ = await offline.store.reloadIfNeeded()
        let merged = try Data(contentsOf: offline.local)
        XCTAssertTrue(offline.history.isPendingLocal(merged))

        let fm = FileManager.default
        let held = offline.folder.appendingPathComponent("held.json")
        try fm.moveItem(at: offline.local, to: held)
        try fm.createDirectory(at: offline.local, withIntermediateDirectories: false)
        try Data().write(to: offline.local.appendingPathComponent("prevent-replacement"))
        let blocked = await offline.store.addGoal(Goal(title: "Refused"))
        XCTAssertFalse(blocked)
        XCTAssertTrue(offline.history.isPendingLocal(merged))
        try fm.removeItem(at: offline.local)
        try fm.moveItem(at: held, to: offline.local)

        // A read-only folder refuses the owner record after the pending marker
        // was already written to the history folder inside it.
        try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: offline.folder.path)
        let saved = await offline.store.addGoal(Goal(title: "Refused"))
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: offline.folder.path)
        XCTAssertFalse(saved)
        XCTAssertEqual(try Data(contentsOf: offline.local), merged)
        XCTAssertTrue(offline.history.isPendingLocal(merged))

        offline.state.withLock { $0.failsWrites = false }
        let relaunched = offline.relaunched()
        guard case .ready = await relaunched.ensureLoaded() else { return XCTFail("Expected the merge to finish") }
        let result = await titles(relaunched)
        XCTAssertEqual(result, ["Shared", "Removable", "Offline", "Online", "Queued"])
    }

    /// An unreadable marker may still name a queued edit, so a refused save must not remove it.
    func testUnreadablePendingMarkerIsKeptWhenASaveIsRefused() async throws {
        let (offline, online) = try await makeDevices()
        await offline.store.addGoal(Goal(title: "Offline"))
        await online.store.addGoal(Goal(title: "Online"))
        _ = await online.store.reloadIfNeeded()
        try online.deliverConflict(current: online.cloudBytes(), others: [offline.cloudBytes()])
        await online.store.addGoal(Goal(title: "Queued"))
        let queued = try Data(contentsOf: online.local)
        XCTAssertTrue(online.history.isPendingLocal(queued))

        let marker = online.history.directory.appendingPathComponent("\(online.history.scope)/PendingLocalRevision")
        try FileManager.default.removeItem(at: marker)
        try FileManager.default.createDirectory(at: marker, withIntermediateDirectories: false)
        let saved = await online.store.addGoal(Goal(title: "Refused"))
        XCTAssertFalse(saved)
        await assertRecovery(online.store, .historyUnavailable)
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))
        XCTAssertEqual(try Data(contentsOf: online.local), queued)
    }

    func testEditsMadeWhileSignedOutJoinTheMerge() async throws {
        let (offline, online) = try await makeDevices()
        await offline.store.addGoal(Goal(title: "Offline"))
        await online.store.addGoal(Goal(title: "Online"))
        let saved = await DataStore(fixtureURLs: (offline.local, nil)).addGoal(Goal(title: "Signed out"))
        XCTAssertTrue(saved)

        try offline.deliverConflict(current: online.cloudBytes(), others: [offline.cloudBytes()])
        let returned = offline.relaunched()
        guard case .ready = await returned.ensureLoaded() else { return XCTFail("Expected a merge") }
        let result = await titles(returned)
        XCTAssertEqual(result, ["Shared", "Removable", "Offline", "Online", "Signed out"])
        XCTAssertTrue(try offline.unresolved().isEmpty)
        XCTAssertEqual(try Data(contentsOf: offline.local), try offline.cloudBytes())
    }

    /// A device restore keeps the local copy and its owner marker, not the sync history.
    func testRestoredDeviceAsksInsteadOfMergingAConflict() async throws {
        let (offline, online) = try await makeDevices()
        await offline.store.addGoal(Goal(title: "Offline"))
        await online.store.addGoal(Goal(title: "Online"))
        let restored = try Data(contentsOf: offline.local)
        let theirs = try online.cloudBytes()
        try FileManager.default.removeItem(at: offline.history.directory)
        try offline.deliverConflict(current: theirs, others: [offline.cloudBytes()])

        let store = offline.relaunched()
        await assertRecovery(store)
        XCTAssertEqual(try offline.cloudBytes(), theirs)
        XCTAssertEqual(try offline.unresolved().count, 1)
        XCTAssertEqual(try Data(contentsOf: offline.local), restored)
        let offer = await store.recoveryOffer()
        XCTAssertEqual(offer, .unverifiedDeviceCopy)
    }

    func testAcceptingKeepsEveryVersionOfALargeConflict() async throws {
        let (offline, online) = try await makeDevices()
        var others: [Data] = []
        for number in 1...12 {
            await online.store.addGoal(Goal(title: "Online \(number)"))
            others.append(try online.cloudBytes())
        }
        let current = try offline.cloudBytes()
        try offline.deliverConflict(current: current, others: others)
        _ = await offline.store.reloadIfNeeded()
        await assertRecovery(offline.store)
        _ = await offline.store.listSyncRecoveryCopies(archiveCloudConflicts: true)
        XCTAssertTrue(offline.archivedConflicts().isSuperset(of: others))

        let offered = await offline.store.canAcceptCurrentCloudForRecovery()
        XCTAssertTrue(offered)
        let accepted = await offline.store.acceptCurrentCloudForRecovery()
        XCTAssertTrue(accepted)
        // The accepted copy stays live; every other version must survive in the archive.
        XCTAssertTrue(offline.archivedConflicts().isSuperset(of: others))
    }

    func testAConflictWithoutListedVersionsCannotBeAccepted() async throws {
        let (offline, _) = try await makeDevices()
        offline.state.withLock { $0.status = .conflicted }
        _ = await offline.store.reloadIfNeeded()
        let asked = await offline.store.reviewConflict()
        XCTAssertTrue(asked)
        let offered = await offline.store.canAcceptCurrentCloudForRecovery()
        XCTAssertFalse(offered)
    }

    func testConflictReportedBeforeItsVersionsArriveIsRetried() async throws {
        let (offline, online) = try await makeDevices()
        await offline.store.addGoal(Goal(title: "Offline"))
        await online.store.addGoal(Goal(title: "Online"))
        offline.state.withLock { $0.status = .conflicted }
        _ = await offline.store.reloadIfNeeded()
        guard case .usingLocal(.conflict) = await offline.store.ensureLoaded() else { return XCTFail("Expected to wait") }

        offline.state.withLock { $0.status = .current }
        try offline.deliverConflict(current: online.cloudBytes(), others: [offline.cloudBytes()])
        let merged = await offline.store.reloadIfNeeded()
        XCTAssertTrue(merged)
        let result = await titles(offline.store)
        XCTAssertEqual(result, ["Shared", "Removable", "Offline", "Online"])
    }

    func testDevicesThatBothMergeAgreeOnTheResult() async throws {
        let (first, second) = try await makeDevices()
        second.setUploaded(false)
        await first.store.addGoal(Goal(title: "First"))
        await second.store.addGoal(Goal(title: "Second"))
        let current = try first.cloudBytes()
        let other = try second.cloudBytes()
        for device in [first, second] {
            try device.deliverConflict(current: current, others: [other])
            let merged = await device.store.reloadIfNeeded()
            XCTAssertTrue(merged)
            XCTAssertTrue(try device.unresolved().isEmpty)
            let published = try JSONDecoder().decode(AppData.self, from: device.cloudBytes())
            XCTAssertTrue(Set(published.goals.map(\.title)).isSuperset(of: ["First", "Second"]))
        }
        let result = try first.cloudBytes()
        XCTAssertEqual(result, try second.cloudBytes())

        try first.deliverConflict(current: result, others: [result])
        _ = await first.store.reloadIfNeeded()
        XCTAssertTrue(try first.unresolved().isEmpty)
        XCTAssertEqual(try first.cloudBytes(), result)
    }

    func testDeviceWithoutHistoryAsksInsteadOfWaiting() async throws {
        let (offline, online) = try await makeDevices()
        await offline.store.addGoal(Goal(title: "Offline"))
        await online.store.addGoal(Goal(title: "Online"))
        let fresh = try Device(folder: offline.folder.deletingLastPathComponent().appendingPathComponent("fresh"))
        try fresh.deliverConflict(current: online.cloudBytes(), others: [offline.cloudBytes()])
        await assertRecovery(fresh.store)
    }

    func testUnchangedSavesDoNotCreateRevisions() async throws {
        let (offline, _) = try await makeDevices()
        let goal = Goal(title: "Temporary")
        await offline.store.addGoal(goal)
        let bytes = try offline.cloudBytes()
        await offline.store.save(await offline.store.getData())
        XCTAssertEqual(try offline.cloudBytes(), bytes)

        let lineage = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])["_mortalLoomSync"]
        XCTAssertEqual((lineage as? [String: Any])?["kind"] as? String, "edit")
        XCTAssertFalse(SharedStoreDocument.isExplicitReplacement(bytes, of: bytes))
    }

    func testUndoingAQueuedEditLeavesTheCloudRevisionAlone() async throws {
        let (offline, online) = try await makeDevices()
        await offline.store.addGoal(Goal(title: "Offline"))
        await online.store.addGoal(Goal(title: "Online"))
        _ = await online.store.reloadIfNeeded()
        let theirs = try online.cloudBytes()
        try online.deliverConflict(current: theirs, others: [offline.cloudBytes()])
        let goal = Goal(title: "Temporary")
        await online.store.addGoal(goal)
        XCTAssertNotEqual(try Data(contentsOf: online.local), theirs)
        let undone = await online.store.removeGoal(id: goal.id)
        XCTAssertTrue(undone)

        try online.deliver(theirs)
        _ = await online.store.reloadIfNeeded()
        XCTAssertEqual(try online.cloudBytes(), theirs)
        let status = await online.store.documentSyncStatus()
        XCTAssertEqual(status, .verified(revision: String(SharedStoreDocument.signature(theirs).prefix(10))))
    }

    func testAVersionThatArrivesDuringReviewNeedsAnotherReview() async throws {
        let (offline, online) = try await makeDevices()
        await rename(shared, to: "Phone", in: offline.store)
        await rename(shared, to: "Mac", in: online.store)
        let theirs = try online.cloudBytes()
        try offline.deliverConflict(current: theirs, others: [offline.cloudBytes()])
        _ = await offline.store.reloadIfNeeded()
        let offered = await offline.store.canAcceptCurrentCloudForRecovery()
        XCTAssertTrue(offered)

        await online.store.addGoal(Goal(title: "Late"))
        try offline.deliverConflict(current: theirs, others: [online.cloudBytes()])
        let stale = await offline.store.acceptCurrentCloudForRecovery()
        XCTAssertFalse(stale)
        XCTAssertEqual(try offline.unresolved().count, 2)
        let offeredAgain = await offline.store.canAcceptCurrentCloudForRecovery()
        XCTAssertTrue(offeredAgain)
        let accepted = await offline.store.acceptCurrentCloudForRecovery()
        XCTAssertTrue(accepted)
        XCTAssertTrue(try offline.unresolved().isEmpty)
    }

    func testWaitingDeviceCanAlwaysReachReview() async throws {
        let (offline, online) = try await makeDevices()
        await offline.store.addGoal(Goal(title: "Offline"))
        await online.store.addGoal(Goal(title: "Online"))
        _ = await online.store.reloadIfNeeded()
        let theirs = try online.cloudBytes()

        // The other device never returns, so the user stops waiting.
        try online.deliverConflict(current: theirs, others: [offline.cloudBytes()])
        await online.store.addGoal(Goal(title: "Queued"))
        let reviewing = await online.store.reviewConflict()
        XCTAssertTrue(reviewing)
        await assertRecovery(online.store)
        let offered = await online.store.canAcceptCurrentCloudForRecovery()
        XCTAssertTrue(offered)
        let queued = try Data(contentsOf: online.local)
        let accepted = await online.store.acceptCurrentCloudForRecovery()
        XCTAssertTrue(accepted)
        XCTAssertTrue(try online.unresolved().isEmpty)
        XCTAssertEqual(online.archivedConflicts(), [try offline.cloudBytes()])
        XCTAssertTrue(online.history.snapshotURLs().contains {
            $0.lastPathComponent.hasPrefix("LocalBeforeCloudAcceptance-") && (try? Data(contentsOf: $0)) == queued
        })

        // PortOS and older versions can't combine anything. Don't wait for them.
        let unmarked = try SharedStoreDocument.withoutReplacementMarker(offline.cloudBytes())
        try online.deliverConflict(current: theirs, others: [unmarked])
        _ = await online.store.reloadIfNeeded()
        await assertRecovery(online.store)
    }
}
