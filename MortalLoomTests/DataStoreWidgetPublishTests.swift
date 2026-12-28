import XCTest
#if os(iOS)
import HealthKit
#endif
@testable import MortalLoom

final class DataStoreWidgetPublishTests: XCTestCase {
    private final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var titles: [[String]] = []
        private var clears = 0
        func record(_ d: AppData) { lock.lock(); titles.append(d.goals.map(\.title)); lock.unlock() }
        func recordClear() { lock.lock(); clears += 1; lock.unlock() }
        var all: [[String]] { lock.lock(); defer { lock.unlock() }; return titles }
        var clearCount: Int { lock.lock(); defer { lock.unlock() }; return clears }
    }

    private func makeDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }

    private func encoded(_ title: String) throws -> Data {
        var value = AppData.empty
        value.goals = [Goal(title: title)]
        return try JSONEncoder().encode(value)
    }

    func testWidgetSnapshotRoundTrip() throws {
        let date = Date(timeIntervalSince1970: 1_735_689_600)
        let apexID = UUID()
        let snapshot = WidgetSnapshot(
            goals: [
                WidgetGoal(title: "Run a marathon", targetDate: date, progressPercent: 42,
                           isOverdue: true, needsCheckIn: false, category: "health")
            ],
            activeCount: 3,
            overdueCount: 1,
            needsCheckInCount: 2,
            healthScore: 82,
            updatedAt: date,
            apexTitle: "Explore outdoors",
            alignmentScore: 64,
            todaysPrompt: "Where will you go next?",
            apexGoalId: apexID
        )

        let encoded = try WidgetSnapshotStore.makeEncoder().encode(snapshot)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertEqual(json["updatedAt"] as? String, "2025-01-01T00:00:00Z")
        XCTAssertNil(json["healthScore"], "healthScore must not be encoded into the App Group snapshot")

        let decoded = try WidgetSnapshotStore.makeDecoder().decode(WidgetSnapshot.self, from: encoded)
        XCTAssertEqual(decoded.goals.count, 1)
        let goal = try XCTUnwrap(decoded.goals.first)
        XCTAssertEqual(goal.title, "Run a marathon")
        XCTAssertEqual(goal.targetDate, date)
        XCTAssertEqual(goal.progressPercent, 42)
        XCTAssertTrue(goal.isOverdue)
        XCTAssertFalse(goal.needsCheckIn)
        XCTAssertEqual(goal.category, "health")
        XCTAssertEqual(decoded.activeCount, 3)
        XCTAssertEqual(decoded.overdueCount, 1)
        XCTAssertEqual(decoded.needsCheckInCount, 2)
        XCTAssertEqual(decoded.healthScore, 0)
        XCTAssertEqual(decoded.updatedAt, date)
        XCTAssertEqual(decoded.apexTitle, "Explore outdoors")
        XCTAssertEqual(decoded.alignmentScore, 64)
        XCTAssertEqual(decoded.todaysPrompt, "Where will you go next?")
        XCTAssertEqual(decoded.apexGoalId, apexID)
    }

    func testLegacyWidgetSnapshotDecodesWithoutAlignmentFields() throws {
        let legacy = """
        {
          "goals": [],
          "activeCount": 0,
          "overdueCount": 0,
          "needsCheckInCount": 0,
          "healthScore": 82,
          "updatedAt": "2025-01-01T00:00:00Z"
        }
        """

        let snapshot = try WidgetSnapshotStore.makeDecoder().decode(WidgetSnapshot.self, from: Data(legacy.utf8))
        XCTAssertEqual(snapshot.updatedAt, Date(timeIntervalSince1970: 1_735_689_600))
        XCTAssertEqual(snapshot.healthScore, 0)
        XCTAssertNil(snapshot.apexTitle)
        XCTAssertNil(snapshot.alignmentScore)
        XCTAssertNil(snapshot.todaysPrompt)
        XCTAssertNil(snapshot.apexGoalId)
    }

    func testFirstLoadSaveAndRemoteInstallPublish() async throws {
        let dir = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let local = dir.appendingPathComponent("local.json")
        let cloud = dir.appendingPathComponent("cloud.json")
        try encoded("A").write(to: cloud)
        let rec = Recorder()
        let store = DataStore(fixtureURLs: (local, cloud), widgetPublisher: { rec.record($0) })

        guard case .ready = await store.ensureLoaded() else { return XCTFail("Expected ready") }
        XCTAssertEqual(rec.all.last, ["A"], "first install from iCloud must publish")

        var edited = await store.getData()
        edited.goals = [Goal(title: "B")]
        let saved = await store.save(edited)
        XCTAssertTrue(saved)
        XCTAssertEqual(rec.all.last, ["B"])

        try encoded("C").write(to: cloud, options: .atomic)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(60)],
                                              ofItemAtPath: cloud.path)
        let before = rec.all.count
        let changed = await store.reloadIfNeeded()
        XCTAssertTrue(changed)
        let data = await store.getData()
        XCTAssertEqual(data.goals.first?.title, "C")
        XCTAssertEqual(rec.all.count, before + 1, "remote install must publish exactly once")
        XCTAssertEqual(rec.all.last, ["C"])
    }

    func testNothingPublishedWhileRecoveryIsNeeded() async throws {
        let dir = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let local = dir.appendingPathComponent("local.json")
        let cloud = dir.appendingPathComponent("cloud.json")
        try Data("not json".utf8).write(to: cloud)
        let rec = Recorder()
        let store = DataStore(
            fixtureURLs: (local, cloud),
            widgetPublisher: { rec.record($0) },
            widgetClearer: { rec.recordClear(); return true }
        )
        guard case .needsRecovery = await store.ensureLoaded() else { return XCTFail("Expected recovery") }
        await store.publishWidgetSnapshot()
        XCTAssertTrue(rec.all.isEmpty)
        XCTAssertEqual(rec.clearCount, 0, "unreadable recovery must not clear the widget snapshot")
    }

    func testAccountChangedRecoveryClearsInMemoryDataAndWidgetSnapshot() async throws {
        let dir = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let local = dir.appendingPathComponent("local.json")
        let accountACloud = dir.appendingPathComponent("accountA.json")
        let accountBCloud = dir.appendingPathComponent("accountB.json")
        try encoded("Account A Secret Goal").write(to: accountACloud)

        // First session loads Account A and stamps local ownership in StoreSyncHistory.
        let accountAStore = DataStore(fixtureURLs: (local, accountACloud))
        guard case .ready(let loadedA) = await accountAStore.ensureLoaded() else {
            return XCTFail("Expected Account A to load")
        }
        XCTAssertEqual(loadedA.goals.map(\.title), ["Account A Secret Goal"])

        // Cold launch under Account B hits .accountChanged recovery and must clear
        // in-memory data and purge the widget snapshot without publishing stale goals.
        let rec = Recorder()
        let accountBStore = DataStore(
            fixtureURLs: (local, accountBCloud),
            fixtureCloudStatus: { .notDownloaded },
            widgetPublisher: { rec.record($0) },
            widgetClearer: { rec.recordClear(); return true }
        )
        guard case .needsRecovery = await accountBStore.ensureLoaded() else {
            return XCTFail("Expected recovery on account switch")
        }
        let reason = await accountBStore.currentRecoveryReason()
        XCTAssertEqual(reason, .accountChanged)
        let inMemory = await accountBStore.getData()
        XCTAssertTrue(inMemory.goals.isEmpty, "in-memory data must be cleared on account switch")
        XCTAssertTrue(rec.all.isEmpty, "stale goals must not be published on account switch")
        XCTAssertEqual(rec.clearCount, 1, "widget snapshot must be cleared on account switch")
    }

    func testInvalidateICloudCachesClearsInMemoryDataAndWidgetSnapshot() async throws {
        let dir = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let local = dir.appendingPathComponent("local.json")
        let cloud = dir.appendingPathComponent("cloud.json")
        try encoded("Private Goal").write(to: cloud)

        final class CloudState: @unchecked Sendable {
            private let lock = NSLock()
            private var value: DataStore.CloudStatus = .current
            var status: DataStore.CloudStatus {
                get { lock.lock(); defer { lock.unlock() }; return value }
                set { lock.lock(); value = newValue; lock.unlock() }
            }
        }
        let cloudState = CloudState()
        let rec = Recorder()
        let store = DataStore(
            fixtureURLs: (local, cloud),
            fixtureCloudStatus: { cloudState.status },
            widgetPublisher: { rec.record($0) },
            widgetClearer: { rec.recordClear(); return true }
        )

        guard case .ready(let initial) = await store.ensureLoaded() else {
            return XCTFail("Expected ready")
        }
        XCTAssertEqual(initial.goals.map(\.title), ["Private Goal"])
        XCTAssertEqual(rec.clearCount, 0)

        // Simulate mid-session identity reset followed by an unverified cloud wait
        // (remove local file so waiting cannot fall back to a verified local copy).
        try FileManager.default.removeItem(at: local)
        cloudState.status = .notDownloaded
        await store.invalidateICloudCaches()

        XCTAssertEqual(rec.clearCount, 1, "invalidateICloudCaches must clear the widget snapshot")
        let afterReset = await store.getData()
        XCTAssertTrue(afterReset.goals.isEmpty, "in-memory data must be cleared by invalidateICloudCaches")
    }

    func testResetAllDataClearsWidgetSnapshot() async throws {
        let dir = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let local = dir.appendingPathComponent("local.json")
        let cloud = dir.appendingPathComponent("cloud.json")
        try encoded("Delete Me").write(to: cloud)

        let rec = Recorder()
        let store = DataStore(
            fixtureURLs: (local, cloud),
            widgetPublisher: { rec.record($0) },
            widgetClearer: { rec.recordClear(); return true }
        )
        guard case .ready = await store.ensureLoaded() else { return XCTFail("Expected ready") }
        let result = await store.resetAllDataDetailed()
        XCTAssertTrue(result.succeeded)
        XCTAssertFalse(result.cloudDataMayReturn)
        XCTAssertEqual(rec.clearCount, 1, "resetAllData must clear the widget snapshot")
    }

    func testSignedOutResetReportsPreviousCloudCopyWithoutDeletingIt() async throws {
        let dir = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let local = dir.appendingPathComponent("local.json")
        let cloud = dir.appendingPathComponent("cloud.json")
        let neverSynced = DataStore(fixtureURLs: (dir.appendingPathComponent("never-synced.json"), nil))
        let localReset = await neverSynced.resetAllDataDetailed()
        XCTAssertTrue(localReset.succeeded)
        XCTAssertFalse(localReset.cloudDataMayReturn)

        let synced = try encoded("Saved in iCloud")
        try synced.write(to: cloud)
        let online = DataStore(fixtureURLs: (local, cloud))
        guard case .ready = await online.ensureLoaded() else { return XCTFail("Expected initial sync") }
        let offline = DataStore(fixtureURLs: (local, nil))
        let result = await offline.resetAllDataDetailed()
        XCTAssertTrue(result.succeeded)
        XCTAssertTrue(result.cloudDataMayReturn)
        XCTAssertEqual(try Data(contentsOf: cloud), synced)
        XCTAssertFalse(try JSONDecoder().decode(AppData.self, from: Data(contentsOf: local)).hasUserData)

        let returned = DataStore(fixtureURLs: (local, cloud))
        guard case .ready(let restored) = await returned.ensureLoaded() else { return XCTFail("Expected cloud copy") }
        XCTAssertEqual(restored.goals.map(\.title), ["Saved in iCloud"])
    }

    func testResetBlocksLateMutationEvenIfWidgetCleanupFails() async throws {
        let dir = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let local = dir.appendingPathComponent("local.json")
        let store = DataStore(fixtureURLs: (local, nil), widgetClearer: { false })
        let generation = await store.resetGeneration
        let result = await store.resetAllDataDetailed()
        XCTAssertTrue(result.storeCleared)
        XCTAssertFalse(result.succeeded)
        let stale = await store.mutate(ifGeneration: generation) { data in
            data.bodyEntries.append(BodyEntry(date: "2026-01-01", weightLbs: 150))
            return (persist: true, result: true)
        }
        XCTAssertNil(stale)
        XCTAssertFalse(try JSONDecoder().decode(AppData.self, from: Data(contentsOf: local)).hasUserData)
    }

    func testMutationRetryCannotRepopulateAResetFromAnotherDevice() async throws {
        let dir = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let local = dir.appendingPathComponent("local.json")
        let cloud = dir.appendingPathComponent("cloud.json")
        let before = try encoded("Before reset")
        try before.write(to: cloud)
        let store = DataStore(fixtureURLs: (local, cloud))
        guard case .ready = await store.ensureLoaded() else { return XCTFail("Expected ready") }
        let generation = await store.resetGeneration
        let reset = try SharedStoreDocument.explicitReplacement(SharedStoreDocument.encoded(AppData.empty),
                                                                predecessor: before)
        try reset.write(to: cloud, options: .atomic)
        let result = await store.mutate(ifGeneration: generation) { data in
            data.bodyEntries.append(BodyEntry(date: "2026-01-01", weightLbs: 150))
            return (persist: true, result: true)
        }
        XCTAssertNil(result)
        XCTAssertEqual(try Data(contentsOf: cloud), reset)
        XCTAssertEqual(try Data(contentsOf: local), reset)
    }

    func testWidgetBridgeSerializesUpdateAndClearAndOmitsHealthScore() throws {
        let dir = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("widget-snapshot.json")

        var data = AppData.empty
        data.profile.birthDate = "1985-06-15"
        data.goals = [Goal(title: "Ship privacy fix")]

        final class ReloadCounter: @unchecked Sendable {
            private let lock = NSLock()
            private var events: [String] = []
            func append(_ e: String) { lock.lock(); events.append(e); lock.unlock() }
            var all: [String] { lock.lock(); defer { lock.unlock() }; return events }
        }
        let counter = ReloadCounter()

        // First write and verify healthScore is omitted from the serialized JSON.
        WidgetBridge.enqueueUpdate(data: data, to: url) { counter.append("update1") }
        WidgetBridge.drainForTesting()
        let raw = try Data(contentsOf: url)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: raw) as? [String: Any])
        XCTAssertNil(json["healthScore"], "widget snapshot must not persist personal healthScore")

        // Enqueue an update immediately followed by a clear: clear runs
        // synchronously on the serial queue after the queued update, so the
        // file is already removed before clear returns.
        WidgetBridge.enqueueUpdate(data: data, to: url) { counter.append("update2") }
        let cleared = WidgetBridge.clear(at: url) { counter.append("clear") }
        XCTAssertTrue(cleared)

        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path),
                       "clear enqueued after update must remove snapshot file before returning")
        XCTAssertEqual(counter.all, ["update1", "update2", "clear"])
    }

    func testInvalidateICloudCachesClearsWidgetSnapshotEvenInSampleDataMode() async throws {
        let dir = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let rec = Recorder()
        let store = DataStore(
            fixtureURLs: (dir.appendingPathComponent("local.json"), nil),
            widgetPublisher: { rec.record($0) },
            widgetClearer: { rec.recordClear(); return true }
        )
        await store.enableSampleDataMode()
        await store.invalidateICloudCaches()
        XCTAssertEqual(rec.clearCount, 1, "account switch must still clear stale widget snapshot in sample-data mode")
        XCTAssertTrue(rec.all.isEmpty, "sample-data mode must not publish widget snapshots")
    }

    func testFixtureStoreWithoutPublisherNeverPublishes() async throws {
        let dir = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = DataStore(fixtureURLs: (dir.appendingPathComponent("l.json"), nil))
        _ = await store.ensureLoaded()
        await store.publishWidgetSnapshot() // no-op, must not touch the app group
    }
}

