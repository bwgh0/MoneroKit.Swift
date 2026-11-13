import CMonero
import Darwin
import HsToolKit
import XCTest
@testable import MoneroKit

/// A stop that comes while a send is in broadcast (a node switch, Tor going
/// on or off, a lock, a wallet switch) must never abort that broadcast. On
/// Android a stop aborted wallet2's daemon request: a node that had already
/// taken the transaction never sent its answer back, the commit failed with
/// "no connection to daemon", and a retry paid twice. Here the commit and the
/// stop run on the kit's one lifecycle queue, so the stop waits for the
/// commit's own result and then closes the wallet. Once the commit returns,
/// the stopping wallet makes no new connection to its node (the old route).
///
/// Runs against the local regtest chain of `mo regtest` (no real funds),
/// through `HoldProxy`, which holds the send_raw_transaction request or its
/// answer. Skips when the chain is not running.
final class SendDuringStopTests: XCTestCase {

    private var proxy: HoldProxy?
    private var kits: [Kit] = []
    private var walletIds: [String] = []

    override func tearDown() {
        for kit in kits {
            let done = expectation(description: "teardown stop")
            Task {
                await kit.stopAsync()
                done.fulfill()
            }
            wait(for: [done], timeout: 240)
        }
        kits = []
        proxy?.stop()
        proxy = nil
        for id in walletIds {
            if let url = try? FileHandler.directoryURL(for: "MoneroKit/\(id)") {
                try? FileManager.default.removeItem(at: url)
            }
        }
        walletIds = []
    }

    // MARK: - Cases

    /// The node took the transaction and holds its answer 6 s. A stop 0.5 s
    /// into the hold waits: the commit succeeds, the stop ends after it.
    func testStopDuringALateAnswerWaitsAndTheSendSucceeds() throws {
        let run = try sendWithStop(mode: .late(seconds: 6))
        XCTAssertNil(run.commitError, "the stop aborted a send the node took: \(String(describing: run.commitError))")
        XCTAssertGreaterThanOrEqual(run.stopEnd.timeIntervalSince(run.commitEnd), 0, "the stop ended before the commit")
        XCTAssertGreaterThan(run.commitEnd.timeIntervalSince(run.stopAt), 4, "the commit did not wait for the held answer")
        XCTAssertTrue(try run.regtest.poolContains(run.txid), "the sent transaction is not in the pool")
        XCTAssertEqual(run.acceptsAfterStop, 0, "the stopping wallet opened a new node connection")
        try assertBalanceAfterReopen(run, expected: run.funded - Int64(run.amount) - Int64(run.fee))
    }

    /// The node never gets the transaction: the hold ends with the connection
    /// closed. The stop waits for that result; nothing is sent.
    func testStopDuringADroppedSendWaitsAndNothingIsSent() throws {
        let run = try sendWithStop(mode: .drop(seconds: 5))
        let message = try XCTUnwrap(commitFailure(run.commitError), "a dropped send did not fail")
        XCTAssertTrue(message.lowercased().contains("no connection to daemon"), message)
        XCTAssertGreaterThanOrEqual(run.stopEnd.timeIntervalSince(run.commitEnd), 0, "the stop ended before the commit")
        XCTAssertGreaterThan(run.commitEnd.timeIntervalSince(run.stopAt), 3, "the stop cut the held send")
        XCTAssertFalse(try run.regtest.poolContains(run.txid), "a dropped send reached the pool")
        XCTAssertEqual(run.acceptsAfterStop, 0, "the stopping wallet opened a new node connection")
        try assertBalanceAfterReopen(run, expected: run.funded)
    }

    /// No stop at all: the node takes the transaction, then the connection
    /// drops before its answer. wallet2 reports the same "no connection to
    /// daemon" as for a send that never left. So a commit failure with a
    /// network error never proves that nothing was sent.
    func testLostAnswerFailsTheCommitAlthoughTheNodeTookTheSend() throws {
        let run = try sendWithStop(mode: .lost, stop: false)
        let message = try XCTUnwrap(commitFailure(run.commitError), "a lost answer did not fail the commit")
        XCTAssertTrue(message.lowercased().contains("no connection to daemon"), message)
        XCTAssertTrue(try run.regtest.poolContains(run.txid), "the node did not take the send")
        try assertBalanceAfterReopen(run, expected: run.funded - Int64(run.amount) - Int64(run.fee))
    }

