import Foundation

// MARK: - Garmin Connect Personal API parser (PURE / network-free)
//
// Takes already-fetched JSON bodies (GarminAPIClient does the I/O in the app target) and maps them to
// NOOP's normalized wearable models. Field names are NOOP's own reading of the public Garmin Connect
// wellness JSON (the same names the GDPR export uses, see GarminExportParser); the Personal API's
// response schemas are thinly documented, so every field is optional, aliases are accepted where the
// two spellings are known, and an absent field stays nil rather than being invented. Verify against
// real responses before trusting a new field. Crafted-input safe via WearableJSON.

/// One heart-rate sample from Garmin's per-day series (→ hrSample on write).
public struct GarminHRPoint: Sendable, Equatable {
    public let ts: Int
    public let bpm: Int
    public init(ts: Int, bpm: Int) { self.ts = ts; self.bpm = bpm }
}

/// One Garmin activity from the activity list (→ the `workout` table on write).
public struct GarminWorkout: Sendable, Equatable {
    public let start: Date
    public let end: Date
    public let activity: String
    public let energyKcal: Double?
    public let distanceM: Double?
    public let avgHr: Int?
    public let maxHr: Int?
    public init(start: Date, end: Date, activity: String, energyKcal: Double?, distanceM: Double?,
                avgHr: Int?, maxHr: Int?) {
        self.start = start; self.end = end; self.activity = activity
        self.energyKcal = energyKcal; self.distanceM = distanceM; self.avgHr = avgHr; self.maxHr = maxHr
    }
}

public enum GarminApiParser {

    // MARK: Sleep

    /// `sleep` range documents → sessions plus a per-day rollup. When a day has several sessions the
    /// longest one backs the rollup (a nap never replaces the night).
    public static func parseSleep(_ bodies: [Data]) -> (sessions: [WearableSleepSession], days: [WearableDailyRow]) {
        var sessions: [WearableSleepSession] = []
        var byDay: [String: WearableDailyRow] = [:]
        var winner: [String: Double] = [:]

        for rec in records(bodies, wrapperKeys: ["dailySleepSummaries", "sleepSummaries"]) {
            let s = (rec["dailySleepDTO"] as? [String: Any]) ?? rec
            guard let start = instant(s, "sleepStartTimestampGMT"),
                  let end = instant(s, "sleepEndTimestampGMT"), end > start else { continue }

            func minutes(_ k: String) -> Double? { WearableJSON.posDbl(s, k).map { $0 / 60.0 } }
            let deep = minutes("deepSleepSeconds"), light = minutes("lightSleepSeconds")
            let rem = minutes("remSleepSeconds"), awake = minutes("awakeSleepSeconds")
            let asleep = [deep, light, rem].compactMap { $0 }.reduce(0, +)
            let total = minutes("sleepTimeSeconds") ?? (asleep > 0 ? asleep : nil)

            let session = WearableSleepSession(
                start: start, end: end, deepMin: deep, lightMin: light, remMin: rem, awakeMin: awake,
                totalSleepMin: total, efficiencyPct: nil, avgHr: nil,
                lowestHr: WearableJSON.posInt(s, "restingHeartRate"),
                avgHrvMs: WearableJSON.posDbl(s, "avgOvernightHrv") ?? WearableJSON.posDbl(s, "averageHrvValue"),
                respRateBpm: WearableJSON.posDbl(s, "averageRespirationValue"),
                sleepScore: WearableJSON.posInt(s, "overallSleepScore") ?? nestedScore(s),
                stages: [])
            sessions.append(session)

            let key = WearableJSON.str(s, "calendarDate") ?? WearableExportImporter.dayString(end)
            let len = total ?? end.timeIntervalSince(start) / 60.0
            guard len > (winner[key] ?? -1) else { continue }
            winner[key] = len
            var row = byDay[key] ?? WearableDailyRow(day: key)
            row.totalSleepMin = session.totalSleepMin; row.deepMin = deep; row.lightMin = light
            row.remMin = rem; row.awakeMin = awake; row.sleepScore = session.sleepScore
            row.avgHrvMs = session.avgHrvMs; row.respRateBpm = session.respRateBpm
            row.restingHr = session.lowestHr
            byDay[key] = row
        }
        return (sessions, byDay.values.sorted { $0.day < $1.day })
    }

    // MARK: HRV

    /// `hrv` range documents → per-day overnight HRV (ms). Uses the night average, not the weekly one.
    public static func parseHrv(_ bodies: [Data]) -> [WearableDailyRow] {
        var out: [WearableDailyRow] = []
        for rec in records(bodies, wrapperKeys: ["hrvSummaries"]) {
            guard let day = WearableJSON.str(rec, "calendarDate"),
                  let hrv = WearableJSON.posDbl(rec, "lastNightAvg") else { continue }
            var row = WearableDailyRow(day: day)
            row.avgHrvMs = hrv
            out.append(row)
        }
        return out
    }

    // MARK: Heart rate