#if os(iOS)
extension DataStoreWidgetPublishTests {
    @MainActor
    private struct ResettingHealthSource: HealthKitImportSource {
        enum Fetch: CaseIterable, Sendable { case latest, weightHistory, metrics }
        let beforeReturning: @MainActor (Fetch) async -> Void
        let isAvailable = true
        let authorizationRequestCompleted = true

        func latestValue(for identifier: HKQuantityTypeIdentifier, unit: HKUnit) async -> (value: Double, date: Date)? {
            guard identifier == .bodyMass else { return nil }
            await beforeReturning(.latest)
            return (150, Date())
        }

        func dailyStats(for identifier: HKQuantityTypeIdentifier, unit: HKUnit,
                        aggregation: HealthKitService.StatAggregation, from: Date, to: Date) async -> [(date: Date, value: Double)] {
            guard identifier == .bodyMass else { return [] }
            await beforeReturning(.weightHistory)
            return [(from, 149)]
        }

        func dailySleepStages(from: Date, to: Date) async -> SleepEngine.Nights {
            await beforeReturning(.metrics)
            return .init(nights: [.init(date: to, totalHours: 8, deepHours: nil, remHours: nil, coreHours: nil)])
        }

        func dailyMindfulMinutes(from: Date, to: Date) async -> [(date: Date, value: Double)] { [] }
    }

