import XCTest
@testable import MortalLoom

/// CRUD + upsert coverage for the `DataStore` actor (issue #58). The existing
/// `DataStoreConcurrencyTests` only exercises the atomic `mutate` primitive;
/// these lock in the dozens of typed accessors (add/remove/update across every
/// domain, the per-date health-metric upsert merge, genome action-state
/// composition, and the visit-note auto-discuss flow) that the UI relies on.
///
/// Every test runs the shared store in sample-data mode + a fresh `.empty`
/// snapshot, so nothing here touches the local file or the iCloud container —
/// the same isolation pattern `DataStoreConcurrencyTests` uses.
///
/// `getData()` is actor-isolated and `async`, so results are bound to a local
/// before asserting — an `await` can't live inside an `XCTAssert` autoclosure.
final class DataStoreCRUDTests: XCTestCase {

    override func setUp() async throws {
        try await super.setUp()
        await DataStore.shared.enableSampleDataMode()
        await DataStore.shared.setInMemory(.empty)
    }

    override func tearDown() async throws {
        // `DataStore.shared` is a process-wide singleton; reset it so leftover
        // rows from a failed assertion here can't leak into another suite that
        // forgets to re-seed in its own setUp.
        await DataStore.shared.setInMemory(.empty)
        try await super.tearDown()
    }

    // MARK: - Alcohol

    func testAlcoholAddRemoveUpdate() async {
        let drink = AlcoholDrink(name: "IPA", oz: 12, abv: 6, count: 1, date: "2026-01-01")
        await DataStore.shared.addAlcoholDrink(drink)
        var data = await DataStore.shared.getData()
        XCTAssertEqual(data.alcoholDrinks.count, 1)

        var edited = drink
        edited.name = "Double IPA"
        edited.count = 2
        await DataStore.shared.updateAlcoholDrink(edited, replacing: drink)
        data = await DataStore.shared.getData()
        XCTAssertEqual(data.alcoholDrinks.first?.name, "Double IPA")
        XCTAssertEqual(data.alcoholDrinks.first?.count, 2)

        await DataStore.shared.removeAlcoholDrink(id: drink.id)
        data = await DataStore.shared.getData()
        XCTAssertTrue(data.alcoholDrinks.isEmpty)
    }

    func testConcurrentAlcoholQuickAddsEachCount() async {
        let preset = AlcoholPreset(name: "IPA", oz: 12, abv: 6)
        async let first = DataStore.shared.logAlcoholPreset(preset, date: "2026-01-01")
        async let second = DataStore.shared.logAlcoholPreset(preset, date: "2026-01-01")
        let saved = await [first, second]
        XCTAssertEqual(saved, [true, true])
        var data = await DataStore.shared.getData()
        XCTAssertEqual(data.alcoholDrinks.map(\.count), [2])

        // From an existing count of 1, two more taps both land.
        for index in data.alcoholDrinks.indices { data.alcoholDrinks[index].count = 1 }
        await DataStore.shared.setInMemory(data)
        async let third = DataStore.shared.logAlcoholPreset(preset, date: "2026-01-01")
        async let fourth = DataStore.shared.logAlcoholPreset(preset, date: "2026-01-01")
        _ = await (third, fourth)
        data = await DataStore.shared.getData()
        XCTAssertEqual(data.alcoholDrinks.map(\.count), [3])

        await DataStore.shared.logAlcoholPreset(AlcoholPreset(name: "Stout", oz: 12, abv: 6), date: "2026-01-01")
        await DataStore.shared.logAlcoholPreset(preset, date: "2026-01-02")
        data = await DataStore.shared.getData()
        XCTAssertEqual(data.alcoholDrinks.map(\.count), [3, 1, 1])
    }

    func testConcurrentNicotineQuickAddsEachCount() async {
        let preset = NicotinePreset(name: "Zyn 6mg", mgPerUnit: 6)
        async let first = DataStore.shared.logNicotinePreset(preset, date: "2026-01-01")
        async let second = DataStore.shared.logNicotinePreset(preset, date: "2026-01-01")
        let saved = await [first, second]
        XCTAssertEqual(saved, [true, true])
        var data = await DataStore.shared.getData()
        XCTAssertEqual(data.nicotineEntries.map(\.count), [2])

        // From an existing count of 1, two more taps both land.
        for index in data.nicotineEntries.indices { data.nicotineEntries[index].count = 1 }
        await DataStore.shared.setInMemory(data)
        async let third = DataStore.shared.logNicotinePreset(preset, date: "2026-01-01")
        async let fourth = DataStore.shared.logNicotinePreset(preset, date: "2026-01-01")
        _ = await (third, fourth)
        data = await DataStore.shared.getData()
        XCTAssertEqual(data.nicotineEntries.map(\.count), [3])

        await DataStore.shared.logNicotinePreset(NicotinePreset(name: "Zyn 3mg", mgPerUnit: 3), date: "2026-01-01")
        await DataStore.shared.logNicotinePreset(preset, date: "2026-01-02")
        data = await DataStore.shared.getData()
        XCTAssertEqual(data.nicotineEntries.map(\.count), [3, 1, 1])
    }

    func testRefusedQuickAddReportsFailure() async {
        var invalid = AppData.empty
        invalid.profile.levTargetAge = 0 // `save` refuses this store
        await DataStore.shared.setInMemory(invalid)

        let drinkSaved = await DataStore.shared.logAlcoholPreset(AlcoholPreset.defaults[0], date: "2026-01-01")
        let entrySaved = await DataStore.shared.logNicotinePreset(NicotinePreset.defaults[0], date: "2026-01-01")
        XCTAssertFalse(drinkSaved)
        XCTAssertFalse(entrySaved)
        let data = await DataStore.shared.getData()
        XCTAssertTrue(data.alcoholDrinks.isEmpty)
        XCTAssertTrue(data.nicotineEntries.isEmpty)
    }

