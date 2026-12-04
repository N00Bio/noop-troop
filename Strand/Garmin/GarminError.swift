// Compiled ONLY when the GARMIN_CLOUD_IMPORT compilation condition is set (by the untracked
// GarminSecrets.xcconfig, see GarminSecrets.example.xcconfig).
#if GARMIN_CLOUD_IMPORT
import Foundation

enum GarminError: LocalizedError, Equatable {
    case notConnected
    case keyRejected(Int)
    case badResponse(Int, String)
    case rateLimited
    case network(String)
    case decode

    var errorDescription: String? {
        switch self {
        case .notConnected:
            return "Add your Garmin personal API key first."
        case .keyRejected(let code):
            return "Garmin rejected the API key (\(code)). It may be wrong or expired; create a new one."
        case .badResponse(let code, let detail):
            let extra = detail.isEmpty ? "" : " — \(detail)"
            return "Garmin returned an error (\(code))\(extra)."
        case .rateLimited:
            return "Garmin is rate-limiting requests."
        case .network(let d):
            return "Network problem talking to Garmin: \(d)"
        case .decode:
            return "Couldn't read Garmin's response."
        }
    }
}
#endif // GARMIN_CLOUD_IMPORT
