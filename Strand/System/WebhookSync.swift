#if os(macOS)
import Foundation
import AppKit
import Security
import WhoopStore

/// Experimental daily webhook push (macOS). At a user-chosen evening time it collects the day's data
/// from EVERY active source in the on-device database (the WHOOP strap, plus Garmin or any other import
/// lane) and POSTs it as one JSON object to an endpoint the user owns, e.g. an n8n Webhook node.
///
/// Scope (docs/SCOPE.md, #1314): default OFF; with no valid endpoint nothing is ever sent. Export only:
/// the response body is ignored and nothing from the receiver ever reaches the database. It is
/// independent of strap sync (own timer, own Task) and a failure only records a status line.
///
/// Scheduling mirrors `ScheduledDebugExport` on macOS: a one-shot wall-clock timer for the next
/// occurrence, a catch-up when the app launches or the Mac wakes after the time has passed, and a short
/// retry after a failed attempt. The pure arithmetic and the JSON body live in
/// `WebhookPayload` (WhoopStore package, unit-tested).
@MainActor
final class WebhookSync: ObservableObject {
    static let shared = WebhookSync()

    // MARK: - Persisted settings (own keys; never part of the .noopbak whitelist)

    private enum K {
        static let enabled = "webhook.enabled"
        static let endpoint = "webhook.endpoint"
        static let time = "webhook.timeMinutes"
        static let lastSuccessDay = "webhook.lastSuccessDay"
        static let lastSuccessMs = "webhook.lastSuccessMs"
        static let lastError = "webhook.lastError"
    }

    private let defaults = UserDefaults.standard

    @Published private(set) var isRunning = false
    @Published private(set) var lastSuccessMs: Int
    @Published private(set) var lastError: String?

    var isEnabled: Bool { defaults.bool(forKey: K.enabled) }
    var endpointText: String { defaults.string(forKey: K.endpoint) ?? "" }
    var endpoint: URL? { WebhookPayload.validatedEndpoint(endpointText) }
    var timeMinutes: Int {
        WebhookPayload.clampMinutes(defaults.object(forKey: K.time) as? Int ?? WebhookPayload.defaultTimeMinutes)
    }
    var hasToken: Bool { WebhookKeyStore.load() != nil }
    private var lastSuccessDay: String? { defaults.string(forKey: K.lastSuccessDay) }

    private init() {
        lastSuccessMs = UserDefaults.standard.integer(forKey: K.lastSuccessMs)
        lastError = UserDefaults.standard.string(forKey: K.lastError)
    }

    // MARK: - Settings API (the Settings screen calls these)

    func setEnabled(_ on: Bool, repo: Repository) {
        defaults.set(on, forKey: K.enabled)
        objectWillChange.send()
        on ? activate(repo: repo) : cancel()
    }

    func setEndpoint(_ text: String, repo: Repository) {
        defaults.set(text.trimmingCharacters(in: .whitespacesAndNewlines), forKey: K.endpoint)
        objectWillChange.send()
        if isEnabled { activate(repo: repo) }
    }

    func setTimeMinutes(_ minutes: Int, repo: Repository) {
        defaults.set(WebhookPayload.clampMinutes(minutes), forKey: K.time)
        objectWillChange.send()
        if isEnabled { activate(repo: repo) }
    }

    func setToken(_ token: String) {
        let t = token.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty { WebhookKeyStore.clear() } else { WebhookKeyStore.save(t) }
        objectWillChange.send()
    }

    // MARK: - Scheduling

    private var timer: DispatchSourceTimer?
    private var wakeObserver: NSObjectProtocol?
    private var retries = 0
    private static let retryDelay: TimeInterval = 15 * 60
    private static let maxRetries = 4

    /// Call on app start (and after any setting change): arms the timer, observes wake-from-sleep, and
    /// delivers today's push once if its time already passed. No-op while disabled or without a valid endpoint.
    func activateIfEnabled(repo: Repository) {
        guard isEnabled else { return }
        activate(repo: repo)
    }

