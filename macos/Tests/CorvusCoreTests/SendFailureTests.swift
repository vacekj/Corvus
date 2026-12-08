import XCTest
@testable import CorvusCore

final class SendFailureTests: XCTestCase {
    func testChallengeToken() {
        let e = #"Proof of type ["recaptcha", "pushChallenge"] required using token 2f1a-b9_C"#
        XCTAssertEqual(SendFailure.challengeToken(e), "2f1a-b9_C")
        XCTAssertNil(SendFailure.challengeToken("Rate limit exceeded: retry after PT60S"))
        XCTAssertEqual(SendFailure.describe(e), "Signal wants you to solve a captcha before you can send again.")
    }

    func testDescribe() {
        XCTAssertEqual(SendFailure.describe("+15550000001 is not on Signal"), "Signal can't find an account for this number.")
        XCTAssertEqual(SendFailure.describe("Rate limit exceeded: retry after PT90S"),
                       "Signal is limiting messages from this account. Try again in 2 min.")
        XCTAssertEqual(SendFailure.describe("Rate limit exceeded: retry after PT3H"),
                       "Signal is limiting messages from this account. Try again in 3 hours.")
        XCTAssertEqual(SendFailure.describe("Websocket closing: WebSocket closing while waiting for a response"),
                       "No connection to Signal.")
        XCTAssertEqual(SendFailure.describe("Untrusted identity key with Aci(x)"),
                       "Their safety number changed. Check it, then send again.")
        XCTAssertEqual(SendFailure.describe("Something odd"), "Something odd")
    }
}
