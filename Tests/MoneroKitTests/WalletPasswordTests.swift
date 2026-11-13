import CMonero
import HsToolKit
import XCTest
@testable import MoneroKit

/// The `.keys` password of a wallet2 file (docs/wallet-keys-password.md in
/// the app): older builds used the wallet id, which is the folder name and
/// sits in the app's UserDefaults, so the spend key was readable from the
/// app container. Now the caller passes a separate secret, and a file from
/// an older build is re-keyed to it on open.
///
/// Every wallet here is a real wallet2 file with no daemon (the node URL
/// points at a closed local port), except the tx-key test, which needs the
/// local regtest chain (`mo regtest`) and skips without it.
final class WalletPasswordTests: XCTestCase {

    private var tempDir: URL!
    private let secret = String(repeating: "a1", count: 32)
    private let legacyId = "0123456789abcdef0123456789abcdef"

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("WalletPasswordTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempDir {
            chmodTree(tempDir, 0o755)
            try? FileManager.default.removeItem(at: tempDir)
        }
    }

    // MARK: - Helpers

    private static let offlineNode = Node(url: URL(string: "http://localhost:1")!, isTrusted: false)

    private func bip39(_ passphrase: String) -> MoneroWallet {
        .bip39(seed: Array(repeating: "abandon", count: 23) + ["art"], passphrase: passphrase)
    }

    private func walletPath(_ name: String) throws -> String {
        let dir = tempDir.appendingPathComponent(name).appendingPathComponent("monero_core")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("wallet").path
    }

    private func core(_ wallet: MoneroWallet, path: String, password: String, legacy: String? = nil, node: Node = offlineNode) -> MoneroCore {
        MoneroCore(
            wallet: wallet,
            account: 0,
            walletPath: path,
            walletPassword: password,
            legacyWalletPassword: legacy,
            node: node,
            restoreHeight: 0,
            networkType: .mainnet,
            reachabilityManager: ReachabilityManager(),
            logger: nil,
            moneroCoreLogLevel: nil
        )
    }

    /// Opens the wallet the way `Kit` does and returns its primary address,
    /// or nil when it did not open. Closes it again (with a store).
    private func openAndClose(_ wallet: MoneroWallet, path: String, password: String, legacy: String? = nil) -> String? {
        let core = core(wallet, path: path, password: password, legacy: legacy)
        core.prepare()
        defer { core.stop() }
        guard core.getWalletPointer() != nil else { return nil }
        return core.address(index: 0)
    }

    /// What an older build left on disk: the file encrypted with `legacy`.
    private func makeLegacyWallet(_ wallet: MoneroWallet, path: String, legacy: String) throws -> String {
        let address = try XCTUnwrap(openAndClose(wallet, path: path, password: legacy), "legacy wallet did not open")
        XCTAssertTrue(opens(path, legacy))
        return address
    }

    private func opens(_ path: String, _ password: String) -> Bool {
        MONERO_WalletManager_verifyWalletPassword(MONERO_WalletManagerFactory_getWalletManager(), path + ".keys", password, true, 1)
    }

    private func movedAside(_ path: String) -> [String] {
        let parent = URL(fileURLWithPath: path).deletingLastPathComponent().deletingLastPathComponent()
        return ((try? FileManager.default.contentsOfDirectory(atPath: parent.path)) ?? []).filter { $0.contains("unreadable") }
    }

    /// Makes every folder under `url` writable again, so a failed test that
    /// left one read-only still cleans up.
    private func chmodTree(_ url: URL, _ mode: mode_t) {
        chmod(url.path, mode)
        let items = FileManager.default.enumerator(atPath: url.path)?.compactMap { $0 as? String } ?? []
        for item in items {
            var isDir: ObjCBool = false
            let path = url.appendingPathComponent(item).path
            if FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue {
                chmod(path, mode)
            }
        }
    }

    // MARK: - New wallets

    func testFreshWalletUsesTheGivenPassword() throws {
        let path = try walletPath("fresh")
        XCTAssertNotNil(openAndClose(bip39(""), path: path, password: secret, legacy: legacyId))

        XCTAssertTrue(opens(path, secret), "a new wallet is not encrypted with the given password")
        XCTAssertFalse(opens(path, legacyId), "a new wallet opens with the wallet id")
    }

    // MARK: - Migration

    func testLegacyWalletMigratesAndStillOpensAtTheNextLaunch() throws {
        let path = try walletPath("legacy")
        let address = try makeLegacyWallet(bip39(""), path: path, legacy: legacyId)

        // First launch of the new build: opens with the legacy password, re-keys.
        XCTAssertEqual(openAndClose(bip39(""), path: path, password: secret, legacy: legacyId), address)
        XCTAssertTrue(opens(path, secret), "the file was not re-keyed")
        XCTAssertFalse(opens(path, legacyId), "the wallet id still opens the file")

        // Second launch: opens with the secret.
        XCTAssertEqual(openAndClose(bip39(""), path: path, password: secret, legacy: legacyId), address)
        // The legacy password is not needed any more.
        XCTAssertEqual(openAndClose(bip39(""), path: path, password: secret), address)
        XCTAssertTrue(opens(path, secret))
        XCTAssertEqual(movedAside(path), [], "a readable wallet was moved aside")
    }

    func testFailedRekeyLeavesTheLegacyWalletOpenable() throws {
        let path = try walletPath("readonly")
        let address = try makeLegacyWallet(bip39(""), path: path, legacy: legacyId)
        let keysBefore = try Data(contentsOf: URL(fileURLWithPath: path + ".keys"))

        // wallet2 writes `wallet.keys.new` next to the file: a read-only
        // folder makes the re-key fail, as a full disk would.
        let walletDir = URL(fileURLWithPath: path).deletingLastPathComponent()
        chmod(walletDir.path, 0o555)
        XCTAssertEqual(openAndClose(bip39(""), path: path, password: secret, legacy: legacyId), address,
                       "a failed re-key must not stop the wallet from opening")
        chmod(walletDir.path, 0o755)

        XCTAssertTrue(opens(path, legacyId), "the legacy password no longer opens the file")
        XCTAssertFalse(opens(path, secret))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path + ".keys")), keysBefore, "the keys file changed")
        XCTAssertTrue(FileManager.default.fileExists(atPath: path), "the cache file is gone")
        XCTAssertEqual(movedAside(path), [])

        // The next launch tries again and succeeds.
        XCTAssertEqual(openAndClose(bip39(""), path: path, password: secret, legacy: legacyId), address)
        XCTAssertTrue(opens(path, secret))
        XCTAssertFalse(opens(path, legacyId))
    }

    func testEachWalletOfAMultiWalletInstallMigratesOnItsOwn() throws {
        let wallets = (0..<3).map { i in
            (wallet: bip39("wallet-\(i)"),
             legacy: String(format: "%032x", 0xabc0 + i),
             secret: String(repeating: String(format: "%02x", 0x10 + i), count: 32),
             name: "w\(i)")
        }
        var addresses: [String] = []
        var paths: [String] = []
        for w in wallets {
            let path = try walletPath(w.name)
            paths.append(path)
            addresses.append(try makeLegacyWallet(w.wallet, path: path, legacy: w.legacy))
        }
        XCTAssertEqual(Set(addresses).count, 3, "the three test wallets must differ")

        // The second wallet cannot be re-keyed at this launch; the others can.
        let lockedDir = URL(fileURLWithPath: paths[1]).deletingLastPathComponent()
        chmod(lockedDir.path, 0o555)
        for (i, w) in wallets.enumerated() {
            XCTAssertEqual(openAndClose(w.wallet, path: paths[i], password: w.secret, legacy: w.legacy), addresses[i])
        }
        chmod(lockedDir.path, 0o755)

        XCTAssertTrue(opens(paths[0], wallets[0].secret))
        XCTAssertTrue(opens(paths[1], wallets[1].legacy), "the failed wallet must keep its legacy password")
        XCTAssertFalse(opens(paths[1], wallets[1].secret))
        XCTAssertTrue(opens(paths[2], wallets[2].secret))
        // No wallet takes another wallet's password.
        for (i, path) in paths.enumerated() {
            for (j, w) in wallets.enumerated() where j != i {
                XCTAssertFalse(opens(path, w.secret), "wallet \(i) opens with the secret of wallet \(j)")
            }
        }

        // Next launch: the second one migrates, the others open with their secrets.
        for (i, w) in wallets.enumerated() {
            XCTAssertEqual(openAndClose(w.wallet, path: paths[i], password: w.secret, legacy: w.legacy), addresses[i])
            XCTAssertTrue(opens(paths[i], w.secret))
            XCTAssertFalse(opens(paths[i], w.legacy))
        }
    }

    func testViewOnlyWalletMigrates() throws {
        let path = try walletPath("view-only")
        // The view-only form of the bip39 test wallet.
        let full = try makeLegacyWallet(bip39(""), path: try walletPath("full"), legacy: legacyId)
        let fullCore = core(bip39(""), path: try walletPath("full"), password: legacyId)
        fullCore.prepare()
        let viewKey = try XCTUnwrap(fullCore.secretViewKey)
        fullCore.stop()

        let watch = MoneroWallet.watch(address: full, viewKey: viewKey)
        XCTAssertEqual(try makeLegacyWallet(watch, path: path, legacy: legacyId), full)
        XCTAssertEqual(openAndClose(watch, path: path, password: secret, legacy: legacyId), full)
        XCTAssertTrue(opens(path, secret))
        XCTAssertFalse(opens(path, legacyId))
    }

    /// A file that no password opens (a lost secret, or a corrupt file) is
    /// re-created from the credentials as before, but the old files are
    /// moved aside, not deleted: their cache holds the per-tx keys.
    func testUnreadableWalletIsMovedAsideNotDeleted() throws {
        let path = try walletPath("lost")
        let address = try makeLegacyWallet(bip39(""), path: path, legacy: "some-other-password-0123456789abcdef")
        let cacheBefore = try Data(contentsOf: URL(fileURLWithPath: path))

        XCTAssertEqual(openAndClose(bip39(""), path: path, password: secret, legacy: legacyId), address)
        XCTAssertTrue(opens(path, secret), "the re-created wallet does not use the secret")

        let aside = movedAside(path)
        XCTAssertEqual(aside.count, 1)
        let parent = URL(fileURLWithPath: path).deletingLastPathComponent().deletingLastPathComponent()
        let oldCache = parent.appendingPathComponent(aside[0]).appendingPathComponent("wallet")
        XCTAssertEqual(try Data(contentsOf: oldCache), cacheBefore, "the old cache was not kept as it was")
    }

    // MARK: - Kit

    func testKitRefusesAWeakPassword() throws {
        let id = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        defer { try? FileHandler.remove(for: "MoneroKit/\(id)") }
        for password in [id, "", "short-password"] {
            XCTAssertThrowsError(try Kit(wallet: bip39(""), account: 0, walletId: id, walletPassword: password,
                                         node: Self.offlineNode, reachabilityManager: ReachabilityManager(), logger: nil)) { error in
                guard case MoneroKitError.weakWalletPassword = error else {
                    return XCTFail("unexpected error \(error)")
                }
            }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: try FileHandler.directoryURL(for: "MoneroKit").appendingPathComponent(id).path),
                       "a refused Kit created files")
    }

    /// The Kit passes the wallet id as the legacy password: a file an older
    /// build left in the Kit's folder opens and is re-keyed.
    func testKitMigratesAFileAnOlderBuildLeft() async throws {
        let id = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let base = "MoneroKit/\(id)/network_\(NetworkType.mainnet.rawValue)"
        defer { try? FileHandler.remove(for: "MoneroKit/\(id)") }

        // An older build's files: its database (with heights) and its wallet.
        do {
            let storage = GrdbStorage(databaseFilePath: try FileHandler.directoryURL(for: base).appendingPathComponent("storage").path)
            storage.update(blockHeights: BlockHeights(daemonHeight: 1, walletHeight: 1))
        }
        let path = try FileHandler.directoryURL(for: "\(base)/monero_core").appendingPathComponent("wallet").path
        let address = try makeLegacyWallet(bip39(""), path: path, legacy: id)

        let kit = try Kit(wallet: bip39(""), account: 0, walletId: id, walletPassword: secret,
                          node: Self.offlineNode, reachabilityManager: ReachabilityManager(), logger: nil)
        await kit.prepareOnly()
        XCTAssertEqual(kit.runtimePrimaryAddress, address)
        await kit.stopAsync()

        XCTAssertTrue(opens(path, secret), "the Kit did not re-key the file")
        XCTAssertFalse(opens(path, id), "the wallet id still opens the file")
    }

    // MARK: - Re-key at launch (no Kit)

    private func newWalletId() -> String {
        UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    }

    /// The path a Kit with `walletId` opens, next to the database a wallet
    /// that ran once has. (A Kit with no database removes the wallet files.)
    private func kitWalletPath(_ id: String) throws -> String {
        let base = "MoneroKit/\(id)/network_\(NetworkType.mainnet.rawValue)"
        let storage = GrdbStorage(databaseFilePath: try FileHandler.directoryURL(for: base).appendingPathComponent("storage").path)
        storage.update(blockHeights: BlockHeights(daemonHeight: 1, walletHeight: 1))
        return try FileHandler.directoryURL(for: "\(base)/monero_core").appendingPathComponent("wallet").path
    }

    private func makeKit(_ wallet: MoneroWallet, id: String, allowLegacy: Bool = true, expected: String? = nil) throws -> Kit {
        try Kit(wallet: wallet, account: 0, walletId: id, walletPassword: secret, allowLegacyPassword: allowLegacy,
                expectedPrimaryAddress: expected, node: Self.offlineNode, reachabilityManager: ReachabilityManager(), logger: nil)
    }

    private func backupPath(_ path: String) -> String {
        URL(fileURLWithPath: path).deletingLastPathComponent().appendingPathComponent(WalletFileRekey.backupFolderName).path
    }

    private func fileBytes(_ path: String) throws -> [Data] {
        [try Data(contentsOf: URL(fileURLWithPath: path + ".keys")), try Data(contentsOf: URL(fileURLWithPath: path))]
    }

    /// True when the keys file and the cache both open with `password`.
    private func fullyOpens(_ path: String, _ password: String) -> Bool {
        let manager = MONERO_WalletManagerFactory_getWalletManager()
        guard let ptr = MONERO_WalletManager_openWallet(manager, path, password, NetworkType.mainnet.rawValue) else { return false }
        defer { MONERO_WalletManager_closeWallet(manager, ptr, false) }
        return MONERO_Wallet_status(ptr) == 0
    }

    /// wallet2's change_password on the files at `path`, as the re-key runs it.
    private func changePassword(_ path: String, from old: String, to new: String) {
        let manager = MONERO_WalletManagerFactory_getWalletManager()
        guard let ptr = MONERO_WalletManager_openWallet(manager, path, old, NetworkType.mainnet.rawValue) else { return XCTFail("no wallet") }
        XCTAssertEqual(MONERO_Wallet_status(ptr), 0)
        XCTAssertTrue(MONERO_Wallet_setPassword(ptr, new))
        MONERO_WalletManager_closeWallet(manager, ptr, false)
    }

    /// A wallet the user never opens: the launch pass re-keys it with no Kit.
    func testRekeyWalletFileReKeysAWalletThatWasNotOpened() async throws {
        let id = newWalletId()
        defer { try? FileHandler.remove(for: "MoneroKit/\(id)") }
        let path = try kitWalletPath(id)
        let address = try makeLegacyWallet(bip39(""), path: path, legacy: id)

        XCTAssertEqual(try Kit.rekeyWalletFile(walletId: id, walletPassword: secret), .rekeyed(primaryAddress: address))
        XCTAssertTrue(opens(path, secret), "the file was not re-keyed")
        XCTAssertFalse(opens(path, id), "the wallet id still opens the file")
        XCTAssertTrue(fullyOpens(path, secret), "the cache does not open with the new password")
        XCTAssertFalse(FileManager.default.fileExists(atPath: backupPath(path)), "the backup is still there")

        // The second run writes nothing.
        let before = try fileBytes(path)
        XCTAssertEqual(try Kit.rekeyWalletFile(walletId: id, walletPassword: secret), .alreadyRekeyed(primaryAddress: address))
        XCTAssertEqual(try fileBytes(path), before, "the second run changed the files")

        // The wallet opens with the new password only, as it was.
        let kit = try makeKit(bip39(""), id: id, allowLegacy: false, expected: address)
        await kit.prepareOnly()
        XCTAssertEqual(kit.runtimePrimaryAddress, address)
        XCTAssertTrue(kit.walletFileUsesWalletPassword)
        await kit.stopAsync()
        XCTAssertEqual(movedAside(path), [], "the re-keyed wallet was made again")
    }

    func testRekeyWalletFileWithNoWalletFileWritesNothing() throws {
        let id = newWalletId()
        defer { try? FileHandler.remove(for: "MoneroKit/\(id)") }
        XCTAssertEqual(try Kit.rekeyWalletFile(walletId: id, walletPassword: secret), .noWalletFile)
        XCTAssertFalse(FileManager.default.fileExists(atPath: try FileHandler._url(for: "MoneroKit/\(id)").path), "a folder was made")
        XCTAssertThrowsError(try Kit.rekeyWalletFile(walletId: id, walletPassword: id), "the wallet id was taken as the password")
    }

    // MARK: - A file that cannot be read

    /// A `.keys` file removed while a Kit opens it (Reset Sync Data, the
    /// launch cache sweep) makes wallet2 throw file_read_error. The C shim
    /// aborted the app on it. Now the check gives a third answer.
    func testPasswordCheckOfAGoneFileGivesNoAnswerAndNoAbort() {
        let manager = MONERO_WalletManagerFactory_getWalletManager()
        let gone = tempDir.appendingPathComponent("gone/wallet.keys").path
        XCTAssertEqual(MONERO_WalletManager_checkWalletPassword(manager, gone, secret, true, 1), -1)
        XCTAssertEqual(MONERO_WalletManager_queryWalletDevice(manager, gone, secret, 1), -1)
        XCTAssertEqual(WalletFileRekey.checkPassword(secret, keysPath: gone, walletManager: manager!), .unreadable)

        // A corrupt file that this process reads is no read error: no
        // password opens it, and the open makes the wallet again as before.
        let corrupt = tempDir.appendingPathComponent("corrupt.keys")
        try? Data("not a keys file".utf8).write(to: corrupt)
        XCTAssertEqual(MONERO_WalletManager_checkWalletPassword(manager, corrupt.path, secret, true, 1), -1)
        XCTAssertEqual(WalletFileRekey.checkPassword(secret, keysPath: corrupt.path, walletManager: manager!), .doesNotOpen)
    }

    /// A file that cannot be read is no wrong password: the open stops with
    /// an error and moves, re-keys and re-makes nothing (a re-make loses
    /// the tx keys and notes). A later open uses the file as it was.
    func testUnreadableWalletFileStopsTheOpenAndTouchesNoFile() throws {
        for legacy in [nil, legacyId] as [String?] {
            let path = try walletPath(legacy == nil ? "unreadable-rekeyed" : "unreadable-legacy")
            let address: String
            if let legacy {
                address = try makeLegacyWallet(bip39(""), path: path, legacy: legacy)
            } else {
                address = try XCTUnwrap(openAndClose(bip39(""), path: path, password: secret))
            }
            let before = try fileBytes(path)
            XCTAssertEqual(chmod(path + ".keys", 0), 0)
            defer { chmod(path + ".keys", 0o644) }

            XCTAssertEqual(WalletFileRekey.checkPassword(secret, keysPath: path + ".keys", walletManager: MONERO_WalletManagerFactory_getWalletManager()!), .unreadable)
            XCTAssertNil(openAndClose(bip39(""), path: path, password: secret, legacy: legacy), "a wallet opened from a file that cannot be read")

            XCTAssertEqual(chmod(path + ".keys", 0o644), 0)
            XCTAssertEqual(try fileBytes(path), before, "a file was written")
            XCTAssertEqual(movedAside(path), [], "the file was moved aside")
            XCTAssertFalse(FileManager.default.fileExists(atPath: backupPath(path)))
            XCTAssertEqual(openAndClose(bip39(""), path: path, password: secret, legacy: legacy), address)
            XCTAssertEqual(movedAside(path), [])
        }
    }

    /// A re-key that a crash stopped left a backup. Live files that cannot
    /// be read give no answer: the backup and the files stay for the next open.
    func testUnreadableLiveFilesKeepTheRekeyBackup() throws {
        let path = try walletPath("unreadable-backup")
        let address = try makeLegacyWallet(bip39(""), path: path, legacy: legacyId)
        XCTAssertTrue(WalletFileRekey.makeBackup(.init(walletPath: path)))
        let before = try fileBytes(path)
        XCTAssertEqual(chmod(path + ".keys", 0), 0)
        defer { chmod(path + ".keys", 0o644) }

        XCTAssertNil(openAndClose(bip39(""), path: path, password: secret, legacy: legacyId))
        XCTAssertTrue(FileManager.default.fileExists(atPath: backupPath(path)), "the backup went")

        XCTAssertEqual(chmod(path + ".keys", 0o644), 0)
        XCTAssertEqual(try fileBytes(path), before, "a file was written")
        XCTAssertEqual(openAndClose(bip39(""), path: path, password: secret, legacy: legacyId), address)
        XCTAssertTrue(opens(path, secret))
        XCTAssertEqual(movedAside(path), [], "the wallet was made again")
    }

    /// wallet2 runs one wallet at a time: no re-key while a Kit has one open.
    func testRekeyWalletFileWaitsWhileAKitHasAWalletOpen() async throws {
        let openId = newWalletId(), otherId = newWalletId()
        defer {
            try? FileHandler.remove(for: "MoneroKit/\(openId)")
            try? FileHandler.remove(for: "MoneroKit/\(otherId)")
        }
        let otherPath = try kitWalletPath(otherId)
        let address = try makeLegacyWallet(bip39("other"), path: otherPath, legacy: otherId)

        let kit = try makeKit(bip39(""), id: openId)
        await kit.prepareOnly()
        XCTAssertEqual(try Kit.rekeyWalletFile(walletId: otherId, walletPassword: secret), .busy)
        XCTAssertTrue(opens(otherPath, otherId), "a busy run wrote the file")
        await kit.stopAsync()

        XCTAssertEqual(try Kit.rekeyWalletFile(walletId: otherId, walletPassword: secret), .rekeyed(primaryAddress: address))
    }

    // MARK: - Crash during a re-key

    /// The backup is on disk and nothing else happened yet.
    func testCrashBeforeThePasswordChangeKeepsTheWalletOpenable() throws {
        let path = try walletPath("crash-before")
        let address = try makeLegacyWallet(bip39(""), path: path, legacy: legacyId)
        XCTAssertTrue(WalletFileRekey.makeBackup(.init(walletPath: path)))

        XCTAssertEqual(openAndClose(bip39(""), path: path, password: secret, legacy: legacyId), address)
        XCTAssertTrue(opens(path, secret))
        XCTAssertFalse(opens(path, legacyId))
        XCTAssertFalse(FileManager.default.fileExists(atPath: backupPath(path)))
        XCTAssertEqual(movedAside(path), [], "the wallet was made again")
    }

    /// wallet2 wrote the keys file under the new password, then the app
    /// died before it wrote the cache. Neither password opens that pair.
    func testCrashBetweenTheKeysAndTheCacheWriteKeepsTheWalletOpenable() throws {
        let path = try walletPath("crash-between")
        let address = try makeLegacyWallet(bip39(""), path: path, legacy: legacyId)
        let cacheBefore = try Data(contentsOf: URL(fileURLWithPath: path))

        // The keys file wallet2 writes first: re-key a copy and take its keys file.
        let copy = try walletPath("crash-between-copy")
        try FileManager.default.copyItem(atPath: path, toPath: copy)
        try FileManager.default.copyItem(atPath: path + ".keys", toPath: copy + ".keys")
        changePassword(copy, from: legacyId, to: secret)

        XCTAssertTrue(WalletFileRekey.makeBackup(.init(walletPath: path)))
        XCTAssertEqual(rename(copy + ".keys", path + ".keys"), 0)
        XCTAssertFalse(fullyOpens(path, secret), "the test does not make the half-written state")
        XCTAssertFalse(fullyOpens(path, legacyId), "the test does not make the half-written state")

        XCTAssertEqual(openAndClose(bip39(""), path: path, password: secret, legacy: legacyId), address)
        XCTAssertTrue(opens(path, secret))
        XCTAssertFalse(opens(path, legacyId))
        XCTAssertTrue(fullyOpens(path, secret))
        XCTAssertEqual(movedAside(path), [], "the wallet was made again: its tx keys would be gone")
        XCTAssertFalse(FileManager.default.fileExists(atPath: backupPath(path)))
        XCTAssertNotEqual(try Data(contentsOf: URL(fileURLWithPath: path)), cacheBefore, "the cache was not re-keyed")
    }

    /// wallet2 wrote both files, then the app died before the backup went.
    func testCrashAfterThePasswordChangeKeepsTheNewFiles() throws {
        let path = try walletPath("crash-after")
        let address = try makeLegacyWallet(bip39(""), path: path, legacy: legacyId)
        XCTAssertTrue(WalletFileRekey.makeBackup(.init(walletPath: path)))
        changePassword(path, from: legacyId, to: secret)

        // No legacy password: the files must open with the new one.
        XCTAssertEqual(openAndClose(bip39(""), path: path, password: secret), address)
        XCTAssertFalse(opens(path, legacyId), "the backup went back over the re-keyed files")
        XCTAssertFalse(FileManager.default.fileExists(atPath: backupPath(path)))
        XCTAssertEqual(movedAside(path), [])
    }

    /// A kill in the middle of the backup removal left one of its two
    /// copies, next to files that the legacy password still opens.
    func testHalfABackupDoesNotBlockTheRekey() throws {
        for (name, gone) in [("half-backup-no-cache", "wallet"), ("half-backup-no-keys", "wallet.keys")] {
            let path = try walletPath(name)
            let address = try makeLegacyWallet(bip39(""), path: path, legacy: legacyId)
            XCTAssertTrue(WalletFileRekey.makeBackup(.init(walletPath: path)))
            try FileManager.default.removeItem(atPath: backupPath(path) + "/" + gone)

            XCTAssertEqual(openAndClose(bip39(""), path: path, password: secret, legacy: legacyId), address, name)
            XCTAssertTrue(fullyOpens(path, secret), "\(name): the re-key did not run")
            XCTAssertFalse(opens(path, legacyId), name)
            XCTAssertFalse(FileManager.default.fileExists(atPath: backupPath(path)), "\(name): the half backup stays")
            XCTAssertEqual(movedAside(path), [], name)
        }
    }

    /// The removal leaves nothing, also over what an earlier kill left.
    func testTheBackupRemovalLeavesNoFolder() throws {
        let path = try walletPath("removal")
        _ = try makeLegacyWallet(bip39(""), path: path, legacy: legacyId)
        let files = WalletFileRekey.Files(walletPath: path)
        XCTAssertTrue(WalletFileRekey.makeBackup(files))
        try FileManager.default.createDirectory(at: files.stagedBackup, withIntermediateDirectories: false)
        try Data([1]).write(to: files.stagedBackup.appendingPathComponent("wallet"))

        WalletFileRekey.removeBackup(files)
        XCTAssertFalse(FileManager.default.fileExists(atPath: files.backup.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: files.stagedBackup.path))
    }

    private static let cacheNoteKey = "test.note"

    /// Opens the files at `path` in full and stores `note` in the cache.
    private func storeCacheNote(_ note: String, path: String, password: String) {
        let manager = MONERO_WalletManagerFactory_getWalletManager()
        guard let ptr = MONERO_WalletManager_openWallet(manager, path, password, NetworkType.mainnet.rawValue) else { return XCTFail("no wallet") }
        XCTAssertEqual(MONERO_Wallet_status(ptr), 0)
        XCTAssertTrue(MONERO_Wallet_setCacheAttribute(ptr, Self.cacheNoteKey, note))
        MONERO_WalletManager_closeWallet(manager, ptr, true)
    }

    private func cacheNote(path: String, password: String) -> String? {
        let manager = MONERO_WalletManagerFactory_getWalletManager()
        guard let ptr = MONERO_WalletManager_openWallet(manager, path, password, NetworkType.mainnet.rawValue) else { return nil }
        defer { MONERO_WalletManager_closeWallet(manager, ptr, false) }
        guard MONERO_Wallet_status(ptr) == 0 else { return nil }
        return MONERO_Wallet_getCacheAttribute(ptr, Self.cacheNoteKey).map { String(cString: $0) }
    }

    /// A backup outlived its re-key (the files did not go back, the disk
    /// was full) and the wallet ran on under the legacy password. The old
    /// copy must never go over the cache that the wallet stored since.
    func testABackupThatOutlivedItsRekeyNeverReplacesANewerCache() throws {
        let path = try walletPath("stale-backup")
        let address = try makeLegacyWallet(bip39(""), path: path, legacy: legacyId)
        XCTAssertTrue(WalletFileRekey.makeBackup(.init(walletPath: path)))
        storeCacheNote("stored after the backup", path: path, password: legacyId)

        XCTAssertEqual(openAndClose(bip39(""), path: path, password: secret, legacy: legacyId), address)
        XCTAssertEqual(cacheNote(path: path, password: secret), "stored after the backup", "the old cache went over the newer one")
        XCTAssertFalse(opens(path, legacyId))
        XCTAssertFalse(FileManager.default.fileExists(atPath: backupPath(path)))
        XCTAssertEqual(movedAside(path), [])
    }

    /// The files of `testCrashBetweenTheKeysAndTheCacheWriteKeepsTheWalletOpenable`:
    /// the keys file under the new password, the cache under the legacy one.
    private func cutOffBetweenTheKeysAndTheCache(_ name: String) throws -> String {
        let path = try walletPath(name)
        _ = try makeLegacyWallet(bip39(""), path: path, legacy: legacyId)
        let copy = try walletPath(name + "-copy")
        try FileManager.default.copyItem(atPath: path, toPath: copy)
        try FileManager.default.copyItem(atPath: path + ".keys", toPath: copy + ".keys")
        changePassword(copy, from: legacyId, to: secret)
        XCTAssertTrue(WalletFileRekey.makeBackup(.init(walletPath: path)))
        XCTAssertEqual(rename(copy + ".keys", path + ".keys"), 0)
        return path
    }

    /// The recovery as it runs for a device wallet. No test can make a
    /// device wallet's keys file, so the test says that the file is one.
    private func recoverAsADeviceWallet(_ path: String) throws {
        let manager = try XCTUnwrap(MONERO_WalletManagerFactory_getWalletManager())
        secret.withCString { password in
            legacyId.withCString { legacy in
                WalletFileRekey.recoverInterruptedRekey(files: .init(walletPath: path), password: password, legacyPassword: legacy, networkType: .mainnet, walletManager: manager, deviceWallet: true)
            }
        }
    }

    /// A device wallet's open talks to the device, so the recovery cannot
    /// open it. Its keys file under the new password does not say that
    /// wallet2 wrote the cache too.
    func testADeviceWalletCutOffBetweenTheKeysAndTheCacheGetsItsBackupBack() throws {
        let path = try cutOffBetweenTheKeysAndTheCache("device-cut-off")
        XCTAssertFalse(fullyOpens(path, secret), "the test does not make the half-written state")

        try recoverAsADeviceWallet(path)
        XCTAssertTrue(fullyOpens(path, legacyId), "the backup went and the cache no longer opens")
        XCTAssertFalse(FileManager.default.fileExists(atPath: backupPath(path)))
    }

    /// wallet2 wrote both files of a device wallet, then the app died
    /// before the backup went.
    func testADeviceWalletWhoseRekeyFinishedKeepsTheNewFiles() throws {
        let path = try walletPath("device-finished")
        _ = try makeLegacyWallet(bip39(""), path: path, legacy: legacyId)
        XCTAssertTrue(WalletFileRekey.makeBackup(.init(walletPath: path)))
        changePassword(path, from: legacyId, to: secret)

        try recoverAsADeviceWallet(path)
        XCTAssertTrue(fullyOpens(path, secret), "the backup went back over the re-keyed files")
        XCTAssertFalse(FileManager.default.fileExists(atPath: backupPath(path)))
    }

    // MARK: - Free space

    /// On a full disk the keys write can work and the cache write can
    /// fail. With too little free space the re-key does not start, and the
    /// next open with room runs it.
    func testNoRekeyStartsWithTooLittleFreeSpace() throws {
        let path = try walletPath("no-room")
        let address = try makeLegacyWallet(bip39(""), path: path, legacy: legacyId)
        let keysBefore = try Data(contentsOf: URL(fileURLWithPath: path + ".keys"))
        let needed = try fileBytes(path).reduce(0) { $0 + Int64($1.count) } * 2
        let realFreeBytes = WalletFileRekey.freeBytes
        defer { WalletFileRekey.freeBytes = realFreeBytes }

        WalletFileRekey.freeBytes = { _ in needed - 1 }
        XCTAssertEqual(openAndClose(bip39(""), path: path, password: secret, legacy: legacyId), address)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path + ".keys")), keysBefore, "the re-key started")
        XCTAssertTrue(opens(path, legacyId))
        XCTAssertFalse(FileManager.default.fileExists(atPath: backupPath(path)))

        WalletFileRekey.freeBytes = realFreeBytes
        XCTAssertEqual(openAndClose(bip39(""), path: path, password: secret, legacy: legacyId), address)
        XCTAssertTrue(fullyOpens(path, secret))
        XCTAssertFalse(opens(path, legacyId))
    }

    /// No answer about the free space never stops a re-key.
    func testUnknownFreeSpaceDoesNotStopTheRekey() throws {
        let path = try walletPath("room-unknown")
        _ = try makeLegacyWallet(bip39(""), path: path, legacy: legacyId)
        let realFreeBytes = WalletFileRekey.freeBytes
        defer { WalletFileRekey.freeBytes = realFreeBytes }
        WalletFileRekey.freeBytes = { _ in nil }
        XCTAssertNotNil(openAndClose(bip39(""), path: path, password: secret, legacy: legacyId))
        XCTAssertTrue(fullyOpens(path, secret))
    }

    // MARK: - The files reach the disk before the backup goes (R-IA4)

    /// The keys file and the cache of the backup.
    private func backupBytes(_ path: String) throws -> [Data] {
        let backup = URL(fileURLWithPath: backupPath(path))
        return [try Data(contentsOf: backup.appendingPathComponent("wallet.keys")), try Data(contentsOf: backup.appendingPathComponent("wallet"))]
    }

    /// wallet2 writes with no sync, so a power cut right after the re-key
    /// can lose the new files. The backup is the only other copy: it goes
    /// only after the new files and their folder are on the disk.
    func testTheRekeyedFilesAreSyncedBeforeTheBackupGoes() throws {
        let path = try walletPath("sync-before-remove")
        _ = try makeLegacyWallet(bip39(""), path: path, legacy: legacyId)
        let before = try fileBytes(path)

        let realSync = WalletFileRekey.syncToDisk
        defer { WalletFileRekey.syncToDisk = realSync }
        var synced: [String] = []
        var backupWasWhole = true
        var liveWasRekeyed = true
        WalletFileRekey.syncToDisk = { url in
            if (try? self.backupBytes(path)) != before { backupWasWhole = false }
            if !self.opens(path, self.secret) || self.opens(path, self.legacyId) { liveWasRekeyed = false }
            synced.append(url.lastPathComponent)
            return realSync(url)
        }

        XCTAssertNotNil(openAndClose(bip39(""), path: path, password: secret, legacy: legacyId))
        XCTAssertEqual(synced, ["wallet.keys", "wallet", "monero_core"], "the keys file, the cache, then the folder")
        XCTAssertTrue(backupWasWhole, "the backup must be whole at each sync")
        XCTAssertTrue(liveWasRekeyed, "the files to sync are the re-keyed ones")
        XCTAssertFalse(FileManager.default.fileExists(atPath: backupPath(path)), "no backup after a good sync")
        XCTAssertTrue(fullyOpens(path, secret))
    }

    /// A sync that fails keeps the backup. The wallet still opens, and the
    /// next open with a working sync removes the backup.
    func testAFailedSyncKeepsTheBackupAndTheNextOpenSettlesIt() throws {
        let path = try walletPath("sync-fails")
        let address = try makeLegacyWallet(bip39(""), path: path, legacy: legacyId)
        let before = try fileBytes(path)

        let realSync = WalletFileRekey.syncToDisk
        defer { WalletFileRekey.syncToDisk = realSync }
        WalletFileRekey.syncToDisk = { _ in false }

        // The re-key itself worked: the wallet opens with the new password.
        XCTAssertEqual(openAndClose(bip39(""), path: path, password: secret, legacy: legacyId), address)
        XCTAssertTrue(fullyOpens(path, secret))
        XCTAssertFalse(opens(path, legacyId))
        XCTAssertEqual(try backupBytes(path), before, "the backup must stay whole when the sync fails")
        let rekeyedKeys = try fileBytes(path)[0]

        // The next open finds the backup next to files that open. The sync
        // still fails: the backup stays, and nothing goes back.
        XCTAssertEqual(openAndClose(bip39(""), path: path, password: secret, legacy: legacyId), address)
        XCTAssertEqual(try backupBytes(path), before, "the open removed the backup with no sync")
        XCTAssertEqual(try fileBytes(path)[0], rekeyedKeys, "the backup went back over files that open")

        // A working sync: the backup goes and the re-keyed files stay.
        WalletFileRekey.syncToDisk = realSync
        XCTAssertEqual(openAndClose(bip39(""), path: path, password: secret, legacy: legacyId), address)
        XCTAssertFalse(FileManager.default.fileExists(atPath: backupPath(path)))
        XCTAssertTrue(fullyOpens(path, secret))
        XCTAssertFalse(opens(path, legacyId))
        XCTAssertEqual(try fileBytes(path)[0], rekeyedKeys)
        XCTAssertEqual(movedAside(path), [])
    }

    /// The files that went back from the backup are copies with no sync:
    /// the backup stays until they are on the disk.
    func testABackupThatWentBackStaysUntilTheFilesAreSynced() throws {
        let path = try walletPath("sync-after-restore")
        _ = try makeLegacyWallet(bip39(""), path: path, legacy: legacyId)
        let before = try fileBytes(path)
        let files = WalletFileRekey.Files(walletPath: path)
        XCTAssertTrue(WalletFileRekey.makeBackup(files))
        changePassword(path, from: legacyId, to: secret)

        let realSync = WalletFileRekey.syncToDisk
        defer { WalletFileRekey.syncToDisk = realSync }
        WalletFileRekey.syncToDisk = { _ in false }
        XCTAssertTrue(WalletFileRekey.restoreBackup(files), "the files went back")
        XCTAssertEqual(try fileBytes(path), before)
        XCTAssertEqual(try backupBytes(path), before, "the backup went with no sync")

        WalletFileRekey.syncToDisk = realSync
        XCTAssertTrue(WalletFileRekey.restoreBackup(files))
        XCTAssertEqual(try fileBytes(path), before)
        XCTAssertFalse(FileManager.default.fileExists(atPath: backupPath(path)))
    }

    // MARK: - Files another app put in the container

    /// After the migration the legacy password is refused: a file that
    /// opens with the wallet id was put there by someone else.
    func testKitRefusesTheLegacyPasswordAfterTheMigration() async throws {
        let id = newWalletId()
        defer { try? FileHandler.remove(for: "MoneroKit/\(id)") }
        let own = try XCTUnwrap(openAndClose(bip39(""), path: try walletPath("own"), password: secret))
        let path = try kitWalletPath(id)
        let planted = try makeLegacyWallet(bip39("planted"), path: path, legacy: id)
        XCTAssertNotEqual(planted, own)

        let kit = try makeKit(bip39(""), id: id, allowLegacy: false)
        await kit.prepareOnly()
        XCTAssertEqual(kit.runtimePrimaryAddress, own, "the planted file was used")
        XCTAssertEqual(kit.primaryAddress, own)
        XCTAssertEqual(kit.openedPrimaryAddress, own)
        await kit.stopAsync()
        XCTAssertEqual(movedAside(path).count, 1, "the planted file was not moved aside")
        XCTAssertTrue(opens(path, secret))
    }

    /// Before the migration a swapped file opens with the wallet id: the
    /// address the caller keeps shows it is not this wallet's file.
    func testKitRejectsAWalletFileOfAnotherAddress() async throws {
        let id = newWalletId()
        defer { try? FileHandler.remove(for: "MoneroKit/\(id)") }
        let own = try XCTUnwrap(openAndClose(bip39(""), path: try walletPath("own"), password: secret))
        let path = try kitWalletPath(id)
        _ = try makeLegacyWallet(bip39("planted"), path: path, legacy: id)

        // The launch pass leaves it as it is.
        XCTAssertEqual(try Kit.rekeyWalletFile(walletId: id, walletPassword: secret, expectedPrimaryAddress: own), .otherWallet)
        XCTAssertTrue(opens(path, id), "the launch pass changed the planted file")

        let kit = try makeKit(bip39(""), id: id, expected: own)
        // Before the wallet opens, only the kept address shows.
        XCTAssertEqual(kit.primaryAddress, own)
        XCTAssertEqual(kit.receiveAddress, own)
        XCTAssertEqual(kit.usedAddresses.map(\.address), [own])
        XCTAssertEqual(kit.openedPrimaryAddress, "")
        await kit.prepareOnly()
        XCTAssertEqual(kit.runtimePrimaryAddress, own, "the planted file was used")
        XCTAssertEqual(kit.primaryAddress, own)
        await kit.stopAsync()
        XCTAssertEqual(movedAside(path).count, 1, "the planted file was not moved aside")
    }

    // MARK: - Address from the credentials

    /// With no kept address (the first launch of a build that keeps one),
    /// the Kit makes the address from the seed. A wallet's own file of each
    /// seed type passes that check and stays where it is.
    func testKitKeepsTheOwnFileOfEachSeedTypeWithNoKeptAddress() async throws {
        let wallets: [(String, MoneroWallet)] = [
            ("bip39", bip39("")),
            ("legacy English", .legacy(seed: try LegacyLanguageAddressTests.vector("English").words, passphrase: "")),
            ("legacy German", .legacy(seed: try LegacyLanguageAddressTests.vector("German").words, passphrase: "")),
            ("polyseed", .polyseed(seed: LegacyLanguageAddressTests.polyseedEnglish.words, passphrase: ""))
        ]
        for (name, wallet) in wallets {
            let id = newWalletId()
            defer { try? FileHandler.remove(for: "MoneroKit/\(id)") }
            let path = try kitWalletPath(id)
            let address = try makeLegacyWallet(wallet, path: path, legacy: id)

            let kit = try makeKit(wallet, id: id)
            await kit.prepareOnly()
            XCTAssertEqual(kit.openedPrimaryAddress, address, name)
            XCTAssertTrue(kit.openedAddressMatchesCredentials, name)
            await kit.stopAsync()
            XCTAssertEqual(movedAside(path), [], "\(name): the wallet's own file was moved aside")
            XCTAssertTrue(opens(path, secret), name)
        }
    }

    /// A file planted before that first launch, which the launch pass
    /// re-keyed: the address from the seed shows it is another wallet's.
    func testKitRejectsAPlantedFileWithNoKeptAddress() async throws {
        let id = newWalletId()
        defer { try? FileHandler.remove(for: "MoneroKit/\(id)") }
        let own = try XCTUnwrap(openAndClose(bip39(""), path: try walletPath("own"), password: secret))
        let path = try kitWalletPath(id)
        let planted = try makeLegacyWallet(bip39("planted"), path: path, legacy: id)
        XCTAssertEqual(try Kit.rekeyWalletFile(walletId: id, walletPassword: secret), .rekeyed(primaryAddress: planted))

        let kit = try makeKit(bip39(""), id: id, allowLegacy: false)
        await kit.prepareOnly()
        XCTAssertEqual(kit.openedPrimaryAddress, own, "the planted file was used")
        XCTAssertTrue(kit.openedAddressMatchesCredentials)
        await kit.stopAsync()
        XCTAssertEqual(movedAside(path).count, 1, "the planted file was not moved aside")
        XCTAssertTrue(opens(path, secret))
    }

    /// A view-only wallet's credentials hold its address. With a kept
    /// address the Kit makes none itself, so the flag is the caller's.
    func testAddressCheckFlagForViewOnlyAndKeptAddresses() async throws {
        let id = newWalletId()
        defer { try? FileHandler.remove(for: "MoneroKit/\(id)") }
        let own = try XCTUnwrap(openAndClose(bip39(""), path: try walletPath("own"), password: secret))
        let path = try kitWalletPath(id)
        _ = try makeLegacyWallet(bip39(""), path: path, legacy: id)

        let kept = try makeKit(bip39(""), id: id, expected: own)
        await kept.prepareOnly()
        XCTAssertEqual(kept.openedPrimaryAddress, own)
        XCTAssertFalse(kept.openedAddressMatchesCredentials)
        await kept.stopAsync()

        let viewKey = try XCTUnwrap(viewKeyOf(path: path))
        let watchId = newWalletId()
        defer { try? FileHandler.remove(for: "MoneroKit/\(watchId)") }
        _ = try kitWalletPath(watchId)
        let watch = try makeKit(.watch(address: own, viewKey: viewKey), id: watchId)
        XCTAssertFalse(watch.openedAddressMatchesCredentials, "true before the open")
        await watch.prepareOnly()
        XCTAssertEqual(watch.openedPrimaryAddress, own)
        XCTAssertTrue(watch.openedAddressMatchesCredentials)
        await watch.stopAsync()
    }

    /// The address check makes the seed's wallet in memory: no file appears
    /// in the container or the working directory, for each seed type, and
    /// the address is the one the seed opens to.
    func testAddressFromTheSeedWritesNoFile() throws {
        let legacy = try LegacyLanguageAddressTests.vector("English")
        let polyseed = LegacyLanguageAddressTests.polyseedEnglish
        let bip39Address = try XCTUnwrap(openAndClose(bip39(""), path: try walletPath("bip39-real"), password: secret))
        let wallets: [(String, MoneroWallet, String)] = [
            ("bip39", bip39(""), bip39Address),
            ("legacy", .legacy(seed: legacy.words, passphrase: ""), legacy.address),
            ("polyseed", .polyseed(seed: polyseed.words, passphrase: ""), polyseed.address)
        ]
        let cwd = FileManager.default.currentDirectoryPath
        for (name, wallet, expected) in wallets {
            let path = try walletPath(name)
            let folder = URL(fileURLWithPath: path).deletingLastPathComponent().path
            let before = filesInContainer()
            let check = core(wallet, path: path, password: secret)
            let start = Date()
            XCTAssertEqual(check.addressFromCredentials(), expected, name)
            print("[WalletPasswordTests] \(name) address check: \(Int(Date().timeIntervalSince(start) * 1000)) ms")
            XCTAssertEqual(filesInContainer().subtracting(before), [], "\(name): the address check left a file")
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder), [], "\(name): a file at the wallet path")
            for leftover in [".keys", ".address.txt", "wallet.keys"] {
                XCTAssertFalse(FileManager.default.fileExists(atPath: (cwd as NSString).appendingPathComponent(leftover)),
                               "\(name): \(leftover) in the working directory")
            }
            XCTAssertEqual(check.credentialsPrimaryAddress, expected, name)
        }
    }

    /// The files the address check could leave: every file in this test's
    /// folder (the wallet paths are in it), and each wallet2 file (`.keys`,
    /// `.address.txt`) in the temporary folder, Documents, Application
    /// Support and the working directory. Other processes of the simulator
    /// write to its shared temporary folder, so only wallet2 names count
    /// there.
    private func filesInContainer() -> Set<String> {
        let fm = FileManager.default
        func files(under root: String, where keep: (String) -> Bool) -> Set<String> {
            var found: Set<String> = []
            for case let item as String in fm.enumerator(atPath: root) ?? FileManager.DirectoryEnumerator() {
                var isDir: ObjCBool = false
                let path = (root as NSString).appendingPathComponent(item)
                if keep(path), fm.fileExists(atPath: path, isDirectory: &isDir), !isDir.boolValue { found.insert(path) }
            }
            return found
        }
        var roots = [fm.temporaryDirectory.path, fm.currentDirectoryPath]
        roots += [FileManager.SearchPathDirectory.documentDirectory, .applicationSupportDirectory]
            .compactMap { fm.urls(for: $0, in: .userDomainMask).first?.path }
        var found = files(under: tempDir.path) { _ in true }
        for root in roots {
            found.formUnion(files(under: root) { $0.hasSuffix(".keys") || $0.hasSuffix(".address.txt") })
        }
        return found
    }

    /// The secret view key of the wallet file at `path` (opens with `secret`).
    private func viewKeyOf(path: String) -> String? {
        let manager = MONERO_WalletManagerFactory_getWalletManager()
        guard let ptr = MONERO_WalletManager_openWallet(manager, path, secret, NetworkType.mainnet.rawValue) else { return nil }
        defer { MONERO_WalletManager_closeWallet(manager, ptr, false) }
        return stringFromCString(MONERO_Wallet_secretViewKey(ptr))
    }

    /// Address rows in the database are not trusted: only the ones wallet2
    /// derived show.
    func testKitIgnoresStoredAddressRowsTheWalletDidNotDerive() async throws {
        let id = newWalletId()
        let base = "MoneroKit/\(id)/network_\(NetworkType.mainnet.rawValue)"
        defer { try? FileHandler.remove(for: "MoneroKit/\(id)") }
        let planted = try XCTUnwrap(openAndClose(bip39("planted"), path: try walletPath("planted"), password: secret))

        let first = try makeKit(bip39(""), id: id)
        await first.prepareOnly()
        let own = first.runtimePrimaryAddress
        await first.stopAsync()
        XCTAssertFalse(own.isEmpty)

        let storage = GrdbStorage(databaseFilePath: try FileHandler.directoryURL(for: base).appendingPathComponent("storage").path)
        storage.update(subAddresses: [SubAddress(address: planted, index: 0), SubAddress(address: planted, index: 1)])

        let unknown = try makeKit(bip39(""), id: id)
        XCTAssertEqual(unknown.primaryAddress, "", "a stored row was served")
        XCTAssertEqual(unknown.receiveAddress, "", "a stored row was served")
        XCTAssertEqual(unknown.usedAddresses.count, 0)

        let kit = try makeKit(bip39(""), id: id, expected: own)
        XCTAssertEqual(kit.receiveAddress, own)
        await kit.prepareOnly()
        XCTAssertEqual(kit.primaryAddress, own)
        XCTAssertNotEqual(kit.receiveAddress, planted)
        XCTAssertFalse(kit.usedAddresses.contains { $0.address == planted })
        await kit.stopAsync()
    }

    // MARK: - Tx keys (regtest)

    /// send → migrate → the tx key is still there. The tx key exists only in
    /// the wallet2 cache file; a rescan cannot bring it back. Needs the local
    /// regtest chain: monerod on 18081, the faucet wallet-rpc on 18083 and
    /// the v1 proxy for mainnet wallets on 18095 (`mo regtest status`).
    func testTxKeysSurviveTheMigration() throws {
        let regtest = try Regtest.require()
        continueAfterFailure = false
        let path = try walletPath("txkey")
        let wm = MONERO_WalletManagerFactory_getWalletManager()

        // An older build's wallet with a sent transaction.
        let w = try XCTUnwrap(MONERO_WalletManager_createWallet(wm, path, legacyId, "English", NetworkType.mainnet.rawValue))
        // An early failure must still close the wallet: an open wallet2
        // with its refresh thread kept the test runner from exiting.
        var openWallet: UnsafeMutableRawPointer? = w
        defer { if let openWallet { MONERO_WalletManager_closeWallet(wm, openWallet, false) } }
        XCTAssertEqual(MONERO_Wallet_status(w), 0)
        let seed = try XCTUnwrap(stringFromCString(MONERO_Wallet_seed(w, "")))
        let address = try XCTUnwrap(stringFromCString(MONERO_Wallet_address(w, 0, 0)))
        XCTAssertTrue(MONERO_Wallet_init(w, regtest.walletNode, 0, "", "", false, false, ""))
        // A new mainnet wallet starts its scan at the mainnet height it
        // estimates from the date, far above the regtest tip.
        MONERO_Wallet_setRefreshFromBlockHeight(w, try regtest.height())
        // monero_c's wallet2 pulls no blocks until refresh is enabled.
        MONERO_Wallet_startRefresh(w)
        XCTAssertTrue(MONERO_Wallet_refresh(w))

        try regtest.fund(address: address, atomic: 2_000_000_000_000)
        try regtest.mine(blocks: 11)
        // wallet2 keeps the daemon height for up to 30 s, so a refresh right
        // after the blocks can stop short of them.
        let tip = try regtest.height()
        let deadline = Date().addingTimeInterval(120)
        while MONERO_Wallet_blockChainHeight(w) < tip, Date() < deadline {
            XCTAssertTrue(MONERO_Wallet_refresh(w), stringFromCString(MONERO_Wallet_errorString(w)) ?? "")
            if MONERO_Wallet_blockChainHeight(w) < tip { Thread.sleep(forTimeInterval: 5) }
        }
        XCTAssertGreaterThanOrEqual(MONERO_Wallet_blockChainHeight(w), tip, "the wallet did not sync to the regtest tip")
        XCTAssertGreaterThan(MONERO_Wallet_unlockedBalance(w, 0), 0, "the funds did not unlock")

        MONERO_Wallet_pauseRefresh(w)
        let pending = try XCTUnwrap(MONERO_Wallet_createTransaction(w, regtest.faucetAddress, "", 100_000_000_000, 0, 0, 0, "", ""))
        XCTAssertEqual(MONERO_PendingTransaction_status(pending), 0,
                       stringFromCString(MONERO_PendingTransaction_errorString(pending)) ?? "")
        // Read the id before the commit: commit empties the pending list,
        // and an empty list comes back as a string literal, not a heap copy.
        XCTAssertEqual(MONERO_PendingTransaction_txCount(pending), 1)
        let txId = try XCTUnwrap(stringFromCString(MONERO_PendingTransaction_txid(pending, ""))).prefix(64)
        XCTAssertEqual(txId.count, 64)
        XCTAssertTrue(MONERO_PendingTransaction_commit(pending, "", false))
        let txKey = try XCTUnwrap(stringFromCString(MONERO_Wallet_getTxKey(w, String(txId))))
        XCTAssertEqual(txKey.count, 64)
        try regtest.mine(blocks: 1)
        XCTAssertTrue(MONERO_Wallet_store(w, path))
        MONERO_WalletManager_closeWallet(wm, w, false)
        openWallet = nil
        XCTAssertTrue(opens(path, legacyId))

        // The new build opens it: migrate, then read the key.
        let credentials = MoneroWallet.legacy(seed: seed.split(separator: " ").map(String.init), passphrase: "")
        let node = Node(url: URL(string: regtest.walletNode)!, isTrusted: false)
        let migrated = core(credentials, path: path, password: secret, legacy: legacyId, node: node)
        migrated.prepare()
        XCTAssertEqual(migrated.address(index: 0), address)
        XCTAssertEqual(migrated.getTxKey(txId: String(txId)), txKey, "the tx key did not survive the migration")
        migrated.stop()
        XCTAssertTrue(opens(path, secret))
        XCTAssertFalse(opens(path, legacyId))

        // Second launch, with the secret only.
        let reopened = core(credentials, path: path, password: secret, node: node)
        reopened.prepare()
        XCTAssertEqual(reopened.getTxKey(txId: String(txId)), txKey, "the tx key is gone at the second launch")
        reopened.stop()
    }
}