    private func activate(repo: Repository) {
        guard isEnabled, endpoint != nil else { cancel(); return }
        arm(after: WebhookPayload.secondsToNextOccurrence(timeMinutes), repo: repo)
        if wakeObserver == nil {
            wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
            ) { [weak self] _ in
                Task { @MainActor in self?.catchUpIfDue(repo: repo) }
            }
        }
        catchUpIfDue(repo: repo)
    }

    private func cancel() {
        timer?.cancel(); timer = nil
        if let o = wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(o); wakeObserver = nil }
        retries = 0
    }

    /// One-shot, wall-clock based so a sleeping Mac or a clock change can't drift it by a day.
    private func arm(after seconds: TimeInterval, repo: Repository) {
        timer?.cancel()
        let t = DispatchSource.makeTimerSource(queue: .main)
        t.schedule(wallDeadline: .now() + seconds)
        t.setEventHandler { [weak self] in
            Task { @MainActor in
                guard let self, self.isEnabled else { return }
                await self.deliver(repo: repo)
            }
        }
        t.resume()
        timer = t
    }

    private func catchUpIfDue(repo: Repository) {
        guard isEnabled, endpoint != nil, !isRunning,
              WebhookPayload.isDue(now: Date(), timeMinutes: timeMinutes, lastSuccessDay: lastSuccessDay)
        else { return }
        Task { await deliver(repo: repo) }
    }

    // MARK: - Delivery

    /// "Send now" button: always sends, ignoring the daily dedup. Returns a one-line outcome.
    @discardableResult
    func sendNow(repo: Repository) async -> String {
        await deliver(repo: repo, manual: true)
    }

    @discardableResult
    private func deliver(repo: Repository, manual: Bool = false) async -> String {
        guard !isRunning else { return "Already sending." }
        guard let url = endpoint else { return record(error: "No valid endpoint.") }
        isRunning = true
        defer { isRunning = false }
        let outcome: String
        do {
            let body = try await buildBody(repo: repo)
            try await post(body, to: url)
            let now = Date()
            defaults.set(WebhookPayload.dayKey(now), forKey: K.lastSuccessDay)
            let ms = Int(now.timeIntervalSince1970 * 1000)
            defaults.set(ms, forKey: K.lastSuccessMs)
            defaults.removeObject(forKey: K.lastError)
            lastSuccessMs = ms; lastError = nil; retries = 0
            outcome = "Sent."
        } catch {
            outcome = record(error: (error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
        }
        // Re-arm: a failed scheduled attempt retries soon (bounded), otherwise the next occurrence.
        // A manual "Send now" never touches the schedule.
        if isEnabled, !manual {
            let failed = lastError != nil
            if failed, retries < Self.maxRetries {
                retries += 1
                arm(after: Self.retryDelay, repo: repo)
            } else {
                retries = 0
                arm(after: WebhookPayload.secondsToNextOccurrence(timeMinutes), repo: repo)
            }
        }
        return outcome
    }

    private func record(error: String) -> String {
        defaults.set(error, forKey: K.lastError)
        lastError = error
        return error
    }

    private enum PushError: LocalizedError {
        case storeUnavailable, encode, badStatus(Int)
        var errorDescription: String? {
            switch self {
            case .storeUnavailable: return "Local database unavailable."
            case .encode: return "Could not build the payload."
            case .badStatus(let c): return "Receiver answered HTTP \(c)."
            }
        }
    }

    private func post(_ body: Data, to url: URL) async throws {
        var req = URLRequest(url: url, timeoutInterval: 30)
        req.httpMethod = "POST"
        req.httpBody = body
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("NOOP", forHTTPHeaderField: "User-Agent")
        if let token = WebhookKeyStore.load() {
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        let (_, resp) = try await URLSession.shared.data(for: req)
        // The response body is deliberately ignored: export only, nothing is read back.
        if let http = resp as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw PushError.badStatus(http.statusCode)
        }
    }

    // MARK: - Collecting the day

    /// Everything each non-archived source holds for today and yesterday (daily rows, since a night's
    /// sleep is filed under the day it ends), sleep sessions since yesterday noon, workouts since local
    /// midnight, and the long-format metric series for the two days. Sources stay separate.
    private func buildBody(repo: Repository) async throws -> Data {
        guard let store = await repo.storeHandle() else { throw PushError.storeUnavailable }
        let cal = Calendar.current
        let now = Date()
        let startOfToday = cal.startOfDay(for: now)
        let yesterday = cal.date(byAdding: .day, value: -1, to: startOfToday) ?? startOfToday
        let sleepFrom = cal.date(byAdding: .hour, value: 12, to: yesterday) ?? yesterday
        let today = WebhookPayload.dayKey(now)
        let yday = WebhookPayload.dayKey(yesterday)
        let nowTs = Int(now.timeIntervalSince1970)

        let devices = try DeviceRegistryStore(dbQueue: store.registryWriter).all()
            .filter { $0.status != .archived }
        var sources: [WebhookPayload.Source] = []
        for d in devices {
            let daily = (try? await store.dailyMetrics(deviceId: d.id, from: yday, to: today)) ?? []
            let sleep = (try? await store.sleepSessions(deviceId: d.id, from: Int(sleepFrom.timeIntervalSince1970),
                                                        to: nowTs, limit: 50)) ?? []
            let workouts = (try? await store.workouts(deviceId: d.id, from: Int(startOfToday.timeIntervalSince1970),
                                                      to: nowTs, limit: 100)) ?? []
            var metrics: [MetricPoint] = []
            for key in (try? await store.metricKeys(deviceId: d.id)) ?? [] {
                metrics += (try? await store.metricSeries(deviceId: d.id, key: key, from: yday, to: today)) ?? []
            }
            sources.append(.init(id: d.id, brand: d.brand, model: d.model, kind: d.sourceKind.rawValue,
                                 daily: daily, sleep: sleep, workouts: workouts, metrics: metrics))
        }
        guard let data = WebhookPayload.encode(day: today, generatedAt: now, sources: sources) else {
            throw PushError.encode
        }
        return data
    }
}

/// Keychain wrapper for the optional bearer token (same pattern as `GarminKeyStore`). The token never
/// touches UserDefaults, logs, or the `.noopbak` backup.
enum WebhookKeyStore {
    private static let baseQuery: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "com.noop.webhook",
        kSecAttrAccount as String: "bearer-token",
    ]

    @discardableResult
    static func save(_ token: String) -> Bool {
        guard let data = token.data(using: .utf8) else { return false }
        SecItemDelete(baseQuery as CFDictionary)
        var attrs = baseQuery
        attrs[kSecValueData as String] = data
        attrs[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(attrs as CFDictionary, nil) == errSecSuccess
    }

    static func load() -> String? {
        var query = baseQuery
        query[kSecReturnData as String] = kCFBooleanTrue
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data, let s = String(data: data, encoding: .utf8), !s.isEmpty else { return nil }
        return s
    }

    static func clear() { SecItemDelete(baseQuery as CFDictionary) }
}
#endif
