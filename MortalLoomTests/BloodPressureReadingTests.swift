import XCTest
#if os(iOS)
import HealthKit
#endif
@testable import MortalLoom

final class BloodPressureReadingTests: XCTestCase {
    private let morning = BloodPressureReading(date: "2026-12-27", time: "07:30", systolic: 142, diastolic: 91)
    private let evening = BloodPressureReading(date: "2026-12-27", time: "21:05", systolic: 121, diastolic: 79)
    private let imported = HealthMetricEntry(date: "2026-12-27",
                                             bloodPressureSystolic: 130, bloodPressureDiastolic: 85)

    override func setUp() async throws {
        try await super.setUp()
        await DataStore.shared.enableSampleDataMode()
        await DataStore.shared.setInMemory(.empty)
    }

    override func tearDown() async throws {
        await DataStore.shared.setInMemory(.empty)
        try await super.tearDown()
    }

    func testSameDayReadingsSurviveImportExportAndDelete() async throws {
        let store = DataStore.shared
        // Appended newest first to show that order comes from the time.
        await store.addBloodPressureReading(evening)
        await store.addBloodPressureReading(morning)
        var sample = imported
        sample.recordImportedBloodPressure()
        await store.upsertHealthMetrics([sample])

        var data = await store.getData()
        XCTAssertEqual(data.bloodPressureReadings, [evening, morning])
        var series = CardioFitnessEngine.bloodPressureSeries(metrics: data.healthMetrics,
                                                             readings: data.bloodPressureReadings)
        XCTAssertEqual(series.map(\.systolic), [142, 121])
        let exportedBytes = await store.exportData()
        let exported = try JSONDecoder().decode(AppData.self, from: XCTUnwrap(exportedBytes))
        XCTAssertEqual(exported.bloodPressureReadings, [evening, morning])

        await store.removeBloodPressureReading(id: morning.id)
        await store.removeBloodPressureReading(id: evening.id)
        data = await store.getData()
        XCTAssertTrue(data.bloodPressureReadings.isEmpty)
        series = CardioFitnessEngine.bloodPressureSeries(metrics: data.healthMetrics,
                                                         readings: data.bloodPressureReadings)
        XCTAssertEqual(series.map(\.systolic), [130])
    }

    #if os(iOS)
    @MainActor
    func testBuild63ManualPressureSurvivesRepeatedHistoryRepairsAndRelaunches() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = "BloodPressureRepair-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: dir)
            defaults.removePersistentDomain(forName: suite)
        }

        // Build 63's Body form wrote the daily fields directly. No separate
        // readings array or import records existed in the saved file.
        let local = dir.appendingPathComponent("MortalLoom.json")
        let id = UUID()
        try Data("""
        {
          "profile": {"lifestyle": {"smokingStatus":"never", "exerciseMinutesPerWeek":150,
            "sleepHoursPerNight":7.5, "dietQuality":"good", "stressLevel":"moderate"}},
          "alcoholDrinks":[], "alcoholPresets":[], "nicotineEntries":[], "nicotinePresets":[],
          "bloodTests":[], "eyeExams":[], "epigeneticTests":[],
          "healthMetrics":[{"id":"\(id.uuidString)", "date":"2025-03-04", "steps":100,
            "bloodPressureSystolic":130, "bloodPressureDiastolic":85}]
        }
        """.utf8).write(to: local)

        let expected = HealthMetricEntry(id: id, date: "2025-03-04", steps: 9_000,
                                         bloodPressureSystolic: 130, bloodPressureDiastolic: 85)
        let day = try XCTUnwrap(DateFormatting.dateFromString(expected.date))
        let now = try XCTUnwrap(DateFormatting.dateFromString("2026-12-27"))
        // Steps should be repaired once. Even later changes in Apple Health
        // must leave the saved pressure and its unknown origin alone.
        for (diastolic, shouldChange) in [(80.0, true), (80.0, false), (76.0, false)] {
            let store = DataStore(fixtureURLs: (local, nil))
            _ = await store.ensureLoaded()
            let sample = HealthKitSync.buildImport(
                quantities: [.bloodPressureSystolic: [(day, 130)], .bloodPressureDiastolic: [(day, diastolic)],
                             .stepCount: [(day, 9_000)]], mindful: [], sleep: .init(), now: now)
            let changed = await HealthKitSync.saveImport(
                sample.metrics, avgSleep: nil, weeklyMinutes: nil, windowStart: day,
                store: store, defaults: defaults, now: now)
            XCTAssertEqual(changed, shouldChange)
            let saved = try JSONDecoder().decode(AppData.self, from: Data(contentsOf: local))
            XCTAssertEqual(saved.healthMetrics, [expected])
            XCTAssertTrue(saved.bloodPressureReadings.isEmpty)
        }
    }
    #endif

    func testSeriesKeepsOtherDaysAndSkipsUndisplayableValues() {
        let earlier = HealthMetricEntry(date: "2026-12-26",
                                        bloodPressureSystolic: 118, bloodPressureDiastolic: 76)
        let huge = BloodPressureReading(date: "2026-12-26", systolic: 1e300, diastolic: 80)
        let series = CardioFitnessEngine.bloodPressureSeries(metrics: [imported, earlier],
                                                             readings: [morning, huge])
        XCTAssertEqual(series.map(\.systolic), [118, 142])
    }

    func testFileWithoutKeyOpensAndCountsReadingsOnceAdded() throws {
        var old = AppData.empty
        old.healthMetrics = [imported]
        var object = try XCTUnwrap(JSONSerialization.jsonObject(
            with: SharedStoreDocument.encoded(old)) as? [String: Any])
        object.removeValue(forKey: "bloodPressureReadings")
        var decoded = try JSONDecoder().decode(AppData.self,
                                               from: JSONSerialization.data(withJSONObject: object))

        XCTAssertTrue(decoded.bloodPressureReadings.isEmpty)
        XCTAssertEqual(CardioFitnessEngine.bloodPressureSeries(
            metrics: decoded.healthMetrics, readings: []).map(\.systolic), [130])
        decoded.healthMetrics = []
        XCTAssertFalse(decoded.hasUserData)
        decoded.bloodPressureReadings = [morning]
        XCTAssertTrue(decoded.hasUserData)
    }

    func testReadingsFromTwoDevicesMergeOverAFileWithoutTheKey() throws {
        var object = try XCTUnwrap(JSONSerialization.jsonObject(
            with: SharedStoreDocument.encoded(AppData.empty)) as? [String: Any])
        object.removeValue(forKey: "bloodPressureReadings")
        let base = try JSONSerialization.data(withJSONObject: object)
        func device(adding reading: BloodPressureReading) throws -> Data {
            var data = AppData.empty
            data.bloodPressureReadings = [reading]
            return try SharedStoreDocument.applyingNativeChange(
                from: SharedStoreDocument.encoded(AppData.empty),
                to: SharedStoreDocument.encoded(data), over: base)
        }

        let merged = try SharedStoreDocument.merge(base: base, local: device(adding: morning),
                                                   cloud: device(adding: evening))
        let readings = try JSONDecoder().decode(AppData.self, from: merged).bloodPressureReadings

        XCTAssertEqual(Set(readings.map(\.id)), [morning.id, evening.id])
        XCTAssertEqual(readings.count, 2)
    }
}
