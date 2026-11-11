import CMonero
import HsToolKit
import XCTest
@testable import MoneroKit

/// Burn addresses (audit B1): an address whose public spend key or view key
/// is all zero, the identity point or another small-order point. No wallet
/// can own such a key, or every wallet can (the identity spend key of the
/// public "abbey" seed), so money sent there is gone. The tests build each
/// address from bytes, then check what wallet2 itself says about it and that
/// the kit refuses it before wallet2 builds a transaction.
final class BurnAddressTests: XCTestCase {

    // MARK: - Fixtures

    /// The "abbey" seed (25 x "abbey") has spend key 0, so its public spend
    /// key is the identity point. Same constant as the Android golden tests.
    static let abbeyAddress = "41fJjQDhryD11111111111111111111111111111111112N1GuTZeagfRbbKcALdcZev4QXGGuoLh2x36LhaxLSxCc2YDhi"

    /// wallet2 network types (0 mainnet, 1 testnet, 2 stagenet; the kit's
    /// NetworkType has no stagenet) and their tags: standard, integrated,
    /// subaddress.
    static let tags: [(net: Int32, standard: UInt8, integrated: UInt8, subaddress: UInt8)] = [
        (0, 0x12, 0x13, 0x2a),
        (1, 0x35, 0x36, 0x3f),
        (2, 0x18, 0x19, 0x24),
    ]

    static let zeroKey = [UInt8](repeating: 0, count: 32)

    // MARK: - Builders

    func testBuilderRebuildsTheKnownConstants() throws {
        XCTAssertEqual(TestAddress.encode(tag: 0x12, spend: Self.zeroKey, view: Self.zeroKey), NullKeyAddress.mainnet)
        XCTAssertEqual(TestAddress.encode(tag: 0x35, spend: Self.zeroKey, view: Self.zeroKey), NullKeyAddress.testnet)
        let abbey = try XCTUnwrap(TestAddress.decode(Self.abbeyAddress))
        XCTAssertEqual(abbey.count, 69)
        XCTAssertEqual(Array(abbey[1 ..< 33]), [0x01] + [UInt8](repeating: 0, count: 31), "abbey spend key is the identity point")
        XCTAssertEqual(TestAddress.encode(tag: 0x12, spend: Array(abbey[1 ..< 33]), view: Array(abbey[33 ..< 65])), Self.abbeyAddress)
    }

    // MARK: - wallet2

    /// The current wallet2 refuses every burn address itself (its
    /// check_address rejects keys outside the prime-order subgroup). The
    /// kit's own check stays as a second layer; this test shows when a
    /// library build stops refusing them.
    func testWallet2RefusesBurnAddresses() throws {
        for (net, standard, integrated, subaddress) in Self.tags {
            XCTAssertFalse(MONERO_Wallet_addressValid(TestAddress.encode(tag: standard, spend: Self.zeroKey, view: Self.zeroKey), net), "net \(net) standard")
            XCTAssertFalse(MONERO_Wallet_addressValid(TestAddress.encode(tag: integrated, spend: Self.zeroKey, view: Self.zeroKey, paymentId: Self.paymentId), net), "net \(net) integrated")
            XCTAssertFalse(MONERO_Wallet_addressValid(TestAddress.encode(tag: subaddress, spend: Self.zeroKey, view: Self.zeroKey), net), "net \(net) subaddress")
        }
        XCTAssertFalse(MONERO_Wallet_addressValid(Self.abbeyAddress, 0), "abbey")
        let real = try Self.realKeys()
        XCTAssertTrue(MONERO_Wallet_addressValid(real.address, 0), "control: a real address")
        for point in Self.smallOrderPoints {
            XCTAssertFalse(MONERO_Wallet_addressValid(TestAddress.encode(tag: 0x12, spend: point, view: real.view), 0), "small-order spend key \(point.prefix(4))")
            XCTAssertFalse(MONERO_Wallet_addressValid(TestAddress.encode(tag: 0x12, spend: real.spend, view: point), 0), "small-order view key \(point.prefix(4))")
        }
    }

