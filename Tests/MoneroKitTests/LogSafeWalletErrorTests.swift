import XCTest
@testable import MoneroKit

/// R-IG3: no kit log line holds a wallet address from wallet2's Trezor mismatch text.
final class LogSafeWalletErrorTests: XCTestCase {
    func testTheMismatchTextLosesItsAddresses() {
        let text = "Device wallet does not match wallet address. Device address: 4AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA, wallet address: 4BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB"
        let safe = logSafeWalletError(text)
        XCTAssertFalse(safe.contains("4AAAA"))
        XCTAssertFalse(safe.contains("4BBBB"))
        XCTAssertTrue(safe.hasPrefix("Device wallet does not match wallet address."))
    }

    func testAnyOtherTextStaysTheSame() {
        let text = "failed to deserialize keys buffer"
        XCTAssertEqual(logSafeWalletError(text), text)
    }
}
