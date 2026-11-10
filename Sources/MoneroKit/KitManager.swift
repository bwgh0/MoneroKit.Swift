import Foundation

class KitManager {
    enum KitState {
        case running, waiting, obselete
    }

    static let shared = KitManager()

    private let queue = DispatchQueue(label: "io.horizontalsystems.monero_kit.kit_manager", qos: .userInitiated)
    private var runningKitId: String?
    private var waitingKitId: String?

    func isRunning(kitId: String) -> Bool {
        queue.sync {
            runningKitId == kitId
        }
    }

    func waitingKitExists() -> Bool {
        queue.sync {
            waitingKitId != nil
        }
    }

    func checkAndGetInitialState(kitId: String) -> KitState {
        queue.sync {
            if let runningKitId, runningKitId != kitId {
                waitingKitId = kitId
                return .waiting
            } else {
                take(kitId)
                return .running
            }
        }
    }

    func checkAndGetState(kitId: String) -> KitState {
        queue.sync {
            if let runningKitId, runningKitId != kitId {
                if let waitingKitId, waitingKitId == kitId {
                    return .waiting
                } else {
                    return .obselete
                }
            } else {
                take(kitId)
                return .running
            }
        }
    }

    /// The kit runs now, so it no longer waits. A kit that waited and then
    /// ran stayed the waiting kit before: every later `_restart()` of it
    /// (a refresh while not synced, `restart()`) stopped it and never
    /// started it again, since a kit "waited". A kit waits, for example,
    /// when the app opens the wallet again while the last stop still waits
    /// for a send's commit. Call on `queue`.
    private func take(_ kitId: String) {
        runningKitId = kitId
        if waitingKitId == kitId {
            waitingKitId = nil
        }
    }

    /// A kit that waited for the slot stopped before it got it.
    func removeWaiting(kitId: String) {
        queue.sync {
            if waitingKitId == kitId {
                waitingKitId = nil
            }
        }
    }

    func removeRunning(kitId: String) {
        queue.sync {
            if runningKitId == kitId {
                runningKitId = nil
            }
        }
    }
}