/// The local regtest chain of `mo regtest`. No real funds.
private struct Regtest {
    let daemon = URL(string: "http://localhost:18081")!
    let faucet = URL(string: "http://localhost:18083")!
    /// The proxy that serves regtest blocks to mainnet wallets.
    let walletNode = "http://localhost:18095"
    let faucetAddress: String

    static func require() throws -> Regtest {
        guard let info = try? call(URL(string: "http://localhost:18081/get_info")!, nil, timeout: 3),
              info["status"] as? String == "OK" else {
            throw XCTSkip("regtest daemon is not running (mo regtest start)")
        }
        guard let proxy = try? call(URL(string: "http://localhost:18095/get_info")!, nil, timeout: 3),
              proxy["status"] as? String == "OK" else {
            throw XCTSkip("regtest proxy on 18095 is not running (mo regtest start)")
        }
        guard let result = try? rpc(URL(string: "http://localhost:18083")!, "get_address", [:]),
              let address = result["address"] as? String else {
            throw XCTSkip("regtest faucet wallet is not running (mo regtest start)")
        }
        return Regtest(faucetAddress: address)
    }

    /// Returns the hash of the transaction.
    @discardableResult
    func fund(address: String, atomic: UInt64) throws -> String {
        let result = try Self.rpc(faucet, "transfer", ["destinations": [["amount": atomic, "address": address]], "priority": 0])
        return try XCTUnwrap(result["tx_hash"] as? String)
    }

