import XCTest
@testable import AppySDK

final class ReleaseAuditTests: XCTestCase {
    let schema = #"{"conversionSchema":[{"fineValue":7,"eventName":"signup","coarseValue":"medium"}]}"#

    func testNoBatchRetryAfterOptOut() {
        let h = Harness()
        defer { h.tearDown() }
        h.launch()
        h.transport.respond(to: "/v1/sdk/events") { .status(503) }
        h.appy.setUserId("audit-user")
        h.appy.track("purchase")
        h.appy.flush()
        h.drain()
        XCTAssertEqual(h.batches.count, 1)
        h.appy.isTrackingEnabled = false
        h.advance(5)
        XCTAssertEqual(h.batches.count, 1, "A cleared batch must not retry")
    }
    func testNoTrackedLaunchRetryAfterOptOut() {
        let h = Harness()
        defer { h.tearDown() }
        h.transport.respond(to: "/v1/sdk/open") { .status(503) }
        h.appy.setUserId("audit-user")
        h.launch()
        h.appy.isTrackingEnabled = false
        h.advance(5)
        XCTAssertEqual(h.opens.filter { $0["trackingEnabled"] as? Bool == true && $0["userId"] != nil }.count, 1)
    }
    func testNoStaleSchemaAfterRemoval() {
        let h = Harness()
        defer { h.tearDown() }
        h.answerOpens(with: schema)
        h.launch()
        h.relaunch()
        h.answerOpens(with: #"{"firstLaunch":false,"attribution":null,"deepLink":null,"installId":"audit-install"}"#)
        h.launch()
        h.appy.track("signup")
        h.drain()
        XCTAssertEqual(h.conversionCalls.count, 0)
    }
    func testFailedConversionCanRetry() {
        let h = Harness()
        defer { h.tearDown() }
        h.answerOpens(with: schema)
        h.launch()
        h.conversionError = AppyConversionValueError.rejected("test")
        h.appy.track("signup")
        h.settleOnMain()
        h.conversionError = nil
        h.appy.track("signup")
        h.drain()
        XCTAssertEqual(h.conversionCalls.count, 2)
    }
    func testPreOpenEventConverted() {
        let h = Harness()
        defer { h.tearDown() }
        h.answerOpens(with: schema)
        h.configure()
        h.appy.track("signup")
        h.advance(1)
        XCTAssertEqual(h.conversionCalls.count, 1)
    }
    func testReenableDoesNotRestartOldBatch() {
        for failure in [Reply.offline, .status(429, headers: ["Retry-After": "3"])] {
            let h = Harness()
            defer { h.tearDown() }
            h.launch()
            h.transport.respond(to: "/v1/sdk/events") { failure }
            h.appy.track("old")
            h.appy.flush()
            h.drain()
            h.appy.isTrackingEnabled = false
            h.appy.isTrackingEnabled = true
            h.transport.respond(to: "/v1/sdk/events") { .status(202) }
            h.appy.track("new")
            h.appy.flush()
            h.advance(10)
            XCTAssertEqual(h.batches.flatMap { $0 }.compactMap { $0["name"] as? String }, ["old", "new"])
        }
    }

    func testEarlyEventsShareFirstOpenAndOnlyHighestRuleWins() {
        let h = Harness()
        defer { h.tearDown() }
        h.answerOpens(with: #"{"conversionSchema":[{"fineValue":2,"eventName":"signup"},{"fineValue":9,"eventName":"purchase"}]}"#)
        h.configure()
        h.appy.track("signup")
        h.appy.track("purchase")
        h.advance(4)
        XCTAssertEqual(h.conversionCalls.map(\.fine), [9])
        let open = h.opens.first?["openId"] as? String
        XCTAssertNotNil(open)
        XCTAssertEqual(h.batches.first?.compactMap { $0["openId"] as? String }, [open, open].compactMap { $0 })
    }

    func testExplicitEmptySchemaClearsCacheButFailedOpenKeepsIt() {
        for empty in [true, false] {
            let h = Harness()
            defer { h.tearDown() }
            h.answerOpens(with: schema)
            h.launch()
            h.relaunch()
            h.transport.respond(to: "/v1/sdk/open") { empty ? .status(200, #"{"conversionSchema":[]}"#) : .offline }
            h.launch()
            h.advance(5)
            h.appy.track("signup")
            h.drain()
            XCTAssertEqual(h.conversionCalls.count, empty ? 0 : 1)
        }
    }

    func testDelayedReplyCannotRemoveReplacementBatch() {
        let h = Harness()
        defer { h.tearDown() }
        h.launch()
        h.transport.respond(to: "/v1/sdk/events") { nil }
        h.appy.track("purchase", deduplicationId: "order-101")
        h.appy.flush()
        h.drain()
        h.appy.isTrackingEnabled = false
        h.appy.isTrackingEnabled = true
        h.appy.track("purchase", deduplicationId: "order-101")
        h.drain()
        h.transport.complete("/v1/sdk/events", at: 0, with: .status(202))
        h.drain()
        h.appy.flush()
        h.advance(3)
        XCTAssertEqual(h.batches.count, 2)
    }

    func testLocalSlug() {
        let link = Links.localLink(for: URL(string: "https://acme.appy.to/spring%E2%80%8B")!, domains: ["acme.appy.to"])
        XCTAssertEqual(link.slug, "spring")
    }
    func testDisabledLinkDoesNotConsumeFirstTrackedLaunch() {
        let h = Harness()
        defer { h.tearDown() }
        h.appy.isTrackingEnabled = false
        h.launch()
        _ = h.appy.handle(url: Harness.springURL)
        h.drain()
        h.appy.isTrackingEnabled = true
        h.advance(5)
        XCTAssertEqual(h.opens.filter { $0["firstLaunch"] as? Bool == true && $0["trackingEnabled"] as? Bool == true }.count, 1)
    }
}
