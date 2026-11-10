import Foundation

/// Keeps a send alive through a stop.
///
/// A send's commit runs on the kit's lifecycle queue, and the stop queues
/// behind it, so a stop never aborts or cuts a commit in flight. The node
/// can take the transaction late (a slow node, a slow Tor circuit), and a
/// cut there makes the app say "failed" for money that left. A retry then
/// pays twice.
///
/// The stop request still has two jobs while it waits:
/// - No new node connection. wallet2 restarts its refresh at the end of
///   every commit, and a sync poll can wait on the daemon lock behind the
///   commit. Both would reconnect when the commit's connection dropped,
///   on the old route (direct after Use Tor turned on). `close` turns
///   wallet2 offline from a helper thread: wallet2 then refuses every new
///   connect at once, and `set_offline` waits on the daemon lock, so the
///   open connection finishes the commit's request first and then closes.
/// - A send that has not started yet never starts: `begin` refuses it, and
///   nothing goes out.
///
/// A commit of several transactions gets no `set_offline` while it runs:
/// wallet2 sends them one by one, and the later ones would fail after the
/// first went out. It only waits, and goes offline when the commit ends.
final class CommitGate: @unchecked Sendable {
    private let lock = NSLock()
    private var closing = false
    private var inFlight: (pointer: UnsafeMutableRawPointer, isSingle: Bool)?
    private var helper: DispatchGroup?

    private let goOffline: (UnsafeMutableRawPointer) -> Void

    init(goOffline: @escaping (UnsafeMutableRawPointer) -> Void) {
        self.goOffline = goOffline
    }

    /// Call right before the commit. False when a stop came first: send
    /// nothing.
    func begin(walletPointer: UnsafeMutableRawPointer, transactionCount: Int) -> Bool {
        lock.withLock {
            guard !self.closing else { return false }
            self.inFlight = (walletPointer, transactionCount <= 1)
            return true
        }
    }

    /// Call when the commit returns. True when a stop came during it: the
    /// wallet is offline (or goes offline now) and must not start a sync.
    @discardableResult
    func end() -> Bool {
        let (stopping, offlineNow): (Bool, UnsafeMutableRawPointer?) = lock.withLock {
            let committed = self.inFlight
            self.inFlight = nil
            guard self.closing, let committed else { return (self.closing, nil) }
            // A several-transaction commit got no helper: go offline now,
            // before the stop's abort, to narrow wallet2's reconnect window.
            return (true, self.helper == nil ? committed.pointer : nil)
        }
        if let offlineNow { goOffline(offlineNow) }
        return stopping
    }

    /// A stop was asked for (any thread). Returns at once.
    func close() {
        let started: (UnsafeMutableRawPointer, DispatchGroup)? = lock.withLock {
            self.closing = true
            guard self.helper == nil, let current = self.inFlight, current.isSingle else { return nil }
            let group = DispatchGroup()
            group.enter()
            self.helper = group
            return (current.pointer, group)
        }
        guard let started else { return }
        let (pointer, group) = started
        NSLog("[MoneroCore] stop asked for during a send: the send keeps its connection, no new one opens")
        // set_offline waits on wallet2's daemon lock, which the commit holds
        // until the node answers or the read times out. The wallet stays
        // open until `waitForHelper()` returns: the stop runs it before
        // the wallet closes.
        DispatchQueue.global(qos: .userInitiated).async { [goOffline] in
            goOffline(pointer)
            group.leave()
        }
    }

    /// A new start: sends go through again.
    func reopen() {
        lock.withLock { self.closing = false }
    }

    /// The stop calls this before it closes the wallet, so the helper
    /// thread never touches a closed wallet. Call it after the stop's
    /// abort: the abort wakes any request that still holds the daemon lock.
    func waitForHelper() {
        guard let group = lock.withLock({ self.helper }) else { return }
        let t0 = Date()
        group.wait()
        lock.withLock { self.helper = nil }
        NSLog("[MoneroCore] stop: offline helper done after %.0fms", Date().timeIntervalSince(t0) * 1000)
    }
}
