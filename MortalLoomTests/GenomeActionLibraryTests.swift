import XCTest
import os
@testable import MortalLoom

// MARK: - GenomeActionLibrary Tests
//
// Library-shape tests — verify the curated genome-action library is
// internally consistent (unique IDs, all conditions reference real markers
// or known pseudo-rsids, citation IDs resolve, every action surfaces for
// at least one realistic finding).

final class GenomeActionLibraryTests: XCTestCase {

    func testLibraryIsNonEmpty() {
        XCTAssertFalse(GenomeActionLibrary.all.isEmpty, "Library should ship curated actions")
    }

    func testAllActionIdsAreUnique() {
        let ids = GenomeActionLibrary.all.map(\.id)
        XCTAssertEqual(Set(ids).count, ids.count, "Action IDs must be unique — collisions would corrupt persisted state keys")
    }

    func testAllActionTitlesAreNonEmpty() {
        for action in GenomeActionLibrary.all {
            XCTAssertFalse(action.title.isEmpty, "Action \(action.id) has empty title")
        }
    }

    func testAllActionDetailsAreNonEmpty() {
        for action in GenomeActionLibrary.all {
            XCTAssertFalse(action.detail.isEmpty, "Action \(action.id) has empty detail")
        }
    }

    /// A consumer genotype alone never decides treatment (#273), so these results defer to a doctor.
    func testHomozygousResultsDoNotPrescribeTreatment() throws {
        for (rsid, genotype) in [("rs1800562", "A/A"), ("rs6025", "T/T"), ("rs1801133", "T/T")] {
            let marker = try XCTUnwrap(GenomeEngine.allCuratedMarkers.first { $0.rsid == rsid })
            let rule = try XCTUnwrap(marker.rules.first { $0.genotypes.contains(genotype) })
            XCTAssertEqual(rule.status, .majorConcern, rsid)

            let text = try XCTUnwrap(marker.implications[rule.status])
            XCTAssertTrue(text.contains("your doctor"), "\(rsid) should point to a doctor")
            for word in ["essential", "recommended"] {
                XCTAssertFalse(text.localizedCaseInsensitiveContains(word), "\(rsid) says treatment is \(word)")
            }
        }
    }

    func testEveryActionHasAtLeastOneCondition() {
        for action in GenomeActionLibrary.all {
            XCTAssertFalse(action.conditions.isEmpty, "Action \(action.id) has no conditions — would never surface")
        }
    }

    func testAllConditionsReferenceKnownRsidsOrPseudoRsids() {
        let curatedRsids = Set(GenomeEngine.allCuratedMarkers.map(\.rsid))
        let pseudoRsids: Set<String> = [
            "apoe",
            "clinvar:pathogenic",
            "clinvar:risk_factor",
            "clinvar:drug_response",
            "clinvar:protective"
        ]
        for action in GenomeActionLibrary.all {
            for cond in action.conditions {
                let isKnown = curatedRsids.contains(cond.rsid) || pseudoRsids.contains(cond.rsid)
                XCTAssertTrue(isKnown, "Action \(action.id) references unknown rsid: \(cond.rsid)")
            }
        }
    }

    func testEveryActionHasValidUrgency() {
        let valid: Set<GenomeActionUrgency> = [.routine, .soon, .prompt]
        for action in GenomeActionLibrary.all {
            XCTAssertTrue(valid.contains(action.urgency))
        }
    }

    func testEveryActionHasValidKind() {
        let valid: Set<GenomeActionKind> = [
            .bloodTest, .screening, .habit, .lifestyle, .supplement,
            .doctorConsult, .partnerScreen, .research
        ]
        for action in GenomeActionLibrary.all {
            XCTAssertTrue(valid.contains(action.kind))
        }
    }

    func testApoeActionsHaveValidHaplotypes() {
        let validApoeHaplotypes: Set<String> = [
            "ε2/ε2", "ε2/ε3", "ε3/ε3", "ε2/ε4", "ε3/ε4", "ε4/ε4"
        ]
        for action in GenomeActionLibrary.all {
            for cond in action.conditions where cond.rsid == "apoe" {
                if let genotypes = cond.genotypes {
                    for g in genotypes {
                        XCTAssertTrue(
                            validApoeHaplotypes.contains(g),
                            "Action \(action.id) has invalid APOE haplotype: \(g)"
                        )
                    }
                }
            }
        }
    }

