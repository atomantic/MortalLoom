import XCTest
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
        await store.upsertHealthMetrics([imported])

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
