import XCTest
@testable import AppySDK

final class ConversionValueTests: XCTestCase {
    func testForwardsValuesToTheSystem() {
        let harness = Harness()
        let done = expectation(description: "completion")
        harness.appy.updateConversionValue(42, coarseValue: .high, lockWindow: true) { error in
            XCTAssertNil(error)
            XCTAssertTrue(Thread.isMainThread)
            done.fulfill()
        }
        wait(for: [done], timeout: 2)
        XCTAssertEqual(harness.conversionCalls.count, 1)
        XCTAssertEqual(harness.conversionCalls.first?.fine, 42)
        XCTAssertEqual(harness.conversionCalls.first?.coarse, .high)
        XCTAssertEqual(harness.conversionCalls.first?.lock, true)
    }

    func testDefaultsToLowAndUnlocked() {
        let harness = Harness()
        harness.appy.updateConversionValue(0)
        XCTAssertEqual(harness.conversionCalls.first?.coarse, .low)
        XCTAssertEqual(harness.conversionCalls.first?.lock, false)
    }

    func testRejectsValuesOutsideZeroToSixtyThree() {
        let harness = Harness()
        for value in [-1, 64] {
            let done = expectation(description: "completion \(value)")
            harness.appy.updateConversionValue(value) { error in
                XCTAssertEqual(error as? AppyConversionValueError, .invalidFineValue)
                done.fulfill()
            }
            wait(for: [done], timeout: 2)
        }
        XCTAssertTrue(harness.conversionCalls.isEmpty)
    }

    func testReportsSystemErrors() {
        let harness = Harness()
        harness.conversionError = AppyConversionValueError.rejected("window closed")
        let done = expectation(description: "completion")
        harness.appy.updateConversionValue(5) { error in
            XCTAssertEqual(error as? AppyConversionValueError, .rejected("window closed"))
            done.fulfill()
        }
        wait(for: [done], timeout: 2)
    }

    func testUnsupportedOutsideIOS() {
        let done = expectation(description: "completion")
        Platform.updateConversionValue(1, .low, false) { error in
            #if os(iOS)
            XCTAssertNotEqual(error as? AppyConversionValueError, .invalidFineValue)
            #else
            XCTAssertEqual(error as? AppyConversionValueError, .unsupported)
            #endif
            done.fulfill()
        }
        wait(for: [done], timeout: 5)
    }

    func testAutomaticConversionSchemaEvaluatesEventsAndOnlyAdvancesFineValue() {
        let harness = Harness()
        harness.answerOpens(with: """
        {
          "matched": false,
          "attribution": { "status": "organic", "verified": false },
          "conversionSchema": [
            { "fineValue": 10, "coarseValue": "low", "eventName": "signup", "lockWindow": false },
            { "fineValue": 35, "coarseValue": "medium", "eventName": "purchase", "minRevenue": 10, "lockWindow": false },
            { "fineValue": 60, "coarseValue": "high", "eventName": "purchase", "minRevenue": 50, "lockWindow": true }
          ]
        }
        """)
        harness.launch()

        // Tracking an unrelated event should not trigger a conversion value update.
        harness.appy.track("tutorial_complete")
        harness.drain()
        XCTAssertTrue(harness.conversionCalls.isEmpty)

        // Tracking "signup" matches fineValue 10.
        harness.appy.track("signup")
        harness.drain()
        XCTAssertEqual(harness.conversionCalls.count, 1)
        XCTAssertEqual(harness.conversionCalls.last?.fine, 10)
        XCTAssertEqual(harness.conversionCalls.last?.coarse, .low)
        XCTAssertEqual(harness.conversionCalls.last?.lock, false)

        // Repeating "signup" should not re-send fineValue 10.
        harness.appy.track("signup")
        harness.drain()
        XCTAssertEqual(harness.conversionCalls.count, 1)

        // Tracking "purchase" with revenue 25 matches fineValue 35 (>= 10, < 50).
        harness.appy.track("purchase", revenue: 25, currency: "USD")
        harness.drain()
        XCTAssertEqual(harness.conversionCalls.count, 2)
        XCTAssertEqual(harness.conversionCalls.last?.fine, 35)
        XCTAssertEqual(harness.conversionCalls.last?.coarse, .medium)
        XCTAssertEqual(harness.conversionCalls.last?.lock, false)

        // Tracking "purchase" with revenue 75 matches fineValue 60 (lockWindow: true).
        harness.appy.track("purchase", revenue: 75, currency: "USD")
        harness.drain()
        XCTAssertEqual(harness.conversionCalls.count, 3)
        XCTAssertEqual(harness.conversionCalls.last?.fine, 60)
        XCTAssertEqual(harness.conversionCalls.last?.coarse, .high)
        XCTAssertEqual(harness.conversionCalls.last?.lock, true)
    }
}
