#if GARMIN_CLOUD_IMPORT
import XCTest
@testable import Strand

final class GarminBackgroundPolicyTests: XCTestCase {
    func testSchedulesOnlyWhenEnabledAndConnected() {
        XCTAssertTrue(GarminBackgroundPolicy.shouldSchedule(enabled: true, hasKey: true))
        XCTAssertFalse(GarminBackgroundPolicy.shouldSchedule(enabled: true, hasKey: false))
        XCTAssertFalse(GarminBackgroundPolicy.shouldSchedule(enabled: false, hasKey: true))
        XCTAssertFalse(GarminBackgroundPolicy.shouldSchedule(enabled: false, hasKey: false))
    }

    func testEarliestBeginIsSixHoursOut() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        XCTAssertEqual(GarminBackgroundPolicy.earliestBeginDate(after: now).timeIntervalSince(now), 6 * 3600)
    }

    func testBackgroundPullIsASmallTail() {
        XCTAssertLessThanOrEqual(GarminBackgroundPolicy.historyDays, 7)
        XCTAssertLessThanOrEqual(GarminBackgroundPolicy.heartRateDays, GarminBackgroundPolicy.historyDays)
    }

    func testDefaultIsOff() {
        let key = "garmin.backgroundRefresh"
        let saved = UserDefaults.standard.object(forKey: key)
        UserDefaults.standard.removeObject(forKey: key)
        defer { if let saved { UserDefaults.standard.set(saved, forKey: key) } }
        XCTAssertFalse(GarminBackgroundPolicy.isEnabled)
    }
}
#endif
