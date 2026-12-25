import XCTest
@testable import MortalLoom

// MARK: - AirQualityService Tests
//
// Covers the pure payload decoder (valid, out-of-range, and malformed JSON)
// and the privacy configuration of the request session. No network access.

final class AirQualityServiceTests: XCTestCase {

    private func payload(aqi: String, pm25: String = "12.0") -> Data {
        Data("{\"current\":{\"us_aqi\":\(aqi),\"pm2_5\":\(pm25)}}".utf8)
    }

    // MARK: Valid payloads

    func testDecodesValidReadingAndRoundsAQI() {
        let reading = AirQualityService.decodeReading(from: payload(aqi: "42.6", pm25: "9.5"))
        XCTAssertEqual(reading?.usAQI, 43)
        XCTAssertEqual(reading?.pm25 ?? -1, 9.5, accuracy: 0.001)
        XCTAssertEqual(reading?.level, .good)
    }

    func testLevelDerivedFromRoundedValue() {
        // 100.4 rounds to 100 (Moderate) and 100.6 rounds to 101 (Unhealthy).
        XCTAssertEqual(AirQualityService.decodeReading(from: payload(aqi: "100.4"))?.level, .moderate)
        XCTAssertEqual(AirQualityService.decodeReading(from: payload(aqi: "100.6"))?.level, .unhealthy)
        XCTAssertEqual(AirQualityService.decodeReading(from: payload(aqi: "100.6"))?.usAQI, 101)
    }

    func testMissingPM25DefaultsToZero() {
        let data = Data("{\"current\":{\"us_aqi\":80}}".utf8)
        XCTAssertEqual(AirQualityService.decodeReading(from: data)?.pm25, 0)
    }

    func testUnrepresentablePM25KeepsValidAQI() {
        let reading = AirQualityService.decodeReading(from: payload(aqi: "80", pm25: "1e400"))
        XCTAssertEqual(reading?.usAQI, 80)
        XCTAssertEqual(reading?.pm25, 0)
    }

    func testNegativePM25DefaultsToZero() {
        XCTAssertEqual(AirQualityService.decodeReading(from: payload(aqi: "80", pm25: "-4"))?.pm25, 0)
    }

    // MARK: Out-of-range and malformed payloads (must return nil, never trap)

    func testHugePositiveAQIReturnsNil() {
        XCTAssertNil(AirQualityService.decodeReading(from: payload(aqi: "1e20")))
    }

    func testHugeNegativeAQIReturnsNil() {
        XCTAssertNil(AirQualityService.decodeReading(from: payload(aqi: "-1e20")))
    }

    func testNegativeAQIReturnsNil() {
        XCTAssertNil(AirQualityService.decodeReading(from: payload(aqi: "-3")))
    }

    func testAQIBeyondPublishedBandsIsHazardous() {
        let reading = AirQualityService.decodeReading(from: payload(aqi: "742"))
        XCTAssertEqual(reading?.usAQI, 742)
        XCTAssertEqual(reading?.level, .hazardous)
    }

    func testImplausibleAQIReturnsNil() {
        XCTAssertNil(AirQualityService.decodeReading(from: payload(aqi: "5001")))
    }

    func testMissingCurrentReturnsNil() {
        XCTAssertNil(AirQualityService.decodeReading(from: Data("{}".utf8)))
    }

    func testMissingAQIReturnsNil() {
        XCTAssertNil(AirQualityService.decodeReading(from: Data("{\"current\":{\"pm2_5\":5}}".utf8)))
    }

    func testMalformedJSONReturnsNil() {
        XCTAssertNil(AirQualityService.decodeReading(from: Data("not json".utf8)))
    }

    // MARK: Session privacy configuration

    func testPrivateSessionDisablesCacheAndCookies() {
        let configuration = AirQualityService.makePrivateSession().configuration
        XCTAssertNil(configuration.urlCache)
        XCTAssertNil(configuration.httpCookieStorage)
        XCTAssertEqual(configuration.httpCookieAcceptPolicy, .never)
        XCTAssertFalse(configuration.httpShouldSetCookies)
        XCTAssertEqual(configuration.requestCachePolicy, .reloadIgnoringLocalCacheData)
    }
}
