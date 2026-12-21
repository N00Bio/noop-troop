// Compiled ONLY when the GARMIN_CLOUD_IMPORT compilation condition is set (by the untracked
// GarminSecrets.xcconfig, see GarminSecrets.example.xcconfig).
#if GARMIN_CLOUD_IMPORT
import Foundation
import Combine
import WhoopStore
#if os(iOS)
import UIKit
#endif
/// Drives the Data Sources "Garmin personal API" card: save key → verify → one-time pull → honest
/// summary → disconnect. @MainActor so all @Published mutations are main-thread. `repo` is taken per
/// action (not stored) for the same reason as `OuraConnectModel`: it only reaches the view through
/// `@EnvironmentObject`, which is not resolved at `init()` time.
@MainActor
final class GarminConnectModel: ObservableObject {
    @Published var busy = false
    @Published var statusText: String?
    @Published var isConnected = GarminKeyStore.isConnected

    func connectAndSync(key: String, repo: Repository) {
        guard GarminKeyStore.save(key) else { statusText = "Paste your Garmin personal API key first."; return }
        isConnected = true
        sync(repo: repo, verifyFirst: true)
        #if os(iOS)
        GarminBackgroundScheduler.updateSchedule()
        #endif
    }

    func sync(repo: Repository, verifyFirst: Bool = false) {
        setBusy(true); statusText = "Contacting Garmin…"
        Task {
            do {
                let client = GarminAPIClient()
                if verifyFirst { try await client.verifyKey() }
                guard let store = await repo.storeHandle() else { fail("No local store."); return }
                let coord = GarminSyncCoordinator(fetcher: client, store: store)
                let s = try await coord.run(today: Self.dayFormatter.string(from: Date())) { [weak self] p in
                    Task { @MainActor in
                        self?.statusText = p.endpoint == "saving"
                            ? "Saving to your database…"
                            : "Importing \(p.endpoint)\(p.detail.map { " (\($0))" } ?? "")…"
                    }
                }
                await repo.refresh()
                var line = "Imported \(s.days) days · \(s.sleeps) sleeps · \(s.workouts) workouts · \(s.hrSamples) HR samples"
                if !s.skippedEndpoints.isEmpty {
                    line += " · skipped: \(s.skippedEndpoints.joined(separator: ", ")) — tap Sync again to retry"
                }
                statusText = line
            } catch let GarminError.keyRejected(code) {
                GarminKeyStore.clear(); isConnected = false
                #if os(iOS)
                GarminBackgroundScheduler.cancel()
                #endif
                statusText = GarminError.keyRejected(code).errorDescription
            } catch { fail((error as? LocalizedError)?.errorDescription ?? error.localizedDescription) }
            setBusy(false)
        }
    }

    func disconnect(repo: Repository) {
        busy = true
        Task {
            GarminKeyStore.clear()
            #if os(iOS)
            GarminBackgroundScheduler.cancel()
            #endif
            if let store = await repo.storeHandle() {
                do {
                    try await store.deleteAllData(deviceId: GarminSyncWriter.deviceId)
                    try DeviceRegistryStore(dbQueue: store.registryWriter).archive(GarminSyncWriter.deviceId)
                    statusText = "Disconnected."
                } catch {
                    statusText = "Disconnected, but couldn't fully clear local Garmin data: \(error.localizedDescription)"
                }
                await repo.refresh()
            } else {
                statusText = "Disconnected."
            }
            isConnected = false; busy = false
        }
    }

    private func fail(_ m: String) { statusText = m; setBusy(false) }

    /// Busy also pins the screen awake on iOS: an auto-lock mid-pull suspends the app and freezes the run.
    private func setBusy(_ b: Bool) {
        busy = b
        #if os(iOS)
        UIApplication.shared.isIdleTimerDisabled = b
        #endif
    }

    private static let dayFormatter: DateFormatter = {
        let f = DateFormatter(); f.calendar = Calendar(identifier: .gregorian)
        f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyy-MM-dd"; return f
    }()
}
#endif // GARMIN_CLOUD_IMPORT
