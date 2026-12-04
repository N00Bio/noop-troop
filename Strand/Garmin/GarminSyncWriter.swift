// Compiled ONLY when the GARMIN_CLOUD_IMPORT compilation condition is set (by the untracked
// GarminSecrets.xcconfig, see GarminSecrets.example.xcconfig).
#if GARMIN_CLOUD_IMPORT
import Foundation
import WhoopStore
import WhoopProtocol
import StrandImport

/// Maps a `GarminSyncResult` into the on-device WhoopStore under `deviceId = "garmin-api"`. HONEST DATA:
/// Garmin values are reference only. `DailyMetric.recovery`/`.strain` stay nil and Garmin's own sleep
/// score goes only to the `ref_sleep_score` metricSeries key. The source registers as `.cloudImport`,
/// which is structurally priority-2 in DayOwnerResolver, so it never seizes a WHOOP day.
enum GarminSyncWriter {
    static let deviceId = "garmin-api"

    @discardableResult
    static func persist(_ result: GarminSyncResult, into store: WhoopStore,
                        deviceId: String = GarminSyncWriter.deviceId) async throws -> GarminSyncSummary {
        var summary = GarminSyncSummary()

        let now = Int(Date().timeIntervalSince1970)
        let device = PairedDevice(
            id: deviceId, brand: "Garmin", model: "Garmin (cloud)",
            sourceKind: .cloudImport, capabilities: [], status: .paired,
            addedAt: now, lastSeenAt: now)
        try DeviceRegistryStore(dbQueue: store.registryWriter).add(device)

        let metrics = result.days.map { d in
            DailyMetric(day: d.day, totalSleepMin: d.totalSleepMin, efficiency: d.efficiencyPct,
                        deepMin: d.deepMin, remMin: d.remMin, lightMin: d.lightMin, disturbances: nil,
                        restingHr: d.restingHr, avgHrv: d.avgHrvMs, recovery: nil, strain: nil,
                        exerciseCount: nil, spo2Pct: d.spo2Pct, skinTempDevC: d.skinTempDevC,
                        respRateBpm: d.respRateBpm, steps: d.steps, activeKcalEst: d.activeKcal)
        }
        summary.days = try await store.upsertDailyMetrics(metrics, deviceId: deviceId)

        let sessions = result.sessions.map { s in
            CachedSleepSession(
                startTs: Int(s.start.timeIntervalSince1970), endTs: Int(s.end.timeIntervalSince1970),
                efficiency: s.efficiencyPct, restingHr: s.lowestHr ?? s.avgHr, avgHrv: s.avgHrvMs,
                stagesJSON: nil)
        }
        summary.sleeps = try await store.upsertSleepSessions(sessions, deviceId: deviceId)

        if !result.heartRate.isEmpty {
            let hr = result.heartRate.map { HRSample(ts: $0.ts, bpm: $0.bpm) }
            summary.hrSamples = try await store.insert(Streams(hr: hr), deviceId: deviceId).hr
        }

        let workouts = result.workouts.map { w in
            WorkoutRow(startTs: Int(w.start.timeIntervalSince1970), endTs: Int(w.end.timeIntervalSince1970),
                       sport: w.activity, source: "garmin", durationS: w.end.timeIntervalSince(w.start),
                       energyKcal: w.energyKcal, avgHr: w.avgHr, maxHr: w.maxHr,
                       strain: nil, distanceM: w.distanceM, zonesJSON: nil, notes: nil, steps: nil)
        }
        summary.workouts = try await store.upsertWorkouts(workouts, deviceId: deviceId)

        summary.metricPoints = try await store.upsertMetricSeries(metricPoints(result.days), deviceId: deviceId)
        return summary
    }

    /// Per-day scalars keyed like `WearableImporter`; Garmin's own sleep score is `ref_`-prefixed.
    static func metricPoints(_ days: [WearableDailyRow]) -> [MetricPoint] {
        var points: [MetricPoint] = []
        func add(_ day: String, _ key: String, _ v: Double?) {
            if let v { points.append(MetricPoint(day: day, key: key, value: v)) }
        }
        for d in days {
            add(d.day, "steps", d.steps.map(Double.init))
            add(d.day, "distance_m", d.distanceM)
            add(d.day, "energy_kcal", d.activeKcal)
            add(d.day, "total_kcal", d.totalKcal)
            add(d.day, "rhr", d.restingHr.map(Double.init))
            add(d.day, "hrv", d.avgHrvMs)
            add(d.day, "stress", d.avgStress.map(Double.init))
            add(d.day, "sleep_total_min", d.totalSleepMin)
            add(d.day, "sleep_deep_min", d.deepMin)
            add(d.day, "sleep_light_min", d.lightMin)
            add(d.day, "sleep_rem_min", d.remMin)
            add(d.day, "ref_sleep_score", d.sleepScore.map(Double.init))
        }
        return points
    }
}
#endif // GARMIN_CLOUD_IMPORT
