import CMonero
import Darwin
import HsToolKit
import XCTest
@testable import MoneroKit

/// A stop off a node whose connection went silent (a stalled Tor stream, a
/// dead NAT mapping) waited for wallet2's 3 min 30 s idle read timeout:
/// the state poll's worker held wallet2's daemon RPC mutex in a read that
/// never ended, and the refresh thread waited on that mutex. `stop()` now
/// aborts the request first (`MONERO_Wallet_abortDaemonRequests`, which
/// wraps wallet2::shutdown()), so the wallet closes at once and its cache
/// is still stored.
final class SilentNodeStopTests: XCTestCase {

    private var tempDir: URL!
    private var server: SilentServer!
    private var core: MoneroCore?

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SilentNodeStopTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        server = try SilentServer()
    }

    override func tearDownWithError() throws {
        core?.stop()
        core = nil
        server?.stop()
        try? FileManager.default.removeItem(at: tempDir)
    }

    private var walletPath: String { tempDir.appendingPathComponent("wallet").path }

    private func makeCore(node: Node) -> MoneroCore {
        MoneroCore(
            wallet: .bip39(seed: Array(repeating: "abandon", count: 23) + ["art"], passphrase: ""),
            account: 0,
            walletPath: walletPath,
            walletPassword: "pw",
            node: node,
            restoreHeight: 0,
            networkType: .mainnet,
            reachabilityManager: ReachabilityManager(),
            logger: nil,
            moneroCoreLogLevel: nil
        )
    }

    private func modificationDate(_ path: String) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
    }

    func testStopOffSilentNodeIsFastAndStoresTheWallet() throws {
        let node = Node(url: URL(string: "http://127.0.0.1:\(server.port)")!, isTrusted: false)
        let core = makeCore(node: node)
        self.core = core

        core.start()
        XCTAssertNotNil(core.getWalletPointer(), "wallet did not open")
        let address = core.address(index: 0)
        XCTAssertFalse(address.isEmpty)

        // Wait until wallet2 has a request in flight on the silent socket.
        let deadline = Date().addingTimeInterval(15)
        while server.acceptedCount == 0 && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.05)
        }
        XCTAssertGreaterThan(server.acceptedCount, 0, "wallet2 never connected to the node")
        // The request now waits on the silent socket (TLS autodetect reads
        // the server hello) and holds the daemon RPC mutex.
        Thread.sleep(forTimeInterval: 1.0)

        let cacheBefore = modificationDate(walletPath)
        let t0 = Date()
        core.stop()
        let elapsed = Date().timeIntervalSince(t0)
        print("[SilentNodeStopTests] stop off a silent node took \(Int(elapsed * 1000)) ms")

        XCTAssertNil(core.getWalletPointer())
        // Before the abort this took about 210 s (wallet2's rpc_timeout).
        XCTAssertLessThan(elapsed, 10, "stop waited on the silent node")

        // The store before close still ran: the cache file was rewritten
        // (wallet2 writes <name>.new and renames it), nothing half-written.
        let cacheAfter = try XCTUnwrap(modificationDate(walletPath), "no wallet cache after stop")
        if let cacheBefore {
            XCTAssertGreaterThan(cacheAfter, cacheBefore, "stop did not store the wallet")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: walletPath + ".new"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: walletPath + ".keys"))

        // The stored wallet opens again cleanly with the same address.
        self.core = nil
        let reopened = makeCore(node: Node(url: URL(string: "http://localhost:1")!, isTrusted: false))
        self.core = reopened
        reopened.prepare()
        let reopenedPointer = try XCTUnwrap(reopened.getWalletPointer(), "stored wallet did not open again")
        XCTAssertEqual(MONERO_Wallet_status(reopenedPointer), 0)
        XCTAssertEqual(reopened.address(index: 0), address)
    }
}

/// Accepts TCP connections on 127.0.0.1 and never sends a byte.
private final class SilentServer {
    let port: UInt16
    private let listenFD: Int32
    private let lock = NSLock()
    private var accepted: [Int32] = []
    private var stopped = false

    var acceptedCount: Int { lock.withLock { accepted.count } }

    init() throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let ok = withUnsafeMutablePointer(to: &addr) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                bind(fd, sa, len) == 0 && listen(fd, 16) == 0 && getsockname(fd, sa, &len) == 0
            }
        }
        guard ok else {
            close(fd)
            throw POSIXError(.EADDRNOTAVAIL)
        }
        listenFD = fd
        port = UInt16(bigEndian: addr.sin_port)

        let thread = Thread { [self] in acceptLoop() }
        thread.start()
    }

    private func acceptLoop() {
        var pfd = pollfd(fd: listenFD, events: Int16(POLLIN), revents: 0)
        while !lock.withLock({ stopped }) {
            guard poll(&pfd, 1, 100) > 0 else { continue }
            let client = accept(listenFD, nil, nil)
            guard client >= 0 else { continue }
            lock.withLock { accepted.append(client) }
        }
        close(listenFD)
        lock.withLock {
            accepted.forEach { close($0) }
            accepted.removeAll()
        }
    }

    func stop() {
        lock.withLock { stopped = true }
    }
}
