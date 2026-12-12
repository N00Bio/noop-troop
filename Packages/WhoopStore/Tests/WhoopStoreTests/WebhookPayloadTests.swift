import XCTest
@testable import WhoopStore

final class WebhookPayloadTests: XCTestCase {

    private var cal: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }

    // MARK: endpoint

    func testHttpsAccepted() {
        XCTAssertNotNil(WebhookPayload.validatedEndpoint("https://n8n.example.com/webhook/abc"))
        XCTAssertNotNil(WebhookPayload.validatedEndpoint("  https://n8n.example.com/webhook/abc \n"))
    }

    func testCleartextOnlyForLocalHosts() {
        XCTAssertNotNil(WebhookPayload.validatedEndpoint("http://localhost:5678/webhook/x"))
        XCTAssertNotNil(WebhookPayload.validatedEndpoint("http://n8n.local:5678/webhook/x"))
        XCTAssertNotNil(WebhookPayload.validatedEndpoint("http://nas:5678/webhook/x"))
        XCTAssertNotNil(WebhookPayload.validatedEndpoint("http://192.168.1.20:5678/webhook/x"))
        XCTAssertNil(WebhookPayload.validatedEndpoint("http://n8n.example.com/webhook/x"))
    }

    func testRejectsGarbageSchemesAndCredentials() {
        XCTAssertNil(WebhookPayload.validatedEndpoint(""))
        XCTAssertNil(WebhookPayload.validatedEndpoint("n8n.example.com/webhook"))
        XCTAssertNil(WebhookPayload.validatedEndpoint("ftp://n8n.example.com/x"))
        XCTAssertNil(WebhookPayload.validatedEndpoint("file:///etc/passwd"))
        XCTAssertNil(WebhookPayload.validatedEndpoint("https://user:pw@n8n.example.com/x"))
    }

    // MARK: schedule

    func testClampAndDayKey() {
        XCTAssertEqual(WebhookPayload.clampMinutes(-5), 0)
        XCTAssertEqual(WebhookPayload.clampMinutes(99_999), 1439)
        XCTAssertEqual(WebhookPayload.dayKey(Date(timeIntervalSince1970: 0), calendar: cal), "1970-01-01")
    }

    func testSecondsToNextOccurrence() {
        let now = cal.date(from: DateComponents(year: 2026, month: 12, day: 12, hour: 20, minute: 0))!
        XCTAssertEqual(WebhookPayload.secondsToNextOccurrence(22 * 60, now: now, calendar: cal), 2 * 3600)
        // Already past 22:00 → tomorrow's.
        let late = cal.date(from: DateComponents(year: 2026, month: 12, day: 12, hour: 23, minute: 0))!
        XCTAssertEqual(WebhookPayload.secondsToNextOccurrence(22 * 60, now: late, calendar: cal), 23 * 3600)
    }

    func testIsDue() {
        let at2130 = cal.date(from: DateComponents(year: 2026, month: 12, day: 12, hour: 21, minute: 30))!
        let at2200 = cal.date(from: DateComponents(year: 2026, month: 12, day: 12, hour: 22, minute: 0))!
        XCTAssertFalse(WebhookPayload.isDue(now: at2130, timeMinutes: 22 * 60, lastSuccessDay: nil, calendar: cal))
        XCTAssertTrue(WebhookPayload.isDue(now: at2200, timeMinutes: 22 * 60, lastSuccessDay: nil, calendar: cal))
        XCTAssertTrue(WebhookPayload.isDue(now: at2200, timeMinutes: 22 * 60, lastSuccessDay: "2026-12-11", calendar: cal))
        XCTAssertFalse(WebhookPayload.isDue(now: at2200, timeMinutes: 22 * 60, lastSuccessDay: "2026-12-12", calendar: cal))
    }

    // MARK: payload

    private func decode(_ data: Data?) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(data)) as? [String: Any])
    }

    func testPayloadKeepsSourcesSeparateAndOmitsNil() throws {
        let whoop = WebhookPayload.Source(
            id: "my-whoop", brand: "WHOOP", model: "WHOOP 4.0", kind: "historyBLE",
            daily: [DailyMetric(day: "2026-12-12", totalSleepMin: 440, efficiency: nil, deepMin: nil,
                                remMin: nil, lightMin: nil, disturbances: nil, restingHr: 52,
                                avgHrv: 71.5, recovery: 83, strain: 12.4, exerciseCount: 1)],
            sleep: [], workouts: [], metrics: [])
        let garmin = WebhookPayload.Source(
            id: "garmin-api", brand: "Garmin", model: "Garmin (cloud)", kind: "cloudImport",
            daily: [], sleep: [], workouts: [],
            metrics: [MetricPoint(day: "2026-12-12", key: "steps", value: 9000),
                      MetricPoint(day: "2026-12-12", key: "stress", value: 31)])
        let empty = WebhookPayload.Source(id: "x", brand: "B", model: "M", kind: "k",
                                          daily: [], sleep: [], workouts: [], metrics: [])
        let data = WebhookPayload.encode(day: "2026-12-12",
                                         generatedAt: Date(timeIntervalSince1970: 0),
                                         sources: [whoop, garmin, empty])
        let obj = try decode(data)
        XCTAssertEqual(obj["schema"] as? Int, 1)
        XCTAssertEqual(obj["day"] as? String, "2026-12-12")
        XCTAssertEqual(obj["generatedAt"] as? String, "1970-01-01T00:00:00Z")
        let sources = try XCTUnwrap(obj["sources"] as? [[String: Any]])
        XCTAssertEqual(sources.count, 2, "source with no rows is dropped")
        let w = try XCTUnwrap(sources.first { $0["brand"] as? String == "WHOOP" })
        let day = try XCTUnwrap((w["daily"] as? [[String: Any]])?.first)
        XCTAssertEqual(day["recovery"] as? Double, 83)
        XCTAssertEqual(day["restingHr"] as? Int, 52)
        XCTAssertNil(day["efficiency"], "nil fields are omitted, not null")
        let g = try XCTUnwrap(sources.first { $0["brand"] as? String == "Garmin" })
        let m = try XCTUnwrap((g["metrics"] as? [String: [String: Double]])?["2026-12-12"])
        XCTAssertEqual(m["steps"], 9000)
        XCTAssertEqual(m["stress"], 31)
    }

    func testEncodingIsDeterministic() {
        let s = WebhookPayload.Source(id: "g", brand: "Garmin", model: "m", kind: "cloudImport",
                                      daily: [], sleep: [], workouts: [],
                                      metrics: [MetricPoint(day: "d", key: "b", value: 1),
                                                MetricPoint(day: "d", key: "a", value: 2)])
        let a = WebhookPayload.encode(day: "d", generatedAt: Date(timeIntervalSince1970: 5), sources: [s])
        let b = WebhookPayload.encode(day: "d", generatedAt: Date(timeIntervalSince1970: 5), sources: [s])
        XCTAssertEqual(a, b)
    }
}
