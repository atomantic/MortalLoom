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

    func testHealthMetricDeduplicatedByDatePreservesFirstSeenOrderAndMergesDuplicates() {
        let firstID = UUID()
        let secondID = UUID()
        let entries = [
            HealthMetricEntry(id: firstID, date: "2026-04-05", hrv: 50, steps: 4000),
            HealthMetricEntry(date: "2026-04-01", steps: 7000),
            HealthMetricEntry(date: "2026-04-03", sleepHours: 7.5),
            HealthMetricEntry(id: secondID, date: "2026-04-05", steps: 6500, sleepHours: 8.0),
            HealthMetricEntry(date: "2026-04-02", restingHeartRate: 54),
            HealthMetricEntry(date: "2026-04-04", vo2Max: 44)
        ]

        let deduped = HealthMetricEntry.deduplicatedByDate(entries)
        XCTAssertEqual(
            deduped.map(\.date),
            ["2026-04-05", "2026-04-01", "2026-04-03", "2026-04-02", "2026-04-04"]
        )
        XCTAssertEqual(deduped[0].id, firstID)
        XCTAssertEqual(deduped[0].hrv, 50)
        XCTAssertEqual(deduped[0].steps, 6500)
        XCTAssertEqual(deduped[0].sleepHours, 8.0)
    }

    func testHealthMetricsMergeIgnoresPermutationOrderAndSortsByDate() throws {
        let d1 = HealthMetricEntry(date: "2026-04-01", hrv: 50, steps: 5000)
        let d2 = HealthMetricEntry(date: "2026-04-02", hrv: 52, steps: 6000)
        let d3 = HealthMetricEntry(date: "2026-04-03", hrv: 54, steps: 7000)
        let d4 = HealthMetricEntry(date: "2026-04-04", hrv: 56, steps: 8000)
        let d5 = HealthMetricEntry(date: "2026-04-05", hrv: 58, steps: 9000)

        var base = AppData.empty
        base.healthMetrics = [d1, d2, d3, d4, d5]

        var localD1 = d1
        localD1.hrv = 61
        let localAdded = HealthMetricEntry(date: "2026-04-06", steps: 10_000)
        var local = AppData.empty
        local.healthMetrics = [d4, localD1, d5, localAdded, d2, d3]

        var cloudD3 = d3
        cloudD3.steps = 7500
        let cloudAdded = HealthMetricEntry(date: "2026-04-00", sleepHours: 7.8)
        var cloud = AppData.empty
        cloud.healthMetrics = [d5, cloudAdded, d2, d1, d4, cloudD3]

        let bytes = try SharedStoreDocument.merge(
            base: SharedStoreDocument.encoded(base),
            local: SharedStoreDocument.encoded(local),
            cloud: SharedStoreDocument.encoded(cloud)
        )
        let rawDoc = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        let rawMetrics = try XCTUnwrap(rawDoc["healthMetrics"] as? [[String: Any]])
        let rawDates = rawMetrics.compactMap { $0["date"] as? String }
        XCTAssertEqual(
            rawDates,
            ["2026-04-00", "2026-04-01", "2026-04-02", "2026-04-03", "2026-04-04", "2026-04-05", "2026-04-06"]
        )

        let decoded = try JSONDecoder().decode(AppData.self, from: bytes)
        XCTAssertEqual(decoded.healthMetrics.map(\.date), rawDates)
        XCTAssertEqual(decoded.healthMetrics.first { $0.date == "2026-04-01" }?.hrv, 61)
        XCTAssertEqual(decoded.healthMetrics.first { $0.date == "2026-04-03" }?.steps, 7500)
        XCTAssertEqual(decoded.healthMetrics.first { $0.date == "2026-04-00" }?.sleepHours, 7.8)
        XCTAssertEqual(decoded.healthMetrics.first { $0.date == "2026-04-06" }?.steps, 10_000)
    }

    func testOverlayRejectsMalformedRawHealthMetricsRow() throws {
        let before = AppData.empty
        var after = AppData.empty
        after.healthMetrics = [HealthMetricEntry(date: "2026-04-01", steps: 5000)]

        let raw = Data(#"{"healthMetrics":[{"steps":1234}]}"#.utf8)
        XCTAssertThrowsError(try SharedStoreDocument.applyingNativeChange(
            from: SharedStoreDocument.encoded(before),
            to: SharedStoreDocument.encoded(after),
            over: raw
        )) {
            XCTAssertTrue($0 is SharedStoreDocument.Conflict)
        }
    }

    func testOverlayRejectsConflictingUnknownExtensionOnDuplicateHealthMetricRows() throws {
        let id1 = UUID()
        let id2 = UUID()
        var before = AppData.empty
        before.healthMetrics = [HealthMetricEntry(id: id1, date: "2026-04-01", hrv: 60, steps: 6500)]
        var after = before
        after.healthMetrics.append(HealthMetricEntry(date: "2026-04-02", steps: 8000))

        let conflictingRaw = Data("""
        {
          "healthMetrics": [
            {"id":"\(id1.uuidString)","date":"2026-04-01","steps":5000,"portOSNote":"first"},
            {"id":"\(id2.uuidString)","date":"2026-04-01","steps":6500,"hrv":60,"portOSNote":"second"}
          ]
        }
        """.utf8)
        XCTAssertThrowsError(try SharedStoreDocument.applyingNativeChange(
            from: SharedStoreDocument.encoded(before),
            to: SharedStoreDocument.encoded(after),
            over: conflictingRaw
        )) {
            XCTAssertTrue($0 is SharedStoreDocument.Conflict)
        }

        let nullThenValueRaw = Data("""
        {
          "healthMetrics": [
            {"id":"\(id1.uuidString)","date":"2026-04-01","steps":5000,"portOSNote":null},
            {"id":"\(id2.uuidString)","date":"2026-04-01","steps":6500,"hrv":60,"portOSNote":"value"}
          ]
        }
        """.utf8)
        XCTAssertThrowsError(try SharedStoreDocument.applyingNativeChange(
            from: SharedStoreDocument.encoded(before),
            to: SharedStoreDocument.encoded(after),
            over: nullThenValueRaw
        )) {
            XCTAssertTrue($0 is SharedStoreDocument.Conflict)
        }

        let valueThenNullRaw = Data("""
        {
          "healthMetrics": [
            {"id":"\(id1.uuidString)","date":"2026-04-01","steps":5000,"portOSNote":"value"},
            {"id":"\(id2.uuidString)","date":"2026-04-01","steps":6500,"hrv":60,"portOSNote":null}
          ]
        }
        """.utf8)
        XCTAssertThrowsError(try SharedStoreDocument.applyingNativeChange(
            from: SharedStoreDocument.encoded(before),
            to: SharedStoreDocument.encoded(after),
            over: valueThenNullRaw
        )) {
            XCTAssertTrue($0 is SharedStoreDocument.Conflict)
        }

        let matchingRaw = Data("""
        {
          "healthMetrics": [
            {"id":"\(id1.uuidString)","date":"2026-04-01","steps":5000,"portOSNote":"same"},
            {"id":"\(id2.uuidString)","date":"2026-04-01","steps":6500,"hrv":60,"portOSNote":"same"}
          ]
        }
        """.utf8)
        let merged = try SharedStoreDocument.applyingNativeChange(
            from: SharedStoreDocument.encoded(before),
            to: SharedStoreDocument.encoded(after),
            over: matchingRaw
        )
        let doc = try XCTUnwrap(JSONSerialization.jsonObject(with: merged) as? [String: Any])
        let metrics = try XCTUnwrap(doc["healthMetrics"] as? [[String: Any]])
        let row = try XCTUnwrap(metrics.first { ($0["date"] as? String) == "2026-04-01" })
        XCTAssertEqual(row["steps"] as? Double, 6500)
        XCTAssertEqual(row["portOSNote"] as? String, "same")
    }

    func testMergeReconcilesIndependentEditsFromLegacyDuplicateDateBase() throws {
        let id1 = UUID()
        let id2 = UUID()
        let base = Data("""
        {
          "healthMetrics": [
            {"id":"\(id1.uuidString)","date":"2026-04-01","steps":5000,"portOSOrigin":"legacy"},
            {"id":"\(id2.uuidString)","date":"2026-04-01","hrv":60,"portOSDevice":"watch"}
          ]
        }
        """.utf8)
        let local = Data("""
        {
          "healthMetrics": [
            {"id":"\(id1.uuidString)","date":"2026-04-01","steps":7000,"hrv":60,"portOSOrigin":"legacy","portOSDevice":"watch"},
            {"id":"\(UUID().uuidString)","date":"2026-04-02","steps":8000}
          ]
        }
        """.utf8)
        let cloud = Data("""
        {
          "healthMetrics": [
            {"id":"\(id1.uuidString)","date":"2026-04-01","steps":5000,"hrv":65,"portOSOrigin":"legacy","portOSDevice":"watch"},
            {"id":"\(UUID().uuidString)","date":"2026-04-03","sleepHours":7.5}
          ]
        }
        """.utf8)

        let merged = try SharedStoreDocument.merge(base: base, local: local, cloud: cloud)
        let doc = try XCTUnwrap(JSONSerialization.jsonObject(with: merged) as? [String: Any])
        let metrics = try XCTUnwrap(doc["healthMetrics"] as? [[String: Any]])
        XCTAssertEqual(metrics.compactMap { $0["date"] as? String }, ["2026-04-01", "2026-04-02", "2026-04-03"])
        XCTAssertEqual(metrics[0]["id"] as? String, id1.uuidString)
        XCTAssertEqual(metrics[0]["steps"] as? Double, 7000)
        XCTAssertEqual(metrics[0]["hrv"] as? Double, 65)
        XCTAssertEqual(metrics[0]["portOSOrigin"] as? String, "legacy")
        XCTAssertEqual(metrics[0]["portOSDevice"] as? String, "watch")
        XCTAssertEqual(metrics[1]["steps"] as? Double, 8000)
        XCTAssertEqual(metrics[2]["sleepHours"] as? Double, 7.5)
    }

    func testNestedExtensionHealthMetricsArrayDoesNotCollapseSameDateRows() throws {
        let id1 = UUID()
        let id2 = UUID()
        let id3 = UUID()
        let base = Data("""
        {
          "extension": {
            "healthMetrics": [
              {"id":"\(id1.uuidString)","date":"2026-04-01","steps":1000}
            ]
          }
        }
        """.utf8)
        let local = Data("""
        {
          "extension": {
            "healthMetrics": [
              {"id":"\(id1.uuidString)","date":"2026-04-01","steps":1000},
              {"id":"\(id2.uuidString)","date":"2026-04-01","steps":2000}
            ]
          }
        }
        """.utf8)
        let cloud = Data("""
        {
          "extension": {
            "healthMetrics": [
              {"id":"\(id1.uuidString)","date":"2026-04-01","steps":1000},
              {"id":"\(id3.uuidString)","date":"2026-04-01","steps":3000}
            ]
          }
        }
        """.utf8)

        let merged = try SharedStoreDocument.merge(base: base, local: local, cloud: cloud)
        let doc = try XCTUnwrap(JSONSerialization.jsonObject(with: merged) as? [String: Any])
        let ext = try XCTUnwrap(doc["extension"] as? [String: Any])
        let rows = try XCTUnwrap(ext["healthMetrics"] as? [[String: Any]])
        XCTAssertEqual(rows.count, 3)
        XCTAssertEqual(Set(rows.compactMap { $0["id"] as? String }), Set([id1.uuidString, id2.uuidString, id3.uuidString]))
    }

    func testOneSidedHealthMetricsPermutationMergesInSortedDateOrder() throws {
        let d1 = HealthMetricEntry(date: "2026-04-01", steps: 5000)
        let d2 = HealthMetricEntry(date: "2026-04-02", steps: 6000)
        let d3 = HealthMetricEntry(date: "2026-04-03", steps: 7000)

        var base = AppData.empty
        base.healthMetrics = [d1, d2, d3]
        var local = base
        local.healthMetrics = [d3, d1, d2]

        let bytes = try SharedStoreDocument.merge(
            base: SharedStoreDocument.encoded(base),
            local: SharedStoreDocument.encoded(local),
            cloud: SharedStoreDocument.encoded(base)
        )
        let rawDoc = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        let rawMetrics = try XCTUnwrap(rawDoc["healthMetrics"] as? [[String: Any]])
        XCTAssertEqual(rawMetrics.compactMap { $0["date"] as? String }, ["2026-04-01", "2026-04-02", "2026-04-03"])
    }

    func testNestedDateKeyedHealthMetricsWithoutUUIDsStillMergesByDate() throws {
        let base = Data("""
        {
          "extension": {
            "healthMetrics": [
              {"date":"2026-04-01","steps":1000},
              {"date":"2026-04-02","steps":2000}
            ]
          }
        }
        """.utf8)
        let local = Data("""
        {
          "extension": {
            "healthMetrics": [
              {"date":"2026-04-01","steps":1500},
              {"date":"2026-04-02","steps":2000}
            ]
          }
        }
        """.utf8)
        let cloud = Data("""
        {
          "extension": {
            "healthMetrics": [
              {"date":"2026-04-01","steps":1000},
              {"date":"2026-04-02","steps":2500}
            ]
          }
        }
        """.utf8)

        let merged = try SharedStoreDocument.merge(base: base, local: local, cloud: cloud)
        let doc = try XCTUnwrap(JSONSerialization.jsonObject(with: merged) as? [String: Any])
        let ext = try XCTUnwrap(doc["extension"] as? [String: Any])
        let rows = try XCTUnwrap(ext["healthMetrics"] as? [[String: Any]])
        XCTAssertEqual(rows.compactMap { $0["date"] as? String }, ["2026-04-01", "2026-04-02"])
        XCTAssertEqual(rows[0]["steps"] as? Double, 1500)
        XCTAssertEqual(rows[1]["steps"] as? Double, 2500)
    }

    func testNestedDateKeyedHealthMetricsAddingUUIDPreservesDateIdentity() throws {
        let addedID = UUID().uuidString
        let base = Data("""
        {
          "extension": {
            "healthMetrics": [
              {"date":"2026-04-01","steps":1000}
            ]
          }
        }
        """.utf8)
        let local = Data("""
        {
          "extension": {
            "healthMetrics": [
              {"id":"\(addedID)","date":"2026-04-01","steps":1000}
            ]
          }
        }
        """.utf8)
        let cloud = Data("""
        {
          "extension": {
            "healthMetrics": [
              {"date":"2026-04-01","steps":2500}
            ]
          }
        }
        """.utf8)

        let merged = try SharedStoreDocument.merge(base: base, local: local, cloud: cloud)
        let doc = try XCTUnwrap(JSONSerialization.jsonObject(with: merged) as? [String: Any])
        let ext = try XCTUnwrap(doc["extension"] as? [String: Any])
        let rows = try XCTUnwrap(ext["healthMetrics"] as? [[String: Any]])
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows[0]["id"] as? String, addedID)
        XCTAssertEqual(rows[0]["steps"] as? Double, 2500)
    }

    func testHealthMetricOptionalFieldNullAndOmittedAreEquivalentInMerge() throws {
        let id = UUID().uuidString
        let base = Data("""
        {
          "healthMetrics": [
            {"id":"\(id)","date":"2026-04-01","hrv":null,"steps":5000}
          ]
        }
        """.utf8)
        let local = Data("""
        {
          "healthMetrics": [
            {"id":"\(id)","date":"2026-04-01","steps":5000}
          ]
        }
        """.utf8)
        let cloud = Data("""
        {
          "healthMetrics": [
            {"id":"\(id)","date":"2026-04-01","hrv":62,"steps":5000}
          ]
        }
        """.utf8)

        let merged = try SharedStoreDocument.merge(base: base, local: local, cloud: cloud)
        let doc = try XCTUnwrap(JSONSerialization.jsonObject(with: merged) as? [String: Any])
        let rows = try XCTUnwrap(doc["healthMetrics"] as? [[String: Any]])
        XCTAssertEqual(rows[0]["hrv"] as? Double, 62)
    }

    func testHealthMetricDeletionSucceedsAgainstNullToOmittedNormalization() throws {
        let id = UUID().uuidString
        let base = Data("""
        {
          "healthMetrics": [
            {"id":"\(id)","date":"2026-04-01","hrv":null,"steps":5000}
          ]
        }
        """.utf8)
        let local = Data("""
        {
          "healthMetrics": [
            {"id":"\(id)","date":"2026-04-01","steps":5000}
          ]
        }
        """.utf8)
        let cloud = Data(#"{"healthMetrics":[]}"#.utf8)

        let merged = try SharedStoreDocument.merge(base: base, local: local, cloud: cloud)
        let doc = try XCTUnwrap(JSONSerialization.jsonObject(with: merged) as? [String: Any])
        let rows = try XCTUnwrap(doc["healthMetrics"] as? [[String: Any]])
        XCTAssertTrue(rows.isEmpty)
    }

    func testNestedDateKeyedHealthMetricsUUIDReplacementMergesConcurrentMeasurementEdit() throws {
        let oldID = UUID().uuidString
        let newID = UUID().uuidString
        let base = Data("""
        {
          "extension": {
            "healthMetrics": [
              {"id":"\(oldID)","date":"2026-04-01","steps":1000}
            ]
          }
        }
        """.utf8)
        let local = Data("""
        {
          "extension": {
            "healthMetrics": [
              {"id":"\(newID)","date":"2026-04-01","steps":1000}
            ]
          }
        }
        """.utf8)
        let cloud = Data("""
        {
          "extension": {
            "healthMetrics": [
              {"id":"\(oldID)","date":"2026-04-01","steps":2500}
            ]
          }
        }
        """.utf8)

        let merged = try SharedStoreDocument.merge(base: base, local: local, cloud: cloud)
        let doc = try XCTUnwrap(JSONSerialization.jsonObject(with: merged) as? [String: Any])
        let ext = try XCTUnwrap(doc["extension"] as? [String: Any])
        let rows = try XCTUnwrap(ext["healthMetrics"] as? [[String: Any]])
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows[0]["id"] as? String, newID)
        XCTAssertEqual(rows[0]["steps"] as? Double, 2500)
    }

    func testHealthMetricsWholeKeyDeletionSucceedsAgainstNullToOmittedNormalization() throws {
        let id = UUID().uuidString
        let base = Data("""
        {
          "healthMetrics": [
            {"id":"\(id)","date":"2026-04-01","hrv":null,"steps":5000}
          ]
        }
        """.utf8)
        let local = Data("""
        {
          "healthMetrics": [
            {"id":"\(id)","date":"2026-04-01","steps":5000}
          ]
        }
        """.utf8)
        let cloud = Data("{}".utf8)

        let merged = try SharedStoreDocument.merge(base: base, local: local, cloud: cloud)
        let doc = try XCTUnwrap(JSONSerialization.jsonObject(with: merged) as? [String: Any])
        XCTAssertNil(doc["healthMetrics"])
    }

    func testNestedHealthMetricsConcurrentSameDateAdditionsWithDistinctUUIDsUseUUIDIdentity() throws {
        let id1 = UUID().uuidString
        let id2 = UUID().uuidString
        let base = Data(#"{"extension":{"healthMetrics":[]}}"#.utf8)
        let local = Data("""
        {
          "extension": {
            "healthMetrics": [
              {"id":"\(id1)","date":"2026-04-01","steps":1000}
            ]
          }
        }
        """.utf8)
        let cloud = Data("""
        {
          "extension": {
            "healthMetrics": [
              {"id":"\(id2)","date":"2026-04-01","steps":2000}
            ]
          }
        }
        """.utf8)

        let merged = try SharedStoreDocument.merge(base: base, local: local, cloud: cloud)
        let doc = try XCTUnwrap(JSONSerialization.jsonObject(with: merged) as? [String: Any])
        let ext = try XCTUnwrap(doc["extension"] as? [String: Any])
        let rows = try XCTUnwrap(ext["healthMetrics"] as? [[String: Any]])
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(Set(rows.compactMap { $0["id"] as? String }), Set([id1, id2]))
    }

    func testRawDocumentParsingKeepsEveryJSONValueKind() throws {
        let bytes = Data(#"{"yes":true,"no":false,"one":1,"zero":0,"fraction":-2.5,"big":18446744073709551615,"text":"1","word":"true","blank":"","none":null,"object":{},"array":[],"nested":[[0,false,null,"0"]]}"#.utf8)
        let expected: SharedStoreDocument = .object([
            "yes": .boolean(true), "no": .boolean(false), "one": .number(1), "zero": .number(0),
            "fraction": .number(Decimal(-5) / 2), "big": .number(Decimal(UInt64.max)),
            "text": .string("1"), "word": .string("true"), "blank": .string(""), "none": .null,
            "object": .object([:]), "array": .array([]),
            "nested": .array([.array([.number(0), .boolean(false), .null, .string("0")])])
        ])
        XCTAssertEqual(try SharedStoreDocument.parse(bytes), expected)
    }
}
