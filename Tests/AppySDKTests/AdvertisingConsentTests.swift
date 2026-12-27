import XCTest
@testable import AppySDK

final class AdvertisingConsentTests: XCTestCase {
    private let id = "11111111-2222-4333-8444-555555555555"

    func testFirstOpenUsesAdvertisingHostOnlyWithATTAndAppConsent() throws {
        let harness = Harness()
        defer { harness.tearDown() }
        harness.attAuthorized = true
        harness.appy.setAdConsent(userData: true, advertisingId: id)
        harness.launch()

        XCTAssertEqual(harness.transport.requests(to: "/v1/sdk/open").first?.url?.host, "ads-api.appy.to")
        XCTAssertEqual(harness.opens.first?["advertisingId"] as? String, id)
        let grant = try XCTUnwrap(harness.opens.first?["adConsent"] as? [String: Any])
        XCTAssertEqual(grant["attAuthorized"] as? Bool, true)
        XCTAssertEqual(grant["revision"] as? Int, 1)

        harness.attAuthorized = false
        harness.relaunch()
        harness.launch()
        XCTAssertEqual(harness.transport.requests(to: "/v1/sdk/open").last?.url?.host, "api.appy.to")
        XCTAssertNil(harness.opens.last?["advertisingId"])
        let denial = try XCTUnwrap(harness.opens.last?["adConsent"] as? [String: Any])
        XCTAssertEqual(denial["attAuthorized"] as? Bool, false)
        XCTAssertEqual(denial["revision"] as? Int, 2)
    }

    func testRevocationDuringFirstOpenUsesNewRevisionAfterInstallExists() throws {
        let harness = Harness()
        defer { harness.tearDown() }
        harness.attAuthorized = true
        harness.transport.respond { _ in nil }
        harness.appy.setAdConsent(userData: true, advertisingId: id)
        harness.launch()
        harness.appy.setAdConsent(userData: false)
        harness.drain()
        XCTAssertEqual(harness.opens.count, 1)

        harness.transport.complete("/v1/sdk/open", at: 0, with: .status(200))
        harness.drain()
        let revoke = try XCTUnwrap(harness.opens.last)
        XCTAssertEqual(revoke["consentOnly"] as? Bool, true)
        XCTAssertEqual(revoke["firstLaunch"] as? Bool, false)
        XCTAssertNil(revoke["advertisingId"])
        let consent = try XCTUnwrap(revoke["adConsent"] as? [String: Any])
        XCTAssertEqual(consent["userData"] as? Bool, false)
        XCTAssertEqual(consent["revision"] as? Int, 2)
        XCTAssertEqual(harness.transport.requests(to: "/v1/sdk/open").last?.url?.host, "api.appy.to")
    }
}
