import Foundation
import CoreLocation

// Privacy note: AirQualityService makes a single HTTPS request to Open-Meteo's
// public Air Quality API (no account, no API key, no tracking cookies). The
// request includes only a rounded coordinate (0.01° precision ≈ 1 km) and
// returns a US AQI value that is mapped to MortalLoom's AirQualityLevel bucket.
// The request runs on a dedicated ephemeral session with no URL cache and no
// cookie storage, so neither the coordinate-bearing URL nor any Set-Cookie
// header is written to disk. The rounded coordinate is never persisted locally
// after the call returns.

enum AirQualityService {

    /// Coordinate precision used when calling the remote API. Rounding to 2
    /// decimal places (~1 km) keeps the request coarse enough that the remote
    /// server cannot triangulate a user's address, while still returning the
    /// correct local AQI reading.
    private static let coordinateRoundingPrecision: Double = 100 // => 1 / 0.01

    /// Plausible AQI values. The EPA's published bands end at 500, but extreme
    /// smoke or dust can push readings past that and those are still hazardous,
    /// so the ceiling only rejects malformed remote data.
    private static let validAQIRange: ClosedRange<Double> = 0...5000

    struct Reading: Sendable, Equatable {
        let usAQI: Int
        let pm25: Double
        let level: AirQualityLevel
    }

    /// Session used for the AQI request. Ephemeral, with caching and cookies
    /// disabled, so the rounded coordinate in the request URL is not persisted.
    static func makePrivateSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpShouldSetCookies = false
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: configuration)
    }

    private static let privateSession = makePrivateSession()

    /// Fetch a single AQI reading for the given coordinate.
    /// Returns nil on any network error, malformed response, or timeout —
    /// callers should gracefully fall back to manual selection.
    static func fetch(coordinate: CLLocationCoordinate2D) async -> Reading? {
        let lat = (coordinate.latitude * coordinateRoundingPrecision).rounded() / coordinateRoundingPrecision
        let lon = (coordinate.longitude * coordinateRoundingPrecision).rounded() / coordinateRoundingPrecision

        var components = URLComponents(string: "https://air-quality-api.open-meteo.com/v1/air-quality")
        components?.queryItems = [
            URLQueryItem(name: "latitude", value: String(lat)),
            URLQueryItem(name: "longitude", value: String(lon)),
            URLQueryItem(name: "current", value: "us_aqi,pm2_5"),
        ]
        guard let url = components?.url else { return nil }

        var request = URLRequest(url: url)
        request.timeoutInterval = 8
        request.cachePolicy = .reloadIgnoringLocalCacheData

        guard let (data, response) = try? await privateSession.data(for: request),
              let http = response as? HTTPURLResponse,
              http.statusCode == 200 else { return nil }

        return decodeReading(from: data)
    }

    /// Decode and validate an Open-Meteo air-quality payload. Returns nil when
    /// `us_aqi` is missing, non-finite, or implausible, so the
    /// Double-to-Int conversion can never trap on remote data.
    static func decodeReading(from data: Data) -> Reading? {
        guard let parsed = try? JSONDecoder().decode(Response.self, from: data),
              let current = parsed.current,
              let aqi = current.us_aqi,
              aqi.isFinite,
              validAQIRange.contains(aqi) else { return nil }

        let usAQI = Int(aqi.rounded())
        let pm25: Double
        if let raw = current.pm2_5, raw.isFinite, raw >= 0 {
            pm25 = raw
        } else {
            pm25 = 0
        }

        return Reading(usAQI: usAQI, pm25: pm25, level: level(forUSAQI: usAQI))
    }

    /// Map a US EPA AQI value to MortalLoom's AirQualityLevel bucket.
    /// US AQI bands: 0–50 Good, 51–100 Moderate, 101–150 Unhealthy for
    /// Sensitive Groups, 151–200 Unhealthy, 201–300 Very Unhealthy, 301+
    /// Hazardous. We collapse 101–200 into our single `unhealthy` bucket
    /// and 201+ into `hazardous` to match the app's 4-step scale.
    static func level(forUSAQI aqi: Int) -> AirQualityLevel {
        switch aqi {
        case ..<0:    return .moderate
        case 0...50:  return .good
        case 51...100: return .moderate
        case 101...200: return .unhealthy
        default:       return .hazardous
        }
    }

    private struct Response: Decodable {
        struct Current: Decodable {
            let us_aqi: Double?
            let pm2_5: Double?

            // Each value decodes independently: an unrepresentable PM2.5 must
            // not discard an otherwise valid AQI reading.
            init(from decoder: Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                us_aqi = try? container.decodeIfPresent(Double.self, forKey: .us_aqi)
                pm2_5 = try? container.decodeIfPresent(Double.self, forKey: .pm2_5)
            }

            private enum CodingKeys: String, CodingKey {
                case us_aqi, pm2_5
            }
        }
        let current: Current?
    }
}