    func testUpdateUnknownAlcoholDrinkIsNoOp() async {
        await DataStore.shared.addAlcoholDrink(AlcoholDrink(name: "IPA", oz: 12, abv: 6, date: "2026-01-01"))
        // An edit targeting an id that isn't present must not append a phantom row.
        let ghost = AlcoholDrink(name: "Ghost", oz: 1, abv: 1, date: "2026-01-02")
        await DataStore.shared.updateAlcoholDrink(ghost, replacing: ghost)
        let data = await DataStore.shared.getData()
        XCTAssertEqual(data.alcoholDrinks.count, 1)
        XCTAssertEqual(data.alcoholDrinks.first?.name, "IPA")
    }

    func testSetAlcoholPresets() async {
        await DataStore.shared.setAlcoholPresets(AlcoholPreset.defaults)
        let data = await DataStore.shared.getData()
        XCTAssertEqual(data.alcoholPresets.count, AlcoholPreset.defaults.count)
    }

    // MARK: - Nicotine

    func testNicotineAddRemoveUpdate() async {
        let entry = NicotineEntry(product: "Zyn 6mg", mgPerUnit: 6, count: 1, date: "2026-01-01")
        await DataStore.shared.addNicotineEntry(entry)
        var data = await DataStore.shared.getData()
        XCTAssertEqual(data.nicotineEntries.count, 1)

        var edited = entry
        edited.count = 3
        await DataStore.shared.updateNicotineEntry(edited, replacing: entry)
        data = await DataStore.shared.getData()
        XCTAssertEqual(data.nicotineEntries.first?.count, 3)

        await DataStore.shared.removeNicotineEntry(id: entry.id)
        data = await DataStore.shared.getData()
        XCTAssertTrue(data.nicotineEntries.isEmpty)
    }

    func testSetNicotinePresets() async {
        await DataStore.shared.setNicotinePresets(NicotinePreset.defaults)
        let data = await DataStore.shared.getData()
        XCTAssertEqual(data.nicotinePresets.count, NicotinePreset.defaults.count)
    }

    // MARK: - Sauna

    func testSaunaAddRemoveUpdate() async {
        let session = SaunaSession(saunaType: .infrared, temperatureF: 140, durationMinutes: 25, date: "2026-01-01")
        await DataStore.shared.addSaunaSession(session)
        var data = await DataStore.shared.getData()
        XCTAssertEqual(data.saunaSessions.count, 1)

        var edited = session
        edited.durationMinutes = 30
        await DataStore.shared.updateSaunaSession(edited, replacing: session)
        data = await DataStore.shared.getData()
        XCTAssertEqual(data.saunaSessions.first?.durationMinutes, 30)

        await DataStore.shared.removeSaunaSession(id: session.id)
        data = await DataStore.shared.getData()
        XCTAssertTrue(data.saunaSessions.isEmpty)
    }

    func testSetSaunaPresets() async {
        await DataStore.shared.setSaunaPresets(SaunaPreset.defaults)
        let data = await DataStore.shared.getData()
        XCTAssertEqual(data.saunaPresets.count, SaunaPreset.defaults.count)
    }

    // MARK: - Blood / Eye / Body / Epigenetic

    func testBloodTestAddRemoveUpdate() async {
        let test = BloodTest(date: "2026-01-01", markers: ["ldl": 90])
        await DataStore.shared.addBloodTest(test)
        var data = await DataStore.shared.getData()
        XCTAssertEqual(data.bloodTests.count, 1)

        var edited = test
        edited.markers["hdl"] = 55
        await DataStore.shared.updateBloodTest(edited, replacing: test)
        data = await DataStore.shared.getData()
        XCTAssertEqual(data.bloodTests.first?.markers["hdl"], 55)

        await DataStore.shared.removeBloodTest(id: test.id)
        data = await DataStore.shared.getData()
        XCTAssertTrue(data.bloodTests.isEmpty)
    }

    func testBloodDonationAddRemoveUpdate() async {
        let donation = BloodDonation(donationType: .wholeBlood, volumeML: 500, date: "2026-01-01")
        await DataStore.shared.addBloodDonation(donation)
        var data = await DataStore.shared.getData()
        XCTAssertEqual(data.bloodDonations.count, 1)

        var edited = donation
        edited.donationType = .plasma
        edited.volumeML = 690
        edited.location = "Downtown Donor Center"
        await DataStore.shared.updateBloodDonation(edited, replacing: donation)
        data = await DataStore.shared.getData()
        XCTAssertEqual(data.bloodDonations.first?.donationType, .plasma)
        XCTAssertEqual(data.bloodDonations.first?.volumeML, 690)
        XCTAssertEqual(data.bloodDonations.first?.location, "Downtown Donor Center")

        await DataStore.shared.removeBloodDonation(id: donation.id)
        data = await DataStore.shared.getData()
        XCTAssertTrue(data.bloodDonations.isEmpty)
    }

    func testUpdateUnknownBloodDonationIsNoOp() async {
        await DataStore.shared.addBloodDonation(
            BloodDonation(donationType: .platelets, volumeML: 300, date: "2026-01-01")
        )
        let ghost = BloodDonation(donationType: .plasma, volumeML: 700, date: "2026-02-01")
        await DataStore.shared.updateBloodDonation(ghost, replacing: ghost)
        let data = await DataStore.shared.getData()
        XCTAssertEqual(data.bloodDonations.count, 1)
        XCTAssertEqual(data.bloodDonations.first?.donationType, .platelets)
    }