    /// The height of the block that holds the transaction.
    func blockHeight(ofTransaction hash: String) throws -> UInt64 {
        let reply = try Self.call(daemon.appendingPathComponent("get_transactions"), ["txs_hashes": [hash]], timeout: 10)
        let tx = try XCTUnwrap((reply["txs"] as? [[String: Any]])?.first)
        return try XCTUnwrap((tx["block_height"] as? NSNumber)?.uint64Value)
    }

    func height() throws -> UInt64 {
        let info = try Self.call(daemon.appendingPathComponent("get_info"), nil, timeout: 10)
        return try XCTUnwrap((info["height"] as? NSNumber)?.uint64Value)
    }

    func mine(blocks: Int) throws {
        _ = try Self.rpc(daemon, "generateblocks", ["amount_of_blocks": blocks, "wallet_address": faucetAddress])
    }

    private static func rpc(_ base: URL, _ method: String, _ params: [String: Any]) throws -> [String: Any] {
        let body: [String: Any] = ["jsonrpc": "2.0", "id": "0", "method": method, "params": params]
        let reply = try call(base.appendingPathComponent("json_rpc"), body, timeout: 120)
        if let error = reply["error"] as? [String: Any] {
            throw NSError(domain: "regtest", code: 1, userInfo: [NSLocalizedDescriptionKey: "\(method): \(error)"])
        }
        return try XCTUnwrap(reply["result"] as? [String: Any])
    }