    /// The app's lock during a send: the stop is asked for (it waits for the
    /// commit), and the PIN opens the wallet again in a new kit before the
    /// node answers. The new kit waits for the slot, then syncs to the tip
    /// with the send in its balance, and a later restart of it syncs again
    /// (a kit that waited stayed the "waiting kit" before, and its restart
    /// stopped it for good).
    func testAWalletOpenedAgainDuringAStopThatWaitsForASendSyncs() throws {
        let regtest = try Regtest.require()
        let proxy = try HoldProxy(upstreamPort: Regtest.walletNodePort)
        self.proxy = proxy

        let seed = try Self.randomLegacySeed()
        let walletId = "send-during-stop-\(UUID().uuidString)"
        let password = String(repeating: "5d", count: 32)
        walletIds.append(walletId)
        let restoreHeight = try regtest.height()
        let old = try makeKit(seed: seed, walletId: walletId, password: password,
                              port: proxy.port, restoreHeight: restoreHeight)
        kits.append(old)
        old.start()

        let address = try waitFor("primary address", timeout: 60) { old.primaryAddress.isEmpty ? nil : old.primaryAddress }
        let funded: Int64 = 2_000_000_000_000
        try regtest.transfer(to: address, amount: UInt64(funded))
        try regtest.mine(blocks: 11)
        _ = try waitFor("synced with unlocked funds", timeout: 240) {
            old.walletState == .synced && old.balanceInfo.unlocked >= funded ? true : nil
        }

        let prepared = try old.prepareSend(to: regtest.faucetAddress, amount: .value(100_000_000_000), memo: nil)
        let txid = try XCTUnwrap(prepared.txids.first)
        proxy.mode = .late(seconds: 6)
        let commitDone = expectation(description: "commit returned")
        let failure = Box<Error>()
        DispatchQueue.global(qos: .userInitiated).async {
            do { try old.commit(prepared) } catch { failure.value = error }
            commitDone.fulfill()
        }
        _ = try waitFor("send request at the node proxy", timeout: 60) { proxy.sendRequests > 0 ? true : nil }
        Thread.sleep(forTimeInterval: 0.5)

        // The lock: a stop that does not wait. Then the PIN: a new kit.
        old.stop()
        let reopened = try makeKit(seed: seed, walletId: walletId, password: password,
                                   port: proxy.port, restoreHeight: restoreHeight)
        kits.append(reopened)
        reopened.start()

        wait(for: [commitDone], timeout: 60)
        XCTAssertNil(failure.value, "the send failed: \(String(describing: failure.value))")
        XCTAssertTrue(try regtest.poolContains(txid), "the sent transaction is not in the pool")
        proxy.mode = .pass

        try regtest.mine(blocks: 1)
        let expected = funded - Int64(prepared.amount) - Int64(prepared.fee)
        let tip = try regtest.height()
        let balance = try waitFor("reopened wallet synced to \(tip)", timeout: 240) { () -> Int64? in
            guard reopened.walletState == .synced, let heights = reopened.blockHeights, heights.walletHeight >= tip else { return nil }
            return reopened.balanceInfo.all
        }
        XCTAssertEqual(balance, expected, "balance of the wallet opened during the stop")

        reopened.restart()
        try regtest.mine(blocks: 1)
        let next = try regtest.height()
        _ = try waitFor("restarted wallet synced to \(next)", timeout: 240) { () -> Bool? in
            guard reopened.walletState == .synced, let heights = reopened.blockHeights, heights.walletHeight >= next else { return nil }
            return true
        }
    }

    // MARK: - A send of several transactions that stops part way