    func testEyeExamAddRemoveUpdate() async {
        let exam = EyeExam(date: "2026-01-01", leftSphere: -1.0, rightSphere: -1.25)
        await DataStore.shared.addEyeExam(exam)
        var data = await DataStore.shared.getData()
        XCTAssertEqual(data.eyeExams.count, 1)

        var edited = exam
        edited.leftSphere = -1.5
        await DataStore.shared.updateEyeExam(edited, replacing: exam)
        data = await DataStore.shared.getData()
        XCTAssertEqual(data.eyeExams.first?.leftSphere, -1.5)

        await DataStore.shared.removeEyeExam(id: exam.id)
        data = await DataStore.shared.getData()
        XCTAssertTrue(data.eyeExams.isEmpty)
    }

    func testStoredBodyReadingsRemainVisibleWithHealthKitData() throws {
        let today = try XCTUnwrap(DateFormatting.dateFromString("2026-12-10"))
        let live = (value: 155.0, date: today)
        var cached = BodyEntry(date: "2026-12-10", weightLbs: 150)
        cached.weightFromHealthKit = true
        let manual = BodyEntry(date: "2026-12-10", weightLbs: 152)
        let older = BodyEntry(date: "2026-12-09", weightLbs: 149)
        func reading(_ entries: [BodyEntry]) -> Double? {
            BodyEntry.latest(in: entries, value: \.weightLbs, imported: \.weightFromHealthKit, live: live)?.value
        }
        XCTAssertEqual(reading([older, cached]), 155)
        XCTAssertEqual(reading([manual, cached, older]), 152)
        XCTAssertEqual(reading([manual, BodyEntry(date: "2026-12-11", weightLbs: 151)]), 151)
    }

    func testBodyEntryAddRemove() async {
        let entry = BodyEntry(date: "2026-01-01", weightLbs: 180)
        await DataStore.shared.addBodyEntry(entry)
        var data = await DataStore.shared.getData()
        XCTAssertEqual(data.bodyEntries.count, 1)

        await DataStore.shared.removeBodyEntry(id: entry.id)
        data = await DataStore.shared.getData()
        XCTAssertTrue(data.bodyEntries.isEmpty)
    }

    func testManualMeasurementsValidation() {
        // Valid weight with and without optional body fat
        let weightOnly = BodyView.validateManualMeasurements(weightText: "175.5", bodyFatText: "")
        XCTAssertEqual(weightOnly?.weight, 175.5)
        XCTAssertNil(weightOnly?.fat)

        let weightAndFat = BodyView.validateManualMeasurements(weightText: " 180 ", bodyFatText: " 18.5 ")
        XCTAssertEqual(weightAndFat?.weight, 180)
        XCTAssertEqual(weightAndFat?.fat, 18.5)

        // Boundary body fat values (1% and 75% inclusive)
        XCTAssertEqual(BodyView.validateManualMeasurements(weightText: "150", bodyFatText: "1")?.fat, 1)
        XCTAssertEqual(BodyView.validateManualMeasurements(weightText: "150", bodyFatText: "75")?.fat, 75)

        // Non-positive or non-finite weight rejected
        XCTAssertNil(BodyView.validateManualMeasurements(weightText: "0", bodyFatText: ""))
        XCTAssertNil(BodyView.validateManualMeasurements(weightText: "-10", bodyFatText: ""))
        XCTAssertNil(BodyView.validateManualMeasurements(weightText: "nan", bodyFatText: ""))
        XCTAssertNil(BodyView.validateManualMeasurements(weightText: "inf", bodyFatText: ""))
        XCTAssertNil(BodyView.validateManualMeasurements(weightText: "", bodyFatText: ""))

        // Out-of-range or invalid body fat rejected
        XCTAssertNil(BodyView.validateManualMeasurements(weightText: "175", bodyFatText: "0"))
        XCTAssertNil(BodyView.validateManualMeasurements(weightText: "175", bodyFatText: "0.9"))
        XCTAssertNil(BodyView.validateManualMeasurements(weightText: "175", bodyFatText: "-5"))
        XCTAssertNil(BodyView.validateManualMeasurements(weightText: "175", bodyFatText: "75.1"))
        XCTAssertNil(BodyView.validateManualMeasurements(weightText: "175", bodyFatText: "100"))
        XCTAssertNil(BodyView.validateManualMeasurements(weightText: "175", bodyFatText: "abc"))
    }

    func testManualBodyEntriesFilteringAndSort() async {
        let manualOlder = BodyEntry(date: "2026-01-01", weightLbs: 180)
        let manualNewer = BodyEntry(date: "2026-01-05", weightLbs: 178, bodyFatPct: 16.2)
        var hkOnlyWeight = BodyEntry(date: "2026-01-06", weightLbs: 177)
        hkOnlyWeight.weightFromHealthKit = true
        var mixedEntry = BodyEntry(date: "2026-01-04", weightLbs: 179, bodyFatPct: 17.0)
        mixedEntry.bodyFatFromHealthKit = true

        let result = BodyView.manualBodyEntries(from: [manualOlder, hkOnlyWeight, mixedEntry, manualNewer])
        XCTAssertEqual(result.map(\.id), [manualNewer.id, mixedEntry.id, manualOlder.id])
        // Mixed entry summary shows only the manual measurement, not the HealthKit body fat.
        XCTAssertEqual(BodyView.manualEntrySummary(mixedEntry), "179.0 lbs")
        XCTAssertEqual(BodyView.manualEntrySummary(manualNewer), "178.0 lbs · 16.2% fat")

        // Deleting a pure manual entry removes the row; deleting a mixed entry clears only manual fields.
        await DataStore.shared.addBodyEntry(manualNewer)
        await DataStore.shared.addBodyEntry(mixedEntry)

        let removedPure = await DataStore.shared.removeBodyEntry(id: manualNewer.id, manualOnly: true)
        XCTAssertTrue(removedPure)
        let removedMixed = await DataStore.shared.removeBodyEntry(id: mixedEntry.id, manualOnly: true)
        XCTAssertTrue(removedMixed)

        let data = await DataStore.shared.getData()
        XCTAssertEqual(data.bodyEntries.count, 1)
        let remaining = try? XCTUnwrap(data.bodyEntries.first)
        XCTAssertEqual(remaining?.id, mixedEntry.id)
        XCTAssertNil(remaining?.weightLbs)
        XCTAssertNil(remaining?.weightFromHealthKit)
        XCTAssertEqual(remaining?.bodyFatPct, 17.0)
        XCTAssertEqual(remaining?.bodyFatFromHealthKit, true)
        XCTAssertTrue(BodyView.manualBodyEntries(from: data.bodyEntries).isEmpty)
    }

