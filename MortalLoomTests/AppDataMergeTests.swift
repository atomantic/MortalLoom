import XCTest
@testable import MortalLoom

/// Exercise the same three-way document merge as DataStore. A common ancestor
/// distinguishes a new record from a deletion, and conflicting edits must be
/// surfaced for recovery. The raw document also carries fields outside AppData.
final class AppDataMergeTests: XCTestCase {
    private func merge(base: AppData = .empty, local: AppData, cloud: AppData) throws -> AppData {
        let bytes = try SharedStoreDocument.merge(
            base: SharedStoreDocument.encoded(base),
            local: SharedStoreDocument.encoded(local),
            cloud: SharedStoreDocument.encoded(cloud)
        )
        return try JSONDecoder().decode(AppData.self, from: bytes)
    }

    private func drink(_ name: String) -> AlcoholDrink {
        AlcoholDrink(name: name, oz: 12, abv: 5, date: "2026-04-01")
    }

    private func withDrinks(_ drinks: [AlcoholDrink]) -> AppData {
        var data = AppData.empty
        data.alcoholDrinks = drinks
        return data
    }

    func testDefaultPresetIDsAreStableAndUniqueAcrossTrackers() {
        let ids = AlcoholPreset.defaults.map(\.id)
            + NicotinePreset.defaults.map(\.id)
            + SaunaPreset.defaults.map(\.id)
        let expectedIDs = ["01", "02", "03", "04", "05", "06", "07", "08", "09", "0A", "0B"]
            .map { "A3C514BE-7731-431B-9D5F-0B73A1EA10\($0)" }
        XCTAssertEqual(ids.map(\.uuidString), expectedIDs)
        XCTAssertEqual(Set(ids).count, 11)
    }

