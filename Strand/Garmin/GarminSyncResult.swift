// Compiled ONLY when the GARMIN_CLOUD_IMPORT compilation condition is set (by the untracked
// GarminSecrets.xcconfig, see GarminSecrets.example.xcconfig).
#if GARMIN_CLOUD_IMPORT
import Foundation
import StrandImport

/// The assembled, parsed output of one Garmin pull, ready to persist.
struct GarminSyncResult {
    var days: [WearableDailyRow] = []        // already coalesced per calendar day
    var sessions: [WearableSleepSession] = []
    var workouts: [GarminWorkout] = []
    var heartRate: [GarminHRPoint] = []
}

/// Counts written, for the honest summary. `skippedEndpoints` lists endpoints whose fetch failed; the
/// pull continues past them and the UI surfaces the skips so a partial import never looks complete.
struct GarminSyncSummary: Equatable {
    var days = 0, sleeps = 0, workouts = 0, hrSamples = 0, metricPoints = 0
    var skippedEndpoints: [String] = []
}
#endif // GARMIN_CLOUD_IMPORT