    /// The node takes the first transaction of a send of several and never
    /// gets the next one. The tx key of the transaction that went out lives
    /// only in wallet2's memory until a store. The commit stores the wallet
    /// before it reports the failure, so the wallet files on disk at that
    /// moment (what a process kill right after leaves) hold that tx key.
    func testAPartialCommitStoresTheTxKeyOfThePartThatWentOut() throws {
        let regtest = try Regtest.require()
        let proxy = try HoldProxy(upstreamPort: Regtest.walletNodePort)
        self.proxy = proxy

        let seed = try Self.randomLegacySeed()
        let walletId = "partial-commit-\(UUID().uuidString)"
        let password = String(repeating: "5d", count: 32)
        walletIds.append(walletId)
        let restoreHeight = try regtest.height()
        let kit = try makeKit(seed: seed, walletId: walletId, password: password,
                              port: proxy.port, restoreHeight: restoreHeight)
        kits.append(kit)
        kit.start()
        let address = try waitFor("primary address", timeout: 60) { kit.primaryAddress.isEmpty ? nil : kit.primaryAddress }

        // More outputs than one transaction can spend, so a send of all
        // funds needs several transactions.
        let each: UInt64 = 10_000_000_000
        let transfers = 20, outputsPerTransfer = 15
        for _ in 0..<transfers {
            try regtest.transfer(to: address, amount: each, outputs: outputsPerTransfer)
        }
        try regtest.mine(blocks: 11)
        let funded = Int64(transfers * outputsPerTransfer) * Int64(each)
        _ = try waitFor("synced with unlocked funds", timeout: 300) {
            kit.walletState == .synced && kit.balanceInfo.unlocked >= funded ? true : nil
        }

        let prepared = try kit.prepareSend(to: regtest.faucetAddress, amount: .all, memo: nil)
        let total = prepared.txids.count
        XCTAssertGreaterThan(total, 1, "the send must need several transactions")

        proxy.mode = .passThenDrop(passes: 1)
        var failure: Error?
        do { try kit.commit(prepared) } catch { failure = error }

        // The wallet files as they are on disk when the commit returns.
        let folder = try FileHandler.directoryURL(for: "MoneroKit/\(walletId)")
        let copy = FileManager.default.temporaryDirectory.appendingPathComponent("partial-commit-copy-\(UUID().uuidString)")
        try FileManager.default.copyItem(at: folder, to: copy)
        defer { try? FileManager.default.removeItem(at: copy) }

        let message = try XCTUnwrap(commitFailure(failure), "expected a failed commit, got \(String(describing: failure))")
        XCTAssertTrue(message.contains("1 of \(total) transactions went out"), message)
        XCTAssertFalse(MoneroCoreError.transactionCommitFailed(message).partialCommitWasRefused,
                       "a dropped connection is no refusal: the rest may have gone out")
        let sent = try prepared.txids.filter { try regtest.poolContains($0) }
        XCTAssertEqual(sent.count, 1, "one transaction reached the node, proxy log: \(proxy.events.joined(separator: " | "))")
        let sentTxid = try XCTUnwrap(sent.first)

        // One wallet2 object at a time: stop the kit, then read the copy.
        let stopped = expectation(description: "stop before the copy opens")
        Task {
            await kit.stopAsync()
            stopped.fulfill()
        }
        wait(for: [stopped], timeout: 240)
        kits = []

        let manager = MONERO_WalletManagerFactory_getWalletManager()
        let copiedWallet = copy.appendingPathComponent("network_0/monero_core/wallet").path
        let wallet = try XCTUnwrap(MONERO_WalletManager_openWallet(manager, copiedWallet, password, 0))
        defer { _ = MONERO_WalletManager_closeWallet(manager, wallet, false) }
        XCTAssertEqual(MONERO_Wallet_status(wallet), 0, "the copy of the wallet files did not open: \(stringFromCString(MONERO_Wallet_errorString(wallet)) ?? "")")
        let txKey = stringFromCString(MONERO_Wallet_getTxKey(wallet, sentTxid)) ?? ""
        XCTAssertFalse(txKey.isEmpty, "the wallet on disk holds no tx key of the transaction that went out")
    }

    // MARK: - Run

    private struct Run {
        let regtest: Regtest
        let walletId: String
        let password: String
        let seed: [String]
        let restoreHeight: UInt64
        let funded: Int64
        let txid: String
        let amount: UInt64
        let fee: UInt64
        let commitError: Error?
        let stopAt: Date
        let commitEnd: Date
        let stopEnd: Date
        let acceptsAfterStop: Int
    }

    private func commitFailure(_ error: Error?) -> String? {
        guard case MoneroCoreError.transactionCommitFailed(let message)? = error else { return nil }
        return message
    }