    @MainActor
    func testResetDuringEachHealthFetchKeepsBothStoresAndWidgetClear() async throws {
        for stage in ResettingHealthSource.Fetch.allCases {
            let dir = try makeDirectory()
            let suite = "HealthReset-\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer {
                try? FileManager.default.removeItem(at: dir)
                defaults.removePersistentDomain(forName: suite)
            }
            let local = dir.appendingPathComponent("local.json")
            let cloud = dir.appendingPathComponent("cloud.json")
            try encoded("Before reset").write(to: cloud)
            let rec = Recorder()
            let store = DataStore(fixtureURLs: (local, cloud), widgetPublisher: { rec.record($0) },
                                  widgetClearer: { rec.recordClear(); return true })
            guard case .ready = await store.ensureLoaded() else { return XCTFail("Expected ready") }

            // Reset inside the query and let the suspended importer resume.
            // Deliberately skip UI cancellation to exercise the actor guard.
            var publicationsAtReset: Int?
            let source = ResettingHealthSource { fetch in
                guard fetch == stage, publicationsAtReset == nil else { return }
                let reset = await store.resetAllDataDetailed()
                XCTAssertTrue(reset.succeeded)
                publicationsAtReset = rec.all.count
            }
            let sync = HealthKitSync(hk: source, store: store, defaults: defaults)
            let generation = await store.resetGeneration
            await sync.syncAll(generation: generation)
            XCTAssertEqual(rec.clearCount, 1)
            XCTAssertEqual(publicationsAtReset, rec.all.count)
            for url in [local, cloud] {
                let cleared = try JSONDecoder().decode(AppData.self, from: Data(contentsOf: url))
                XCTAssertFalse(cleared.hasUserData, "\(stage)")
                XCTAssertEqual(cleared.profile, AppData.empty.profile)
            }
            XCTAssertNil(sync.lastSuccessfulSync)
            let repairs = [HealthKitSync.HistoryRepair.partialDays, .sleepNights]
            for repair in repairs { XCTAssertNil(defaults.object(forKey: repair.repairedFromKey)) }

            // A request still awaiting authorization when reset happened
            // cannot start, but an immediate fresh request must get through.
            await sync.syncAll(generation: generation)
            XCTAssertNil(sync.lastSuccessfulSync)
            await sync.syncAll(generation: store.resetGeneration, throttled: true)
            XCTAssertNotNil(sync.lastSuccessfulSync)
            let fresh = await store.getData()
            XCTAssertEqual(fresh.bodyEntries.count, 2)
            XCTAssertEqual(fresh.healthMetrics.first?.sleepHours, 8)
            for repair in repairs { XCTAssertNotNil(defaults.object(forKey: repair.repairedFromKey)) }
            sync.clearAfterReset()
            XCTAssertNil(sync.lastSuccessfulSync)
            for repair in repairs { XCTAssertNil(defaults.object(forKey: repair.repairedFromKey)) }
        }
    }
}
#endif