    func testEpigeneticTestAddRemove() async {
        let test = EpigeneticTest(date: "2026-01-01", chronologicalAge: 40, biologicalAge: 36)
        await DataStore.shared.addEpigeneticTest(test)
        var data = await DataStore.shared.getData()
        XCTAssertEqual(data.epigeneticTests.count, 1)

        await DataStore.shared.removeEpigeneticTest(id: test.id)
        data = await DataStore.shared.getData()
        XCTAssertTrue(data.epigeneticTests.isEmpty)
    }

    // MARK: - Health metrics (upsert / field-merge)

    func testUpsertHealthMetricMergesFieldsForSameDate() async {
        await DataStore.shared.upsertHealthMetric(HealthMetricEntry(date: "2026-01-01", hrv: 55))
        // Second upsert for the same date carries a different field — the
        // existing row must gain `steps` while keeping `hrv`, not be replaced.
        await DataStore.shared.upsertHealthMetric(HealthMetricEntry(date: "2026-01-01", steps: 8000))

        let data = await DataStore.shared.getData()
        XCTAssertEqual(data.healthMetrics.count, 1, "same-date upsert must merge, not append")
        XCTAssertEqual(data.healthMetrics.first?.hrv, 55)
        XCTAssertEqual(data.healthMetrics.first?.steps, 8000)
    }

    func testUpsertHealthMetricAppendsDistinctDates() async {
        await DataStore.shared.upsertHealthMetric(HealthMetricEntry(date: "2026-01-01", hrv: 55))
        await DataStore.shared.upsertHealthMetric(HealthMetricEntry(date: "2026-01-02", hrv: 60))
        let data = await DataStore.shared.getData()
        XCTAssertEqual(data.healthMetrics.count, 2)
    }

    func testBulkUpsertHealthMetrics() async {
        await DataStore.shared.upsertHealthMetric(HealthMetricEntry(date: "2026-01-01", hrv: 55))
        // One new date + one merge into the existing date in a single bulk call.
        await DataStore.shared.upsertHealthMetrics([
            HealthMetricEntry(date: "2026-01-01", steps: 9000),
            HealthMetricEntry(date: "2026-01-02", hrv: 61),
        ])

        let data = await DataStore.shared.getData()
        XCTAssertEqual(data.healthMetrics.count, 2)
        let jan1 = data.healthMetrics.first { $0.date == "2026-01-01" }
        XCTAssertEqual(jan1?.hrv, 55, "existing field preserved across bulk merge")
        XCTAssertEqual(jan1?.steps, 9000, "bulk merge adds the new field")
    }

    func testBulkUpsertEmptyIsNoOp() async {
        await DataStore.shared.upsertHealthMetrics([])
        let data = await DataStore.shared.getData()
        XCTAssertTrue(data.healthMetrics.isEmpty)
    }

    // MARK: - Goals

    func testGoalAddUpdateRemove() async {
        let goal = Goal(title: "Run a 10k")
        await DataStore.shared.addGoal(goal)
        var data = await DataStore.shared.getData()
        XCTAssertEqual(data.goals.count, 1)

        var edited = goal
        edited.status = .completed
        await DataStore.shared.updateGoal(edited, replacing: goal)
        data = await DataStore.shared.getData()
        XCTAssertEqual(data.goals.first?.status, .completed)

        await DataStore.shared.removeGoal(id: goal.id)
        data = await DataStore.shared.getData()
        XCTAssertTrue(data.goals.isEmpty)
    }

    // MARK: - Habits

    func testHabitAddUpdateRemove() async {
        let habit = Habit(name: "Meditate")
        await DataStore.shared.addHabit(habit)
        var data = await DataStore.shared.getData()
        XCTAssertEqual(data.habits.count, 1)

        var edited = habit
        edited.name = "Meditate 10m"
        await DataStore.shared.updateHabit(edited, replacing: habit)
        data = await DataStore.shared.getData()
        XCTAssertEqual(data.habits.first?.name, "Meditate 10m")

        await DataStore.shared.removeHabit(id: habit.id)
        data = await DataStore.shared.getData()
        XCTAssertTrue(data.habits.isEmpty)
    }

    func testLogAndRemoveHabitCompletion() async {
        let habit = Habit(name: "Meditate")
        await DataStore.shared.addHabit(habit)

        let completion = HabitCompletion(date: "2026-01-01")
        await DataStore.shared.logHabitCompletion(habitId: habit.id, completion: completion)
        var data = await DataStore.shared.getData()
        XCTAssertEqual(data.habits.first?.completions.count, 1)

        await DataStore.shared.removeHabitCompletion(habitId: habit.id, completionId: completion.id)
        data = await DataStore.shared.getData()
        XCTAssertEqual(data.habits.first?.completions.count, 0)
    }

