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

    // MARK: - Values imported from Apple Health (#282)

    private func assertConflict(base: AppData, local: AppData, cloud: AppData, _ message: String,
                                line: UInt = #line) {
        XCTAssertThrowsError(try merge(base: base, local: local, cloud: cloud), message, line: line) {
            XCTAssertTrue($0 is SharedStoreDocument.Conflict, message, line: line)
        }
    }

    /// Every value that both an import and a form (or PortOS) can write.
    private func withSharedValues(_ value: Double, imported: Bool, over base: AppData) -> AppData {
        var data = base
        if imported {
            XCTAssertTrue(data.profile.lifestyle.applyHealthImport(
                sleepHours: value, exerciseMinutes: Int(value), bmi: value))
        } else {
            var typed = data.profile.lifestyle
            typed.sleepHoursPerNight = value
            typed.exerciseMinutesPerWeek = Int(value)
            typed.bmi = value
            data.profile.lifestyle = typed
        }
        data.bodyEntries[0].weightLbs = value
        data.bodyEntries[0].bodyFatPct = value
        data.bodyEntries[0].weightFromHealthKit = imported ? true : nil
        data.bodyEntries[0].bodyFatFromHealthKit = imported ? true : nil
        data.healthMetrics[0].bloodPressureSystolic = value
        data.healthMetrics[0].bloodPressureDiastolic = value
        if imported { data.healthMetrics[0].recordImportedBloodPressure() }
        return data
    }

    private func sharedValues(_ data: AppData) -> [Double?] {
        let lifestyle = data.profile.lifestyle
        return [lifestyle.sleepHoursPerNight, Double(lifestyle.exerciseMinutesPerWeek), lifestyle.bmi,
                data.bodyEntries[0].weightLbs, data.bodyEntries[0].bodyFatPct,
                data.healthMetrics[0].bloodPressureSystolic, data.healthMetrics[0].bloodPressureDiastolic]
    }

    private var importBase: AppData {
        var base = AppData.empty
        base.bodyEntries = [BodyEntry(date: "2026-12-27")]
        base.healthMetrics = [HealthMetricEntry(date: "2026-12-27", steps: 100, sleepHours: 5)]
        return base
    }

    func testDifferentImportsKeepTheCloudValuesAndTheirRecords() throws {
        for base in [importBase, withSharedValues(4, imported: true, over: importBase),
                     withSharedValues(4, imported: false, over: importBase)] {
            var local = withSharedValues(6, imported: true, over: base)
            var cloud = withSharedValues(8, imported: true, over: base)
            local.healthMetrics[0].steps = 850
            cloud.healthMetrics[0].steps = 900
            local.healthMetrics[0].sleepHours = 7.5
            cloud.healthMetrics[0].sleepHours = nil
            local.healthMetrics[0].hrv = 40

            let result = try merge(base: base, local: local, cloud: cloud)
            cloud.healthMetrics[0].hrv = 40
            XCTAssertEqual(result.profile, cloud.profile)
            XCTAssertEqual(result.bodyEntries, cloud.bodyEntries)
            XCTAssertEqual(result.healthMetrics, cloud.healthMetrics)
        }
    }

    func testATypedValueThatDiffersFromAnImportStillRequiresRecovery() {
        let base = withSharedValues(4, imported: true, over: importBase)
        // One field at a time, so that no other field can raise the conflict.
        let fields: [(name: String, copy: (AppData, inout AppData) -> Void)] = [
            ("sleep", {
                $1.profile.lifestyle.sleepHoursPerNight = $0.profile.lifestyle.sleepHoursPerNight
                $1.profile.lifestyle.sleepHoursFromHealthKit = $0.profile.lifestyle.sleepHoursFromHealthKit
            }),
            ("exercise", {
                $1.profile.lifestyle.exerciseMinutesPerWeek = $0.profile.lifestyle.exerciseMinutesPerWeek
                $1.profile.lifestyle.exerciseMinutesFromHealthKit = $0.profile.lifestyle.exerciseMinutesFromHealthKit
            }),
            ("BMI", {
                $1.profile.lifestyle.bmi = $0.profile.lifestyle.bmi
                $1.profile.lifestyle.bmiFromHealthKit = $0.profile.lifestyle.bmiFromHealthKit
            }),
            ("weight", {
                $1.bodyEntries[0].weightLbs = $0.bodyEntries[0].weightLbs
                $1.bodyEntries[0].weightFromHealthKit = $0.bodyEntries[0].weightFromHealthKit
            }),
            ("body fat", {
                $1.bodyEntries[0].bodyFatPct = $0.bodyEntries[0].bodyFatPct
                $1.bodyEntries[0].bodyFatFromHealthKit = $0.bodyEntries[0].bodyFatFromHealthKit
            }),
            ("systolic", {
                $1.healthMetrics[0].bloodPressureSystolic = $0.healthMetrics[0].bloodPressureSystolic
                $1.healthMetrics[0].systolicFromHealthKit = $0.healthMetrics[0].systolicFromHealthKit
            }),
            ("diastolic", {
                $1.healthMetrics[0].bloodPressureDiastolic = $0.healthMetrics[0].bloodPressureDiastolic
                $1.healthMetrics[0].diastolicFromHealthKit = $0.healthMetrics[0].diastolicFromHealthKit
            }),
        ]
        for field in fields {
            // Typed values keep the older import's record, as a writer that
            // doesn't know about records leaves it.
            var typed = base, imported = base, otherTyped = base
            field.copy(withSharedValues(6, imported: false, over: base), &typed)
            field.copy(withSharedValues(8, imported: true, over: base), &imported)
            field.copy(withSharedValues(9, imported: false, over: base), &otherTyped)
            assertConflict(base: base, local: typed, cloud: imported, "\(field.name) typed here")
            assertConflict(base: base, local: imported, cloud: typed, "\(field.name) typed on the other device")
            assertConflict(base: base, local: typed, cloud: otherTyped, "\(field.name) typed on both")
        }
    }

    func testAValueChangedOnOneSideKeepsItsOrigin() throws {
        let base = withSharedValues(4, imported: true, over: importBase)
        let typed = withSharedValues(6, imported: false, over: base)
        let imported = withSharedValues(6, imported: true, over: base)
        for (local, cloud) in [(typed, base), (base, typed), (typed, imported), (imported, typed)] {
            let result = try merge(base: base, local: local, cloud: cloud)
            XCTAssertEqual(sharedValues(result), Array(repeating: 6, count: 7))
            // The typed value must still be protected in a later merge.
            assertConflict(base: base, local: result, cloud: withSharedValues(8, imported: true, over: base),
                           "Expected a typed value")
        }
    }

    func testTypingTheImportedValueAgainIsStillAnEdit() throws {
        let base = withSharedValues(4, imported: true, over: importBase)
        var retyped = base
        retyped.profile.lifestyle.sleepHoursFromHealthKit = nil
        var imported = base
        XCTAssertTrue(imported.profile.lifestyle.applyHealthImport(sleepHours: 8))
        assertConflict(base: base, local: retyped, cloud: imported, "typed here")
        assertConflict(base: base, local: imported, cloud: retyped, "typed on the other device")
        XCTAssertEqual(try merge(base: base, local: retyped, cloud: base).profile, retyped.profile)
        XCTAssertEqual(try merge(base: base, local: base, cloud: retyped).profile, retyped.profile)
    }

    func testDifferentImportsKeepOneWholeReading() throws {
        let start = importBase
        func day(_ systolic: Double, _ diastolic: Double, sleep: Double, deep: Double) -> AppData {
            var data = start
            data.healthMetrics[0].bloodPressureSystolic = systolic
            data.healthMetrics[0].bloodPressureDiastolic = diastolic
            data.healthMetrics[0].recordImportedBloodPressure()
            data.healthMetrics[0].sleepHours = sleep
            data.healthMetrics[0].sleepDeepHours = deep
            return data
        }
        let base = day(120, 80, sleep: 6, deep: 1)
        let local = day(130, 85, sleep: 8, deep: 2)
        // The cloud changed only one value of each reading.
        let cloud = day(120, 75, sleep: 7, deep: 1)
        XCTAssertEqual(try merge(base: base, local: local, cloud: cloud).healthMetrics, cloud.healthMetrics)

        // The same applies if each device changed a different value.
        let ours = day(130, 80, sleep: 4, deep: 1)
        let theirs = day(120, 85, sleep: 6, deep: 5)
        XCTAssertEqual(try merge(base: base, local: ours, cloud: theirs).healthMetrics, theirs.healthMetrics)
        // A reading the cloud didn't change comes from here, whole.
        XCTAssertEqual(try merge(base: base, local: ours, cloud: base).healthMetrics, ours.healthMetrics)

        // Keeping the cloud's reading must not drop the half typed here.
        var typed = local
        typed.healthMetrics[0].bloodPressureSystolic = 142
        assertConflict(base: base, local: typed, cloud: cloud, "systolic typed here")
        typed.healthMetrics[0].bloodPressureSystolic = nil
        assertConflict(base: base, local: typed, cloud: cloud, "systolic cleared here")
        typed = base
        typed.healthMetrics[0].bloodPressureSystolic = 142
        let combined = try merge(base: base, local: typed, cloud: cloud).healthMetrics[0]
        XCTAssertEqual(combined.bloodPressureSystolic, 142)
        XCTAssertEqual(combined.bloodPressureDiastolic, 75)

        // The upload order doesn't decide which typed and imported halves survive.
        var typedDiastolic = base
        typedDiastolic.healthMetrics[0].bloodPressureDiastolic = 75
        let importedSystolic = day(130, 80, sleep: 6, deep: 1)
        for (here, there) in [(importedSystolic, typedDiastolic), (typedDiastolic, importedSystolic)] {
            let row = try merge(base: base, local: here, cloud: there).healthMetrics[0]
            XCTAssertEqual(row.bloodPressureSystolic, 130)
            XCTAssertEqual(row.bloodPressureDiastolic, 75)
        }

        // An equal value marked as typed here stays typed.
        var retyped = day(120, 85, sleep: 6, deep: 1)
        retyped.healthMetrics[0].systolicFromHealthKit = nil
        assertConflict(base: base, local: retyped, cloud: cloud, "systolic marked as typed here")

        // Both imports read the same new systolic, so their readings still differ.
        let oursNew = day(130, 85, sleep: 6, deep: 1)
        let theirsNew = day(130, 80, sleep: 6, deep: 1)
        XCTAssertEqual(try merge(base: base, local: oursNew, cloud: theirsNew).healthMetrics, theirsNew.healthMetrics)
    }

    func testAnOutdatedRecordInTheBaseDoesNotProveAnImport() throws {
        // PortOS typed 6 over an imported 4 and kept the record of the 4.
        let base = withSharedValues(6, imported: false, over: withSharedValues(4, imported: true, over: importBase))
        var typed = base
        typed.profile.lifestyle.sleepHoursPerNight = 4
        typed.healthMetrics[0].bloodPressureSystolic = 4
        let imported = withSharedValues(8, imported: true, over: base)
        for keepsSleep in [true, false] {
            var edited = typed
            if keepsSleep {
                edited.healthMetrics = base.healthMetrics
            } else {
                edited.profile = base.profile
            }
            assertConflict(base: base, local: edited, cloud: imported, "typed here")
            assertConflict(base: base, local: imported, cloud: edited, "typed on the other device")
        }
    }

    func testAMergeDoesNotKeepARecordThatATypedValueHappensToMatch() throws {
        // Another writer typed 6 over an imported 4, then typed 4 again.
        let base = withSharedValues(6, imported: false, over: withSharedValues(4, imported: true, over: importBase))
        var local = base
        local.healthMetrics[0].bloodPressureSystolic = 4
        var cloud = base
        cloud.healthMetrics[0].hrv = 40

        let result = try merge(base: base, local: local, cloud: cloud)
        XCTAssertEqual(result.healthMetrics[0].bloodPressureSystolic, 4)
        XCTAssertNil(result.healthMetrics[0].systolicFromHealthKit)
        // As the next base, it must still protect the typed value.
        var later = result
        later.healthMetrics[0].bloodPressureSystolic = 8
        later.healthMetrics[0].recordImportedBloodPressure()
        var here = result
        here.healthMetrics[0].bloodPressureSystolic = 9
        assertConflict(base: result, local: here, cloud: later, "typed here")
    }

    private func importedPressure(_ systolic: Double?, _ diastolic: Double?) -> HealthMetricEntry {
        var sample = HealthMetricEntry(date: "2026-12-27", bloodPressureSystolic: systolic,
                                       bloodPressureDiastolic: diastolic)
        sample.recordImportedBloodPressure()
        return sample
    }

    func testImportsPreserveTheWholeUnmarkedOrEditedPressure() {
        let typed = HealthMetricEntry(date: "2026-12-27", bloodPressureSystolic: 130, bloodPressureDiastolic: 85)
        let systolicOnly = HealthMetricEntry(date: typed.date, bloodPressureSystolic: 130)
        let diastolicOnly = HealthMetricEntry(date: typed.date, bloodPressureDiastolic: 85)
        // PortOS can edit or clear one value without knowing about import records.
        var edited = importedPressure(130, 80)
        edited.bloodPressureDiastolic = 85
        var cleared = importedPressure(130, 85)
        cleared.bloodPressureSystolic = nil

        for stored in [typed, systolicOnly, diastolicOnly, edited, cleared] {
            var data = AppData.empty
            data.healthMetrics = [stored]
            for sample in [importedPressure(130, 85), importedPressure(130, 80), importedPressure(118, 76)] {
                XCTAssertFalse(data.upsertHealthMetrics([sample]))
                XCTAssertEqual(data.healthMetrics, [stored])
            }
        }
    }

    func testKnownImportsAcceptCorrectionsWithoutCombiningPartialReadings() throws {
        var data = importBase
        let id = data.healthMetrics[0].id
        XCTAssertTrue(data.upsertHealthMetrics([importedPressure(125, nil)]))
        XCTAssertFalse(data.upsertHealthMetrics([importedPressure(nil, 80)]))
        XCTAssertNil(data.healthMetrics[0].bloodPressureDiastolic)
        XCTAssertTrue(data.upsertHealthMetrics([importedPressure(130, 85)]))
        data = try JSONDecoder().decode(AppData.self, from: SharedStoreDocument.encoded(data))

        XCTAssertFalse(data.upsertHealthMetrics([importedPressure(120, nil), importedPressure(nil, 70)]))
        XCTAssertTrue(data.upsertHealthMetrics([importedPressure(130, 80)]))
        XCTAssertFalse(data.upsertHealthMetrics([importedPressure(130, 80)]))
        let row = try XCTUnwrap(data.healthMetrics.first)
        XCTAssertEqual(row.id, id)
        XCTAssertEqual(row.bloodPressureSystolic, 130)
        XCTAssertEqual(row.systolicFromHealthKit, 130)
        XCTAssertEqual(row.bloodPressureDiastolic, 80)
        XCTAssertEqual(row.diastolicFromHealthKit, 80)
    }

    func testRetypingAnImportedPressureProtectsItFromLaterImports() {
        var data = AppData.empty
        let sample = importedPressure(130, 85)
        data.healthMetrics = [sample]
        let retyped = HealthMetricEntry(id: sample.id, date: sample.date,
                                        bloodPressureSystolic: 130, bloodPressureDiastolic: 85)
        XCTAssertTrue(data.upsertHealthMetrics([retyped]))
        XCTAssertFalse(data.upsertHealthMetrics([importedPressure(120, 80)]))
        XCTAssertEqual(data.healthMetrics, [retyped])
    }

    func testClearingATypedOrImportedBloodPressureIsNotAnImport() {
        let base = withSharedValues(4, imported: true, over: importBase)
        var cleared = base
        cleared.healthMetrics[0].bloodPressureSystolic = nil
        cleared.healthMetrics[0].bloodPressureDiastolic = nil
        var imported = base
        imported.healthMetrics[0].bloodPressureSystolic = 8
        imported.healthMetrics[0].bloodPressureDiastolic = 8
        imported.healthMetrics[0].recordImportedBloodPressure()
        assertConflict(base: base, local: cleared, cloud: imported, "cleared here")
        assertConflict(base: base, local: imported, cloud: cleared, "cleared on the other device")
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