    private func sendWithStop(mode: HoldProxy.Mode, stop: Bool = true) throws -> Run {
        let regtest = try Regtest.require()
        let proxy = try HoldProxy(upstreamPort: Regtest.walletNodePort)
        self.proxy = proxy

        let seed = try Self.randomLegacySeed()
        let walletId = "send-during-stop-\(UUID().uuidString)"
        let password = String(repeating: "5d", count: 32)
        walletIds.append(walletId)
        let restoreHeight = try regtest.height()
        let kit = try makeKit(seed: seed, walletId: walletId, password: password,
                              port: proxy.port, restoreHeight: restoreHeight)
        kits.append(kit)
        kit.start()

        let address = try waitFor("primary address", timeout: 60) { kit.primaryAddress.isEmpty ? nil : kit.primaryAddress }
        let funded: Int64 = 2_000_000_000_000
        try regtest.transfer(to: address, amount: UInt64(funded))
        try regtest.mine(blocks: 11)
        _ = try waitFor("synced with unlocked funds", timeout: 240) {
            kit.walletState == .synced && kit.balanceInfo.unlocked >= funded ? true : nil
        }

        let amount: UInt64 = 100_000_000_000
        let prepared = try kit.prepareSend(to: regtest.faucetAddress, amount: .value(Int(amount)), memo: nil)
        let txid = try XCTUnwrap(prepared.txids.first)

        proxy.mode = mode
        let commitDone = expectation(description: "commit returned")
        let result = Box<(Error?, Date)>()
        DispatchQueue.global(qos: .userInitiated).async {
            var failure: Error?
            do { try kit.commit(prepared) } catch { failure = error }
            result.value = (failure, Date())
            commitDone.fulfill()
        }

        _ = try waitFor("send request at the node proxy", timeout: 60) { proxy.sendRequests > 0 ? true : nil }
        Thread.sleep(forTimeInterval: 0.5)
        let stopAt = Date()
        let stopEnd = Box<Date>()
        var waits = [commitDone]
        if stop {
            let stopDone = expectation(description: "stop returned")
            Task {
                await kit.stopAsync()
                stopEnd.value = Date()
                stopDone.fulfill()
            }
            waits.append(stopDone)
        }
        wait(for: waits, timeout: 260)
        // Time for a late connection of the stopping wallet to show.
        Thread.sleep(forTimeInterval: 2)
        let (commitError, commitEnd) = try XCTUnwrap(result.value)
        let accepts = proxy.accepts(after: stopAt)
        print("[SendDuringStopTests] mode=\(mode) commitError=\(String(describing: commitError)) commit \(Int(commitEnd.timeIntervalSince(stopAt) * 1000)) ms after stop request, stop end \(stopEnd.value.map { Int($0.timeIntervalSince(stopAt) * 1000) } ?? -1) ms, accepts after stop=\(accepts), proxy log: \(proxy.events.joined(separator: " | "))")
        return Run(regtest: regtest, walletId: walletId, password: password, seed: seed, restoreHeight: restoreHeight,
                   funded: funded, txid: txid, amount: prepared.amount, fee: prepared.fee, commitError: commitError,
                   stopAt: stopAt, commitEnd: commitEnd, stopEnd: stopEnd.value ?? commitEnd, acceptsAfterStop: accepts)
    }

    /// Reopens the stored wallet on the plain regtest node, confirms the pool
    /// in a block and checks the balance to the piconero.
    private func assertBalanceAfterReopen(_ run: Run, expected: Int64, file: StaticString = #filePath, line: UInt = #line) throws {
        for kit in kits {
            let done = expectation(description: "stop before reopen")
            Task {
                await kit.stopAsync()
                done.fulfill()
            }
            wait(for: [done], timeout: 240)
        }
        kits = []
        try run.regtest.mine(blocks: 1)
        let kit = try makeKit(seed: run.seed, walletId: run.walletId, password: run.password,
                              port: Regtest.walletNodePort, restoreHeight: run.restoreHeight)
        kits.append(kit)
        kit.start()
        let tip = try run.regtest.height()
        let balance = try waitFor("reopened wallet synced to \(tip)", timeout: 240) { () -> Int64? in
            guard kit.walletState == .synced, let heights = kit.blockHeights, heights.walletHeight >= tip else { return nil }
            return kit.balanceInfo.all
        }
        XCTAssertEqual(balance, expected, "balance after reopen", file: file, line: line)
    }