    /// One `dailyHeartRate` document: resting HR for the day plus the `[epochMs, bpm]` time series.
    public static func parseHeartRate(_ body: Data) -> (day: WearableDailyRow?, samples: [GarminHRPoint]) {
        guard let obj = WearableJSON.object(body) else { return (nil, []) }
        var row: WearableDailyRow?
        if let day = WearableJSON.str(obj, "calendarDate"),
           let rhr = WearableJSON.posInt(obj, "restingHeartRate") {
            var r = WearableDailyRow(day: day); r.restingHr = rhr; row = r
        }
        var samples: [GarminHRPoint] = []
        for pair in obj["heartRateValues"] as? [Any] ?? [] {
            guard let p = pair as? [Any], p.count >= 2,
                  let t = (p[0] as? NSNumber)?.doubleValue, let b = (p[1] as? NSNumber)?.doubleValue,
                  t.isFinite, b.isFinite, b > 0, b < 300, t > 0, t < 9e15 else { continue }
            samples.append(GarminHRPoint(ts: Int(t >= 1e11 ? t / 1000.0 : t), bpm: Int(b)))
        }
        return (row, samples)
    }

    // MARK: Daily summaries and stress

    /// `dailySummaries` documents → steps, distance, active kcal, resting HR, average stress.
    public static func parseDaily(_ bodies: [Data]) -> [WearableDailyRow] {
        var out: [WearableDailyRow] = []
        for rec in records(bodies, wrapperKeys: ["dailySummaries", "summaries"]) {
            guard let day = WearableJSON.str(rec, "calendarDate") else { continue }
            var row = WearableDailyRow(day: day)
            row.restingHr = WearableJSON.posInt(rec, "restingHeartRate")
            row.steps = WearableJSON.posInt(rec, "totalSteps") ?? WearableJSON.posInt(rec, "steps")
            row.distanceM = WearableJSON.posDbl(rec, "totalDistanceMeters")
            row.activeKcal = WearableJSON.posDbl(rec, "activeKilocalories")
            row.totalKcal = WearableJSON.posDbl(rec, "totalKilocalories")
            row.avgStress = WearableJSON.posInt(rec, "averageStressLevel")
            out.append(row)
        }
        return out
    }

    /// `stress` range documents → per-day average stress (0..100). Garmin uses negative values for "no data".
    public static func parseStress(_ bodies: [Data]) -> [WearableDailyRow] {
        var out: [WearableDailyRow] = []
        for rec in records(bodies, wrapperKeys: ["values", "stressValues"]) {
            let day = WearableJSON.str(rec, "calendarDate")
            let v = (rec["values"] as? [String: Any]) ?? rec
            guard let day, let stress = WearableJSON.posInt(v, "overallStressLevel") ?? WearableJSON.posInt(v, "avgStressLevel"),
                  stress <= 100 else { continue }
            var row = WearableDailyRow(day: day)
            row.avgStress = stress
            out.append(row)
        }
        return out
    }

    // MARK: Activities

    /// `activities` list pages → workouts. `startTimeGMT` is `yyyy-MM-dd HH:mm:ss` (UTC), `duration` seconds.
    public static func parseActivities(_ bodies: [Data]) -> [GarminWorkout] {
        var out: [GarminWorkout] = []
        for rec in records(bodies, wrapperKeys: ["activities"]) {
            guard let startStr = WearableJSON.str(rec, "startTimeGMT"),
                  let start = gmtFormatter.date(from: startStr),
                  let dur = WearableJSON.posDbl(rec, "duration"), dur < 1e7 else { continue }
            let type = (rec["activityType"] as? [String: Any]).flatMap { WearableJSON.str($0, "typeKey") }
            out.append(GarminWorkout(
                start: start, end: start.addingTimeInterval(dur), activity: type ?? "other",
                energyKcal: WearableJSON.posDbl(rec, "calories"), distanceM: WearableJSON.posDbl(rec, "distance"),
                avgHr: WearableJSON.posInt(rec, "averageHR"), maxHr: WearableJSON.posInt(rec, "maxHR")))
        }
        return out
    }

    // MARK: Helpers

    /// Flattens bodies into record dicts: a bare array, a `{wrapperKey: [...]}` object, or a single object.
    static func records(_ bodies: [Data], wrapperKeys: [String]) -> [[String: Any]] {
        var out: [[String: Any]] = []
        for body in bodies {
            if let arr = WearableJSON.array(body) {
                out.append(contentsOf: arr.compactMap { $0 as? [String: Any] })
            } else if let obj = WearableJSON.object(body) {
                if let key = wrapperKeys.first(where: { obj[$0] is [Any] }), let arr = obj[key] as? [Any] {
                    out.append(contentsOf: arr.compactMap { $0 as? [String: Any] })
                } else {
                    out.append(obj)
                }
            }
        }
        return out
    }

    /// Epoch millis (≥ 1e11) or seconds, as a number or an ISO string.
    private static func instant(_ v: [String: Any], _ key: String) -> Date? {
        if let t = WearableJSON.dbl(v, key), t > 0 {
            return Date(timeIntervalSince1970: t >= 1e11 ? t / 1000.0 : t)
        }
        if let s = WearableJSON.str(v, key), let d = WhoopTime.parse(s, offsetMinutes: 0) { return d }
        return nil
    }

    private static func nestedScore(_ s: [String: Any]) -> Int? {
        guard let scores = s["sleepScores"] as? [String: Any],
              let overall = scores["overall"] as? [String: Any] else { return nil }
        return WearableJSON.posInt(overall, "value")
    }

    private static let gmtFormatter: DateFormatter = {
        let f = DateFormatter(); f.calendar = Calendar(identifier: .gregorian)
        f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"; return f
    }()
}