    func testActionsResolveForAtLeastOneFinding() {
        // Every action should match at least one realistic marker/clinvar/apoe
        // input. This catches actions whose conditions are unreachable
        // (e.g. typo'd rsid + unmatched genotype).
        let bucket = GenomePriorityEngine.bucketActions(GenomeActionLibrary.all)
        for action in GenomeActionLibrary.all {
            // For each condition, verify the action would be returned by an
            // appropriate priority lookup.
            for cond in action.conditions {
                let bucketActions = bucket.byRsid[cond.rsid] ?? []
                XCTAssertTrue(
                    bucketActions.contains(where: { $0.id == action.id }),
                    "Action \(action.id) condition rsid \(cond.rsid) doesn't bucket back to itself"
                )
            }
        }
    }

    func testHabitTemplateBridgesHaveTitlesAndCadence() {
        for action in GenomeActionLibrary.all {
            if case .habitTemplate(let template) = action.bridge {
                XCTAssertFalse(template.title.isEmpty, "Action \(action.id) habit template missing title")
                XCTAssertGreaterThan(template.cadence.target, 0, "Action \(action.id) habit template has zero target")
            }
        }
    }

    func testGoalTemplateBridgesHaveTitle() {
        for action in GenomeActionLibrary.all {
            if case .goalTemplate(let template) = action.bridge {
                XCTAssertFalse(template.title.isEmpty, "Action \(action.id) goal template missing title")
            }
        }
    }

    func testBloodMarkerBridgesResolveInBloodMarkers() {
        for action in GenomeActionLibrary.all {
            if case .bloodMarkerKey(let key) = action.bridge {
                XCTAssertFalse(key.isEmpty, "Action \(action.id) blood marker bridge has empty key")
                XCTAssertNotNil(
                    BloodMarkers.byKey[key],
                    "Action \(action.id) blood marker bridge '\(key)' does not resolve in BloodMarkers.byKey"
                )
                XCTAssertNotNil(
                    BloodMarkers.categoryIndex(forKey: key),
                    "Action \(action.id) blood marker bridge '\(key)' does not belong to any BloodMarkers.categories entry"
                )
            }
        }
    }

    func testFerritinAndCrpMarkersExistInOtherCategory() {
        let ferritin = BloodMarkers.byKey["ferritin"]
        XCTAssertNotNil(ferritin)
        XCTAssertEqual(ferritin?.label, "Ferritin")
        XCTAssertEqual(ferritin?.unit, "ng/mL")
        XCTAssertEqual(ferritin?.min, 20)
        XCTAssertEqual(ferritin?.max, 300)
        XCTAssertEqual(ferritin?.status(for: 100), .normal)
        XCTAssertEqual(ferritin?.status(for: 10), .low)
        XCTAssertEqual(ferritin?.status(for: 450), .high)

        let crp = BloodMarkers.byKey["crp"]
        XCTAssertNotNil(crp)
        XCTAssertEqual(crp?.label, "hs-CRP")
        XCTAssertEqual(crp?.unit, "mg/L")
        XCTAssertEqual(crp?.min, 0.0)
        XCTAssertEqual(crp?.max, 3.0)
        XCTAssertEqual(crp?.status(for: 1.0), .normal)
        XCTAssertEqual(crp?.status(for: 5.5), .high)

        let otherIndex = BloodMarkers.categories.firstIndex { $0.name == "Other" }
        XCTAssertNotNil(otherIndex)
        XCTAssertEqual(BloodMarkers.categoryIndex(forKey: "ferritin"), otherIndex)
        XCTAssertEqual(BloodMarkers.categoryIndex(forKey: "crp"), otherIndex)
        XCTAssertNil(BloodMarkers.categoryIndex(forKey: "nonexistent_marker"))
    }

    func testDoctorConsultActionsTendToHaveTalkingPoints() {
        // Most doctor-consult actions ship with a talking point — not strictly
        // required (some actions cover broad themes), but if missing on the
        // majority it suggests data drift. Assert a reasonable floor.
        let consults = GenomeActionLibrary.all.filter { $0.kind == .doctorConsult }
        let withTP = consults.filter { $0.doctorTalkingPoint != nil }
        XCTAssertGreaterThan(withTP.count, consults.count / 2,
                             "Most doctor-consult actions should provide a talking point")
    }

    // MARK: - matches() behaviour

    func testApoeActionMatchesItsHaplotypes() {
        // Find an APOE action and verify it matches one of its declared haplotypes
        guard let action = GenomeActionLibrary.all.first(where: { a in
            a.conditions.contains { $0.rsid == "apoe" && $0.genotypes != nil }
        }) else {
            XCTFail("Expected at least one genotype-restricted APOE action")
            return
        }
        let g = action.conditions.first(where: { $0.rsid == "apoe" })!.genotypes!.first!
        // matches() is rsid-bound; APOE actions use rsid="apoe"
        XCTAssertTrue(action.matches(rsid: "apoe", genotype: g, status: .concern))
    }