    // MARK: - Helpers

    private func makeKit(seed: [String], walletId: String, password: String, port: UInt16, restoreHeight: UInt64) throws -> Kit {
        try Kit(wallet: .legacy(seed: seed, passphrase: ""), account: 0, restoreHeight: restoreHeight,
                walletId: walletId, walletPassword: password,
                node: Node(url: URL(string: "http://127.0.0.1:\(port)")!, isTrusted: false),
                networkType: .mainnet, reachabilityManager: ReachabilityManager(), logger: nil)
    }

    private func waitFor<T>(_ what: String, timeout: TimeInterval, _ probe: () throws -> T?) throws -> T {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let value = try probe() { return value }
            Thread.sleep(forTimeInterval: 0.25)
        }
        throw NSError(domain: "SendDuringStopTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "timed out: \(what)"])
    }

    private static func randomLegacySeed() throws -> [String] {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("seed-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let manager = MONERO_WalletManagerFactory_getWalletManager()
        let wallet = try XCTUnwrap(MONERO_WalletManager_createWallet(manager, directory.appendingPathComponent("w").path, "pw", "English", 0))
        let seed = stringFromCString(MONERO_Wallet_seed(wallet, "")) ?? ""
        _ = MONERO_WalletManager_closeWallet(manager, wallet, false)
        let words = seed.split(separator: " ").map(String.init)
        XCTAssertEqual(words.count, 25)
        return words
    }
}

private final class Box<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: T?
    var value: T? {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}

// MARK: - Regtest

/// The local regtest chain of `mo regtest`. No real funds.
private struct Regtest {
    static let walletNodePort: UInt16 = 18095
    let daemon = URL(string: "http://127.0.0.1:18081")!
    let faucet = URL(string: "http://127.0.0.1:18083")!
    let faucetAddress: String

    static func require() throws -> Regtest {
        guard let info = try? call(URL(string: "http://127.0.0.1:18081/get_info")!, [:], timeout: 3),
              info["status"] as? String == "OK" else { throw XCTSkip("regtest daemon is not running") }
        guard let proxy = try? call(URL(string: "http://127.0.0.1:\(walletNodePort)/get_info")!, [:], timeout: 3),
              proxy["status"] as? String == "OK" else { throw XCTSkip("regtest node proxy is not running") }
        guard let result = try? rpc(URL(string: "http://127.0.0.1:18083")!, "get_address", [:]),
              let address = result["address"] as? String else { throw XCTSkip("regtest faucet is not running") }
        return Regtest(faucetAddress: address)
    }

    func height() throws -> UInt64 {
        let info = try Self.call(daemon.appendingPathComponent("get_info"), [:], timeout: 10)
        return try XCTUnwrap((info["height"] as? NSNumber)?.uint64Value)
    }

    /// One transaction that pays `amount` to `address` in each of `outputs`
    /// outputs.
    func transfer(to address: String, amount: UInt64, outputs: Int = 1) throws {
        let destinations = Array(repeating: ["address": address, "amount": amount] as [String: Any], count: outputs)
        _ = try Self.rpc(faucet, "transfer", ["destinations": destinations, "priority": 0])
    }

    func mine(blocks: Int) throws {
        _ = try Self.rpc(daemon, "generateblocks", ["amount_of_blocks": blocks, "wallet_address": faucetAddress])
    }

    func poolContains(_ txid: String) throws -> Bool {
        let pool = try Self.call(daemon.appendingPathComponent("get_transaction_pool_hashes"), [:], timeout: 10)
        return (pool["tx_hashes"] as? [String] ?? []).contains(txid)
    }

    static func rpc(_ base: URL, _ method: String, _ params: [String: Any]) throws -> [String: Any] {
        let body: [String: Any] = ["jsonrpc": "2.0", "id": "0", "method": method, "params": params]
        let reply = try call(base.appendingPathComponent("json_rpc"), body, timeout: 120)
        if let error = reply["error"] as? [String: Any] {
            throw NSError(domain: "regtest", code: 1, userInfo: [NSLocalizedDescriptionKey: "\(method): \(error)"])
        }
        return try XCTUnwrap(reply["result"] as? [String: Any])
    }