    func testIndependentlySeededStoresMergeWithoutDuplicatingDefaultPresets() throws {
        let seed = try SharedStoreDocument.encoded(AppData.empty)
        var local = try JSONDecoder().decode(AppData.self, from: seed)
        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: seed) as? [String: Any])
        legacy.removeValue(forKey: "saunaPresets")
        let legacyBytes = try JSONSerialization.data(withJSONObject: legacy)
        var cloud = try JSONDecoder().decode(AppData.self, from: legacyBytes)
        XCTAssertEqual(try SharedStoreDocument.encoded(cloud), seed)

        local.alcoholPresets[0].name = "Local beer"
        cloud.nicotinePresets[0].name = "Cloud pouch"
        cloud.saunaPresets[0].durationMinutes += 5

        let result = try merge(local: local, cloud: cloud)
        XCTAssertEqual(result.alcoholPresets, local.alcoholPresets)
        XCTAssertEqual(result.nicotinePresets, cloud.nicotinePresets)
        XCTAssertEqual(result.saunaPresets, cloud.saunaPresets)
    }

    func testConcurrentDrinkInsertsKeepBothRecordsEvenWithIdenticalValues() throws {
        let a = drink("IPA")
        let b = drink("IPA")
        let result = try merge(local: withDrinks([a]), cloud: withDrinks([b]))
        XCTAssertEqual(result.alcoholDrinks.count, 2)
        XCTAssertTrue(result.alcoholDrinks.contains(a))
        XCTAssertTrue(result.alcoholDrinks.contains(b))
    }

    func testConcurrentNicotineInsertsKeepBothRecords() throws {
        let a = NicotineEntry(product: "Gum", mgPerUnit: 2, date: "2026-04-01")
        let b = NicotineEntry(product: "Patch", mgPerUnit: 6, date: "2026-04-01")
        var local = AppData.empty
        var cloud = AppData.empty
        local.nicotineEntries = [a]
        cloud.nicotineEntries = [b]

        let result = try merge(local: local, cloud: cloud)
        XCTAssertEqual(result.nicotineEntries.count, 2)
        XCTAssertTrue(result.nicotineEntries.contains(a))
        XCTAssertTrue(result.nicotineEntries.contains(b))
    }

    func testCloudEditToUnchangedLocalDrinkReplacesSingleRecord() throws {
        let base = withDrinks([drink("IPA")])
        var cloud = base
        cloud.alcoholDrinks[0].name = "IPA DOUBLE"
        cloud.alcoholDrinks[0].oz = 16
        cloud.alcoholDrinks[0].count = 2

        let result = try merge(base: base, local: base, cloud: cloud)
        XCTAssertEqual(result.alcoholDrinks, cloud.alcoholDrinks)
    }

    func testCompetingEditsToSameDrinkFieldRequireRecovery() {
        let base = withDrinks([drink("IPA")])
        var local = base
        var cloud = base
        local.alcoholDrinks[0].count = 2
        cloud.alcoholDrinks[0].count = 3

        XCTAssertThrowsError(try merge(base: base, local: local, cloud: cloud)) {
            XCTAssertTrue($0 is SharedStoreDocument.Conflict)
        }
    }

    func testEitherWriterCanAddRecordsToAnEmptyStore() throws {
        let data = withDrinks([drink("IPA"), drink("Stout")])
        XCTAssertEqual(try merge(local: .empty, cloud: data).alcoholDrinks, data.alcoholDrinks)
        XCTAssertEqual(try merge(local: data, cloud: .empty).alcoholDrinks, data.alcoholDrinks)
    }

    func testOlderCloudSnapshotCannotEraseNewLocalEntries() throws {
        // The phone still has the two records shared with the Mac. Changes
        // elsewhere in the phone's document must preserve all eight additions.
        let drinks = (0..<10).map { drink("Drink \($0)") }
        let base = withDrinks(Array(drinks.prefix(2)))
        var cloud = base
        cloud.profile.countdownMode = .lev

        let result = try merge(base: base, local: withDrinks(drinks), cloud: cloud)
        XCTAssertEqual(result.alcoholDrinks, drinks)
        XCTAssertEqual(result.profile.countdownMode, .lev)
    }

    func testDeletionSurvivesConcurrentAdditionFromEitherWriter() throws {
        let removed = drink("IPA")
        let added = drink("Stout")
        let base = withDrinks([removed])
        let extended = withDrinks([removed, added])

        let deletedLocally = try merge(base: base, local: .empty, cloud: extended)
        let deletedRemotely = try merge(base: base, local: extended, cloud: .empty)
        XCTAssertEqual(deletedLocally.alcoholDrinks, [added])
        XCTAssertEqual(deletedRemotely.alcoholDrinks, [added])
    }

    func testDeletingAnIndependentlyEditedRecordRequiresRecovery() {
        let base = withDrinks([drink("IPA")])
        var edited = base
        edited.alcoholDrinks[0].count = 2

        XCTAssertThrowsError(try merge(base: base, local: .empty, cloud: edited)) {
            XCTAssertTrue($0 is SharedStoreDocument.Conflict)
        }
        XCTAssertThrowsError(try merge(base: base, local: edited, cloud: .empty)) {
            XCTAssertTrue($0 is SharedStoreDocument.Conflict)
        }
    }

    // Health metrics are keyed by day. DataStoreRecoveryTests covers concurrent
    // inserts with different UUIDs on the same day. Here the day already exists.
    func testEditsToExistingDayCombineIndependentMeasurements() throws {
        var base = AppData.empty
        base.healthMetrics = [HealthMetricEntry(date: "2026-04-01", hrv: 50, steps: 5000)]
        var local = base
        var cloud = base
        local.healthMetrics[0].hrv = 55
        cloud.healthMetrics[0].steps = 8000

        let result = try merge(base: base, local: local, cloud: cloud)
        var expected = base.healthMetrics[0]
        expected.hrv = 55
        expected.steps = 8000
        XCTAssertEqual(result.healthMetrics, [expected])
    }

    func testMetricsOnDifferentDatesSurviveEvenWhenUUIDMatches() throws {
        let id = UUID()
        let a = HealthMetricEntry(id: id, date: "2026-04-01", hrv: 50)
        let b = HealthMetricEntry(id: id, date: "2026-04-02", hrv: 55)
        var local = AppData.empty
        var cloud = AppData.empty
        local.healthMetrics = [a]
        cloud.healthMetrics = [b]

        let result = try merge(local: local, cloud: cloud)
        XCTAssertEqual(result.healthMetrics.sorted { $0.date < $1.date }, [a, b])
    }

    func testProfileEditsMergeIncludingAnExplicitReturnToDefault() throws {
        var base = AppData.empty
        base.profile.birthDate = "1980-01-01"
        base.profile.lifestyle.exerciseMinutesPerWeek = 90
        var local = base
        var cloud = base
        local.profile.lifestyle.exerciseMinutesPerWeek = LifestyleData.default.exerciseMinutesPerWeek
        cloud.profile.birthDate = "1979-07-31"

        let result = try merge(base: base, local: local, cloud: cloud)
        XCTAssertEqual(result.profile.birthDate, "1979-07-31")
        XCTAssertEqual(result.profile.lifestyle.exerciseMinutesPerWeek, LifestyleData.default.exerciseMinutesPerWeek)
    }

    func testMissingProfileValueDistinguishesNoEditFromExplicitRemoval() throws {
        var local = AppData.empty
        local.profile.birthDate = "1979-07-31"
        local.profile.biologicalSex = .male
        let unchanged = try merge(local: local, cloud: .empty)
        XCTAssertEqual(unchanged.profile, local.profile)

        var cloud = local
        cloud.profile.birthDate = nil
        let cleared = try merge(base: local, local: local, cloud: cloud)
        XCTAssertNil(cleared.profile.birthDate)
        XCTAssertEqual(cleared.profile.biologicalSex, .male)
    }

    func testConcurrentDonationInsertsKeepBothRecords() throws {
        let a = BloodDonation(donationType: .wholeBlood, volumeML: 500, date: "2026-03-01")
        let b = BloodDonation(donationType: .plasma, volumeML: 700, date: "2026-04-01")
        var local = AppData.empty
        var cloud = AppData.empty
        local.bloodDonations = [a]
        cloud.bloodDonations = [b]

        let result = try merge(local: local, cloud: cloud)
        XCTAssertEqual(result.bloodDonations.count, 2)
        XCTAssertTrue(result.bloodDonations.contains(a))
        XCTAssertTrue(result.bloodDonations.contains(b))
    }

    func testIndependentDonationEditsCombineOnTheSameRecord() throws {
        var base = AppData.empty
        base.bloodDonations = [BloodDonation(donationType: .wholeBlood, volumeML: 500, date: "2026-03-01")]
        var local = base
        var cloud = base
        local.bloodDonations[0].location = "Community Blood Drive"
        cloud.bloodDonations[0].volumeML = 480

        let result = try merge(base: base, local: local, cloud: cloud)
        var expected = base.bloodDonations[0]
        expected.location = "Community Blood Drive"
        expected.volumeML = 480
        XCTAssertEqual(result.bloodDonations, [expected])
    }

    func testConcurrentOpaqueFieldsSurviveDocumentMerge() throws {
        // Decoding as AppData before merging would erase these extensions.
        let bytes = try SharedStoreDocument.merge(
            base: Data(#"{"extension":{"origin":"PortOS"}}"#.utf8),
            local: Data(#"{"extension":{"origin":"PortOS","local":true}}"#.utf8),
            cloud: Data(#"{"extension":{"origin":"PortOS","cloud":[1,2]}}"#.utf8)
        )
        let expected = Data(#"{"extension":{"origin":"PortOS","local":true,"cloud":[1,2]}}"#.utf8)
        XCTAssertEqual(try SharedStoreDocument.parse(bytes), try SharedStoreDocument.parse(expected))
    }
}
