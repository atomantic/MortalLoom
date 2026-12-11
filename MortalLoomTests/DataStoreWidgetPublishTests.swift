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