    func testLogHabitCompletionForUnknownHabitIsNoOp() async {
        // No habit exists — logging must be a safe no-op, not a crash or a
        // phantom habit.
        await DataStore.shared.logHabitCompletion(habitId: UUID(), completion: HabitCompletion(date: "2026-01-01"))
        let data = await DataStore.shared.getData()
        XCTAssertTrue(data.habits.isEmpty)
    }

    // MARK: - Profile

    func testProfileEditKeepsInterveningHealthKitAndSettingsUpdates() async {
        let original = AppData.empty.profile
        var draft = original
        draft.lifestyle.dietQuality = .excellent
        var latest = original
        latest.lifestyle.bmi = 22.237
        latest.lifestyle.exerciseMinutesPerWeek = 210
        latest.countdownMode = .lev
        latest.locationProfile = LocationProfile(countryCode: "US")
        let concurrentSave = await DataStore.shared.saveProfile(latest, replacing: original)
        XCTAssertEqual(concurrentSave, .saved)

        let result = await DataStore.shared.saveProfile(draft, replacing: original)
        XCTAssertEqual(result, .saved)
        let data = await DataStore.shared.getData()
        latest.lifestyle.dietQuality = .excellent
        XCTAssertEqual(data.profile, latest)
    }

    func testRerunningSetupUpdatesExistingApexAndRetainsConcurrentReflections() async {
        let profile = AppData.empty.profile
        let original = Goal(title: "First", goalType: .apex)
        var current = original
        current.checkIns = [GoalCheckIn(note: "Remote reflection")]
        await DataStore.shared.addGoal(current)
        var edit = original
        edit.title = "Updated"
        let result = await DataStore.shared.saveProfile(profile, replacing: profile, adding: edit, replacingApex: original)
        XCTAssertEqual(result, .saved)
        let saved = await DataStore.shared.getData()
        XCTAssertEqual(saved.goals.count, 1)
        XCTAssertEqual(saved.goals.activeApex?.title, "Updated")
        XCTAssertEqual(saved.goals.activeApex?.id, original.id)
        XCTAssertEqual(saved.goals.activeApex?.checkIns, current.checkIns)

        await DataStore.shared.removeGoal(id: original.id)
        let retry = await DataStore.shared.saveProfile(profile, replacing: profile, adding: edit, replacingApex: original)
        XCTAssertEqual(retry, .conflict)
        let latest = await DataStore.shared.getData()
        XCTAssertTrue(latest.goals.isEmpty)
    }

    func testConflictingProfileEditDoesNotAppendOnboardingGoal() async {
        let original = AppData.empty.profile
        var draft = original
        draft.lifestyle.stressLevel = .low
        var latest = original
        latest.lifestyle.stressLevel = .high
        let concurrentSave = await DataStore.shared.saveProfile(latest, replacing: original)
        XCTAssertEqual(concurrentSave, .saved)

        let result = await DataStore.shared.saveProfile(draft, replacing: original, adding: Goal(title: "My goal"))
        XCTAssertEqual(result, .conflict)
        let data = await DataStore.shared.getData()
        XCTAssertEqual(data.profile, latest)
        XCTAssertTrue(data.goals.isEmpty)
    }

    func testOnboardingRetriesProfileAndGoalTogetherAfterCloudRefusal() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let local = dir.appendingPathComponent("local.json")
        let cloud = dir.appendingPathComponent("cloud.json")
        let waiting = dir.appendingPathComponent("waiting")
        let store = DataStore(fixtureURLs: (local, cloud), fixtureCloudStatus: {
            FileManager.default.fileExists(atPath: waiting.path) ? .notDownloaded : .current
        })
        let initial = try JSONEncoder().encode(AppData.empty)
        try initial.write(to: cloud)
        let original = await store.getData().profile
        var draft = original
        draft.birthDate = "1980-06-01"
        let goal = Goal(title: "My goal")
        try Data().write(to: waiting)
        let refused = await store.saveProfile(draft, replacing: original, adding: goal)
        XCTAssertEqual(refused, .refused)
        XCTAssertEqual(try Data(contentsOf: local), initial)
        XCTAssertEqual(try Data(contentsOf: cloud), initial)
        let beforeRetry = await store.getData()
        XCTAssertEqual(beforeRetry.profile, original)
        XCTAssertTrue(beforeRetry.goals.isEmpty)

