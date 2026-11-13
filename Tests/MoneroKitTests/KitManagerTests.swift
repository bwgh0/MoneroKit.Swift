import XCTest
@testable import MoneroKit

/// The one-wallet-at-a-time slot of `KitManager` (no node needed).
final class KitManagerTests: XCTestCase {

    /// A kit that waited for the slot and then got it is no longer the
    /// waiting kit. Before, it stayed one, and each later `_restart()` of it
    /// stopped it and never started it again: the wallet that the app opened
    /// while the last stop waited for a send's commit never synced again
    /// after a refresh in an error state.
    func testAKitThatWaitedAndRunsIsNoLongerWaiting() {
        let manager = KitManager()
        XCTAssertEqual(manager.checkAndGetInitialState(kitId: "old"), .running)
        XCTAssertEqual(manager.checkAndGetInitialState(kitId: "new"), .waiting)
        XCTAssertTrue(manager.waitingKitExists())
        XCTAssertEqual(manager.checkAndGetState(kitId: "new"), .waiting, "the old kit still runs")

        manager.removeRunning(kitId: "old")
        XCTAssertEqual(manager.checkAndGetState(kitId: "new"), .running)
        XCTAssertTrue(manager.isRunning(kitId: "new"))
        XCTAssertFalse(manager.waitingKitExists(), "the kit that waited runs now")
    }

    func testAKitThatLostItsWaitingTurnIsObsoleteAndTheNewOneStillWaits() {
        let manager = KitManager()
        _ = manager.checkAndGetInitialState(kitId: "old")
        _ = manager.checkAndGetInitialState(kitId: "first")
        XCTAssertEqual(manager.checkAndGetInitialState(kitId: "second"), .waiting)
        XCTAssertEqual(manager.checkAndGetState(kitId: "first"), .obselete)
        XCTAssertTrue(manager.waitingKitExists())

        manager.removeRunning(kitId: "old")
        XCTAssertEqual(manager.checkAndGetState(kitId: "second"), .running)
        XCTAssertFalse(manager.waitingKitExists())
    }

    /// A kit that opens with no wait (`prepareOnly`, the address check of
    /// a phrase) beside a running kit is never the waiting kit. Before, it
    /// stayed the waiting kit after its stop, and a view-only wallet that
    /// restarted later stayed stopped until lock and unlock.
    func testAKitThatOpensWithNoWaitIsNeverTheWaitingKit() {
        let manager = KitManager()
        XCTAssertEqual(manager.checkAndGetInitialState(kitId: "wallet"), .running)

        XCTAssertFalse(manager.takeIfFree(kitId: "probe"), "the wallet has the slot")
        XCTAssertFalse(manager.waitingKitExists())
        manager.removeRunning(kitId: "probe")
        XCTAssertTrue(manager.isRunning(kitId: "wallet"), "the stop of the probe leaves the wallet's slot")
        XCTAssertFalse(manager.waitingKitExists(), "a restart of the wallet starts it again")
    }

    func testAKitThatOpensWithNoWaitKeepsTheTurnOfTheWaitingKit() {
        let manager = KitManager()
        _ = manager.checkAndGetInitialState(kitId: "old")
        XCTAssertEqual(manager.checkAndGetInitialState(kitId: "new"), .waiting)

        XCTAssertFalse(manager.takeIfFree(kitId: "probe"))
        XCTAssertEqual(manager.checkAndGetState(kitId: "new"), .waiting, "still the turn of the kit that waits")

        manager.removeRunning(kitId: "old")
        XCTAssertEqual(manager.checkAndGetState(kitId: "new"), .running)
        XCTAssertFalse(manager.waitingKitExists())
    }

    /// With a free slot it runs, and a wallet that starts meanwhile waits
    /// for its stop, as before.
    func testAKitThatOpensWithNoWaitTakesAFreeSlot() {
        let manager = KitManager()
        XCTAssertTrue(manager.takeIfFree(kitId: "probe"))
        XCTAssertTrue(manager.isRunning(kitId: "probe"))
        XCTAssertEqual(manager.checkAndGetInitialState(kitId: "wallet"), .waiting)

        manager.removeRunning(kitId: "probe")
        XCTAssertEqual(manager.checkAndGetState(kitId: "wallet"), .running)
        XCTAssertFalse(manager.waitingKitExists())
    }

    func testAKitStoppedWhileItWaitedLeavesNoWaitingKit() {
        let manager = KitManager()
        _ = manager.checkAndGetInitialState(kitId: "old")
        _ = manager.checkAndGetInitialState(kitId: "new")
        manager.removeWaiting(kitId: "new")
        XCTAssertFalse(manager.waitingKitExists())
        XCTAssertTrue(manager.isRunning(kitId: "old"))
    }
}