    private static func call(_ url: URL, _ body: [String: Any]?, timeout: TimeInterval) throws -> [String: Any] {
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body ?? [:])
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

/// IK1: Receive makes addresses on the view wallet, up to 190 past the last
/// paid one. A Trezor send runs on the device wallet, a second wallet2 file.
/// wallet2 gave that file the lookahead 5 x 20, so it never saw a payment to
/// an address 20 or more places ahead, and no Trezor send could spend it.
final class DeviceLookaheadTests: XCTestCase {

    private var tempDir: URL!
    private let secret = String(repeating: "a1", count: 32)

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DeviceLookaheadTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempDir { try? FileManager.default.removeItem(at: tempDir) }
    }

    /// A device wallet file as wallet2 makes it with no larger value: the
    /// keys file holds 5 x 20, and no cache is there yet, so wallet2 builds
    /// the address table from the keys file at the next open. A software
    /// wallet stands in for the Trezor: the table rule is the same.
    /// Returns the primary address and address 150.
    private func makeFileWithTheOldLookahead(at path: String, refreshFrom height: UInt64) throws -> (primary: String, address150: String) {
        let wm = MONERO_WalletManagerFactory_getWalletManager()
        let w = try XCTUnwrap(MONERO_WalletManager_createWallet(wm, path, secret, "English", NetworkType.mainnet.rawValue))
        defer { MONERO_WalletManager_closeWallet(wm, w, false) }
        XCTAssertEqual(MONERO_Wallet_status(w), 0)
        let primary = try XCTUnwrap(stringFromCString(MONERO_Wallet_address(w, 0, 0)))
        let address150 = try XCTUnwrap(stringFromCString(MONERO_Wallet_address(w, 0, 150)))
        MONERO_Wallet_setRefreshFromBlockHeight(w, height)
        MONERO_Wallet_setSubaddressLookahead(w, 5, 20)
        // A password change writes the keys file again, with 5 x 20 in it.
        XCTAssertTrue(MONERO_Wallet_setPassword(w, secret))
        try FileManager.default.removeItem(atPath: path)
        return (primary, address150)
    }

