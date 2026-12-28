# App Store Submission Checklist

Check the product descriptions and privacy declarations in App Store Connect for
each submission. Editing this checklist or the local StoreKit file leaves the
live listings unchanged.

## Product descriptions

Use the following wording for the Alignment Score, blood tests and Pro sections
of **both** English (U.S.) descriptions.

> Your Alignment Score combines average progress on active supporting goals with how often you meet your linked habit targets.
>
> Log results for 40+ blood test markers and compare them with reference ranges for free.
>
> MortalLoom Pro is an optional one-time purchase. It unlocks genome analysis, blood marker trend alerts and activity correlations, epigenetic age tracking, and eye prescription history.

For each platform, check the marker count against `BloodMarkers.all`, the score
against `GoalEngine.alignmentScore` and `HabitEngine.alignmentContribution`, and
the Pro list against `PaywallView`. Remove any conflicting claims elsewhere in
the description. Use “import” for genome files. Keep blood test entry, body
composition, substance tracking and data export out of the paid feature list.

- [ ] **iOS** — Save the version’s Description in App Store Connect, reopen it and verify all three passages.
- [ ] **macOS** — Save the Mac version’s Description separately, reopen it and verify all three passages.
- [ ] **MortalLoom Pro** — Check the in-app purchase description against `MortalLoom/App/Products.storekit` and confirm the product is non-consumable.

## Privacy Nutrition Labels

The on-device `PrivacyInfo.xcprivacy` manifest is the source of truth for accessed-API reasons.

MortalLoom is privacy-first: no accounts, no telemetry, no third-party tracking. The
only outbound network calls are to public, keyless, account-less APIs.

| Data type | Collected? | Linked to you? | Used for tracking? | Why |
|---|---|---|---|---|
| Coarse Location | Yes (transient) | **Not Linked to You** | No | A rounded ~1 km coordinate is sent to `air-quality-api.open-meteo.com` for a single AQI lookup. No account/API key/cookie; the coordinate is never persisted (`AirQualityService.fetch` rounds to 0.01°, `LocationService.takeCoordinate()` discards it as it is read, and the request uses an ephemeral session with no cache or cookies). |

**Verify before each submission:** in App Store Connect → App Privacy, confirm
**Coarse Location** is declared as *collected*, **Not Linked to You**, **not used for
tracking**, with the "App Functionality" purpose. No other data types are collected.

Reference: `MortalLoom/Services/AirQualityService.swift`,
`MortalLoom/Services/LocationService.swift`, `MortalLoom/App/PrivacyInfo.xcprivacy`.
