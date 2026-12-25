import CoreLocation
import XCTest
@testable import MortalLoom

/// Drives `LocationService` through a fake manager and geocoder, so no
/// permission prompt is shown and no network request is made.
@MainActor
final class LocationServiceTests: XCTestCase {

    private final class FakeManager: LocationManaging {
        var authorizationStatus: CLAuthorizationStatus
        weak var delegate: CLLocationManagerDelegate?
        var desiredAccuracy: CLLocationAccuracy = 0
        var authorizationRequests = 0
        var locationRequests = 0

        init(_ status: CLAuthorizationStatus) { authorizationStatus = status }
        func requestWhenInUseAuthorization() { authorizationRequests += 1 }
        func requestLocation() { locationRequests += 1 }
    }

    private let fix = CLLocation(latitude: 37.77, longitude: -122.42)

    private var granted: CLAuthorizationStatus {
        #if os(iOS)
        .authorizedWhenInUse
        #else
        .authorized
        #endif
    }

    private func makeService(
        _ manager: FakeManager,
        place: LocationService.Place? = ("US", "CA")
    ) -> LocationService {
        LocationService(manager: manager, geocode: { _ in place })
    }

    private func waitUntil(_ condition: () -> Bool) async {
        for _ in 0..<1_000 where !condition() { await Task.yield() }
        XCTAssertTrue(condition())
    }

    func testFirstTimeGrantReturnsOnlyAfterGeocoding() async {
        let manager = FakeManager(.notDetermined)
        let service = makeService(manager)
        var finished = false
        let detection = Task {
            await service.detect()
            finished = true
        }
        await waitUntil { manager.authorizationRequests == 1 }

        service.authorizationDidChange(.notDetermined)
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(service.status, .requesting)
        XCTAssertEqual(manager.locationRequests, 0)

        service.authorizationDidChange(granted)
        await waitUntil { manager.locationRequests == 1 }
        XCTAssertFalse(finished)

        service.locationRequestDidFinish(fix)
        await detection.value
        XCTAssertEqual(service.status, .done)
        XCTAssertEqual(service.detectedCountryCode, "US")
        XCTAssertEqual(service.detectedRegionCode, "US-CA")
        XCTAssertEqual(service.takeCoordinate()?.latitude, fix.coordinate.latitude)
        XCTAssertNil(service.takeCoordinate())
        XCTAssertNil(service.lastCoordinate)
    }

    func testDenialAtPromptFinishesWithoutRequestingLocation() async {
        for refusal in [CLAuthorizationStatus.denied, .restricted] {
            let manager = FakeManager(.notDetermined)
            let service = makeService(manager)
            let detection = Task { await service.detect() }
            await waitUntil { manager.authorizationRequests == 1 }

            service.authorizationDidChange(refusal)
            service.authorizationDidChange(refusal)
            await detection.value
            XCTAssertEqual(service.status, .denied)
            XCTAssertEqual(manager.locationRequests, 0)
        }
    }

    func testConcurrentDetectJoinsTheRequestInFlight() async {
        let manager = FakeManager(.notDetermined)
        let service = makeService(manager)
        var results: [String?] = []
        let first = Task {
            await service.detect()
            results.append(service.detectedCountryCode)
        }
        await waitUntil { manager.authorizationRequests == 1 }
        let second = Task {
            await service.detect()
            results.append(service.detectedCountryCode)
        }
        for _ in 0..<20 { await Task.yield() }
        XCTAssertTrue(results.isEmpty)

        service.authorizationDidChange(granted)
        await waitUntil { manager.locationRequests == 1 }
        service.locationRequestDidFinish(fix)
        service.locationRequestDidFinish(fix)
        await first.value
        await second.value
        XCTAssertEqual(results, ["US", "US"])
        XCTAssertEqual(manager.authorizationRequests, 1)
        XCTAssertEqual(manager.locationRequests, 1)
    }

    func testFailedRetryDropsEarlierResults() async {
        let manager = FakeManager(granted)
        let service = makeService(manager)
        let first = Task { await service.detect() }
        await waitUntil { manager.locationRequests == 1 }
        service.locationRequestDidFinish(fix)
        await first.value

        let retry = Task { await service.detect() }
        await waitUntil { manager.locationRequests == 2 }
        service.locationRequestDidFinish(nil)
        await retry.value
        XCTAssertEqual(service.status, .failed("Could not determine location"))
        XCTAssertNil(service.detectedCountryCode)
        XCTAssertNil(service.detectedRegionCode)
        XCTAssertNil(service.lastCoordinate)
    }

    func testGeocodingFailureFinishesAsFailed() async {
        let manager = FakeManager(granted)
        let service = makeService(manager, place: nil)
        let detection = Task { await service.detect() }
        await waitUntil { manager.locationRequests == 1 }
        service.locationRequestDidFinish(fix)
        await detection.value
        XCTAssertEqual(service.status, .failed("Could not determine country"))
        XCTAssertNil(service.detectedCountryCode)
    }
}