    /// Scans to the regtest tip and returns the balance of account 0.
    private func balanceAfterSync(_ w: UnsafeMutableRawPointer, tip: UInt64) -> UInt64 {
        MONERO_Wallet_startRefresh(w)
        // wallet2 keeps the daemon height for up to 30 s, so a refresh right
        // after new blocks can stop short of them.
        let deadline = Date().addingTimeInterval(120)
        while MONERO_Wallet_blockChainHeight(w) < tip, Date() < deadline {
            XCTAssertTrue(MONERO_Wallet_refresh(w), stringFromCString(MONERO_Wallet_errorString(w)) ?? "")
            if MONERO_Wallet_blockChainHeight(w) < tip { Thread.sleep(forTimeInterval: 5) }
        }
        XCTAssertGreaterThanOrEqual(MONERO_Wallet_blockChainHeight(w), tip, "the wallet did not sync to the regtest tip")
        MONERO_Wallet_pauseRefresh(w)
        return MONERO_Wallet_balance(w, 0)
    }

    func testADeviceWalletIsMadeWithTheLookaheadThatReceiveNeeds() {
        XCTAssertEqual(MoneroCore.deviceSubaddressLookahead.major, 5)
        XCTAssertEqual(MoneroCore.deviceSubaddressLookahead.minor, 200)
        XCTAssertEqual(MoneroCore.deviceSubaddressLookaheadArgument, "5:200")
    }