    static func call(_ url: URL, _ body: [String: Any], timeout: TimeInterval) throws -> [String: Any] {
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let result = Box<Result<Data, Error>>()
        let done = DispatchSemaphore(value: 0)
        URLSession.shared.dataTask(with: request) { data, _, error in
            result.value = error.map { .failure($0) } ?? .success(data ?? Data())
            done.signal()
        }.resume()
        done.wait()
        let data = try XCTUnwrap(result.value).get()
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }
}

// MARK: - Hold proxy

/// A plain-HTTP proxy in front of the regtest node. Every request passes,
/// except send_raw_transaction, which follows `mode`:
/// - pass: forwarded at once.
/// - drop: held, never forwarded (the node never gets the transaction), then
///   the connection closes.
/// - late: forwarded (the node takes it), the answer held, then returned.
/// - lost: forwarded (the node takes it), then the connection closes with
///   no answer.
/// - passThenDrop: the first `passes` send requests since the proxy started
///   pass; each later one is dropped at once (the node never gets it).
/// A TLS hello (wallet2's SSL autodetect) is refused by closing, as a plain
/// node does, so wallet2 goes on in plain HTTP.
private final class HoldProxy: @unchecked Sendable {
    enum Mode: CustomStringConvertible {
        case pass
        case drop(seconds: TimeInterval)
        case late(seconds: TimeInterval)
        case lost
        case passThenDrop(passes: Int)

        var description: String {
            switch self {
            case .pass: return "pass"
            case .drop(let s): return "drop \(Int(s))"
            case .late(let s): return "late \(Int(s))"
            case .lost: return "lost"
            case .passThenDrop(let n): return "pass \(n), then drop"
            }
        }
    }

    let port: UInt16
    private let upstreamPort: UInt16
    private let listenFD: Int32
    private let lock = NSLock()
    private var stopped = false
    private var currentMode: Mode = .pass
    private var acceptTimes: [Date] = []
    private var sendCount = 0
    private var log: [String] = []
    private var open: [Int32] = []
    private let start = Date()

    var mode: Mode {
        get { lock.withLock { currentMode } }
        set { lock.withLock { currentMode = newValue } }
    }
    var sendRequests: Int { lock.withLock { sendCount } }
    var events: [String] { lock.withLock { log } }
    func accepts(after date: Date) -> Int { lock.withLock { acceptTimes.filter { $0 > date }.count } }

