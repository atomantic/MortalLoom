import Foundation
import CoreLocation

/// The slice of `CLLocationManager` that `LocationService` uses, so tests can
/// substitute a fake that never shows a permission prompt.
@MainActor
protocol LocationManaging: AnyObject {
    var authorizationStatus: CLAuthorizationStatus { get }
    var delegate: CLLocationManagerDelegate? { get set }
    var desiredAccuracy: CLLocationAccuracy { get set }
    func requestWhenInUseAuthorization()
    func requestLocation()
}

extension CLLocationManager: LocationManaging {}

// Privacy note: LocationService requests a single coarse location fix (country-level accuracy),
// reverse-geocodes it to an ISO country code + region via Apple's network geocoder (CLGeocoder),
// briefly uses the coordinate for air-quality lookup via AirQualityService,
// and then discards the coordinates. The coordinate is never persisted; it is sent to Apple's
// geocoder and to Open-Meteo for air quality.

@Observable @MainActor
final class LocationService: NSObject {
    static let shared = LocationService(manager: CLLocationManager(), geocode: appleGeocode)

    typealias Place = (countryCode: String, administrativeArea: String?)
    typealias Geocode = @MainActor (CLLocation) async -> Place?

    enum Status: Equatable {
        case idle
        case requesting      // waiting for permission
        case detecting       // got permission, waiting for location fix
        case done
        case denied
        case failed(String)
    }

    var status: Status = .idle
    var isBusy: Bool { status == .requesting || status == .detecting }
    var detectedCountryCode: String?
    var detectedRegionCode: String?
    /// Coordinate from the most recent successful fix. Removed by `takeCoordinate()`
    /// when a caller consumes it (e.g., for an air-quality lookup).
    /// We keep it only long enough for the one-shot lookup; it is never persisted.
    private(set) var lastCoordinate: CLLocationCoordinate2D?

    private let manager: any LocationManaging
    private let geocode: Geocode
    private var detection: Task<Void, Never>?
    private var authorizationContinuation: CheckedContinuation<CLAuthorizationStatus, Never>?
    private var locationContinuation: CheckedContinuation<CLLocation?, Never>?

    init(manager: any LocationManaging, geocode: @escaping Geocode) {
        self.manager = manager
        self.geocode = geocode
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyKilometer
    }

    /// Returns once detection has succeeded, been denied, or failed, including any
    /// wait for the permission prompt. A call made while a detection is already
    /// running waits for that one instead of starting another.
    func detect() async {
        if let detection {
            await detection.value
            return
        }
        let task = Task {
            await performDetection()
            detection = nil
        }
        detection = task
        await task.value
    }

    private func performDetection() async {
        detectedCountryCode = nil
        detectedRegionCode = nil
        lastCoordinate = nil

        var authStatus = manager.authorizationStatus
        if authStatus == .notDetermined {
            status = .requesting
            authStatus = await withCheckedContinuation { c in
                authorizationContinuation = c
                manager.requestWhenInUseAuthorization()
            }
        }
        guard isAuthorized(authStatus) else {
            status = .denied
            return
        }
        await requestLocationAndGeocode()
    }

    private func isAuthorized(_ status: CLAuthorizationStatus) -> Bool {
        #if os(iOS)
        return status == .authorizedWhenInUse || status == .authorizedAlways
        #else
        return status == .authorized
        #endif
    }

    private func requestLocationAndGeocode() async {
        status = .detecting
        let loc = await withCheckedContinuation { c in
            locationContinuation = c
            manager.requestLocation()
        }
        guard let loc else {
            status = .failed("Could not determine location")
            return
        }
        lastCoordinate = loc.coordinate
        guard let place = await geocode(loc) else {
            status = .failed("Could not determine country")
            return
        }
        detectedCountryCode = place.countryCode
        detectedRegionCode = regionCode(area: place.administrativeArea, country: place.countryCode)
        status = .done
    }

    private static func appleGeocode(_ location: CLLocation) async -> Place? {
        guard let placemark = try? await CLGeocoder().reverseGeocodeLocation(location).first,
              let code = placemark.isoCountryCode else { return nil }
        return (code, placemark.administrativeArea)
    }

    /// The authorization delegate also fires with `.notDetermined` (on manager
    /// creation and when the prompt is raised); only a real decision resumes.
    func authorizationDidChange(_ status: CLAuthorizationStatus) {
        guard status != .notDetermined else { return }
        authorizationContinuation?.resume(returning: status)
        authorizationContinuation = nil
    }

    /// `nil` means the location request failed.
    func locationRequestDidFinish(_ location: CLLocation?) {
        locationContinuation?.resume(returning: location)
        locationContinuation = nil
    }

    /// Hand over the transient coordinate and discard the stored copy, so it is
    /// consumed at most once and nothing lingers in memory.
    func takeCoordinate() -> CLLocationCoordinate2D? {
        defer { lastCoordinate = nil }
        return lastCoordinate
    }

    /// Build an ISO 3166-2 region code (e.g. "US-CA") from a geocoded placemark.
    /// Apple returns `administrativeArea` as a state/province abbreviation in the
    /// US and a full name in some other locales (e.g. "England" for GB), so we
    /// try direct code-match first and fall back to reverse name lookup.
    private func regionCode(area: String?, country: String) -> String? {
        guard let area else { return nil }
        let candidate = "\(country.uppercased())-\(area.uppercased())"
        if LocationEngine.regionDisplayName(candidate) != candidate { return candidate }
        return LocationEngine.regionCode(countryCode: country, administrativeAreaName: area)
    }
}

extension LocationService: CLLocationManagerDelegate {
    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        Task { @MainActor in
            locationRequestDidFinish(locations.first)
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        Task { @MainActor in
            locationRequestDidFinish(nil)
        }
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let s = manager.authorizationStatus
        Task { @MainActor in
            authorizationDidChange(s)
        }
    }
}