    func testOnlyADeviceWalletGetsTheLookaheadAfterAnOpen() {
        let device = MoneroCore.subaddressLookaheadAfterOpen(for: .trezor(deviceName: "Trezor"))
        XCTAssertEqual(device?.major, 5)
        XCTAssertEqual(device?.minor, 200)
        let words = Array(repeating: "abandon", count: 23) + ["art"]
        XCTAssertNil(MoneroCore.subaddressLookaheadAfterOpen(for: .bip39(seed: words, passphrase: "")))
        XCTAssertNil(MoneroCore.subaddressLookaheadAfterOpen(for: .legacy(seed: words, passphrase: "")))
        XCTAssertNil(MoneroCore.subaddressLookaheadAfterOpen(for: .polyseed(seed: words, passphrase: "")))
        XCTAssertNil(MoneroCore.subaddressLookaheadAfterOpen(for: .watch(address: "4", viewKey: "0")))
    }

    /// Needs the local regtest chain (`mo regtest status`). No real funds.
    func testADeviceOpenFindsAPaymentToAddress150OfAFileWithTheOldLookahead() throws {
        let regtest = try Regtest.require()
        continueAfterFailure = false
        let dir = tempDir.appendingPathComponent("monero_core")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let path = dir.appendingPathComponent("wallet").path
        let start = try regtest.height()
        let made = try makeFileWithTheOldLookahead(at: path, refreshFrom: start)
        let paid: UInt64 = 700_000_000_000
        try regtest.fund(address: made.address150, atomic: paid)
        try regtest.mine(blocks: 2)
        let tip = try regtest.height()
        let wm = MONERO_WalletManagerFactory_getWalletManager()

        // Control: a plain open of this file does not see the payment. If
        // this fails, the file is no stand-in and the test proves nothing.
        let plain = try XCTUnwrap(MONERO_WalletManager_openWallet(wm, path, secret, NetworkType.mainnet.rawValue))
        XCTAssertEqual(MONERO_Wallet_status(plain), 0)
        XCTAssertTrue(MONERO_Wallet_init(plain, regtest.walletNode, 0, "", "", false, false, ""))
        MONERO_Wallet_setRefreshFromBlockHeight(plain, start)
        let plainBalance = balanceAfterSync(plain, tip: tip)
        MONERO_WalletManager_closeWallet(wm, plain, false)
        XCTAssertEqual(plainBalance, 0, "the stand-in file has a larger table than 5 x 20")
        XCTAssertFalse(FileManager.default.fileExists(atPath: path), "the control must leave no cache")

        // The kit's open of a device wallet.
        let core = MoneroCore(
            wallet: .trezor(deviceName: "Trezor"),
            account: 0,
            walletPath: path,
            walletPassword: secret,
            expectedPrimaryAddress: made.primary,
            node: Node(url: URL(string: regtest.walletNode)!, isTrusted: false),
            restoreHeight: start,
            networkType: .mainnet,
            reachabilityManager: ReachabilityManager(),
            logger: nil,
            moneroCoreLogLevel: nil
        )
        core.prepare()
        defer { core.stop() }
        let w = try XCTUnwrap(core.getWalletPointer(), "the device open did not give a wallet")
        XCTAssertEqual(MONERO_Wallet_status(w), 0)
        core.connectToDaemon()
        XCTAssertEqual(balanceAfterSync(w, tip: tip), paid, "the device wallet did not find the payment to address 150")
    }