    // MARK: - Kit check

    /// Every form on every network, with a zero, identity or other
    /// small-order key as the spend key, the view key or both.
    func testIsNullKeyAndKitIsValidRefuseEveryBurnForm() throws {
        let real = try Self.realKeys()
        // The sign-bit and non-canonical (p, p + 1) encodings too.
        let nonCanonical: [[UInt8]] = [
            [0x01] + [UInt8](repeating: 0, count: 30) + [0x80],
            [0xec] + [UInt8](repeating: 0xff, count: 31),
            [0xed] + [UInt8](repeating: 0xff, count: 30) + [0x7f],
            [0xee] + [UInt8](repeating: 0xff, count: 30) + [0x7f],
        ]
        let badKeys = Self.smallOrderPoints + nonCanonical
        var checked = 0
        for (net, standard, integrated, subaddress) in Self.tags {
            for tag in [standard, integrated, subaddress] {
                let paymentId = tag == integrated ? Self.paymentId : nil
                for bad in badKeys {
                    for (spend, view) in [(bad, real.view), (real.spend, bad), (bad, bad)] {
                        let address = TestAddress.encode(tag: tag, spend: spend, view: view, paymentId: paymentId)
                        XCTAssertTrue(NullKeyAddress.isNullKey(address), "net \(net) tag \(tag) not caught")
                        if net < 2, let network = NetworkType(rawValue: net) {
                            XCTAssertFalse(Kit.isValid(address: address, networkType: network), "net \(net) tag \(tag) valid")
                        }
                        checked += 1
                    }
                }
            }
        }
        XCTAssertEqual(checked, 3 * 3 * badKeys.count * 3)
        XCTAssertTrue(NullKeyAddress.isNullKey(Self.abbeyAddress))
        XCTAssertFalse(Kit.isValid(address: Self.abbeyAddress, networkType: .mainnet))
    }