    init(upstreamPort: UInt16) throws {
        self.upstreamPort = upstreamPort
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var addr = Self.loopback(port: 0)
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let ok = withUnsafeMutablePointer(to: &addr) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                bind(fd, sa, len) == 0 && listen(fd, 32) == 0 && getsockname(fd, sa, &len) == 0
            }
        }
        guard ok else {
            close(fd)
            throw POSIXError(.EADDRNOTAVAIL)
        }
        listenFD = fd
        port = UInt16(bigEndian: addr.sin_port)
        Thread { [self] in acceptLoop() }.start()
    }

    func stop() {
        lock.withLock {
            stopped = true
            open.forEach { shutdown($0, SHUT_RDWR) }
        }
    }

    private var isStopped: Bool { lock.withLock { stopped } }

    private func note(_ text: String) {
        let t = String(format: "%.3f", Date().timeIntervalSince(start))
        lock.withLock { log.append("\(t) \(text)") }
    }

    private static func loopback(port: UInt16) -> sockaddr_in {
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        return addr
    }

    private func acceptLoop() {
        var pfd = pollfd(fd: listenFD, events: Int16(POLLIN), revents: 0)
        while !isStopped {
            guard poll(&pfd, 1, 100) > 0 else { continue }
            let client = accept(listenFD, nil, nil)
            guard client >= 0 else { continue }
            var noSigPipe: Int32 = 1
            setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
            lock.withLock {
                acceptTimes.append(Date())
                open.append(client)
            }
            Thread { [self] in serve(client) }.start()
        }
        close(listenFD)
    }

    private func connectUpstream() -> Int32? {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var noSigPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        var addr = Self.loopback(port: upstreamPort)
        let ok = withUnsafeMutablePointer(to: &addr) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                connect(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
        guard ok else {
            close(fd)
            return nil
        }
        lock.withLock { open.append(fd) }
        return fd
    }

    private func serve(_ client: Int32) {
        var upstream: Int32?
        defer {
            close(client)
            if let upstream { close(upstream) }
        }
        var buffer = Data()
        // A TLS hello first: refuse it as a plain node does.
        guard let first = readMore(client, into: &buffer), first, buffer.first != 0x16 else {
            if buffer.first == 0x16 { note("tls hello refused") }
            return
        }
        while !isStopped {
            guard let (head, body) = readMessage(client, buffer: &buffer) else { return }
            let path = String(decoding: head.prefix(200), as: UTF8.self).split(separator: " ").dropFirst().first.map(String.init) ?? ""
            let isSend = path.contains("sendrawtransaction") || path.contains("send_raw_transaction")
            var mode: Mode = isSend ? self.mode : .pass
            if isSend {
                let count: Int = lock.withLock {
                    sendCount += 1
                    return sendCount
                }
                if case .passThenDrop(let passes) = mode {
                    mode = count <= passes ? .pass : .drop(seconds: 0)
                }
                note("send in (\(mode))")
            }
            if case .drop(let seconds) = mode {
                sleepUnlessStopped(seconds)
                note("send dropped, connection closed")
                return
            }
            if upstream == nil { upstream = connectUpstream() }
            guard let up = upstream, writeAll(up, head + body) else { return }
            var upBuffer = Data()
            guard let (rhead, rbody) = readMessage(up, buffer: &upBuffer) else { return }
            if isSend {
                let status = String(decoding: rbody.prefix(400), as: UTF8.self).contains("\"OK\"") ? "OK" : "not OK"
                note("send relayed, node answered \(status)")
            }
            switch mode {
            case .late(let seconds):
                sleepUnlessStopped(seconds)
            case .lost:
                note("send answer lost, connection closed")
                return
            default:
                break
            }
            guard writeAll(client, rhead + rbody) else {
                if isSend { note("send answer could not be returned") }
                return
            }
            if isSend { note("send answer returned") }
        }
    }

    private func sleepUnlessStopped(_ seconds: TimeInterval) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end, !isStopped { Thread.sleep(forTimeInterval: 0.05) }
    }

    /// Reads what is there, waiting up to 100 ms at a time. Nil on close.
    private func readMore(_ fd: Int32, into buffer: inout Data) -> Bool? {
        var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        while !isStopped {
            let ready = poll(&pfd, 1, 100)
            if ready < 0 { return nil }
            if ready == 0 { continue }
            var chunk = [UInt8](repeating: 0, count: 65536)
            let n = read(fd, &chunk, chunk.count)
            if n <= 0 { return nil }
            buffer.append(contentsOf: chunk[0 ..< n])
            return true
        }
        return nil
    }

    /// One HTTP message (headers and a Content-Length body) from `buffer`,
    /// reading more as needed.
    private func readMessage(_ fd: Int32, buffer: inout Data) -> (Data, Data)? {
        let separator = Data("\r\n\r\n".utf8)
        while buffer.range(of: separator) == nil {
            guard readMore(fd, into: &buffer) == true else { return nil }
        }
        let headEnd = buffer.range(of: separator)!.upperBound
        let head = buffer.subdata(in: buffer.startIndex ..< headEnd)
        var length = 0
        for line in String(decoding: head, as: UTF8.self).components(separatedBy: "\r\n") {
            let parts = line.split(separator: ":", maxSplits: 1)
            if parts.count == 2, parts[0].lowercased() == "content-length" {
                length = Int(parts[1].trimmingCharacters(in: .whitespaces)) ?? 0
            }
        }
        while buffer.count - (headEnd - buffer.startIndex) < length {
            guard readMore(fd, into: &buffer) == true else { return nil }
        }
        let bodyEnd = headEnd + length
        let body = buffer.subdata(in: headEnd ..< bodyEnd)
        buffer = buffer.subdata(in: bodyEnd ..< buffer.endIndex)
        return (head, body)
    }

    private func writeAll(_ fd: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return true }
            var sent = 0
            while sent < raw.count {
                let n = write(fd, base + sent, raw.count - sent)
                if n <= 0 { return false }
                sent += n
            }
            return true
        }
    }
}
