# MortalLoom

<p align="center">
  <img src="MortalLoom/App/Assets.xcassets/AppLogo.imageset/AppLogo.png" alt="MortalLoom" width="200" />
</p>

<p align="center">
  <strong>Spend your time on what actually matters.</strong>
</p>

<p align="center">
  Privacy-first life planning for iOS and macOS. Name your North Star, build life pillars, and track the goals and habits that support them. Explore how your health and lifestyle affect your longevity estimate.
</p>

<p align="center">
  No accounts. No servers. No tracking. Your data stays on your device and in your iCloud.
</p>

## Features

**Align your time**

- **North Star** names your lifelong purpose.
- **Life Pillars** break that purpose into three to six areas of focus.
- **Concrete Goals** give you a deadline and a way to track progress in each pillar.
- **Alignment Score** combines average progress on active supporting goals with how often you meet your linked habit targets.
- **Stagnation Prompts** invite you to reflect when a pillar or goal goes quiet.
- **Weekly Review** guides you through five minutes of reflection and planning.

**Extend your runway**

- **Longevity Clock** estimates life expectancy using your profile, lifestyle and available health data.
- **Blood Tests** include reference ranges for 40+ markers so you can compare your results.
- **Body Composition** tracks your weight and body fat.
- **Substance Tracking** logs alcohol and nicotine use and shows NIAAA risk levels for alcohol.
- **Apple Health** integration imports steps, heart rate, HRV, sleep, VO₂ max and more with your permission.
- **Lifestyle Assessment** shows how habits affect your longevity estimate.
- **Life Calendar** places goal dates on a timeline of your life in years, months or weeks.
- **LEV Tracker** counts down to 2045, a hypothetical target for Longevity Escape Velocity.

**MortalLoom Pro** is an optional one-time purchase. It unlocks four features.

- **Genome Analysis** lets you import 23andMe or AncestryDNA data and compare variants with ClinVar on your device.
- **Blood Marker Insights** adds trend alerts and shows how your results correlate with daily activity.
- **Epigenetic Age** compares your biological age with your chronological age over time.
- **Eye Prescription History** tracks changes across eye exams.

## Privacy

We never receive your records. There are no analytics, no telemetry, no third-party SDKs, and no server-side components. The optional location lookup sends a coordinate to Apple's geocoder and, for air quality, to Open-Meteo, a public air-quality service; only the resulting country, region and air-quality level are kept. All data is stored locally on your device and optionally synced via your personal iCloud account. Goal work blocks you add to a calendar may also sync with that calendar's account. You can export your data anytime.

## Development

### Prerequisites

- Xcode 16+
- [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`)
- Apple Developer account (Team ID: TYQ32QCF6K)

### Setup

```bash
# Clone
git clone git@github.com:atomantic/MortalLoom.git
cd MortalLoom

# Configure deployment credentials
cp .env.example .env
# Edit .env with your App Store Connect API key details

# Generate Xcode project
xcodegen generate

# Build (adjust the simulator name to one installed locally: `xcrun simctl list devices available`)
xcodebuild build -project MortalLoom.xcodeproj -scheme MortalLoom_iOS \
  -destination 'platform=iOS Simulator,name=iPhone 17' \
  -configuration Debug CODE_SIGNING_ALLOWED=NO -quiet
```

### Local tests

```sh
# Existing complete iOS unit-test gate.
./scripts/test-native.sh
# Optional native macOS unit suite or both suites.
./scripts/test-native.sh --macos
./scripts/test-native.sh --all
# Focused iteration; run the complete applicable gate before shipping.
./scripts/test-native.sh --ios --only-testing MortalLoomTests_iOS/SomeTestSuite
```

Regenerate the tracked Xcode project with `xcodegen generate` after changing
`project.yml` (or pass `--regenerate-project`). The script uses checkout-local,
platform-specific DerivedData, limits Xcode jobs, and disables parallel
XCTest workers. When the optional slashdo native lane is installed, the script
shares its host-wide queue and simulator ownership/cleanup with other
projects; it detects standard Codex, Claude and OpenCode installations, or
use `SLASHDO_NATIVE_XCODE=/path/to/native-xcode.sh`. An invalid explicit
helper path fails instead of bypassing the queue. Without slashdo, direct
Xcode fallback remains available, warns that no host-wide lock is held,
and never explicitly boots, shuts down or erases devices. Xcode may leave a
simulator booted; avoid concurrent fallback native jobs.
Select an explicit available iPhone simulator with `--simulator-id YOUR_UDID`
or `MORTALLOOM_TEST_SIMULATOR_ID=YOUR_UDID` for the local deploy test gate.
The deploy gate still runs the complete iOS unit suite for every release
platform unless its existing explicit skip flag is supplied.

### Deploy to TestFlight

Before release, run the [two-device iCloud smoke test](docs/icloud-smoke-test.md) with synthetic data on signed iPhone and Mac builds.

```bash
./deploy.sh              # all platforms (iOS + macOS), same as --all
./deploy.sh --ios        # iOS only
./deploy.sh --macos      # macOS only
./deploy.sh --all        # Both platforms
./deploy.sh --skip-tests # Skip test run
```

### Project Structure

```
MortalLoom/
├── App/          # Entry point, Info.plist, entitlements
├── Theme/        # Adaptive colors, layout constants, card styles
├── Views/        # SwiftUI views per feature section
├── Engine/       # Pure computation (longevity clock, risk assessment)
├── Services/     # Stateful I/O (HealthKit, ClinVar, notifications, StoreKit, calendar, location, air quality)
├── Models/       # Data types (health metrics, blood markers)
├── Storage/      # Actor-based file I/O, iCloud sync
```

## Tech Stack

- **Swift 6.0** / **SwiftUI**
- **iOS 17.0+** / **macOS 14.0+**
- **XcodeGen** for project generation
- **HealthKit** for Apple Health integration
- **iCloud Documents** for cross-device sync
- **Local `deploy.sh`** for TestFlight uploads

## License

MIT — see [LICENSE](./LICENSE).