    func testApoeActionDoesNotMatchOtherHaplotypes() {
        guard let action = GenomeActionLibrary.all.first(where: { a in
            a.conditions.contains { $0.rsid == "apoe" && ($0.genotypes ?? []).contains("ε4/ε4") }
        }) else { return }  // skip if library no longer contains an ε4/ε4 action
        XCTAssertFalse(action.matches(rsid: "apoe", genotype: "ε2/ε2", status: .concern))
    }

    func testMatchesRequiresMinStatus() {
        // Build a one-off action with minStatus = .majorConcern
        let action = GenomeAction(
            id: "test-min",
            kind: .lifestyle,
            title: "T",
            detail: "D",
            urgency: .soon,
            conditions: [GenomeActionCondition(rsid: "rs1", minStatus: .majorConcern)],
            bridge: nil,
            citationIds: [],
            doctorTalkingPoint: nil
        )
        XCTAssertFalse(action.matches(rsid: "rs1", genotype: nil, status: .concern))
        XCTAssertTrue(action.matches(rsid: "rs1", genotype: nil, status: .majorConcern))
    }

    func testMatchesRequiresRsid() {
        let action = GenomeAction(
            id: "test-rsid",
            kind: .lifestyle,
            title: "T",
            detail: "D",
            urgency: .soon,
            conditions: [GenomeActionCondition(rsid: "rs1")],
            bridge: nil,
            citationIds: [],
            doctorTalkingPoint: nil
        )
        XCTAssertTrue(action.matches(rsid: "rs1", genotype: nil, status: .concern))
        XCTAssertFalse(action.matches(rsid: "rs2", genotype: nil, status: .concern))
    }

    func testMatchesNormalizesGenotype() {
        let action = GenomeAction(
            id: "test-norm",
            kind: .lifestyle,
            title: "T",
            detail: "D",
            urgency: .soon,
            conditions: [GenomeActionCondition(rsid: "rs1", genotypes: ["A/T"])],
            bridge: nil,
            citationIds: [],
            doctorTalkingPoint: nil
        )
        // "TA" should normalize to "A/T" and match
        XCTAssertTrue(action.matches(rsid: "rs1", genotype: "TA", status: .concern))
        XCTAssertTrue(action.matches(rsid: "rs1", genotype: "A/T", status: .concern))
        XCTAssertFalse(action.matches(rsid: "rs1", genotype: "C/G", status: .concern))
    }

    func testMatchesGenotypeRequiresValueWhenAllowlistPresent() {
        let action = GenomeAction(
            id: "test-allow",
            kind: .lifestyle,
            title: "T",
            detail: "D",
            urgency: .soon,
            conditions: [GenomeActionCondition(rsid: "rs1", genotypes: ["A/A"])],
            bridge: nil,
            citationIds: [],
            doctorTalkingPoint: nil
        )
        XCTAssertFalse(action.matches(rsid: "rs1", genotype: nil, status: .concern))
    }

    // MARK: - Action kinds & cosmetics

    func testGenomeActionKindLabelsAreNonEmpty() {
        for kind in [GenomeActionKind.bloodTest, .screening, .habit, .lifestyle,
                     .supplement, .doctorConsult, .partnerScreen, .research] {
            XCTAssertFalse(kind.label.isEmpty)
            XCTAssertFalse(kind.icon.isEmpty)
        }
    }

    func testGenomeActionUrgencyLabelsAreDistinct() {
        let labels = [
            GenomeActionUrgency.routine.label,
            GenomeActionUrgency.soon.label,
            GenomeActionUrgency.prompt.label
        ]
        XCTAssertEqual(Set(labels).count, labels.count)
    }

    // MARK: - GenomeActionState

    func testActionStateKey() {
        let key = GenomeActionState.key(rsid: "rs1234", actionId: "my-action")
        XCTAssertEqual(key, "rs1234:my-action")
    }

    func testActionStateIsResolved() {
        XCTAssertTrue(GenomeActionState(key: "k", status: .discussed).isResolved)
        XCTAssertTrue(GenomeActionState(key: "k", status: .done).isResolved)
        XCTAssertFalse(GenomeActionState(key: "k", status: .pending).isResolved)
        XCTAssertFalse(GenomeActionState(key: "k", status: .inProgress).isResolved)
        XCTAssertFalse(GenomeActionState(key: "k", status: .snoozed).isResolved)
        XCTAssertFalse(GenomeActionState(key: "k", status: .dismissed).isResolved)
    }

