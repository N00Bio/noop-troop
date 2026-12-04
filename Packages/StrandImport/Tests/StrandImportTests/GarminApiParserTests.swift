import XCTest
@testable import StrandImport

// Fixtures are hand-written to the field names GarminApiParser reads; they are NOT captured Garmin
// responses. Replace/extend them with real captures once available.
final class GarminApiParserTests: XCTestCase {
    private func data(_ s: String) -> Data { Data(s.utf8) }

    func testSleepFoldsLongestSessionOntoDay() {
        let json = """
        {"dailySleepSummaries":[
          {"calendarDate":"2026-01-02","sleepStartTimestampGMT":1767304800000,"sleepEndTimestampGMT":1767330000000,
           "deepSleepSeconds":3600,"lightSleepSeconds":14400,"remSleepSeconds":5400,"awakeSleepSeconds":600,
           "restingHeartRate":48,"avgOvernightHrv":62.5,"overallSleepScore":81},
          {"calendarDate":"2026-01-02","sleepStartTimestampGMT":1767340000000,"sleepEndTimestampGMT":1767343600000,
           "lightSleepSeconds":3000,"restingHeartRate":70}
        ]}
        """
        let r = GarminApiParser.parseSleep([data(json)])
        XCTAssertEqual(r.sessions.count, 2)
        XCTAssertEqual(r.days.count, 1)
        XCTAssertEqual(r.days.first?.totalSleepMin, 390)
        XCTAssertEqual(r.days.first?.restingHr, 48)
        XCTAssertEqual(r.days.first?.avgHrvMs, 62.5)
        XCTAssertEqual(r.days.first?.sleepScore, 81)
    }

    func testSleepSkipsRecordWithoutValidWindow() {
        let json = #"[{"calendarDate":"2026-01-02","deepSleepSeconds":3600}]"#
        XCTAssertTrue(GarminApiParser.parseSleep([data(json)]).sessions.isEmpty)
    }

    func testHrvUsesLastNightAverage() {
        let json = #"{"hrvSummaries":[{"calendarDate":"2026-01-02","lastNightAvg":55,"weeklyAvg":60},{"calendarDate":"2026-01-03"}]}"#
        let rows = GarminApiParser.parseHrv([data(json)])
        XCTAssertEqual(rows.map(\.day), ["2026-01-02"])
        XCTAssertEqual(rows.first?.avgHrvMs, 55)
    }

    func testHeartRateSeriesDropsGapsAndAcceptsMillis() {
        let json = #"{"calendarDate":"2026-01-02","restingHeartRate":50,"heartRateValues":[[1767304800000,62],[1767304920000,null],[1767305040000,0],[1767305160000,64]]}"#
        let r = GarminApiParser.parseHeartRate(data(json))
        XCTAssertEqual(r.day?.restingHr, 50)
        XCTAssertEqual(r.samples, [GarminHRPoint(ts: 1767304800, bpm: 62), GarminHRPoint(ts: 1767305160, bpm: 64)])
    }

    func testDailyAndStress() {
        let daily = GarminApiParser.parseDaily([data(#"[{"calendarDate":"2026-01-02","totalSteps":9000,"restingHeartRate":52,"averageStressLevel":31,"totalDistanceMeters":7000.5}]"#)])
        XCTAssertEqual(daily.first?.steps, 9000)
        XCTAssertEqual(daily.first?.avgStress, 31)
        XCTAssertEqual(daily.first?.distanceM, 7000.5)
        let stress = GarminApiParser.parseStress([data(#"[{"calendarDate":"2026-01-02","values":{"overallStressLevel":28}},{"calendarDate":"2026-01-03","values":{"overallStressLevel":-1}}]"#)])
        XCTAssertEqual(stress.map(\.day), ["2026-01-02"])
        XCTAssertEqual(stress.first?.avgStress, 28)
    }

    func testActivitiesParseGmtStartAndDuration() throws {
        let json = #"[{"startTimeGMT":"2026-01-02 07:00:00","duration":2400.0,"distance":6200.0,"calories":410,"averageHR":150,"maxHR":178,"activityType":{"typeKey":"running"}},{"startTimeGMT":"bad","duration":10}]"#
        let w = GarminApiParser.parseActivities([data(json)])
        XCTAssertEqual(w.count, 1)
        XCTAssertEqual(w.first?.activity, "running")
        XCTAssertEqual(w.first?.end.timeIntervalSince(w.first!.start), 2400)
        XCTAssertEqual(w.first?.avgHr, 150)
        XCTAssertEqual(w.first?.start, ISO8601DateFormatter().date(from: "2026-01-02T07:00:00Z"))
    }

    func testGarbageBodiesYieldNothing() {
        XCTAssertTrue(GarminApiParser.parseDaily([data("not json")]).isEmpty)
        XCTAssertTrue(GarminApiParser.parseActivities([data("{}")]).isEmpty)
    }
}
