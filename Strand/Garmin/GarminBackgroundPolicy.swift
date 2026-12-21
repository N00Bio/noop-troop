// Compiled ONLY when the GARMIN_CLOUD_IMPORT compilation condition is set (by the untracked
// GarminSecrets.xcconfig, see GarminSecrets.example.xcconfig).
#if GARMIN_CLOUD_IMPORT
import Foundation

/// Pure scheduling rules for the iOS background refresh of the Garmin lane. Platform-neutral so a
/// plain unit test can pin it; the BGTaskScheduler wiring lives in `StrandiOS/Garmin/`.
enum GarminBackgroundPolicy {
    /// UserDefaults key of the per-install opt-in. Default OFF: the foreground pull stays the only
    /// network activity unless the person turns this on. Not part of the `.noopbak` whitelist.
    static let enabledKey = "garmin.backgroundRefresh"

    /// Earliest-begin spacing only; iOS decides the real wake time.
    static let refreshInterval: TimeInterval = 6 * 3600

    /// A background wake is short and metered, so it re-pulls a small tail instead of the 90-day
    /// history of the foreground pull: enough to cover a missed day, cheap enough to finish.
    static let historyDays = 3
    static let heartRateDays = 2

    static func shouldSchedule(enabled: Bool, hasKey: Bool) -> Bool { enabled && hasKey }

    static func earliestBeginDate(after date: Date) -> Date {
        date.addingTimeInterval(refreshInterval)
    }

    static var isEnabled: Bool { UserDefaults.standard.bool(forKey: enabledKey) }
}

/// The work a background wake performs: a short incremental pull, written through the same
/// parser/writer as the foreground pull. Returns whether the pull completed.
@MainActor
enum GarminBackgroundSync {
    static func run(repo: Repository, now: Date = Date()) async -> Bool {
        guard GarminBackgroundPolicy.shouldSchedule(enabled: GarminBackgroundPolicy.isEnabled,
                                                    hasKey: GarminKeyStore.isConnected),
              let store = await repo.storeHandle() else { return false }
        do {
            let f = DateFormatter()
            f.calendar = Calendar(identifier: .gregorian)
            f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = TimeZone(identifier: "UTC")
            f.dateFormat = "yyyy-MM-dd"
            let summary = try await GarminSyncCoordinator(fetcher: GarminAPIClient(), store: store)
                .run(today: f.string(from: now),
                     historyDays: GarminBackgroundPolicy.historyDays,
                     heartRateDays: GarminBackgroundPolicy.heartRateDays)
            await repo.refresh()
            return summary.skippedEndpoints.isEmpty
        } catch GarminError.keyRejected(_) {
            // An expired personal key will never recover by retrying: forget it, like the foreground path.
            GarminKeyStore.clear()
            return false
        } catch {
            return false
        }
    }
}
#endif // GARMIN_CLOUD_IMPORT
