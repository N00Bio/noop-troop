#if os(macOS)
import Foundation
import Combine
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
        static let enabledAtMs = "webhook.enabledAtMs"      // never back-fill a day from before enabling
        static let lastSuccessDay = "webhook.lastSuccessDay" // DATA day of the last SCHEDULED delivery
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
        if on { defaults.set(Int(Date().timeIntervalSince1970 * 1000), forKey: K.enabledAtMs) }
        objectWillChange.send()
        if on { activate(repo: repo) } else { cancelScheduled() }
    }

    func setEndpoint(_ text: String, repo: Repository) {
        defaults.set(text.trimmingCharacters(in: .whitespacesAndNewlines), forKey: K.endpoint)
        objectWillChange.send()
        scheduledTask?.cancel()          // a pending/in-flight automatic push must not use the old target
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
    /// The automatic (timer / catch-up) delivery in flight, so disabling or re-pointing the endpoint can
    /// cancel it. A manual "Send now" is deliberately not tracked here: it was explicitly requested.
    private var scheduledTask: Task<Void, Never>?
    private var retries = 0
    private static let retryDelay: TimeInterval = 15 * 60
    private static let busyDelay: TimeInterval = 60
    private static let maxRetries = 4

    /// Call on app start (and after any setting change): arms the timer, observes wake-from-sleep, and
    /// delivers an owed push once. No-op while disabled or without a valid endpoint.
    func activateIfEnabled(repo: Repository) {
        guard isEnabled else { return }
        activate(repo: repo)
    }

    private func activate(repo: Repository) {
        guard isEnabled, endpoint != nil else { cancelScheduled(); return }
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

    private func cancelScheduled() {
        scheduledTask?.cancel(); scheduledTask = nil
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
            Task { @MainActor in self?.timerFired(repo: repo) }
        }
        t.resume()
        timer = t
    }

    private func timerFired(repo: Repository) {
        guard isEnabled else { return }
        // Same gate as the catch-up, so a changed time can't push a day that already succeeded.
        guard !isRunning else { arm(after: Self.busyDelay, repo: repo); return }
        guard let occ = owedOccurrence() else {
            arm(after: WebhookPayload.secondsToNextOccurrence(timeMinutes), repo: repo)
            return
        }
        startScheduledDelivery(for: occ, repo: repo)
    }

    private func catchUpIfDue(repo: Repository) {
        guard isEnabled, endpoint != nil, !isRunning, let occ = owedOccurrence() else { return }
        startScheduledDelivery(for: occ, repo: repo)
    }

    private func owedOccurrence() -> Date? {
        let ms = defaults.integer(forKey: K.enabledAtMs)
        let notBefore = ms > 0 ? Calendar.current.startOfDay(for: Date(timeIntervalSince1970: Double(ms) / 1000)) : nil
        return WebhookPayload.owedOccurrence(now: Date(), timeMinutes: timeMinutes,
                                             lastSuccessDay: lastSuccessDay, notBefore: notBefore)
    }

    private func startScheduledDelivery(for occurrence: Date, repo: Repository) {
        scheduledTask?.cancel()
        scheduledTask = Task { await deliver(repo: repo, dayOf: occurrence) }
    }

    // MARK: - Delivery

    /// "Send now" button: always sends today's data so far, ignoring the daily dedup, and never marks the
    /// day as delivered (a mid-day partial must not suppress the evening push). Returns a one-line outcome.
    @discardableResult
    func sendNow(repo: Repository) async -> String {
        await deliver(repo: repo, dayOf: nil)
    }

    /// `dayOf` is the scheduled occurrence being delivered (its calendar day is the data day), or nil for a
    /// manual send of today.
    @discardableResult
    private func deliver(repo: Repository, dayOf occurrence: Date?) async -> String {
        let manual = occurrence == nil
        guard !isRunning else {
            if !manual { arm(after: Self.busyDelay, repo: repo) }   // keep the one-shot timer alive
            return "Already sending."
        }
        isRunning = true
        defer { isRunning = false }
        let now = Date()
        let dayStart = Calendar.current.startOfDay(for: occurrence ?? now)
        let outcome: String
        do {
            let body = try await buildBody(repo: repo, dayStart: dayStart, now: now)
            // Revalidate AFTER the (suspending) collection: settings may have changed meanwhile.
            try Task.checkCancellation()
            if !manual && !isEnabled { throw CancellationError() }
            guard let url = endpoint else { throw PushError.noEndpoint }
            try await post(body, to: url)
            let done = Date()
            if !manual { defaults.set(WebhookPayload.dayKey(dayStart), forKey: K.lastSuccessDay) }
            let ms = Int(done.timeIntervalSince1970 * 1000)
            defaults.set(ms, forKey: K.lastSuccessMs)
            defaults.removeObject(forKey: K.lastError)
            lastSuccessMs = ms; lastError = nil; retries = 0
            outcome = "Sent."
        } catch is CancellationError {
            return "Cancelled."          // a settings change superseded this run; it owns the re-arm
        } catch let e as URLError where e.code == .cancelled {
            return "Cancelled."
        } catch {
            outcome = record(error: (error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
        }
        // A manual "Send now" never touches the schedule.
        if isEnabled, !manual {
            if lastError != nil, retries < Self.maxRetries {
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
        case storeUnavailable, encode, noEndpoint, badStatus(Int)
        var errorDescription: String? {
            switch self {
            case .storeUnavailable: return "Local database unavailable."
            case .encode: return "Could not build the payload."
            case .noEndpoint: return "No valid endpoint."
            case .badStatus(let c): return "Receiver answered HTTP \(c)."
            }
        }
    }

    /// Refuses every redirect, so a 307/308 can never forward the health-data POST (and the bearer token)
    /// to a host that was not configured. The 3xx then surfaces as a non-2xx status.
    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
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
        let (_, resp) = try await URLSession.shared.data(for: req, delegate: NoRedirect())
        // The response body is deliberately ignored: export only, nothing is read back.
        if let http = resp as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw PushError.badStatus(http.statusCode)
        }
    }

    // MARK: - Collecting the day

    /// Everything each source holds for the data day starting at `dayStart`: daily rows for that day and the
    /// one before (a night's sleep is filed under the day it ends), sleep sessions since the previous noon,
    /// workouts within the day, and the long-format metric series for the two days. Sources stay separate.
    ///
    /// Sources are the non-archived registry devices PLUS the computed ("-noop") namespaces the scoring
    /// engine writes recovery, strain and sleep to, labelled `computed` so the receiver can tell NOOP's own
    /// scores from a source's raw rows. Any read failure throws, so the delivery error/retry path reports
    /// it instead of recording a day as sent with data missing.
    private func buildBody(repo: Repository, dayStart: Date, now: Date) async throws -> Data {
        guard let store = await repo.storeHandle() else { throw PushError.storeUnavailable }
        let cal = Calendar.current
        let nextDay = cal.date(byAdding: .day, value: 1, to: dayStart) ?? dayStart
        let until = min(now, nextDay)
        let yesterday = cal.date(byAdding: .day, value: -1, to: dayStart) ?? dayStart
        let sleepFrom = cal.date(byAdding: .hour, value: 12, to: yesterday) ?? yesterday
        let today = WebhookPayload.dayKey(dayStart)
        let yday = WebhookPayload.dayKey(yesterday)
        let untilTs = Int(until.timeIntervalSince1970)

        struct Target { let id: String; let brand: String; let model: String; let kind: String }
        let registry = try DeviceRegistryStore(dbQueue: store.registryWriter).all()
            .filter { $0.status != .archived }
        var targets = registry.map { Target(id: $0.id, brand: $0.brand, model: $0.model, kind: $0.sourceKind.rawValue) }
        for id in repo.computedReadIds where !targets.contains(where: { $0.id == id }) {
            let base = registry.first { $0.id + "-noop" == id }
            targets.append(Target(id: id, brand: base?.brand ?? "WHOOP",
                                  model: (base?.model ?? "WHOOP") + " (NOOP computed)", kind: "computed"))
        }

        var sources: [WebhookPayload.Source] = []
        for d in targets {
            try Task.checkCancellation()
            let daily = try await store.dailyMetrics(deviceId: d.id, from: yday, to: today)
            let sleep = try await store.sleepSessions(deviceId: d.id, from: Int(sleepFrom.timeIntervalSince1970),
                                                      to: untilTs, limit: 50)
            let workouts = try await store.workouts(deviceId: d.id, from: Int(dayStart.timeIntervalSince1970),
                                                    to: untilTs, limit: 100)
            var metrics: [MetricPoint] = []
            for key in try await store.metricKeys(deviceId: d.id) {
                metrics += try await store.metricSeries(deviceId: d.id, key: key, from: yday, to: today)
            }
            sources.append(.init(id: d.id, brand: d.brand, model: d.model, kind: d.kind,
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