    /// Real addresses pass: a primary, its integrated form and a subaddress
    /// from wallet2, on mainnet and testnet.
    func testRealAddressesStayValid() throws {
        for network in [NetworkType.mainnet, .testnet] {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("burn-real-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            let manager = MONERO_WalletManagerFactory_getWalletManager()
            let wallet = try XCTUnwrap(MONERO_WalletManager_createWallet(manager, directory.appendingPathComponent("w").path, "pw", "English", network.rawValue))
            defer { _ = MONERO_WalletManager_closeWallet(manager, wallet, false) }
            MONERO_Wallet_addSubaddress(wallet, 0, "")
            let primary = stringFromCString(MONERO_Wallet_address(wallet, 0, 0)) ?? ""
            let sub = stringFromCString(MONERO_Wallet_address(wallet, 0, 1)) ?? ""
            let integrated = stringFromCString(MONERO_Wallet_integratedAddress(wallet, "0102030405060708")) ?? ""
            for (name, address) in [("primary", primary), ("subaddress", sub), ("integrated", integrated)] {
                XCTAssertFalse(address.isEmpty, "\(network) \(name) empty")
                XCTAssertFalse(NullKeyAddress.isNullKey(address), "\(network) \(name) taken for a burn address")
                XCTAssertTrue(Kit.isValid(address: address, networkType: network), "\(network) \(name) refused")
                XCTAssertNotNil(NullKeyAddress.publicKeys(of: address), "\(network) \(name) did not decode")
            }
        }
        XCTAssertFalse(NullKeyAddress.isNullKey(""))
        XCTAssertFalse(NullKeyAddress.isNullKey("not an address"))
        XCTAssertNil(MoneroBase58.decode("0OIl"), "characters outside the alphabet")
        XCTAssertNil(MoneroBase58.decode("zzzzzzzzzzz"), "a block over 64 bits")
    }

    /// The send check refuses a burn address and an amount of 0 or less
    /// (wallet2 reads 0 as "send all"); `.all` stays the only sweep.
    func testCheckSendRefusesBurnAddressesAndZeroAmounts() throws {
        let real = try Self.realKeys()
        for burn in [NullKeyAddress.mainnet, Self.abbeyAddress,
                     TestAddress.encode(tag: 0x13, spend: Self.zeroKey, view: Self.zeroKey, paymentId: Self.paymentId),
                     TestAddress.encode(tag: 0x2a, spend: Self.zeroKey, view: Self.zeroKey)] {
            XCTAssertEqual(sendFailure { try MoneroCore.checkSend(to: burn, amount: .value(1_000_000_000)) }, "Invalid address")
            XCTAssertEqual(sendFailure { try MoneroCore.checkSend(to: burn, amount: .all) }, "Invalid address")
        }
        XCTAssertEqual(sendFailure { try MoneroCore.checkSend(to: real.address, amount: .value(0)) }, "Invalid amount")
        XCTAssertEqual(sendFailure { try MoneroCore.checkSend(to: real.address, amount: .value(-1)) }, "Invalid amount")
        XCTAssertNoThrow(try MoneroCore.checkSend(to: real.address, amount: .value(1)))
        XCTAssertNoThrow(try MoneroCore.checkSend(to: real.address, amount: .all))
    }

    /// The public Kit API refuses before anything else, even on a kit that
    /// never started.
    func testKitSendRefusesBeforeTheWallet() throws {
        let id = "burn-kit-\(UUID().uuidString)"
        defer {
            if let url = try? FileHandler.directoryURL(for: "MoneroKit/\(id)") { try? FileManager.default.removeItem(at: url) }
        }
        let kit = try Kit(wallet: .bip39(seed: Array(repeating: "abandon", count: 23) + ["art"], passphrase: ""), account: 0,
                          walletId: id, walletPassword: String(repeating: "5d", count: 32),
                          node: Node(url: URL(string: "http://localhost:18095")!, isTrusted: false),
                          networkType: .mainnet, reachabilityManager: ReachabilityManager(), logger: nil)
        let real = try Self.realKeys()
        XCTAssertEqual(sendFailure { _ = try kit.prepareSend(to: NullKeyAddress.mainnet, amount: .value(1), memo: nil) }, "Invalid address")
        XCTAssertEqual(sendFailure { _ = try kit.send(to: Self.abbeyAddress, amount: .all, memo: nil) }, "Invalid address")
        XCTAssertEqual(sendFailure { _ = try kit.prepareSend(to: real.address, amount: .value(0), memo: nil) }, "Invalid amount")
        XCTAssertEqual(sendFailure { _ = try kit.send(to: real.address, amount: .value(0), memo: nil) }, "Invalid amount")
    }

    // MARK: - Empty seed

    /// PBKDF2("") is one key for every phone: an empty BIP39 list never
    /// makes a wallet.
    func testEmptyBip39SeedIsRefused() {
        for empty in [[], [""], ["", " "], ["\n"]] as [[String]] {
            XCTAssertTrue(MoneroCore.isEmptySeed(empty))
            XCTAssertThrowsError(try spendKeyHexFromBip39(mnemonic: empty)) { XCTAssertEqual($0 as? MoneroKitError, .invalidSeed) }
            XCTAssertThrowsError(try Kit.key(wallet: .bip39(seed: empty, passphrase: ""), privateKey: true, spendKey: true))
        }
        XCTAssertFalse(MoneroCore.isEmptySeed(["abandon"]))
        XCTAssertNoThrow(try spendKeyHexFromBip39(mnemonic: Array(repeating: "abandon", count: 23) + ["art"]))
    }

    /// A kit made with an empty BIP39 list opens no wallet and shows no
    /// address.
    func testKitWithAnEmptyBip39SeedMakesNoWallet() throws {
        let id = "burn-empty-\(UUID().uuidString)"
        defer {
            if let url = try? FileHandler.directoryURL(for: "MoneroKit/\(id)") { try? FileManager.default.removeItem(at: url) }
        }
        let kit = try Kit(wallet: .bip39(seed: [], passphrase: ""), account: 0, walletId: id,
                          walletPassword: String(repeating: "5d", count: 32),
                          node: Node(url: URL(string: "http://localhost:1")!, isTrusted: false),
                          networkType: .mainnet, reachabilityManager: ReachabilityManager(), logger: nil)
        kit.start()
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline, kit.primaryAddress.isEmpty { Thread.sleep(forTimeInterval: 0.25) }
        XCTAssertTrue(kit.primaryAddress.isEmpty, "an empty seed opened a wallet")
        let stopped = expectation(description: "stop")
        Task {
            await kit.stopAsync()
            stopped.fulfill()
        }
        wait(for: [stopped], timeout: 60)
    }

    private func sendFailure(_ work: () throws -> Void) -> String? {
        do {
            try work()
            return nil
        } catch MoneroCoreError.transactionSendFailed(let message) {
            return message
        } catch {
            return "other error: \(error)"
        }
    }
}

extension BurnAddressTests {
    static let paymentId: [UInt8] = [1, 2, 3, 4, 5, 6, 7, 8]