    func testActionStateCodableRoundTrip() throws {
        let state = GenomeActionState(
            key: "rs1:a1",
            status: .inProgress,
            updatedAt: "2026-01-15",
            note: "Working on it",
            linkedGoalId: UUID(),
            linkedHabitId: UUID(),
            linkedVisitNoteId: UUID()
        )
        let data = try JSONEncoder().encode(state)
        let decoded = try JSONDecoder().decode(GenomeActionState.self, from: data)
        XCTAssertEqual(state, decoded)
    }

    func testGeneticEvidenceCodableRoundTrip() throws {
        let evidence = GeneticEvidence(rsid: "rs1234", gene: "TEST", reason: "concern", actionId: "a1")
        let data = try JSONEncoder().encode(evidence)
        let decoded = try JSONDecoder().decode(GeneticEvidence.self, from: data)
        XCTAssertEqual(evidence, decoded)
    }

    // MARK: - NavigationFocus Bridge Routing

    @MainActor
    func testRouteToBloodMarkerSetsTestsTabAndPostsFocusNotification() {
        let suiteName = "NavigationFocusTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set(BloodTab.donations.rawValue, forKey: BloodTab.selectedKey)

        let center = NotificationCenter()
        let navigatedPage = OSAllocatedUnfairLock<AppPage?>(initialState: nil)
        let focusedMarker = OSAllocatedUnfairLock<String?>(initialState: nil)
        let navToken = center.addObserver(forName: .navigateToPage, object: nil, queue: nil) { notif in
            let page = notif.object as? AppPage
            navigatedPage.withLock { $0 = page }
        }
        let focusToken = center.addObserver(forName: .focusBloodMarker, object: nil, queue: nil) { notif in
            let key = notif.object as? String
            focusedMarker.withLock { $0 = key }
        }
        defer {
            center.removeObserver(navToken)
            center.removeObserver(focusToken)
            NavigationFocus.clear()
        }

        NavigationFocus.routeToBloodMarker("ferritin", userDefaults: defaults, center: center)

        XCTAssertEqual(defaults.string(forKey: BloodTab.selectedKey), BloodTab.tests.rawValue)
        XCTAssertEqual(navigatedPage.withLock { $0 }, .blood)
        XCTAssertEqual(focusedMarker.withLock { $0 }, "ferritin")
        XCTAssertNil(NavigationFocus.consumeBloodMarkerKey(matching: "crp"))
        XCTAssertEqual(NavigationFocus.consumeBloodMarkerKey(matching: "ferritin"), "ferritin")
        XCTAssertNil(NavigationFocus.consumeBloodMarkerKey())
    }

    @MainActor
    func testRouteToLifestyleFieldNavigatesAndQueuesField() {
        let center = NotificationCenter()
        let navigatedPage = OSAllocatedUnfairLock<AppPage?>(initialState: nil)
        let focusedFieldRaw = OSAllocatedUnfairLock<String?>(initialState: nil)
        let navToken = center.addObserver(forName: .navigateToPage, object: nil, queue: nil) { notif in
            let page = notif.object as? AppPage
            navigatedPage.withLock { $0 = page }
        }
        let focusToken = center.addObserver(forName: .focusLifestyleField, object: nil, queue: nil) { notif in
            let raw = notif.object as? String
            focusedFieldRaw.withLock { $0 = raw }
        }
        defer {
            center.removeObserver(navToken)
            center.removeObserver(focusToken)
            NavigationFocus.clear()
        }

        NavigationFocus.routeToLifestyleField(.sleepHoursPerNight, center: center)

        XCTAssertEqual(navigatedPage.withLock { $0 }, .lifestyle)
        XCTAssertEqual(focusedFieldRaw.withLock { $0 }, LifestyleField.sleepHoursPerNight.rawValue)
        XCTAssertNil(NavigationFocus.consumeLifestyleField(matching: .dietQuality))
        XCTAssertEqual(NavigationFocus.consumeLifestyleField(matching: .sleepHoursPerNight), .sleepHoursPerNight)
        XCTAssertNil(NavigationFocus.consumeLifestyleField())
    }

