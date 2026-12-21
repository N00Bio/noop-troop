// Compiled ONLY when the GARMIN_CLOUD_IMPORT compilation condition is set (by the untracked
// GarminSecrets.xcconfig, see GarminSecrets.example.xcconfig).
#if GARMIN_CLOUD_IMPORT
import Foundation
import WhoopStore
import StrandImport

/// Abstracts the fetch so the coordinator is testable without a live network (GarminAPIClient conforms).
protocol GarminDataFetching {
    func fetch(_ endpoint: GarminAPI.Endpoint) async throws -> Data
    func fetchAllActivities(pageSize: Int, maxPages: Int) async throws -> [Data]
}
extension GarminAPIClient: GarminDataFetching {}

struct GarminSyncProgress: Equatable {
    let endpoint: String
    var detail: String? = nil
}

/// One user-initiated pull of the last `historyDays` days across the wired Garmin endpoints →
/// `GarminApiParser` → `GarminSyncWriter`. Range endpoints are fetched in 30-day windows; the per-day
/// heart-rate series (one request per day) covers only the last `heartRateDays`. A failing endpoint is
/// recorded as skipped and the pull continues (honest partial).
final class GarminSyncCoordinator {
    private let fetcher: GarminDataFetching
    private let store: WhoopStore
    init(fetcher: GarminDataFetching, store: WhoopStore) { self.fetcher = fetcher; self.store = store }

    static let windowDays = 30

    func run(today: String, historyDays: Int = 90, heartRateDays: Int = 14,
             onProgress: @escaping (GarminSyncProgress) -> Void = { _ in }) async throws -> GarminSyncSummary {
        let end = Self.dayFmt.date(from: today) ?? Date()
        let windows = Self.windows(endingAt: end, totalDays: historyDays)
        var result = GarminSyncResult()
        var skipped: [String] = []

        func pull(_ label: String, _ make: (String, String) -> GarminAPI.Endpoint) async -> [Data] {
            var bodies: [Data] = []
            for (i, w) in windows.enumerated() {
                onProgress(GarminSyncProgress(endpoint: label, detail: "window \(i + 1)/\(windows.count)"))
                do { bodies.append(try await fetcher.fetch(make(w.start, w.end))) }
                catch { if !skipped.contains(label) { skipped.append(label) } }
            }
            return bodies
        }

        let dailyBodies = await pull("daily") { .dailySummaries(start: $0, end: $1) }
        let stressBodies = await pull("stress") { .stressRange(start: $0, end: $1) }
        let hrvBodies = await pull("hrv") { .hrvRange(from: $0, to: $1) }
        let sleepBodies = await pull("sleep") { .sleepRange(start: $0, end: $1) }

        var activityBodies: [Data] = []
        onProgress(GarminSyncProgress(endpoint: "activities"))
        do { activityBodies = try await fetcher.fetchAllActivities(pageSize: 100, maxPages: 50) }
        catch { skipped.append("activities") }

        let sleep = GarminApiParser.parseSleep(sleepBodies)
        result.sessions = sleep.sessions
        result.workouts = GarminApiParser.parseActivities(activityBodies)
        // First non-nil wins, in this order: Garmin's own daily resting HR before the sleep-window one.
        result.days = Self.merge([GarminApiParser.parseDaily(dailyBodies),
                                  GarminApiParser.parseHrv(hrvBodies),
                                  sleep.days,
                                  GarminApiParser.parseStress(stressBodies)])

        // Checkpoint the light data before the per-day heart-rate loop so an interruption can't cost it.
        onProgress(GarminSyncProgress(endpoint: "saving"))
        var summary = try await GarminSyncWriter.persist(result, into: store)

        var hrDays = Self.windows(endingAt: end, totalDays: heartRateDays, windowDays: 1).map(\.start)
        hrDays.reverse()
        var restingByDay: [WearableDailyRow] = []
        for (i, day) in hrDays.enumerated() {
            onProgress(GarminSyncProgress(endpoint: "heartrate", detail: "day \(i + 1)/\(hrDays.count)"))
            do {
                let body = try await fetcher.fetch(.heartRate(date: day))
                let parsed = GarminApiParser.parseHeartRate(body)
                if let row = parsed.day { restingByDay.append(row) }
                if !parsed.samples.isEmpty {
                    summary.hrSamples += try await GarminSyncWriter.persist(
                        GarminSyncResult(heartRate: parsed.samples), into: store).hrSamples
                }
            } catch {
                if !skipped.contains("heartrate") { skipped.append("heartrate") }
            }
        }
        if !restingByDay.isEmpty {
            // Resting HR from the heart-rate endpoint outranks the daily summary's, so merge it first.
            let merged = Self.merge([restingByDay, result.days]).filter { d in restingByDay.contains { $0.day == d.day } }
            let patch = GarminSyncResult(days: merged)
            _ = try await GarminSyncWriter.persist(patch, into: store)
        }

        summary.skippedEndpoints = skipped
        return summary
    }

    /// Coalesces per-day rows: for each field the first non-nil value in `sources` order wins.
    static func merge(_ sources: [[WearableDailyRow]]) -> [WearableDailyRow] {
        var byDay: [String: WearableDailyRow] = [:]
        for rows in sources {
            for r in rows {
                var m = byDay[r.day] ?? WearableDailyRow(day: r.day)
                m.restingHr = m.restingHr ?? r.restingHr
                m.avgHrvMs = m.avgHrvMs ?? r.avgHrvMs
                m.respRateBpm = m.respRateBpm ?? r.respRateBpm
                m.steps = m.steps ?? r.steps
                m.distanceM = m.distanceM ?? r.distanceM
                m.activeKcal = m.activeKcal ?? r.activeKcal
                m.totalKcal = m.totalKcal ?? r.totalKcal
                m.avgStress = m.avgStress ?? r.avgStress
                m.totalSleepMin = m.totalSleepMin ?? r.totalSleepMin
                m.deepMin = m.deepMin ?? r.deepMin
                m.lightMin = m.lightMin ?? r.lightMin
                m.remMin = m.remMin ?? r.remMin
                m.awakeMin = m.awakeMin ?? r.awakeMin
                m.sleepScore = m.sleepScore ?? r.sleepScore
                byDay[r.day] = m
            }
        }
        return byDay.values.sorted { $0.day < $1.day }
    }

    /// Contiguous `windowDays`-sized `yyyy-MM-dd` ranges covering the `totalDays` ending at `end`, oldest first.
    static func windows(endingAt end: Date, totalDays: Int, windowDays: Int = GarminSyncCoordinator.windowDays)
        -> [(start: String, end: String)] {
        guard totalDays > 0, windowDays > 0 else { return [] }
        var out: [(start: String, end: String)] = []
        var remaining = totalDays
        var windowEnd = end
        while remaining > 0 {
            let span = min(windowDays, remaining)
            let windowStart = windowEnd.addingTimeInterval(-Double(span - 1) * 86_400)
            out.append((start: Self.dayFmt.string(from: windowStart), end: Self.dayFmt.string(from: windowEnd)))
            windowEnd = windowStart.addingTimeInterval(-86_400)
            remaining -= span
        }
        return out.reversed()
    }

    private static let dayFmt: DateFormatter = {
        let f = DateFormatter(); f.calendar = Calendar(identifier: .gregorian)
        f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyy-MM-dd"; return f
    }()
}
#endif // GARMIN_CLOUD_IMPORT