    /// The 8 points of order 1, 2, 4 or 8 (each checked by 8P = O on the
    /// curve, in Python, when this list was written).
    static let smallOrderPoints: [[UInt8]] = [
        "0000000000000000000000000000000000000000000000000000000000000000",
        "0000000000000000000000000000000000000000000000000000000000000080",
        "0100000000000000000000000000000000000000000000000000000000000000",
        "26e8958fc2b227b045c3f489f2ef98f0d5dfac05d3c63339b13802886d53fc05",
        "26e8958fc2b227b045c3f489f2ef98f0d5dfac05d3c63339b13802886d53fc85",
        "c7176a703d4dd84fba3c0b760d10670f2a2053fa2c39ccc64ec7fd7792ac037a",
        "c7176a703d4dd84fba3c0b760d10670f2a2053fa2c39ccc64ec7fd7792ac03fa",
        "ecffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff7f",
    ].map { hex in stride(from: 0, to: hex.count, by: 2).map { UInt8(hex.dropFirst($0).prefix(2), radix: 16)! } }

    /// A real wallet's keys (a new wallet2 wallet, never funded).
    static func realKeys() throws -> (address: String, spend: [UInt8], view: [UInt8]) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("burn-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let manager = MONERO_WalletManagerFactory_getWalletManager()
        let wallet = try XCTUnwrap(MONERO_WalletManager_createWallet(manager, directory.appendingPathComponent("w").path, "pw", "English", 0))
        let address = stringFromCString(MONERO_Wallet_address(wallet, 0, 0)) ?? ""
        _ = MONERO_WalletManager_closeWallet(manager, wallet, false)
        let bytes = try XCTUnwrap(TestAddress.decode(address))
        return (address, Array(bytes[1 ..< 33]), Array(bytes[33 ..< 65]))
    }

    // MARK: - Regtest

