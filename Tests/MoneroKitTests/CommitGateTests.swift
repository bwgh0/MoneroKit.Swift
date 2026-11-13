import XCTest
@testable import MoneroKit

/// The rules a stop follows while a send's commit runs (no node needed).
/// The regtest proof is in `SendDuringStopTests`.
final class CommitGateTests: XCTestCase {
    private final class OfflineCalls: @unchecked Sendable {
        private let lock = NSLock()
        private var pointers: [UnsafeMutableRawPointer] = []
        func add(_ pointer: UnsafeMutableRawPointer) { lock.withLock { pointers.append(pointer) } }
        var all: [UnsafeMutableRawPointer] { lock.withLock { pointers } }
    }

    private let wallet = UnsafeMutableRawPointer(bitPattern: 0x1000)!

    func testASendAfterTheStopRequestSendsNothing() {
        let calls = OfflineCalls()
        let gate = CommitGate { calls.add($0) }
        gate.close()
        XCTAssertFalse(gate.begin(walletPointer: wallet, transactionCount: 1))
        XCTAssertTrue(calls.all.isEmpty, "no send in flight: the stop's own abort runs, no offline helper")
    }

    func testAStopDuringASingleSendGoesOfflineWithoutWaitingForTheSend() {
        let calls = OfflineCalls()
        let offline = expectation(description: "offline helper ran while the send was still in flight")
        let gate = CommitGate { calls.add($0); offline.fulfill() }
        XCTAssertTrue(gate.begin(walletPointer: wallet, transactionCount: 1))
        gate.close()
        wait(for: [offline], timeout: 2)
        XCTAssertTrue(gate.end(), "the send ends with a stop pending: no sync after it")
        gate.waitForHelper()
        XCTAssertEqual(calls.all, [wallet], "offline once, from the helper")
    }

    func testAStopDuringASeveralTransactionSendGoesOfflineOnlyWhenItEnds() {
        let calls = OfflineCalls()
        let gate = CommitGate { calls.add($0) }
        XCTAssertTrue(gate.begin(walletPointer: wallet, transactionCount: 3))
        gate.close()
        XCTAssertTrue(calls.all.isEmpty, "offline now would fail the transactions not sent yet")
        XCTAssertTrue(gate.end())
        XCTAssertEqual(calls.all, [wallet])
        gate.waitForHelper()
    }

    func testASendWithNoStopKeepsSyncing() {
        let calls = OfflineCalls()
        let gate = CommitGate { calls.add($0) }
        XCTAssertTrue(gate.begin(walletPointer: wallet, transactionCount: 1))
        XCTAssertFalse(gate.end())
        gate.close()
        gate.waitForHelper()
        XCTAssertTrue(calls.all.isEmpty, "a stop after the send: the stop's own abort, no helper")
    }

    /// The app shows its own text for a send that went out in part, so it
    /// must know this error from every other commit error.
    func testThePartialCommitErrorIsKnownFromOtherCommitErrors() {
        let refusal = "transaction abc was rejected by daemon with status: Failed. Reason:  fee too low"
        let partial = MoneroCoreError.transactionCommitFailed(MoneroCoreError.partialCommitMessage(sent: 2, total: 3, firstUnsentError: refusal))
        XCTAssertTrue(partial.isPartialCommit)
        XCTAssertEqual(MoneroCoreError.partialCommitMessage(sent: 2, total: 3, firstUnsentError: refusal), "2 of 3 transactions went out, then the send stopped")
        XCTAssertFalse(MoneroCoreError.transactionCommitFailed("no connection to daemon").isPartialCommit)
        XCTAssertFalse(MoneroCoreError.transactionCommitFailed("transaction abc was rejected by daemon with status: Failed").isPartialCommit)
        XCTAssertFalse(MoneroCoreError.transactionSendFailed(MoneroCoreError.partialCommitMessage(sent: 1, total: 2, firstUnsentError: refusal)).isPartialCommit)
        XCTAssertFalse(MoneroCoreError.walletNotInitialized.isPartialCommit)
    }

    /// R-IE8: a send of several transactions stopped after a part went out.
    /// Only when the node refused the first transaction that did not go out
    /// is the rest known to be unsent. Any other error (no connection, a
    /// timeout, "double spend", anything else) may hide a rest that went out
    /// too. Both stay partial commits. The message never holds wallet2's text:
    /// "was rejected by daemon" in it would make the app offer a retry.
    func testAPartialCommitIsRefusedOnlyWhenTheNodeRefusedTheNextTransaction() {
        let refusals = [
            "transaction abc was rejected by daemon with status: Failed. Reason:  fee too low",
            "daemon is busy. Please try again later.",
        ]
        let others = [
            "no connection to daemon. Please make sure daemon is running.",
            "transaction abc was rejected by daemon with status: Failed. Reason:  double spend",
            "Unknown exception: timed out",
            "the node says the daemon is busy",
            "",
        ]
        for error in refusals + others {
            let message = MoneroCoreError.partialCommitMessage(sent: 1, total: 2, firstUnsentError: error)
            let partial = MoneroCoreError.transactionCommitFailed(message)
            XCTAssertTrue(partial.isPartialCommit, error)
            XCTAssertEqual(partial.partialCommitWasRefused, refusals.contains(error), error)
            XCTAssertTrue(message.hasPrefix("1 of 2 transactions went out"), message)
            for raw in ["daemon", "rejected", "busy", "double spend"] {
                XCTAssertFalse(message.lowercased().contains(raw), "no wallet2 text in: \(message)")
            }
        }
        XCTAssertEqual(MoneroCoreError.partialCommitMessage(sent: 1, total: 2, firstUnsentError: others[0]),
                       "1 of 2 transactions went out, then the node did not confirm the rest")
        XCTAssertFalse(MoneroCoreError.transactionCommitFailed(refusals[0]).partialCommitWasRefused, "not a partial commit")
    }

    func testANewStartLetsSendsThroughAgain() {
        let gate = CommitGate { _ in }
        gate.close()
        gate.reopen()
        XCTAssertTrue(gate.begin(walletPointer: wallet, transactionCount: 1))
        XCTAssertFalse(gate.end())
    }
}
