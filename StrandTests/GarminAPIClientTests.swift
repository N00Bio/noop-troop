// Tests the GARMIN_CLOUD_IMPORT-gated Garmin lane; compiled only when the flag is set
// (StrandTests shares OuraConfig.xcconfig, which also includes GarminSecrets.xcconfig).
#if GARMIN_CLOUD_IMPORT
import XCTest
import StrandImport
@testable import Strand

final class GarminAPIClientTests: XCTestCase {
    override func setUp() { super.setUp(); OuraURLProtocolStub.reset() }

    func testTokenRequestUsesApiKeyHeader() {
        let req = GarminAPI.tokenRequest(apiKey: "abc")
        XCTAssertEqual(req.httpMethod, "POST")
        XCTAssertEqual(req.value(forHTTPHeaderField: "Authorization"), "ApiKey abc")
        XCTAssertEqual(req.url?.host, "personal.connectapi.garmin.com")
    }

    func testParseTokenAcceptsPlainTextAndQuoted() {
        XCTAssertEqual(GarminAPI.parseToken(Data("  jwt.a.b\n".utf8)), "jwt.a.b")
        XCTAssertEqual(GarminAPI.parseToken(Data("\"jwt.a.b\"".utf8)), "jwt.a.b")
        XCTAssertNil(GarminAPI.parseToken(Data("  ".utf8)))
    }

    func testDataRequestBuildsPathQueryAndBearer() {
        let req = GarminAPI.dataRequest(.sleepRange(start: "2026-01-01", end: "2026-01-07"), token: "t")
        XCTAssertEqual(req.value(forHTTPHeaderField: "Authorization"), "Bearer t")
        XCTAssertEqual(req.url?.path, "/sleep-service/sleep/dailySleepSummariesByDate")
        XCTAssertEqual(req.url?.query, "endDate=2026-01-07&startDate=2026-01-01")
    }

    func testFetchExchangesKeyOnceThenReusesToken() async throws {
        OuraURLProtocolStub.queue = [
            .init(status: 200, body: Data("tok".utf8)),
            .init(status: 200, body: Data("[]".utf8)),
            .init(status: 200, body: Data("[]".utf8)),
        ]
        let client = GarminAPIClient(keyProvider: { "key" }, session: OuraURLProtocolStub.session(), backoff: 0)
        _ = try await client.fetch(.heartRate(date: "2026-01-01"))
        _ = try await client.fetch(.heartRate(date: "2026-01-02"))
        XCTAssertEqual(OuraURLProtocolStub.requestedURLs.count, 3)
    }

    func testUnauthorizedReExchangesToken() async throws {
        OuraURLProtocolStub.queue = [
            .init(status: 200, body: Data("tok1".utf8)),
            .init(status: 401, body: Data()),
            .init(status: 200, body: Data("tok2".utf8)),
            .init(status: 200, body: Data("{}".utf8)),
        ]
        let client = GarminAPIClient(keyProvider: { "key" }, session: OuraURLProtocolStub.session(), backoff: 0)
        _ = try await client.fetch(.dailySummaries(start: "2026-01-01", end: "2026-01-02"))
        XCTAssertEqual(OuraURLProtocolStub.requestedURLs.count, 4)
    }

    func testMissingKeyThrowsNotConnected() async {
        let client = GarminAPIClient(keyProvider: { nil }, session: OuraURLProtocolStub.session(), backoff: 0)
        do { _ = try await client.fetch(.heartRate(date: "2026-01-01")); XCTFail("expected throw") }
        catch { XCTAssertEqual(error as? GarminError, .notConnected) }
    }

    func testRejectedKeyThrowsKeyRejected() async {
        OuraURLProtocolStub.queue = [.init(status: 401, body: Data())]
        let client = GarminAPIClient(keyProvider: { "bad" }, session: OuraURLProtocolStub.session(), backoff: 0)
        do { try await client.verifyKey(); XCTFail("expected throw") }
        catch { XCTAssertEqual(error as? GarminError, .keyRejected(401)) }
    }

    func testActivityPagingStopsOnShortPage() async throws {
        OuraURLProtocolStub.queue = [
            .init(status: 200, body: Data("tok".utf8)),
            .init(status: 200, body: Data(#"[{"a":1},{"a":2}]"#.utf8)),
            .init(status: 200, body: Data(#"[{"a":3}]"#.utf8)),
        ]
        let client = GarminAPIClient(keyProvider: { "key" }, session: OuraURLProtocolStub.session(), backoff: 0)
        let pages = try await client.fetchAllActivities(pageSize: 2, maxPages: 10)
        XCTAssertEqual(pages.count, 2)
        XCTAssertEqual(OuraURLProtocolStub.requestedURLs.last?.query, "limit=2&start=2")
    }

    func testWindowsCoverRangeOldestFirstWithoutGaps() {
        let end = ISO8601DateFormatter().date(from: "2026-03-31T00:00:00Z")!
        let w = GarminSyncCoordinator.windows(endingAt: end, totalDays: 45)
        XCTAssertEqual(w.count, 2)
        XCTAssertEqual(w.last?.end, "2026-03-31")
        XCTAssertEqual(w.last?.start, "2026-03-02")
        XCTAssertEqual(w.first?.end, "2026-03-01")
        XCTAssertEqual(w.first?.start, "2026-02-15")
    }

    func testMergeFirstNonNilWinsPerField() {
        var a = WearableDailyRow(day: "2026-01-02"); a.restingHr = 50
        var b = WearableDailyRow(day: "2026-01-02"); b.restingHr = 60; b.avgHrvMs = 55
        let m = GarminSyncCoordinator.merge([[a], [b]])
        XCTAssertEqual(m.count, 1)
        XCTAssertEqual(m.first?.restingHr, 50)
        XCTAssertEqual(m.first?.avgHrvMs, 55)
    }

    func testMetricPointsKeepGarminSleepScoreReferenceOnly() {
        var d = WearableDailyRow(day: "2026-01-02"); d.sleepScore = 80; d.steps = 9000
        let keys = Set(GarminSyncWriter.metricPoints([d]).map(\.key))
        XCTAssertTrue(keys.contains("ref_sleep_score"))
        XCTAssertFalse(keys.contains("recovery") || keys.contains("strain"))
    }
}
#endif // GARMIN_CLOUD_IMPORT
