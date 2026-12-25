import XCTest
@testable import MortalLoom

final class DataStoreWidgetPublishTests: XCTestCase {
    private final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var titles: [[String]] = []
        func record(_ d: AppData) { lock.lock(); titles.append(d.goals.map(\.title)); lock.unlock() }
        var all: [[String]] { lock.lock(); defer { lock.unlock() }; return titles }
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
        XCTAssertEqual(decoded.healthScore, 82)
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
        XCTAssertEqual(snapshot.healthScore, 82)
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
        let store = DataStore(fixtureURLs: (local, cloud), widgetPublisher: { rec.record($0) })
        guard case .needsRecovery = await store.ensureLoaded() else { return XCTFail("Expected recovery") }
        await store.publishWidgetSnapshot()
        XCTAssertTrue(rec.all.isEmpty)
    }

    func testFixtureStoreWithoutPublisherNeverPublishes() async throws {
        let dir = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = DataStore(fixtureURLs: (dir.appendingPathComponent("l.json"), nil))
        _ = await store.ensureLoaded()
        await store.publishWidgetSnapshot() // no-op, must not touch the app group
    }
}
