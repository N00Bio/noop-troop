import Foundation

/// Pure logic for the Experimental daily webhook push (macOS): endpoint validation, the schedule
/// arithmetic, and the JSON payload. No I/O, no UserDefaults, no networking — so all of it is
/// unit-testable headlessly (`swift test --filter WebhookPayloadTests`). The stateful scheduler and the
/// HTTP POST live in the app layer (`WebhookSync`).
///
/// Boundary (docs/SCOPE.md, #1314): export only. The payload is built from the on-device database and
/// sent one way to an endpoint the user owns; nothing is ever read back from the receiver.
public enum WebhookPayload {

    /// Schema version of the JSON body. Bump on any breaking change so a receiver can branch on it.
    public static let schemaVersion = 1

    /// Default push time: 22:00 local, in minutes since midnight.
    public static let defaultTimeMinutes = 22 * 60
    public static let minutesPerDay = 24 * 60

    // MARK: - Endpoint validation

    /// The endpoint as a URL, or nil when `text` isn't an acceptable target.
    ///
    /// Rules: `https` always; plain `http` only for hosts the macOS app's ATS exemption
    /// (`NSAllowsLocalNetworking`) can actually reach — `localhost`, `*.local`, an unqualified host name
    /// or an IP literal — so a public endpoint can never be configured to carry health data in
    /// cleartext. No embedded `user:pass@` (credentials go in the bearer field, not the URL, so they
    /// never show up in logs or the settings UI).
    public static func validatedEndpoint(_ text: String) -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let comps = URLComponents(string: trimmed),
              let scheme = comps.scheme?.lowercased(),
              let host = comps.host, !host.isEmpty,
              comps.user == nil, comps.password == nil,
              let url = comps.url else { return nil }
        switch scheme {
        case "https": return url
        case "http": return isLocalHost(host) ? url : nil
        default: return nil
        }
    }

    /// Hosts for which cleartext HTTP is acceptable (mirrors what ATS local networking lets through).
    static func isLocalHost(_ host: String) -> Bool {
        let h = host.lowercased()
        if h == "localhost" || h.hasSuffix(".local") { return true }
        if !h.contains(".") && !h.contains(":") { return true }          // unqualified name
        if h.contains(":") { return true }                                // IPv6 literal
        let parts = h.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count == 4 && parts.allSatisfy { UInt8($0) != nil }  // IPv4 literal
    }

    // MARK: - Schedule

    public static func clampMinutes(_ minutes: Int) -> Int { min(max(minutes, 0), minutesPerDay - 1) }

    /// `yyyy-MM-dd` in `calendar`'s zone — the same day-key shape the database uses.
    public static func dayKey(_ date: Date, calendar: Calendar = .current) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    /// Seconds until the next wall-clock occurrence of `minuteOfDay` (today if still ahead, else
    /// tomorrow). Never below 1 s.
    public static func secondsToNextOccurrence(_ minuteOfDay: Int, now: Date = Date(),
                                               calendar: Calendar = .current) -> TimeInterval {
        let m = clampMinutes(minuteOfDay)
        var comps = calendar.dateComponents([.year, .month, .day], from: now)
        comps.hour = m / 60; comps.minute = m % 60; comps.second = 0
        var target = calendar.date(from: comps) ?? now
        if target <= now { target = calendar.date(byAdding: .day, value: 1, to: target) ?? target }
        return max(1, target.timeIntervalSince(now))
    }

    /// True when today's push is owed: the chosen time has passed and today wasn't already delivered.
    /// Covers a launch after the scheduled minute (the app was closed or the Mac asleep).
    public static func isDue(now: Date, timeMinutes: Int, lastSuccessDay: String?,
                             calendar: Calendar = .current) -> Bool {
        let c = calendar.dateComponents([.hour, .minute], from: now)
        let nowMinutes = (c.hour ?? 0) * 60 + (c.minute ?? 0)
        guard nowMinutes >= clampMinutes(timeMinutes) else { return false }
        return lastSuccessDay != dayKey(now, calendar: calendar)
    }

    // MARK: - Payload

    /// One data source (a paired strap or an import lane such as Garmin) and what it holds for the window.
    public struct Source {
        public let id: String
        public let brand: String
        public let model: String
        public let kind: String
        public let daily: [DailyMetric]
        public let sleep: [CachedSleepSession]
        public let workouts: [WorkoutRow]
        public let metrics: [MetricPoint]
        public init(id: String, brand: String, model: String, kind: String,
                    daily: [DailyMetric], sleep: [CachedSleepSession],
                    workouts: [WorkoutRow], metrics: [MetricPoint]) {
            self.id = id; self.brand = brand; self.model = model; self.kind = kind
            self.daily = daily; self.sleep = sleep; self.workouts = workouts; self.metrics = metrics
        }
        /// Nothing to report for the window.
        var isEmpty: Bool { daily.isEmpty && sleep.isEmpty && workouts.isEmpty && metrics.isEmpty }
    }

    /// The JSON body: `{schema, generatedAt, day, sources:[{id, brand, model, kind, daily[], sleep[],
    /// workouts[], metrics{day:{key:value}}}]}`. Sources with no rows in the window are left out, nil
    /// fields are omitted, and keys are sorted so identical data yields identical bytes. Each source
    /// stays separate (WHOOP and Garmin are never merged) so the receiver decides how to combine them.
    public static func encode(day: String, generatedAt: Date, sources: [Source]) -> Data? {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]
        let body: [String: Any] = [
            "schema": schemaVersion,
            "generatedAt": iso.string(from: generatedAt),
            "day": day,
            "sources": sources.filter { !$0.isEmpty }.map(sourceObject),
        ]
        return try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
    }

    private static func sourceObject(_ s: Source) -> [String: Any] {
        var metrics: [String: [String: Double]] = [:]
        for p in s.metrics where p.value.isFinite { metrics[p.day, default: [:]][p.key] = p.value }
        return [
            "id": s.id, "brand": s.brand, "model": s.model, "kind": s.kind,
            "daily": s.daily.map(dailyObject),
            "sleep": s.sleep.map(sleepObject),
            "workouts": s.workouts.map(workoutObject),
            "metrics": metrics,
        ]
    }

    private static func put(_ d: inout [String: Any], _ key: String, _ v: Double?) {
        if let v, v.isFinite { d[key] = v }
    }
    private static func put(_ d: inout [String: Any], _ key: String, _ v: Int?) {
        if let v { d[key] = v }
    }

    static func dailyObject(_ m: DailyMetric) -> [String: Any] {
        var d: [String: Any] = ["day": m.day]
        put(&d, "recovery", m.recovery); put(&d, "strain", m.strain)
        put(&d, "restingHr", m.restingHr); put(&d, "avgHrv", m.avgHrv)
        put(&d, "totalSleepMin", m.totalSleepMin); put(&d, "efficiency", m.efficiency)
        put(&d, "deepMin", m.deepMin); put(&d, "remMin", m.remMin); put(&d, "lightMin", m.lightMin)
        put(&d, "disturbances", m.disturbances); put(&d, "exerciseCount", m.exerciseCount)
        put(&d, "spo2Pct", m.spo2Pct); put(&d, "skinTempDevC", m.skinTempDevC)
        put(&d, "respRateBpm", m.respRateBpm)
        put(&d, "steps", m.steps); put(&d, "activeKcal", m.activeKcalEst)
        return d
    }

    static func sleepObject(_ s: CachedSleepSession) -> [String: Any] {
        var d: [String: Any] = ["startTs": s.startTs, "endTs": s.endTs]
        put(&d, "efficiency", s.efficiency); put(&d, "restingHr", s.restingHr); put(&d, "avgHrv", s.avgHrv)
        return d
    }

    static func workoutObject(_ w: WorkoutRow) -> [String: Any] {
        var d: [String: Any] = ["startTs": w.startTs, "endTs": w.endTs, "sport": w.sport, "source": w.source]
        put(&d, "durationS", w.durationS); put(&d, "energyKcal", w.energyKcal)
        put(&d, "avgHr", w.avgHr); put(&d, "maxHr", w.maxHr); put(&d, "strain", w.strain)
        put(&d, "distanceM", w.distanceM); put(&d, "steps", w.steps)
        return d
    }
}
