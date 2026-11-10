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

    func testAKitStoppedWhileItWaitedLeavesNoWaitingKit() {
        let manager = KitManager()
        _ = manager.checkAndGetInitialState(kitId: "old")
        _ = manager.checkAndGetInitialState(kitId: "new")
        manager.removeWaiting(kitId: "new")
        XCTAssertFalse(manager.waitingKitExists())
        XCTAssertTrue(manager.isRunning(kitId: "old"))
    }
}