    // MARK: - The one rescan of an old file (R-IB5)

    func testOnlyAPaymentThatTheOldTableCouldMissAsksForTheRescan() {
        func misses(_ index: Int, height: UInt64 = 100, held: Set<String> = [], from: UInt64 = 50, scanned: UInt64 = 200) -> Bool {
            MoneroCore.deviceFileMisses([ViewWalletPayment(hash: "aa", height: height, addressIndex: index)], held: held, refreshHeight: from, scannedHeight: scanned)
        }
        XCTAssertEqual(MoneroCore.oldDeviceSubaddressLookaheadMinor, 20)
        XCTAssertTrue(misses(20))
        XCTAssertTrue(misses(150))
        XCTAssertFalse(misses(19), "the old table held the addresses 0...19")
        XCTAssertFalse(misses(0))
        XCTAssertFalse(misses(150, held: ["aa"]), "the file has the payment")
        XCTAssertTrue(misses(150, held: ["bb"]))
        XCTAssertFalse(misses(150, height: 0), "a payment with no block yet")
        XCTAssertFalse(misses(150, height: 200), "the file did not scan this block yet")
        XCTAssertTrue(misses(150, height: 199))
        XCTAssertFalse(misses(150, height: 49), "a block below the first block that the file scans: a rescan cannot find it")
        XCTAssertTrue(misses(150, height: 50))
        XCTAssertTrue(misses(150, height: 1, from: 0))
        XCTAssertFalse(MoneroCore.deviceFileMisses([], held: [], refreshHeight: 0, scannedHeight: 200))
        XCTAssertTrue(MoneroCore.deviceFileMisses([
            ViewWalletPayment(hash: "aa", height: 100, addressIndex: 3),
            ViewWalletPayment(hash: "bb", height: 100, addressIndex: 40),
        ], held: ["aa"], refreshHeight: 0, scannedHeight: 200))
    }

    func testOnlyAConfirmedIncomingTransactionIsAViewWalletPayment() {
        func row(_ hash: String, _ type: TransactionType = .incoming, height: UInt64 = 100, pending: Bool = false, failed: Bool = false, indices: [Int] = [150]) -> TransactionInfo {
            TransactionInfo(transaction: Transaction(hash: hash, type: type, blockHeight: height, amount: 1, fee: 0, isPending: pending, isFailed: failed,
                                                     timestamp: 0, note: nil, recipientAddress: nil, subaddressIndices: indices))
        }
        let payments = ViewWalletPayment.payments(in: [
            row("in"),
            row("several", indices: [3, 40, 7]),
            row("out", .outgoing),
            row("self", .sentToSelf),
            row("pending", pending: true),
            row("failed", failed: true),
            row("no block", height: 0),
            row("no index", indices: []),
        ])
        XCTAssertEqual(payments, [
            ViewWalletPayment(hash: "in", height: 100, addressIndex: 150),
            ViewWalletPayment(hash: "several", height: 100, addressIndex: 40),
        ])
    }

    func testAFileWithNoScannedBlockNeedsNoRescan() {
        XCTAssertFalse(MoneroCore.deviceFileScannedBlocks(scannedHeight: 0, refreshHeight: 0))
        XCTAssertFalse(MoneroCore.deviceFileScannedBlocks(scannedHeight: 1, refreshHeight: 0), "the genesis block only")
        XCTAssertFalse(MoneroCore.deviceFileScannedBlocks(scannedHeight: 500, refreshHeight: 500), "block hashes up to the refresh height only")
        XCTAssertTrue(MoneroCore.deviceFileScannedBlocks(scannedHeight: 501, refreshHeight: 500))
        XCTAssertTrue(MoneroCore.deviceFileScannedBlocks(scannedHeight: 2, refreshHeight: 0))
    }

    private func deviceCore(path: String, primary: String, node: Node, restoreHeight: UInt64, rescan: Bool) -> MoneroCore {
        MoneroCore(
            wallet: .trezor(deviceName: "Trezor"),
            account: 0,
            walletPath: path,
            walletPassword: secret,
            expectedPrimaryAddress: primary,
            node: node,
            restoreHeight: restoreHeight,
            rescanOldDeviceFile: rescan,
            networkType: .mainnet,
            reachabilityManager: ReachabilityManager(),
            logger: nil,
            moneroCoreLogLevel: nil
        )
    }

