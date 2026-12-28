# CLAUDE.md

## Commands

```bash
# Generate Xcode project (required after project.yml changes)
xcodegen generate

# Build iOS (the `name=` must match an iPhone installed locally: `xcrun simctl list devices available`)
xcodebuild build -project MortalLoom.xcodeproj -scheme MortalLoom_iOS \
  -destination 'platform=iOS Simulator,name=iPhone 17' \
  -configuration Debug -derivedDataPath .build/DerivedData CODE_SIGNING_ALLOWED=NO -quiet

# Build macOS
xcodebuild build -project MortalLoom.xcodeproj -scheme MortalLoom_macOS \
  -destination 'platform=macOS' -configuration Debug -derivedDataPath .build/DerivedData CODE_SIGNING_ALLOWED=NO -quiet

# Run tests (existing full iOS gate, optional macOS or focused unit suites)
./scripts/test-native.sh --ios
./scripts/test-native.sh --macos
./scripts/test-native.sh --ios --only-testing MortalLoomTests_iOS/SomeTestSuite

# Parallel runs: a dedicated simulator per run (the trap deletes it when the run ends, pass or fail)
# Each parallel run needs its own checkout or worktree: the script's DerivedData path is fixed per checkout.
# Replace iOS-26-5 with an installed runtime from `xcrun simctl list runtimes` (identifier after "SimRuntime.").
(
  UDID="$(xcrun simctl create "MortalLoom Test $$" com.apple.CoreSimulator.SimDeviceType.iPhone-17 com.apple.CoreSimulator.SimRuntime.iOS-26-5)" || exit 1
  trap 'xcrun simctl delete "$UDID"' EXIT
  ./scripts/test-native.sh --ios --simulator-id "$UDID"
)

# Deploy to TestFlight
./deploy.sh              # all platforms (iOS + macOS), same as --all
./deploy.sh --ios        # iOS only
./deploy.sh --macos      # macOS only
./deploy.sh --all        # all platforms
./deploy.sh --skip-tests # Skip tests
```

Use the shared native test entrypoint for local iteration instead of raw
parallel Xcode tests. It uses checkout-local DerivedData, limits Xcode jobs,
and delegates to an optional installed slashdo host-wide lane; see README for
simulator selection and fallback. Regenerate the tracked project first when
project.yml changes. Run the complete required unit suite before shipping.

`scripts/test-native.sh` takes no DerivedData flag: it always uses its own checkout-local `.build/TestDerivedData/{ios,macos}`. The `xcodebuild build` commands above pass `-derivedDataPath .build/DerivedData` (`.build/` is gitignored). Only delete simulators you created yourself, and never use one already booted by another run.

## Product Vision

MortalLoom is a **privacy-first longevity tracking app**. No accounts, no logins, no data collection, no telemetry, no third-party tracking. Your health data stays on your device and in your iCloud — never on our servers (we don't have any). You can export your data anytime, but it's never shared without your explicit action.

This is the core brand promise and must be reflected in all App Store copy, marketing, and in-app messaging.

## Architecture

MortalLoom is a native iOS/macOS SwiftUI app for lifespan health tracking. It mirrors the MeatSpace section of the PortOS web app under a new brand.

- **Bundle ID**: `net.shadowpuppet.MeatSpaceTracker`
- **Team ID**: `TYQ32QCF6K`
- **App Store Connect ID**: `6760883701`
- **Platforms**: iOS 17.0+, macOS 14.0+
- **Language**: Swift 6.0

### Project Structure
```
MortalLoom/
├── App/          # Entry point, Info.plist, entitlements
├── Theme/        # Colors, layout constants, card styles
├── Views/        # SwiftUI views (Overview, Body, Substances, Blood, Genome, Lifestyle, Settings)
├── Engine/       # Pure computation (longevity clock, risk assessment, rolling averages)
├── Services/     # Stateful I/O orchestrators (HealthKit, ClinVar, notifications, StoreKit, calendar, location, air quality)
├── Models/       # Data types (health metrics, blood markers, genome variants)
├── Storage/      # Actor-based file I/O, iCloud sync
```

### Key Features
- Alignment Score combines average progress on active supporting goals with how often linked habits meet their targets (`GoalEngine.alignmentScore`, `HabitEngine.alignmentContribution`).
- Longevity clock countdown with life expectancy calculation
- Alcohol & nicotine substance tracking with NIAAA risk levels
- Blood test entry and reference ranges for 40+ markers
- Body composition tracking
- Apple Health integration
- Lifestyle questionnaire for mortality calculations

**MortalLoom Pro** is a one-time purchase. Keep descriptions in sync with `PaywallView` and the feature gates. Pro unlocks genome analysis with ClinVar, blood marker trend alerts and activity correlations, epigenetic age tracking, and eye prescription history. Blood test entry, body composition, substance tracking and data export are free.

### Data Source
- **XcodeGen** (`project.yml`) is the source of truth — never edit xcodeproj directly
- **iCloud Documents** with local fallback for data persistence

## Code Conventions

- **No classes** — use functional programming + actors
- **No try/catch** — errors bubble to centralized handling
- **Pure engine functions** — no side effects, testable in isolation
- **Platform-adaptive** — `#if os(macOS)` / `#if os(iOS)` guards
- **Dark mode default** with light/dark adaptive colors
- **Single-line emoji-prefixed logging**

## iCloud Sync Pattern

Data is stored as one JSON file (`MortalLoom.json`) in the iCloud ubiquity container (`iCloud.net.shadowpuppet.MeatSpaceTracker`) with a local copy in Documents. `DataStore` (actor) keeps a per-iCloud-account `StoreSyncHistory` in the local sandbox (last/previous verified cloud bytes plus a pending-local marker) and reconciles local and cloud edits with a three-way merge in `SharedStoreDocument` (records merge by `id`, health metrics by `date`); `SharedStoreDocument` also preserves unknown/PortOS fields on save. Suspicious contractions, divergent same-field edits, account changes, or an unreadable store block writes and send the user to the recovery screen (`ContentView` `.recovery`). Values that two devices imported from Apple Health are not such edits: the merge keeps the cloud's. A field that a form can also write needs an import record (`SharedStoreDocument.importedReadings`), or a typed value would be dropped silently. Record edits from forms should pass the snapshot the form opened with (see `updateGoal(_:replacing:)`). Every iCloud write records the revisions it replaces in the `_mortalLoomSync` marker (`SharedStoreDocument.recordingLineage`); a single iCloud conflict version is auto-merged only when that ancestry proves the common base. `ICloudMonitor` watches `NSMetadataQuery` and app foregrounding, debounces 2s, calls `DataStore.reloadIfNeeded()`, and posts `.dataDidSync` when data changed.

## Git Workflow

- **main**: Active development
- **Push pattern**: `git pull --rebase --autostash && git push`
