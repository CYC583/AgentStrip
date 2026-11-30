@testable import AgentStripCore
import XCTest

/// Tests for GrokQuotaProvider.swift, which is kept in the tree but not built.
final class GrokQuotaProviderTests: XCTestCase {
    func testGrokPrepaidBalance() {
        let s = GrokQuotaProvider.parse([
            "billingMode": "PREPAID_BILLING_MODE_PREPAID",
            "eligible": true,
            "availableCents": "374",
            "fundedCents": "3500",
            "spentCents": "3126",
        ])
        XCTAssertEqual(s.extra?.remaining, "$3.74")
        XCTAssertEqual(s.extra?.short, "$3.7")
        XCTAssertEqual(s.extra?.fraction ?? -1, 374.0 / 3500.0, accuracy: 1e-9)
        XCTAssertTrue(s.windows.isEmpty, "prepaid response has no plan windows; those come from the local cache")
    }

    func testGrokUserIdFromJWT() {
        // header.payload.sig — payload is {"sub":"grok|user_01ABC"}
        let payload = Data(#"{"sub":"grok|user_01ABC"}"#.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .trimmingCharacters(in: CharacterSet(charactersIn: "="))
        let jwt = "eyJhbGciOiJIUzI1NiJ9.\(payload).sig"
        XCTAssertEqual(GrokQuotaProvider.userId(fromToken: jwt), "user_01ABC")
    }
}
