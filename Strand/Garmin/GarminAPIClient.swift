// Compiled ONLY when the GARMIN_CLOUD_IMPORT compilation condition is set.
#if GARMIN_CLOUD_IMPORT
import Foundation

/// Garmin Connect Personal API (read-only, your own data). Auth: the personal API key is exchanged
/// at the token endpoint for a plain-text JWT valid 24 h, then sent as `Bearer` on data calls.
enum GarminAPI {
    static let baseURL = "https://personal.connectapi.garmin.com"
    static let tokenPath = "/personalapitoken-service/personal-api/personal-api-key/token"
    /// Tokens live 24 h; renew a little early.
    static let tokenLifetime: TimeInterval = 24 * 3600 - 300

    /// Data endpoints (all GET). Date params are `YYYY-MM-DD`.
    enum Endpoint {
        case sleepRange(start: String, end: String)
        case hrvRange(from: String, to: String)
        case heartRate(date: String)
        case dailySummaries(start: String, end: String)
        case stressRange(start: String, end: String)
        case activities(start: Int, limit: Int)

        var path: String {
            switch self {
            case .sleepRange: return "/sleep-service/sleep/dailySleepSummariesByDate"
            case .hrvRange(let f, let t): return "/hrv-service/hrv/daily/\(f)/\(t)"
            case .heartRate: return "/wellness-service/wellness/dailyHeartRate"
            case .dailySummaries: return "/usersummary-service/v2/dailysummaries"
            case .stressRange(let s, let e): return "/usersummary-service/stats/stress/daily/\(s)/\(e)"
            case .activities: return "/activitylist-service/activities/search/activities"
            }
        }

        var query: [String: String] {
            switch self {
            case .sleepRange(let s, let e), .dailySummaries(let s, let e): return ["startDate": s, "endDate": e]
            case .heartRate(let d): return ["date": d]
            case .activities(let s, let l): return ["start": String(s), "limit": String(l)]
            case .hrvRange, .stressRange: return [:]
            }
        }

        /// Stable label for the progress line and the skipped-endpoint report.
        var label: String {
            switch self {
            case .sleepRange: return "sleep"
            case .hrvRange: return "hrv"
            case .heartRate: return "heartrate"
            case .dailySummaries: return "daily"
            case .stressRange: return "stress"
            case .activities: return "activities"
            }
        }
    }

    static func tokenRequest(apiKey: String) -> URLRequest {
        var req = URLRequest(url: URL(string: baseURL + tokenPath)!)
        req.httpMethod = "POST"
        req.setValue("ApiKey \(apiKey)", forHTTPHeaderField: "Authorization")
        return req
    }

    static func dataRequest(_ endpoint: Endpoint, token: String) -> URLRequest {
        var comps = URLComponents(string: baseURL + endpoint.path)!
        if !endpoint.query.isEmpty {
            comps.queryItems = endpoint.query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        }
        var req = URLRequest(url: comps.url!)
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        return req
    }

    /// The token endpoint answers with the raw JWT as plain text (not JSON); tolerate a JSON string too.
    static func parseToken(_ data: Data) -> String? {
        guard var s = String(data: data, encoding: .utf8) else { return nil }
        s = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("\""), s.hasSuffix("\""), s.count >= 2 { s = String(s.dropFirst().dropLast()) }
        return s.isEmpty ? nil : s
    }
}

/// Fetches Garmin data. Caches the 24 h token, re-exchanges it on expiry or a 401, retries 429 with
/// a bounded backoff. Returns raw JSON bodies; mapping into NOOP models lives in `GarminApiParser`
/// (StrandImport) so the (thinly documented) response shapes can be verified against real responses.
final class GarminAPIClient {
    private let keyProvider: () -> String?
    private let session: URLSession
    private let backoff: TimeInterval
    private var token: (value: String, expires: Date)?

    init(keyProvider: @escaping () -> String? = { GarminKeyStore.load() },
         session: URLSession = .shared, backoff: TimeInterval = 2) {
        self.keyProvider = keyProvider
        self.session = session
        self.backoff = backoff
    }

    func fetch(_ endpoint: GarminAPI.Endpoint) async throws -> Data {
        for attempt in 0..<3 {
            let tok = try await validToken(forceRefresh: false)
            let (data, code) = try await send(GarminAPI.dataRequest(endpoint, token: tok))
            switch code {
            case 200..<300:
                return data
            case 429:
                if backoff > 0 { try? await Task.sleep(nanoseconds: UInt64(backoff * 1_000_000_000)) }
            case 401 where attempt == 0:
                token = nil
            default:
                throw GarminError.badResponse(code, String(data: data, encoding: .utf8) ?? "")
            }
        }
        throw GarminError.rateLimited
    }

    /// Pages the activity list (`start`/`limit`) until a short page or `maxPages`. Returns every page body.
    func fetchAllActivities(pageSize: Int = 100, maxPages: Int = 50) async throws -> [Data] {
        var pages: [Data] = []
        var start = 0
        for _ in 0..<maxPages {
            let body = try await fetch(.activities(start: start, limit: pageSize))
            pages.append(body)
            let count = (try? JSONSerialization.jsonObject(with: body) as? [Any])?.count ?? 0
            if count < pageSize { break }
            start += pageSize
        }
        return pages
    }

    /// Verifies the stored key by exchanging it for a token.
    func verifyKey() async throws {
        _ = try await validToken(forceRefresh: true)
    }

    private func validToken(forceRefresh: Bool) async throws -> String {
        if !forceRefresh, let t = token, Date() < t.expires { return t.value }
        guard let key = keyProvider() else { throw GarminError.notConnected }
        let (data, code) = try await send(GarminAPI.tokenRequest(apiKey: key))
        guard (200..<300).contains(code) else {
            if code == 401 || code == 403 { throw GarminError.keyRejected(code) }
            throw GarminError.badResponse(code, "")
        }
        guard let value = GarminAPI.parseToken(data) else { throw GarminError.decode }
        token = (value, Date().addingTimeInterval(GarminAPI.tokenLifetime))
        return value
    }

    private func send(_ req: URLRequest) async throws -> (Data, Int) {
        do {
            let (data, resp) = try await session.data(for: req)
            return (data, (resp as? HTTPURLResponse)?.statusCode ?? 0)
        } catch {
            throw GarminError.network(error.localizedDescription)
        }
    }
}
#endif // GARMIN_CLOUD_IMPORT