    /// A device wallet file of an older build scanned past a payment to
    /// address 150 with the 5 x 20 table. The larger table of this build
    /// does not bring the payment back: wallet2 never looks at a scanned
    /// block again. The kit tells that the file misses the payment, and one
    /// open with `rescanOldDeviceFile` scans the file again. The tx key of
    /// the file's own send stays.
    /// Needs the local regtest chain (`mo regtest status`). No real funds.
    func testAnOldDeviceFileThatScannedPastAPaymentIsScannedAgainOnce() throws {
        let regtest = try Regtest.require()
        continueAfterFailure = false
        let dir = tempDir.appendingPathComponent("monero_core")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let path = dir.appendingPathComponent("wallet").path
        let start = try regtest.height()
        let made = try makeFileWithTheOldLookahead(at: path, refreshFrom: start)
        let low: UInt64 = 2_000_000_000_000
        let far: UInt64 = 700_000_000_000
        // Two transactions: one that pays both addresses is in the file's
        // history, and the kit cannot tell that the file lacks a part of it.
        let lowHash = try regtest.fund(address: made.primary, atomic: low)
        let farHash = try regtest.fund(address: made.address150, atomic: far)
        try regtest.mine(blocks: 11)
        let lowPayment = ViewWalletPayment(hash: lowHash, height: try regtest.blockHeight(ofTransaction: lowHash), addressIndex: 0)
        let farPayment = ViewWalletPayment(hash: farHash, height: try regtest.blockHeight(ofTransaction: farHash), addressIndex: 150)
        let wm = MONERO_WalletManagerFactory_getWalletManager()

        // The older build: it scans both blocks with the 5 x 20 table,
        // sends once and stores its cache.
        let old = try XCTUnwrap(MONERO_WalletManager_openWallet(wm, path, secret, NetworkType.mainnet.rawValue))
        // An early failure must still close the wallet: an open wallet2
        // with its refresh thread kept the test runner from exiting.
        var openWallet: UnsafeMutableRawPointer? = old
        defer { if let openWallet { MONERO_WalletManager_closeWallet(wm, openWallet, false) } }
        XCTAssertEqual(MONERO_Wallet_status(old), 0)
        XCTAssertTrue(MONERO_Wallet_init(old, regtest.walletNode, 0, "", "", false, false, ""))
        MONERO_Wallet_setRefreshFromBlockHeight(old, start)
        XCTAssertEqual(balanceAfterSync(old, tip: try regtest.height()), low, "the stand-in file has a larger table than 5 x 20")
        XCTAssertGreaterThan(MONERO_Wallet_unlockedBalance(old, 0), 0, "the funds did not unlock")
        let pending = try XCTUnwrap(MONERO_Wallet_createTransaction(old, regtest.faucetAddress, "", 100_000_000_000, 0, 0, 0, "", ""))
        XCTAssertEqual(MONERO_PendingTransaction_status(pending), 0,
                       stringFromCString(MONERO_PendingTransaction_errorString(pending)) ?? "")
        // Read the id before the commit: commit empties the pending list.
        let txId = String(try XCTUnwrap(stringFromCString(MONERO_PendingTransaction_txid(pending, ""))).prefix(64))
        XCTAssertEqual(txId.count, 64)
        XCTAssertTrue(MONERO_PendingTransaction_commit(pending, "", false))
        let txKey = try XCTUnwrap(stringFromCString(MONERO_Wallet_getTxKey(old, txId)))
        XCTAssertEqual(txKey.count, 64)
        try regtest.mine(blocks: 2)
        let tip = try regtest.height()
        let blind = balanceAfterSync(old, tip: tip)
        XCTAssertLessThan(blind, low, "the send is not in the balance")
        XCTAssertGreaterThan(blind, 0)
        // No path: with a path wallet2 looks for the cache file first, and
        // the stand-in has none yet.
        XCTAssertTrue(MONERO_Wallet_store(old, ""), stringFromCString(MONERO_Wallet_errorString(old)) ?? "")
        XCTAssertTrue(FileManager.default.fileExists(atPath: path), "the stand-in has no cache")
        MONERO_WalletManager_closeWallet(wm, old, false)
        openWallet = nil

        let node = Node(url: URL(string: regtest.walletNode)!, isTrusted: false)
        var openCore: MoneroCore?
        defer { openCore?.stop() }
        func open(rescan: Bool, node: Node) throws -> (core: MoneroCore, wallet: UnsafeMutableRawPointer, scanned: UInt64) {
            let core = deviceCore(path: path, primary: made.primary, node: node, restoreHeight: start, rescan: rescan)
            core.prepare()
            openCore = core
            let w = try XCTUnwrap(core.getWalletPointer(), "the device open did not give a wallet")
            XCTAssertEqual(MONERO_Wallet_status(w), 0)
            let scanned = MONERO_Wallet_blockChainHeight(w)
            core.connectToDaemon()
            return (core, w, scanned)
        }
        func close(_ core: MoneroCore) {
            core.stop()
            openCore = nil
        }

        // This build's open: the larger table, and still no payment.
        var session = try open(rescan: false, node: node)
        XCTAssertGreaterThanOrEqual(session.scanned, tip)
        XCTAssertEqual(MONERO_Wallet_blockChainHeight(session.wallet), session.scanned, "an open with no rescan asked reset the scan")
        XCTAssertEqual(balanceAfterSync(session.wallet, tip: tip), blind, "wallet2 found the payment with no rescan: the rescan is not needed")
        XCTAssertNil(MoneroCore.deviceScanMark(session.wallet))
        XCTAssertFalse(session.core.deviceKeyImagesOwed)
        XCTAssertTrue(session.core.deviceWalletMisses([lowPayment, farPayment]), "the kit did not see that the file lacks the payment")
        XCTAssertFalse(session.core.deviceWalletMisses([lowPayment]), "the file has this payment")
        XCTAssertFalse(session.core.deviceWalletMisses([]))
        XCTAssertEqual(session.core.getTxKey(txId: txId), txKey)
        close(session.core)

        // The rescan is asked for, and the node gives no answer: wallet2
        // skips the rescan with no error. Nothing changes, nothing is marked.
        let deadNode = Node(url: URL(string: "http://localhost:1")!, isTrusted: false)
        session = try open(rescan: true, node: deadNode)
        XCTAssertEqual(MONERO_Wallet_blockChainHeight(session.wallet), session.scanned, "a rescan with no node changed the scan")
        XCTAssertNil(MoneroCore.deviceScanMark(session.wallet), "a rescan that did not run was marked")
        XCTAssertEqual(MONERO_Wallet_balance(session.wallet, 0), blind)
        close(session.core)

        // The rescan with a node.
        session = try open(rescan: true, node: node)
        XCTAssertLessThan(MONERO_Wallet_blockChainHeight(session.wallet), session.scanned, "the scan was not reset")
        XCTAssertEqual(MoneroCore.deviceScanMark(session.wallet), .reset)
        XCTAssertTrue(session.core.deviceKeyImagesOwed, "the device owes its key images after the rescan")
        XCTAssertEqual(session.core.getTxKey(txId: txId), txKey, "the tx key did not survive the rescan")

        // A kill at this point: the files on disk hold the reset and the
        // mark together, so the next session goes on and does not start
        // over. The copy is opened as the next session opens the file.
        let killed = tempDir.appendingPathComponent("killed")
        try FileManager.default.createDirectory(at: killed, withIntermediateDirectories: true)
        let killedPath = killed.appendingPathComponent("wallet").path
        try FileManager.default.copyItem(atPath: path, toPath: killedPath)
        try FileManager.default.copyItem(atPath: path + ".keys", toPath: killedPath + ".keys")
        let copy = try XCTUnwrap(MONERO_WalletManager_openWallet(wm, killedPath, secret, NetworkType.mainnet.rawValue))
        let copyStatus = MONERO_Wallet_status(copy)
        let copyMark = MoneroCore.deviceScanMark(copy)
        let copyHeight = MONERO_Wallet_blockChainHeight(copy)
        let copyTxKey = stringFromCString(MONERO_Wallet_getTxKey(copy, txId))
        MONERO_WalletManager_closeWallet(wm, copy, false)
        XCTAssertEqual(copyStatus, 0)
        XCTAssertEqual(copyMark, .reset, "the mark was not stored with the reset")
        XCTAssertLessThan(copyHeight, session.scanned, "the reset was not stored with the mark")
        XCTAssertEqual(copyTxKey, txKey)

        XCTAssertEqual(balanceAfterSync(session.wallet, tip: tip), blind + far, "the rescan did not find the payment to address 150")
        XCTAssertFalse(session.core.deviceWalletMisses([lowPayment, farPayment]))
        close(session.core)

        // One rescan only: the same request on the scanned file does nothing.
        session = try open(rescan: true, node: node)
        XCTAssertGreaterThanOrEqual(session.scanned, tip)
        XCTAssertEqual(MONERO_Wallet_blockChainHeight(session.wallet), session.scanned, "the file was scanned again a second time")
        XCTAssertEqual(MoneroCore.deviceScanMark(session.wallet), .reset, "only a key image sync clears the debt")
        XCTAssertEqual(MONERO_Wallet_balance(session.wallet, 0), blind + far)
        XCTAssertEqual(session.core.getTxKey(txId: txId), txKey)
        XCTAssertFalse(session.core.deviceWalletMisses([lowPayment, farPayment]))
        close(session.core)
    }

    /// The rescan is for device wallets only: the same request on a
    /// software wallet does nothing.
    func testASoftwareWalletIsNeverScannedAgain() throws {
        let regtest = try Regtest.require()
        continueAfterFailure = false
        let dir = tempDir.appendingPathComponent("monero_core")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let path = dir.appendingPathComponent("wallet").path
        let words = Array(repeating: "abandon", count: 23) + ["art"]
        let node = Node(url: URL(string: regtest.walletNode)!, isTrusted: false)
        func open() throws -> (core: MoneroCore, wallet: UnsafeMutableRawPointer) {
            let core = MoneroCore(
                wallet: .bip39(seed: words, passphrase: ""),
                account: 0,
                walletPath: path,
                walletPassword: secret,
                node: node,
                restoreHeight: 0,
                rescanOldDeviceFile: true,
                networkType: .mainnet,
                reachabilityManager: ReachabilityManager(),
                logger: nil,
                moneroCoreLogLevel: nil
            )
            core.prepare()
            return (core, try XCTUnwrap(core.getWalletPointer()))
        }
        var openCore: MoneroCore?
        defer { openCore?.stop() }

        var session = try open()
        openCore = session.core
        XCTAssertNil(MoneroCore.deviceScanMark(session.wallet), "a software wallet got the device mark")
        session.core.connectToDaemon()
        let tip = try regtest.height()
        _ = balanceAfterSync(session.wallet, tip: tip)
        session.core.stop()
        openCore = nil

        session = try open()
        openCore = session.core
        let scanned = MONERO_Wallet_blockChainHeight(session.wallet)
        XCTAssertGreaterThanOrEqual(scanned, tip)
        session.core.connectToDaemon()
        XCTAssertEqual(MONERO_Wallet_blockChainHeight(session.wallet), scanned, "a software wallet was scanned again")
        XCTAssertNil(MoneroCore.deviceScanMark(session.wallet))
        XCTAssertFalse(session.core.deviceKeyImagesOwed)
        XCTAssertFalse(session.core.deviceWalletMisses([ViewWalletPayment(hash: "aa", height: 1, addressIndex: 150)]))
        session.core.stop()
        openCore = nil
    }
}