    /// On the local regtest chain (no real funds), with a funded wallet:
    /// the kit refuses each burn address and an amount of 0 before wallet2
    /// builds anything, and the balance stays whole. Then wallet2 itself,
    /// on the same funded wallet file, refuses each burn address
    /// ("Invalid destination address"). Nothing is committed.
    func testFundedWalletNeverBuildsATransactionToABurnAddress() throws {
        let regtest = try BurnRegtest.require()
        let walletId = "burn-regtest-\(UUID().uuidString)"
        let password = String(repeating: "5d", count: 32)
        defer {
            if let url = try? FileHandler.directoryURL(for: "MoneroKit/\(walletId)") { try? FileManager.default.removeItem(at: url) }
        }
        let seed = try Self.randomLegacySeed()
        let kit = try Kit(wallet: .legacy(seed: seed, passphrase: ""), account: 0, restoreHeight: try regtest.height(),
                          walletId: walletId, walletPassword: password,
                          node: Node(url: URL(string: BurnRegtest.walletNode)!, isTrusted: false),
                          networkType: .mainnet, reachabilityManager: ReachabilityManager(), logger: nil)
        kit.start()
        let address = try Self.waitFor("primary address", timeout: 60) { kit.primaryAddress.isEmpty ? nil : kit.primaryAddress }
        let funded: Int64 = 2_000_000_000_000
        try regtest.transfer(to: address, amount: UInt64(funded))
        try regtest.mine(blocks: 11)
        _ = try Self.waitFor("synced with unlocked funds", timeout: 240) {
            kit.walletState == .synced && kit.balanceInfo.unlocked >= funded ? true : nil
        }

        let burns: [(String, String)] = [
            ("zero keys", NullKeyAddress.mainnet),
            ("abbey", Self.abbeyAddress),
            ("integrated zero keys", TestAddress.encode(tag: 0x13, spend: Self.zeroKey, view: Self.zeroKey, paymentId: Self.paymentId)),
            ("subaddress zero keys", TestAddress.encode(tag: 0x2a, spend: Self.zeroKey, view: Self.zeroKey)),
            ("order-8 spend key", TestAddress.encode(tag: 0x12, spend: Self.smallOrderPoints[3], view: Array(TestAddress.decode(address)![33 ..< 65]))),
        ]
        for (name, burn) in burns {
            XCTAssertEqual(sendFailure { _ = try kit.prepareSend(to: burn, amount: .value(1_000_000_000), memo: nil) }, "Invalid address", name)
            XCTAssertEqual(sendFailure { _ = try kit.prepareSend(to: burn, amount: .all, memo: nil) }, "Invalid address", name)
            XCTAssertEqual(sendFailure { _ = try kit.send(to: burn, amount: .all, memo: nil) }, "Invalid address", name)
        }
        XCTAssertEqual(sendFailure { _ = try kit.prepareSend(to: regtest.faucetAddress, amount: .value(0), memo: nil) }, "Invalid amount")
        XCTAssertEqual(sendFailure { _ = try kit.send(to: regtest.faucetAddress, amount: .value(0), memo: nil) }, "Invalid amount")
        // Control: a real recipient builds (never committed).
        let control = try kit.prepareSend(to: regtest.faucetAddress, amount: .value(1_000_000_000), memo: nil)
        XCTAssertEqual(control.amount, 1_000_000_000)
        XCTAssertEqual(kit.balanceInfo.unlocked, funded, "a refused send moved funds")

        let stopped = expectation(description: "stop")
        Task {
            await kit.stopAsync()
            stopped.fulfill()
        }
        wait(for: [stopped], timeout: 240)

        // wallet2 on its own, on the same funded wallet.
        let path = try FileHandler.directoryURL(for: "MoneroKit/\(walletId)/network_0/monero_core").appendingPathComponent("wallet").path
        let manager = MONERO_WalletManagerFactory_getWalletManager()
        let wallet = try XCTUnwrap(MONERO_WalletManager_openWallet(manager, path, password, 0))
        defer { _ = MONERO_WalletManager_closeWallet(manager, wallet, false) }
        XCTAssertEqual(MONERO_Wallet_status(wallet), 0, stringFromCString(MONERO_Wallet_errorString(wallet)) ?? "")
        XCTAssertTrue(MONERO_Wallet_init(wallet, BurnRegtest.walletNode, 0, "", "", false, false, ""))
        XCTAssertGreaterThanOrEqual(MONERO_Wallet_unlockedBalance(wallet, 0), UInt64(funded), "the raw wallet lost its balance")
        for (name, burn) in burns {
            let pending = MONERO_Wallet_createTransaction(wallet, burn, "", 1_000_000_000, 0, 0, 0, "", "")
            let status = pending.map { MONERO_PendingTransaction_status($0) } ?? -1
            let error = pending.flatMap { stringFromCString(MONERO_PendingTransaction_errorString($0)) } ?? ""
            print("[BurnAddressTests] funded wallet2 createTransaction \(name): status=\(status) error='\(error)'")
            XCTAssertNotEqual(status, 0, "wallet2 built a transaction to \(name)")
            XCTAssertEqual(error, "Invalid destination address", name)
        }
    }