        try FileManager.default.removeItem(at: waiting)
        let saved = await store.saveProfile(draft, replacing: original, adding: goal)
        XCTAssertEqual(saved, .saved)
        let persisted = try JSONDecoder().decode(AppData.self, from: Data(contentsOf: cloud))
        XCTAssertEqual(persisted.profile, draft)
        XCTAssertEqual(persisted.goals, [goal])
        XCTAssertEqual(try Data(contentsOf: local), try Data(contentsOf: cloud))
    }

    func testUpdateGoalsSavesAllOrNoneAndRetriesOnceAfterCloudRefusal() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let local = dir.appendingPathComponent("local.json")
        let cloud = dir.appendingPathComponent("cloud.json")
        let waiting = dir.appendingPathComponent("waiting")
        let store = DataStore(fixtureURLs: (local, cloud), fixtureCloudStatus: {
            FileManager.default.fileExists(atPath: waiting.path) ? .notDownloaded : .current
        })
        var seeded = AppData.empty
        seeded.goals = [Goal(title: "North Star"), Goal(title: "Pillar")]
        let initial = try JSONEncoder().encode(seeded)
        try initial.write(to: cloud)
        let originals = await store.getData().goals
        var drafts = originals
        drafts[0].checkIns.append(GoalCheckIn(progressPct: 0, note: "Monthly rethink"))
        drafts[1].status = .abandoned

        try Data().write(to: waiting)
        let refused = await store.updateGoals(drafts, replacing: originals)
        XCTAssertFalse(refused)
        XCTAssertEqual(try Data(contentsOf: local), initial)
        XCTAssertEqual(try Data(contentsOf: cloud), initial)

        try FileManager.default.removeItem(at: waiting)
        let saved = await store.updateGoals(drafts, replacing: originals)
        XCTAssertTrue(saved)
        let persisted = try JSONDecoder().decode(AppData.self, from: Data(contentsOf: cloud))
        XCTAssertEqual(persisted.goals, drafts)

        // One goal that can't be merged holds back the others.
        var next = drafts
        next[0].title = "Renamed"
        let missing = Goal(title: "Deleted elsewhere")
        let partial = await store.updateGoals(next + [missing], replacing: drafts + [missing])
        XCTAssertFalse(partial)
        let after = await store.getData()
        XCTAssertEqual(after.goals, drafts)
    }

    func testSaveProfileAndCountdownMode() async {
        let profile = HealthProfile(birthDate: "1990-05-01", biologicalSex: .male, lifestyle: .default)
        let original = await DataStore.shared.getData().profile
        let result = await DataStore.shared.saveProfile(profile, replacing: original)
        XCTAssertEqual(result, .saved)
        var data = await DataStore.shared.getData()
        XCTAssertEqual(data.profile.birthDate, "1990-05-01")

        await DataStore.shared.updateCountdownMode(.lev)
        data = await DataStore.shared.getData()
        XCTAssertEqual(data.profile.countdownMode, .lev)
        XCTAssertEqual(data.profile.birthDate, "1990-05-01",
                       "switching countdown mode must not clear the rest of the profile")
    }

    // MARK: - Genome action state

    func testDeletingGenomeLinkedHabitAndGoalUpdatesActionStates() async {
        let habit = Habit(name: "Walk")
        let goal = Goal(title: "Walk a 5k")
        let previousDate = "2020-01-01"
        let habitOnly = GenomeActionState(key: "rs123:habit", status: .inProgress,
                                          updatedAt: previousDate, linkedHabitId: habit.id)
        let goalOnly = GenomeActionState(key: "rs123:goal", status: .inProgress,
                                         updatedAt: previousDate, linkedGoalId: goal.id)
        let both = GenomeActionState(key: "rs123:both", status: .inProgress,
                                     updatedAt: previousDate, linkedGoalId: goal.id, linkedHabitId: habit.id)
        let discussed = GenomeActionState(key: "rs123:discussed", status: .discussed,
                                          updatedAt: previousDate, note: "Discussed at visit",
                                          linkedGoalId: goal.id, linkedHabitId: habit.id)
        let done = GenomeActionState(key: "rs123:done", status: .done,
                                     updatedAt: previousDate, linkedGoalId: goal.id, linkedHabitId: habit.id)
        let unrelated = GenomeActionState(key: "rs123:other", status: .inProgress,
                                          updatedAt: previousDate, linkedHabitId: UUID())
        var initial = AppData.empty
        initial.habits = [habit]
        initial.goals = [goal]
        initial.genomeActionStates = Dictionary(uniqueKeysWithValues:
            [habitOnly, goalOnly, both, discussed, done, unrelated].map { ($0.key, $0) }
        )
        await DataStore.shared.setInMemory(initial)

        let removedHabit = await DataStore.shared.removeHabit(id: habit.id)
        XCTAssertTrue(removedHabit)
        var stored = await DataStore.shared.getData()
        XCTAssertTrue(stored.habits.isEmpty)
        XCTAssertEqual(stored.genomeActionStates[goalOnly.key], goalOnly)
        let today = DateFormatting.todayString()
        var expected = initial.genomeActionStates
        for action in [habitOnly, both, discussed, done] {
            expected[action.key]?.linkedHabitId = nil
        }
        expected[habitOnly.key]?.status = .pending
        expected[habitOnly.key]?.updatedAt = today
        XCTAssertEqual(stored.genomeActionStates, expected)

        let removedGoal = await DataStore.shared.removeGoal(id: goal.id)
        XCTAssertTrue(removedGoal)
        stored = await DataStore.shared.getData()
        XCTAssertTrue(stored.goals.isEmpty)
        for action in [goalOnly, both, discussed, done] {
            expected[action.key]?.linkedGoalId = nil
        }
        for action in [goalOnly, both] {
            expected[action.key]?.status = .pending
            expected[action.key]?.updatedAt = DateFormatting.todayString()
        }
        XCTAssertEqual(stored.genomeActionStates, expected)
    }

    func testGenomeActionStatusComposesAndPreservesOnReupdate() async {
        await DataStore.shared.setGenomeActionStatus(
            rsid: "rs123", actionId: "act1", status: .pending, note: "discuss with doc"
        )
        let key = GenomeActionState.key(rsid: "rs123", actionId: "act1")
        var states = await DataStore.shared.getData().genomeActionStates
        XCTAssertEqual(states[key]?.status, .pending)
        XCTAssertEqual(states[key]?.note, "discuss with doc")

        // Re-update status with nil note — the previously stored note must be
        // preserved (coalesced from the existing state), not overwritten to nil.
        await DataStore.shared.setGenomeActionStatus(rsid: "rs123", actionId: "act1", status: .done)
        states = await DataStore.shared.getData().genomeActionStates
        XCTAssertEqual(states[key]?.status, .done)
        XCTAssertEqual(states[key]?.note, "discuss with doc", "nil note must coalesce to the existing note")
    }

    func testSentinelHideAndRestorePreservesCompletedActions() async {
        // Complete an action before hiding the finding via the sentinel key.
        await DataStore.shared.setGenomeActionStatus(rsid: "rs555", actionId: "act1", status: .done)
        await DataStore.shared.setGenomeActionStatus(
            rsid: "rs555",
            actionId: GenomeActionState.findingSentinelActionId,
            status: .snoozed
        )

        let sentinelKey = GenomeActionState.sentinelKey(for: "rs555")
        let act1Key = GenomeActionState.key(rsid: "rs555", actionId: "act1")

        var states = await DataStore.shared.getData().genomeActionStates
        XCTAssertEqual(states[sentinelKey]?.status, .snoozed)
        XCTAssertEqual(states[act1Key]?.status, .done, "hiding via sentinel must not overwrite completed actions")

        await DataStore.shared.restoreGenomeFinding(rsid: "rs555", actionIds: ["act1"])
        states = await DataStore.shared.getData().genomeActionStates
        XCTAssertNil(states[sentinelKey], "restore must remove the finding sentinel entry")
        XCTAssertEqual(states[act1Key]?.status, .done, "completed action must remain done after restore")
    }

    func testRestoreLegacyPerActionDismissedFinding() async {
        await DataStore.shared.setGenomeActionStatus(rsid: "rs556", actionId: "act1", status: .dismissed)
        await DataStore.shared.setGenomeActionStatus(rsid: "rs556", actionId: "act2", status: .dismissed)

        let act1Key = GenomeActionState.key(rsid: "rs556", actionId: "act1")
        let act2Key = GenomeActionState.key(rsid: "rs556", actionId: "act2")

        await DataStore.shared.restoreGenomeFinding(rsid: "rs556", actionIds: ["act1", "act2"])
        let states = await DataStore.shared.getData().genomeActionStates
        XCTAssertEqual(states[act1Key]?.status, .pending, "legacy all-dismissed actions must reset to pending")
        XCTAssertEqual(states[act2Key]?.status, .pending, "legacy all-dismissed actions must reset to pending")
    }

    func testRestoreSentinelPreservesNonHidingDismissedAction() async {
        // One dismissed + one discussed action does not hide the finding on its own;
        // restoring a finding-level snooze must remove the sentinel without reactivating act1.
        await DataStore.shared.setGenomeActionStatus(rsid: "rs557", actionId: "act1", status: .dismissed)
        await DataStore.shared.setGenomeActionStatus(rsid: "rs557", actionId: "act2", status: .discussed)
        await DataStore.shared.setGenomeActionStatus(
            rsid: "rs557",
            actionId: GenomeActionState.findingSentinelActionId,
            status: .snoozed
        )

        let sentinelKey = GenomeActionState.sentinelKey(for: "rs557")
        let act1Key = GenomeActionState.key(rsid: "rs557", actionId: "act1")
        let act2Key = GenomeActionState.key(rsid: "rs557", actionId: "act2")

        await DataStore.shared.restoreGenomeFinding(rsid: "rs557", actionIds: ["act1", "act2"])
        let states = await DataStore.shared.getData().genomeActionStates
        XCTAssertNil(states[sentinelKey], "sentinel entry must be removed")
        XCTAssertEqual(states[act1Key]?.status, .dismissed, "partial dismissed action must not be reactivated")
        XCTAssertEqual(states[act2Key]?.status, .discussed, "discussed action must be preserved")
    }

    func testSampleModeIsolatesGenomeAndBackupsFromDisk() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let cloudFolder = dir.appendingPathComponent("Cloud")
        try FileManager.default.createDirectory(at: cloudFolder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let local = dir.appendingPathComponent("local.json")
        let cloud = cloudFolder.appendingPathComponent("cloud.json")
        let store = DataStore(fixtureURLs: (local, cloud))
        try SharedStoreDocument.encoded(AppData.empty).write(to: local)
        let paths = [dir, cloudFolder].map { $0.appendingPathComponent("genome-raw.txt") }
        for url in paths { try Data("fixture".utf8).write(to: url) }
        await store.enableSampleDataMode()
        let before = await store.loadGenomeFile()
        XCTAssertNil(before)
        await store.saveGenomeFile("sample", removalMarker: nil)
        let sample = await store.loadGenomeFile()
        XCTAssertEqual(sample, "sample")
        await store.deleteGenomeFile()
        let after = await store.loadGenomeFile()
        XCTAssertNil(after)
        for url in paths { XCTAssertEqual(try Data(contentsOf: url), Data("fixture".utf8)) }
        let backup = await store.backupCurrentFile(reason: "test")
        XCTAssertNil(backup)
    }

    func testSaveGenomeScanRecord() async {
        let record = GenomeScanRecord(
            scannedAt: Date(timeIntervalSince1970: 0),
            apoeHaplotype: "e3/e3",
            apoeStatus: nil,
            categoryRisks: [:]
        )
        await DataStore.shared.saveGenomeScanRecord(record, removalMarker: nil)
        let data = await DataStore.shared.getData()
        XCTAssertEqual(data.genomeScanRecord?.apoeHaplotype, "e3/e3")
    }

    // MARK: - Visit notes (auto-discuss flow)

    func testAddVisitNoteAutoDiscussesPendingActions() async {
        await DataStore.shared.setGenomeActionStatus(rsid: "rs123", actionId: "act1", status: .pending)
        let note = VisitNote(findingKey: "rs123", body: "Discussed at annual physical")
        await DataStore.shared.addVisitNote(note) // autoDiscussPending defaults to true

        let data = await DataStore.shared.getData()
        XCTAssertEqual(data.genomeVisitNotes.count, 1)
        let key = GenomeActionState.key(rsid: "rs123", actionId: "act1")
        XCTAssertEqual(data.genomeActionStates[key]?.status, .discussed,
                       "pending actions on the same finding must flip to discussed")
        XCTAssertEqual(data.genomeActionStates[key]?.linkedVisitNoteId, note.id,
                       "the discussed action must link back to the note")
    }

    func testAddVisitNoteAutoDiscussesUntouchedActionsAndPreservesNonPendingStates() async {
        let store = DataStore.shared
        await store.setGenomeActionStatus(rsid: "rs123", actionId: "started", status: .inProgress)
        await store.setGenomeActionStatus(rsid: "rs123", actionId: "done", status: .done)
        let untouchedKey = GenomeActionState.key(rsid: "rs123", actionId: "untouched")
        let startedKey = GenomeActionState.key(rsid: "rs123", actionId: "started")
        let doneKey = GenomeActionState.key(rsid: "rs123", actionId: "done")
        let before = await store.getData()
        XCTAssertNil(before.genomeActionStates[untouchedKey])

        let note = VisitNote(findingKey: "rs123", body: "Discussed at annual physical")
        let saved = await store.addVisitNote(
            note, actionIds: ["untouched", "started", "done"], autoDiscussPending: true
        )

        XCTAssertTrue(saved)
        let after = await store.getData()
        XCTAssertEqual(after.genomeVisitNotes.first?.id, note.id)
        XCTAssertEqual(after.genomeActionStates[untouchedKey]?.status, .discussed)
        XCTAssertEqual(after.genomeActionStates[untouchedKey]?.linkedVisitNoteId, note.id)
        XCTAssertEqual(before.genomeActionStates[startedKey]?.status, .inProgress)
        XCTAssertEqual(before.genomeActionStates[doneKey]?.status, .done)
        XCTAssertEqual(after.genomeActionStates[startedKey], before.genomeActionStates[startedKey])
        XCTAssertEqual(after.genomeActionStates[doneKey], before.genomeActionStates[doneKey])
    }

    func testAddVisitNoteWithoutAutoDiscussLeavesPending() async {
        await DataStore.shared.setGenomeActionStatus(rsid: "rs123", actionId: "act1", status: .pending)
        await DataStore.shared.addVisitNote(
            VisitNote(findingKey: "rs123", body: "Visit Mode checklist note"),
            actionIds: ["act1", "untouched"], autoDiscussPending: false
        )

        let data = await DataStore.shared.getData()
        let key = GenomeActionState.key(rsid: "rs123", actionId: "act1")
        XCTAssertEqual(data.genomeActionStates[key]?.status, .pending,
                       "Visit Mode (autoDiscussPending:false) must not auto-complete a deliberately-pending action")
        XCTAssertNil(data.genomeActionStates[GenomeActionState.key(rsid: "rs123", actionId: "untouched")])
    }

    func testUpdateAndRemoveVisitNote() async {
        let note = VisitNote(findingKey: "rs123", body: "original")
        await DataStore.shared.addVisitNote(note, autoDiscussPending: false)

        var edited = note
        edited.body = "edited"
        await DataStore.shared.updateVisitNote(edited, replacing: note)
        var data = await DataStore.shared.getData()
        XCTAssertEqual(data.genomeVisitNotes, [edited])

        await DataStore.shared.removeVisitNote(id: note.id)
        data = await DataStore.shared.getData()
        XCTAssertTrue(data.genomeVisitNotes.isEmpty)
    }

    func testRemoveVisitNoteClearsOnlyLinksToDeletedNote() async {
        let note = VisitNote(findingKey: "rs123", body: "Remove")
        let otherNote = VisitNote(findingKey: "rs123", body: "Keep")
        let discussed = GenomeActionState(key: "rs123:discussed", status: .discussed,
                                          updatedAt: "2026-01-01", linkedVisitNoteId: note.id)
        let done = GenomeActionState(key: "rs123:done", status: .done,
                                     updatedAt: "2026-01-01", linkedVisitNoteId: note.id)
        let unrelated = GenomeActionState(key: "rs123:other", status: .discussed,
                                          updatedAt: "2026-01-02", linkedVisitNoteId: otherNote.id)
        var initial = AppData.empty
        initial.genomeVisitNotes = [note, otherNote]
        initial.genomeActionStates = Dictionary(uniqueKeysWithValues:
            [discussed, done, unrelated].map { ($0.key, $0) }
        )
        await DataStore.shared.setInMemory(initial)

        let removed = await DataStore.shared.removeVisitNote(id: note.id)
        XCTAssertTrue(removed)
        let stored = await DataStore.shared.getData()
        XCTAssertEqual(stored.genomeVisitNotes, [otherNote])
        var expected = initial.genomeActionStates
        expected[discussed.key]?.linkedVisitNoteId = nil
        expected[done.key]?.linkedVisitNoteId = nil
        XCTAssertEqual(stored.genomeActionStates, expected)
    }

    // MARK: - Export / import serialization boundary

    func testExportRoundTrips() async throws {
        await DataStore.shared.addAlcoholDrink(AlcoholDrink(name: "IPA", oz: 12, abv: 6, date: "2026-01-01"))
        let exported = await DataStore.shared.exportData()
        let unwrapped = try XCTUnwrap(exported)
        let decoded = try JSONDecoder().decode(AppData.self, from: unwrapped)
        XCTAssertEqual(decoded.alcoholDrinks.first?.name, "IPA")
    }

    func testImportRejectsGarbage() async {
        let garbage = Data("not json".utf8)
        let ok = await DataStore.shared.importData(from: garbage)
        XCTAssertFalse(ok, "undecodable import data must be rejected")
    }
}