    @MainActor
    func testRouteToAlcoholIntakeRoutesToHabitsAlcoholTab() {
        let center = NotificationCenter()
        let navigatedPage = OSAllocatedUnfairLock<AppPage?>(initialState: nil)
        let focusedHabitTabRaw = OSAllocatedUnfairLock<String?>(initialState: nil)
        let focusedLifestyleRaw = OSAllocatedUnfairLock<String?>(initialState: nil)
        let navToken = center.addObserver(forName: .navigateToPage, object: nil, queue: nil) { notif in
            let page = notif.object as? AppPage
            navigatedPage.withLock { $0 = page }
        }
        let habitToken = center.addObserver(forName: .focusHabitTab, object: nil, queue: nil) { notif in
            let raw = notif.object as? String
            focusedHabitTabRaw.withLock { $0 = raw }
        }
        let lifestyleToken = center.addObserver(forName: .focusLifestyleField, object: nil, queue: nil) { notif in
            let raw = notif.object as? String
            focusedLifestyleRaw.withLock { $0 = raw }
        }
        defer {
            center.removeObserver(navToken)
            center.removeObserver(habitToken)
            center.removeObserver(lifestyleToken)
            NavigationFocus.clear()
        }

        NavigationFocus.clear()
        NavigationFocus.routeToLifestyleField(.alcoholIntake, center: center)

        XCTAssertEqual(navigatedPage.withLock { $0 }, .habits)
        XCTAssertEqual(focusedHabitTabRaw.withLock { $0 }, HabitTab.alcohol.rawValue)
        XCTAssertNil(focusedLifestyleRaw.withLock { $0 })
        XCTAssertNil(NavigationFocus.pendingLifestyleField)
        XCTAssertNil(NavigationFocus.consumeHabitTab(matching: .sauna))
        let consumed = NavigationFocus.consumeHabitTab(matching: .alcohol)
        XCTAssertEqual(consumed, .alcohol)
        XCTAssertNil(NavigationFocus.consumeHabitTab())

        // Exercise HabitsPage's focus state when Alcohol is hidden in Settings:
        // Alcohol becomes temporarily visible without altering saved tab or visibility,
        // and leaving the page restores the saved tab and hides Alcohol again.
        var hiddenState = HabitTabFocusState(
            selectedTab: .sauna,
            transientTab: nil,
            showAlcohol: false,
            showNicotine: false,
            showSauna: true
        )
        hiddenState.focus(.alcohol)
        XCTAssertEqual(hiddenState.effectiveTab, .alcohol)
        XCTAssertTrue(hiddenState.visibleTabs.contains(.alcohol))
        XCTAssertEqual(hiddenState.selectedTab, .sauna)
        XCTAssertFalse(hiddenState.showAlcohol)

        hiddenState.clearTransient()
        XCTAssertEqual(hiddenState.effectiveTab, .sauna)
        XCTAssertFalse(hiddenState.visibleTabs.contains(.alcohol))

        // When Alcohol is already enabled in Settings, focusing updates selectedTab directly.
        var visibleState = HabitTabFocusState(
            selectedTab: .myHabits,
            transientTab: nil,
            showAlcohol: true,
            showNicotine: true,
            showSauna: true
        )
        visibleState.focus(.alcohol)
        XCTAssertEqual(visibleState.effectiveTab, .alcohol)
        XCTAssertEqual(visibleState.selectedTab, .alcohol)
        XCTAssertNil(visibleState.transientTab)
    }

    @MainActor
    func testPendingFocusIsClearedWhenNavigationSupersedesIt() {
        let suiteName = "NavigationFocusSupersedeTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        let center = NotificationCenter()
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            NavigationFocus.clear()
        }

        // A Habits navigation immediately supersedes an unconsumed Blood focus.
        NavigationFocus.routeToBloodMarker("ferritin", userDefaults: defaults, center: center)
        XCTAssertEqual(NavigationFocus.pendingBloodMarkerKey, "ferritin")

        NavigationFocus.routeToLifestyleField(.alcoholIntake, center: center)
        XCTAssertNil(NavigationFocus.pendingBloodMarkerKey)
        XCTAssertNil(NavigationFocus.consumeBloodMarkerKey())
        XCTAssertEqual(NavigationFocus.pendingHabitTab, .alcohol)

        // Navigating to a matching page preserves the pending focus; a different page clears it.
        NavigationFocus.clearIfSuperseded(navigatingTo: .habits)
        XCTAssertEqual(NavigationFocus.pendingHabitTab, .alcohol)

        NavigationFocus.clearIfSuperseded(navigatingTo: .overview)
        XCTAssertNil(NavigationFocus.pendingHabitTab)
        XCTAssertNil(NavigationFocus.consumeHabitTab())
    }
}