    static func randomLegacySeed() throws -> [String] {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("seed-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let manager = MONERO_WalletManagerFactory_getWalletManager()
        let wallet = try XCTUnwrap(MONERO_WalletManager_createWallet(manager, directory.appendingPathComponent("w").path, "pw", "English", 0))
        let seed = stringFromCString(MONERO_Wallet_seed(wallet, "")) ?? ""
        _ = MONERO_WalletManager_closeWallet(manager, wallet, false)
        return seed.split(separator: " ").map(String.init)
    }

    static func waitFor<T>(_ what: String, timeout: TimeInterval, _ probe: () throws -> T?) throws -> T {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let value = try probe() { return value }
            Thread.sleep(forTimeInterval: 0.25)
        }
        throw NSError(domain: "BurnAddressTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "timed out: \(what)"])
    }
}

/// Monero base58 and Keccak-256 for building test addresses from bytes.
enum TestAddress {
    private static let alphabet = Array("123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz")
    private static let encodedSizes = [0, 2, 3, 5, 6, 7, 9, 10, 11]

    static func encode(tag: UInt8, spend: [UInt8], view: [UInt8], paymentId: [UInt8]? = nil) -> String {
        var payload = [tag] + spend + view + (paymentId ?? [])
        payload += Keccak256.hash(payload).prefix(4)
        return base58(payload)
    }

    static func base58(_ bytes: [UInt8]) -> String {
        var out = ""
        var index = 0
        while index < bytes.count {
            let block = Array(bytes[index ..< min(index + 8, bytes.count)])
            var num: UInt64 = 0
            for b in block { num = num << 8 | UInt64(b) }
            var chars = [Character](repeating: alphabet[0], count: encodedSizes[block.count])
            var i = chars.count - 1
            while num > 0 {
                chars[i] = alphabet[Int(num % 58)]
                num /= 58
                i -= 1
            }
            out += String(chars)
            index += 8
        }
        return out
    }

    static func decode(_ s: String) -> [UInt8]? {
        let chars = Array(s)
        var out: [UInt8] = []
        var index = 0
        while index < chars.count {
            let block = chars[index ..< min(index + 11, chars.count)]
            guard let size = encodedSizes.firstIndex(of: block.count) else { return nil }
            var num: UInt64 = 0
            for c in block {
                guard let digit = alphabet.firstIndex(of: c) else { return nil }
                num = num &* 58 &+ UInt64(digit)
            }
            out += (0 ..< size).reversed().map { UInt8(truncatingIfNeeded: num >> (8 * $0)) }
            index += 11
        }
        return out
    }
}

/// Keccak-256 with the original padding (Monero's cn_fast_hash).
enum Keccak256 {
    private static let rc: [UInt64] = [
        0x0000000000000001, 0x0000000000008082, 0x800000000000808A, 0x8000000080008000,
        0x000000000000808B, 0x0000000080000001, 0x8000000080008081, 0x8000000000008009,
        0x000000000000008A, 0x0000000000000088, 0x0000000080008009, 0x000000008000000A,
        0x000000008000808B, 0x800000000000008B, 0x8000000000008089, 0x8000000000008003,
        0x8000000000008002, 0x8000000000000080, 0x000000000000800A, 0x800000008000000A,
        0x8000000080008081, 0x8000000000008080, 0x0000000080000001, 0x8000000080008008,
    ]
    private static let rotation: [UInt64] = [
        0, 1, 62, 28, 27,
        36, 44, 6, 55, 20,
        3, 10, 43, 25, 39,
        41, 45, 15, 21, 8,
        18, 2, 61, 56, 14,
    ]

    static func hash(_ message: [UInt8]) -> [UInt8] {
        let rate = 136
        var padded = message
        padded.append(0x01)
        while padded.count % rate != 0 { padded.append(0) }
        padded[padded.count - 1] |= 0x80
        var state = [UInt64](repeating: 0, count: 25)
        for blockStart in stride(from: 0, to: padded.count, by: rate) {
            for lane in 0 ..< rate / 8 {
                var value: UInt64 = 0
                for b in 0 ..< 8 { value |= UInt64(padded[blockStart + lane * 8 + b]) << (8 * UInt64(b)) }
                state[lane] ^= value
            }
            permute(&state)
        }
        var out: [UInt8] = []
        for lane in 0 ..< 4 {
            for b in 0 ..< 8 { out.append(UInt8(truncatingIfNeeded: state[lane] >> (8 * UInt64(b)))) }
        }
        return out
    }

    private static func rotl(_ x: UInt64, _ n: UInt64) -> UInt64 {
        n == 0 ? x : (x << n) | (x >> (64 - n))
    }

    private static func permute(_ a: inout [UInt64]) {
        for round in 0 ..< 24 {
            var c = [UInt64](repeating: 0, count: 5)
            for x in 0 ..< 5 { c[x] = a[x] ^ a[x + 5] ^ a[x + 10] ^ a[x + 15] ^ a[x + 20] }
            for x in 0 ..< 5 {
                let d = c[(x + 4) % 5] ^ rotl(c[(x + 1) % 5], 1)
                for y in 0 ..< 5 { a[x + 5 * y] ^= d }
            }
            var b = [UInt64](repeating: 0, count: 25)
            for x in 0 ..< 5 {
                for y in 0 ..< 5 {
                    b[y + 5 * ((2 * x + 3 * y) % 5)] = rotl(a[x + 5 * y], rotation[x + 5 * y])
                }
            }
            for x in 0 ..< 5 {
                for y in 0 ..< 5 {
                    a[x + 5 * y] = b[x + 5 * y] ^ (~b[(x + 1) % 5 + 5 * y] & b[(x + 2) % 5 + 5 * y])
                }
            }
            a[0] ^= rc[round]
        }
    }
}

/// The local regtest chain of `mo regtest`. No real funds.
private struct BurnRegtest {
    static let walletNode = "http://localhost:18095"
    let daemon = URL(string: "http://localhost:18081")!
    let faucet = URL(string: "http://localhost:18083")!
    let faucetAddress: String

    static func require() throws -> BurnRegtest {
        guard let info = try? call(URL(string: "http://localhost:18081/get_info")!, [:], timeout: 3),
              info["status"] as? String == "OK" else { throw XCTSkip("regtest daemon is not running (mo regtest start)") }
        guard let proxy = try? call(URL(string: "\(walletNode)/get_info")!, [:], timeout: 3),
              proxy["status"] as? String == "OK" else { throw XCTSkip("regtest proxy on 18095 is not running (mo regtest start)") }
        guard let result = try? rpc(URL(string: "http://localhost:18083")!, "get_address", [:]),
              let address = result["address"] as? String else { throw XCTSkip("regtest faucet is not running (mo regtest start)") }
        return BurnRegtest(faucetAddress: address)
    }

    func height() throws -> UInt64 {
        let info = try Self.call(daemon.appendingPathComponent("get_info"), [:], timeout: 10)
        return try XCTUnwrap((info["height"] as? NSNumber)?.uint64Value)
    }

    func transfer(to address: String, amount: UInt64) throws {
        _ = try Self.rpc(faucet, "transfer", ["destinations": [["address": address, "amount": amount]], "priority": 0])
    }

    func mine(blocks: Int) throws {
        _ = try Self.rpc(daemon, "generateblocks", ["amount_of_blocks": blocks, "wallet_address": faucetAddress])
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
        var result: Result<Data, Error>?
        let done = DispatchSemaphore(value: 0)
        URLSession.shared.dataTask(with: request) { data, _, error in
            result = error.map { .failure($0) } ?? .success(data ?? Data())
            done.signal()
        }.resume()
        done.wait()
        let data = try XCTUnwrap(result).get()
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }
}
