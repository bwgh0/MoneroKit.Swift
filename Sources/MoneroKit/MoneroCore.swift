import CMonero
import Combine
import Foundation
import HsToolKit

class MoneroCore {
    weak var delegate: MoneroCoreDelegate?

    private let globalEventQueue = DispatchQueue.global(qos: .userInteractive)
    private let refreshQueue = DispatchQueue(label: "io.horizontalsystems.monero_kit.core_refresh_queue", qos: .utility)

    private var wallet: MoneroWallet
    private var stateManager: SyncStateManager
    private var walletListener: WalletListener
    private var networkType: NetworkType = .mainnet
    private var walletManagerPointer: UnsafeMutableRawPointer?
    private var walletPointer: UnsafeMutableRawPointer? {
        didSet { walletGeneration = Self.nextWalletGeneration() }
    }
    /// Changes on every wallet open and close, unique across every kit in
    /// the process (a new kit for the same wallet never reuses one). A
    /// `PreparedTransaction` commits only in the open it was signed in.
    private var walletGeneration = MoneroCore.nextWalletGeneration()
    private static let walletGenerationLock = NSLock()
    private static var lastWalletGeneration = 0
    private static func nextWalletGeneration() -> Int {
        walletGenerationLock.lock()
        defer { walletGenerationLock.unlock() }
        lastWalletGeneration &+= 1
        return lastWalletGeneration
    }
    /// True once the wallet opened/recovered with status == 0. Gates the
    /// store-on-close in `stopCore()`: a wallet that never opened cleanly
    /// (corrupt cache, unreachable hardware device) must not serialize its
    /// empty in-memory state over a previously good cache file — that file
    /// is the only holder of per-transaction keys.
    private var walletOpenedCleanly = false
    /// wallet2's error text when a hardware wallet's open ended in an error
    /// state and the object was kept (see `openWallet`). Nil when the wallet
    /// opened cleanly, and for every other wallet source. The text of the
    /// open stays here: wallet2's own status changes with each later call.
    private(set) var deviceOpenError: String?
    private var cWalletPath: UnsafeMutablePointer<CChar>?
    /// The `.keys` file password: a random per-wallet secret the caller
    /// keeps outside the wallet files (the app keeps it in the Keychain).
    private var cWalletPassword: UnsafeMutablePointer<CChar>?
    /// The password that older builds used for this file (the wallet id,
    /// which is also the directory name). A file that opens only with it is
    /// re-keyed to `cWalletPassword` once it opens cleanly. Nil once the
    /// caller knows the file was re-keyed: from then on a file that opens
    /// with the wallet id was put there by someone else.
    private var cLegacyWalletPassword: UnsafeMutablePointer<CChar>?
    /// The primary address the caller keeps outside the wallet files (the
    /// app keeps it in the Keychain). A file that opens to another address
    /// is not this wallet's file and is not used.
    private let expectedPrimaryAddress: String?
    /// The primary address that `wallet` gives, as wallet2 makes it: a
    /// view-only wallet's own address, or the address of a wallet made from
    /// the seed. Nil for a hardware wallet and until known. Set by
    /// `prepare()` (see `addressFromCredentials()`).
    private(set) var credentialsPrimaryAddress: String?
    /// True while this core counts as an open wallet in `WalletFileGate`.
    private var holdsFileGate = false
    /// True once the open wallet's files open with `cWalletPassword` and
    /// not with the legacy password. Set by `prepare()`.
    private(set) var walletFileUsesPassword = false
    private let logger: Logger?
    private let moneroCoreLogLevel: Int32? // 0..4
    /// Keeps a send's commit alive through a stop: see `CommitGate`.
    private let commitGate = CommitGate { walletPointer in
        let t0 = Date()
        MONERO_Wallet_setOffline(walletPointer, true)
        NSLog("[MoneroCore] stop: wallet offline after %.0fms (no new node connection)", Date().timeIntervalSince(t0) * 1000)
    }
    private var restoreHeight: UInt64 = 0
    /// The caller found that this device (Trezor) wallet file scanned past
    /// a payment: see `resetOldDeviceFileScan`.
    private let rescanOldDeviceFile: Bool
    /// The wallet whose scan reset waits on the node, for `stopRequested()`.
    private var scanResetPointer: UnsafeMutableRawPointer?
    /// True from `stopRequested()` to `startRequested()`.
    private var stopAsked = false
    private let scanResetLock = NSLock()
    var account: UInt32
    var node: Node

    /// The actual refresh-from-block-height set by the C++ wallet (e.g. decoded from Polyseed birthday)
    var actualRefreshFromBlockHeight: UInt64 {
        guard let walletPtr = walletPointer else { return restoreHeight }
        return MONERO_Wallet_getRefreshFromBlockHeight(walletPtr)
    }

    private var transactions: [Transaction] = [] {
        didSet {
            globalEventQueue.async { [weak self] in
                guard let self else { return }
                delegate?.transactionsDidChange(transactions: transactions)
            }
        }
    }

    private var subAddresses: [SubAddress] = [] {
        didSet {
            globalEventQueue.async { [weak self] in
                guard let self else { return }
                delegate?.subAddresssesDidChange(subAddresses: subAddresses)
            }
        }
    }

    /// nil until the first read after the wallet opens, so that read always
    /// publishes. Until then the app shows the balance stored by the last
    /// run; a wallet emptied elsewhere reads 0, and a default of 0 here hid
    /// that change and kept the stale balance on screen.
    private var balance: Balance? {
        didSet {
            globalEventQueue.async { [weak self] in
                guard let self, let balance, oldValue != balance else { return }
                delegate?.balanceDidChange(balance: balance)
            }
        }
    }

    var state: WalletState {
        stateManager.state
    }

    var blockHeights: (UInt64, UInt64)? {
        stateManager.blockHeights
    }

    /// True when the wallet has no spend key (created from address + view key).
    /// Send / sign operations are rejected by wallet2 for view-only wallets.
    var isWatchOnly: Bool {
        guard let walletPtr = walletPointer else { return false }
        return MONERO_Wallet_watchOnly(walletPtr)
    }

    /// The wallet's private view key as a 64-char lowercase hex string, or
    /// nil if no wallet is currently open. Safe to expose — the view key
    /// alone cannot authorize spending.
    var secretViewKey: String? {
        guard let walletPtr = walletPointer else { return nil }
        return stringFromCString(MONERO_Wallet_secretViewKey(walletPtr))
    }

    /// Internal accessor for wallet pointer
    func getWalletPointer() -> UnsafeMutableRawPointer? {
        return walletPointer
    }

    init(wallet: MoneroWallet, account: UInt32, walletPath: String, walletPassword: String, legacyWalletPassword: String? = nil, expectedPrimaryAddress: String? = nil, node: Node, restoreHeight: UInt64, rescanOldDeviceFile: Bool = false, networkType: NetworkType, reachabilityManager: ReachabilityManager, logger: Logger?, moneroCoreLogLevel: Int32?) {
        self.wallet = wallet
        self.rescanOldDeviceFile = rescanOldDeviceFile
        self.account = account
        self.expectedPrimaryAddress = expectedPrimaryAddress.flatMap { $0.isEmpty ? nil : $0 }
        if case let .watch(address, _) = wallet, !address.isEmpty {
            credentialsPrimaryAddress = address
        }
        cWalletPath = strdup((walletPath as NSString).utf8String)
        cWalletPassword = strdup((walletPassword as NSString).utf8String)
        if let legacyWalletPassword, legacyWalletPassword != walletPassword {
            cLegacyWalletPassword = strdup((legacyWalletPassword as NSString).utf8String)
        }
        self.node = node
        self.restoreHeight = restoreHeight
        self.networkType = networkType
        self.logger = logger
        self.moneroCoreLogLevel = moneroCoreLogLevel
        stateManager = SyncStateManager(logger: logger, restoreHeight: restoreHeight, reachabilityManager: reachabilityManager)
        walletListener = WalletListener()
        walletManagerPointer = MONERO_WalletManagerFactory_getWalletManager()

        bindCallbacks()
    }

    /// Connect the state manager and wallet listener events to this core.
    /// `stopWalletServices()` clears them, so no callback runs against a
    /// closed wallet.
    private func bindCallbacks() {
        stateManager.onSyncStateChanged = { [weak self] in
            self?.onSyncStateChanged()
        }

        walletListener.onNewTransaction = { [weak self] in
            self?.startStateManager()
        }

        walletListener.onNewBlock = { [weak self] in
            self?.startStateManager()
        }
    }

    deinit {
        wallet.clear()
        releaseFileGate()

        // The passwords are secrets: zero them before the memory goes back.
        for ptr in [cWalletPassword, cLegacyWalletPassword].compactMap({ $0 }) {
            memset(ptr, 0, strlen(ptr))
            free(ptr)
        }
        if let ptr = cWalletPath { free(ptr) }
    }

    private func startStateManager() {
        guard let walletPointer, let cWalletPassword else { return }

        stateManager.start(walletPointer: walletPointer, cWalletPassword: cWalletPassword)
    }

    private func openWallet(migrate: Bool = true) throws {
        if let moneroCoreLogLevel {
            MONERO_WalletManagerFactory_setLogLevel(moneroCoreLogLevel)
        }

        guard let walletManagerPointer, let cWalletPath else { return }
        deviceOpenError = nil

        let walletExists = MONERO_WalletManager_walletExists(walletManagerPointer, cWalletPath)
        var recoveredWalletPtr: UnsafeMutableRawPointer?
        /// True when the file opened only with the legacy password.
        var openedWithLegacyPassword = false
        /// True when wallet2 made the wallet from `wallet` in this call.
        var madeFromCredentials = false

        if walletExists {
            // A re-key that a crash stopped left a backup: finish or undo it
            // before wallet2 reads the files.
            if let cWalletPassword {
                WalletFileRekey.recoverInterruptedRekey(files: walletFiles, password: cWalletPassword, legacyPassword: cLegacyWalletPassword, networkType: networkType, walletManager: walletManagerPointer)
            }

            // The address the file must open to. When the caller keeps none
            // yet, the credentials give it. Read before the file opens:
            // wallet2 runs one wallet at a time.
            let fileAddressCheck = expectedPrimaryAddress ?? addressFromCredentials()

            // Each try with the wrong password fails in load_keys, before
            // the cache loads, and writes nothing: closeWallet(store: false)
            // and wallet2's own close skip the store of a wallet whose open
            // failed.
            var openStatus: Int32 = 1
            for candidate in try passwordCandidates() {
                if let failedPtr = recoveredWalletPtr {
                    MONERO_WalletManager_closeWallet(walletManagerPointer, failedPtr, false)
                    recoveredWalletPtr = nil
                }
                recoveredWalletPtr = MONERO_WalletManager_openWallet(walletManagerPointer, cWalletPath, candidate.password, networkType.rawValue)
                openStatus = recoveredWalletPtr.map { MONERO_Wallet_status($0) } ?? 1
                openedWithLegacyPassword = candidate.isLegacy
                // A device wallet can fail after its keys decrypted (the
                // Trezor bridge is not up yet). Keep that object, as before.
                if openStatus == 0 { break }
                if case .trezor = wallet { break }
            }
            if openStatus == 0 {
                NSLog("[MoneroCore] Wallet opened with the \(openedWithLegacyPassword ? "legacy" : "wallet") password")
            }

            // A file that opens to another primary address than the caller
            // keeps is not this wallet's file (another app can write the
            // container). Never use it: it goes aside and the wallet is
            // made again from its credentials, as for an unreadable file.
            if openStatus == 0, let expectedPrimaryAddress = fileAddressCheck, let openedPtr = recoveredWalletPtr {
                let opened = stringFromCString(MONERO_Wallet_address(openedPtr, 0, 0)) ?? ""
                if opened != expectedPrimaryAddress {
                    NSLog("[MoneroCore] ERROR the wallet file opens to another address than this wallet's: not using it")
                    logger?.error("Wallet file opens to another address than this wallet's: not using it")
                    MONERO_WalletManager_closeWallet(walletManagerPointer, openedPtr, false)
                    recoveredWalletPtr = nil
                    openStatus = 1
                }
            }

            // wallet2's openWallet returns a non-null Wallet even when the
            // `.keys` file failed to load or decrypt — the error lives in
            // status() and the account keys stay default-constructed (all
            // zeros). Using that object anyway serves the null-key address
            // to the UI and burns anything sent to it. If we still hold the
            // credentials (every source except a hardware device), discard
            // the broken object, move the unreadable files aside, and
            // re-derive the wallet from the credentials — same keys, at
            // worst a rescan. The old files stay on disk: their cache holds
            // the per-tx keys (wallet2 encrypts it with a key from the
            // password the file opened with).
            var canRecreate: Bool {
                if case .trezor = wallet { return false }
                return true
            }
            if openStatus != 0, canRecreate {
                let msg = recoveredWalletPtr
                    .flatMap { stringFromCString(MONERO_Wallet_errorString($0)) } ?? "open returned null"
                NSLog("[MoneroCore] ERROR opening existing wallet (status=\(openStatus)): \(msg) — recreating from credentials")
                logger?.error("Error opening existing wallet (status=\(openStatus)): \(msg) — recreating from credentials")

                if let brokenPtr = recoveredWalletPtr {
                    // store=false: never let a keyless wallet object overwrite
                    // the on-disk files.
                    MONERO_WalletManager_closeWallet(walletManagerPointer, brokenPtr, false)
                    recoveredWalletPtr = nil
                }

                let walletDir = URL(fileURLWithPath: String(cString: cWalletPath)).deletingLastPathComponent()
                try Self.moveAside(walletDirectory: walletDir)
                try FileManager.default.createDirectory(at: walletDir, withIntermediateDirectories: true)

                openedWithLegacyPassword = false
                madeFromCredentials = true
                recoveredWalletPtr = try createWalletFromCredentials()
            }
        } else {
            madeFromCredentials = true
            recoveredWalletPtr = try createWalletFromCredentials()
        }

        guard let walletPtr = recoveredWalletPtr else {
            let errorCStr = MONERO_WalletManager_errorString(walletManagerPointer)
            let msg = stringFromCString(errorCStr) ?? "Unknown recovery error"
            NSLog("[MoneroCore] ERROR recovering wallet: \(msg)")
            logger?.error("Error recovering wallet: \(msg)")
            throw MoneroCoreError.walletStatusError(msg)
        }

        let walletStatus = MONERO_Wallet_status(walletPtr)
        if walletStatus != 0 {
            let errorCStr = MONERO_Wallet_errorString(walletPtr)
            let msg = stringFromCString(errorCStr) ?? "Unknown wallet error"
            NSLog("[MoneroCore] Wallet status after creation: status=\(walletStatus), error=\(msg)")
            logger?.error("Wallet status after creation: \(walletStatus) \(msg)")

            // Only a device-bound wallet may keep a pointer in an error
            // state: createWalletFromDevice legitimately returns one when
            // the Trezor bridge isn't reachable yet, and the object becomes
            // usable once the device session reconnects. For every software
            // source an error status means the keys are not the wallet's
            // keys — fail the open rather than expose a keyless wallet.
            guard case .trezor = wallet else {
                MONERO_WalletManager_closeWallet(walletManagerPointer, walletPtr, false)
                throw MoneroCoreError.walletStatusError(msg)
            }
            deviceOpenError = msg
        } else if case .trezor = wallet {} else {
            // Belt and suspenders: even with status 0, refuse to run a
            // software wallet whose keys read as zero — its receive address
            // would be the null-key address and funds sent there are burned.
            let viewKey = stringFromCString(MONERO_Wallet_secretViewKey(walletPtr))
            let primary = stringFromCString(MONERO_Wallet_address(walletPtr, 0, 0)) ?? ""
            if viewKey == NullKeyAddress.zeroSecretKey || NullKeyAddress.isNullKey(primary) {
                NSLog("[MoneroCore] ERROR wallet opened with null keys — refusing to use it")
                logger?.error("Wallet opened with null keys — refusing to use it")
                MONERO_WalletManager_closeWallet(walletManagerPointer, walletPtr, false)
                throw MoneroCoreError.walletStatusError("Wallet keys failed to load")
            }
            if madeFromCredentials { credentialsPrimaryAddress = primary }
        }

        walletOpenedCleanly = walletStatus == 0

        var usesPassword = !openedWithLegacyPassword
        if openedWithLegacyPassword, walletOpenedCleanly, migrate {
            switch migrateToWalletPassword(walletPtr: walletPtr) {
            case .rekeyed:
                usesPassword = true
            case .notStarted:
                break
            case .reverted:
                // The object can hold keys under the new password while the
                // files are back under the legacy one: a store through it
                // would write a cache that neither password opens. Open the
                // files again.
                MONERO_WalletManager_closeWallet(walletManagerPointer, walletPtr, false)
                walletOpenedCleanly = false
                try openWallet(migrate: false)
                return
            }
        }
        walletFileUsesPassword = usesPassword

        // Before the first refresh: wallet2 grows its address table at once
        // when the value goes up. Only for a wallet whose keys loaded: the
        // call computes keys from them.
        if walletOpenedCleanly, let lookahead = Self.subaddressLookaheadAfterOpen(for: wallet) {
            MONERO_Wallet_setSubaddressLookahead(walletPtr, lookahead.major, lookahead.minor)
        }
        // A device file made now scans every block with the larger table:
        // it never needs the rescan of `resetOldDeviceFileScan`.
        if walletOpenedCleanly, madeFromCredentials, case .trezor = wallet {
            Self.setDeviceScanMark(.done, walletPtr)
        }

        // Set wallet pointer immediately after recovery — address derivation
        // only needs the wallet2 object, not a daemon connection.
        walletPointer = walletPtr
        wallet.clear()

        // Don't NSLog the primary address — combined with the balance
        // log in updateBalance it produces an address+balance pair in
        // the unified system log, which is a deanonymization vector
        // if log access is ever compromised. Keep address derivation
        // for the sync path that does need it elsewhere.
        _ = stringFromCString(MONERO_Wallet_address(walletPtr, 0, 0))
    }

    /// The passwords to try on an existing `.keys` file, in order. The one
    /// that wallet2's password check accepts comes alone. When none passes
    /// the check, all come, current first, and the real open decides.
    /// Throws, and writes nothing, when the file is gone or cannot be read
    /// (its folder was removed while this Kit opened it): that is no answer
    /// about the password, so it must not lead to the move aside and the
    /// re-make below. A later start tries again.
    private func passwordCandidates() throws -> [(password: UnsafeMutablePointer<CChar>, isLegacy: Bool)] {
        guard let cWalletPassword else { return [] }
        var candidates = [(password: cWalletPassword, isLegacy: false)]
        if let cLegacyWalletPassword {
            candidates.append((password: cLegacyWalletPassword, isLegacy: true))
        }
        guard let walletManagerPointer, let keysPath = keysFilePath else { return candidates }
        for candidate in candidates {
            switch WalletFileRekey.checkPassword(candidate.password, keysPath: keysPath, walletManager: walletManagerPointer) {
            case .opens:
                return [candidate]
            case .doesNotOpen:
                continue
            case .unreadable:
                NSLog("[MoneroCore] ERROR the wallet file could not be read: not opening it now")
                logger?.error("Wallet file could not be read: not opening it now")
                throw MoneroCoreError.walletStatusError("Wallet keys failed to load")
            }
        }
        return candidates
    }

    private var keysFilePath: String? {
        cWalletPath.map { String(cString: $0) + ".keys" }
    }

    private var walletFiles: WalletFileRekey.Files {
        WalletFileRekey.Files(walletPath: cWalletPath.map { String(cString: $0) } ?? "")
    }

    /// Re-encrypt the files of a wallet that opened with the legacy
    /// password under `cWalletPassword` (see `WalletFileRekey`: the cache
    /// key comes from the password too, so wallet2 rewrites the keys file
    /// and the cache, and a backup covers a crash between the two). The
    /// caller must hold the new password somewhere safe before this runs.
    /// On failure nothing is lost: the legacy password still opens the
    /// files, and the next open tries again.
    private func migrateToWalletPassword(walletPtr: UnsafeMutableRawPointer) -> WalletFileRekey.Outcome {
        guard let cWalletPassword, let cLegacyWalletPassword, let walletManagerPointer else { return .notStarted }
        let outcome = WalletFileRekey.rekey(
            walletPtr: walletPtr,
            files: walletFiles,
            password: cWalletPassword,
            legacyPassword: cLegacyWalletPassword,
            walletManager: walletManagerPointer
        )
        logger?.info("Wallet password migration: \(outcome)")
        return outcome
    }

    /// Rename an unreadable wallet directory to `<name>.unreadable-<time>`
    /// next to it. Nothing is deleted: the directory goes with its wallet
    /// when the wallet's cache is removed.
    static func moveAside(walletDirectory: URL) throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: walletDirectory.path) else { return }
        let stamp = Int(Date().timeIntervalSince1970 * 1000)
        var target = walletDirectory.deletingLastPathComponent()
            .appendingPathComponent("\(walletDirectory.lastPathComponent).unreadable-\(stamp)")
        var suffix = 1
        while fm.fileExists(atPath: target.path) {
            target = walletDirectory.deletingLastPathComponent()
                .appendingPathComponent("\(walletDirectory.lastPathComponent).unreadable-\(stamp)-\(suffix)")
            suffix += 1
        }
        try fm.moveItem(at: walletDirectory, to: target)
    }

    /// The primary address of a wallet made from the credentials alone,
    /// cached in `credentialsPrimaryAddress`. For a seed, wallet2 makes the
    /// wallet with the same call that makes the real one, so the address is
    /// the one the seed opens to. The path is empty: wallet2 then keeps the
    /// wallet in memory and writes no keys file, cache or address file
    /// (wallet2::generate stores only to a named path). The password is a
    /// random one, zeroed after use, never the wallet's own. Nil for a
    /// hardware wallet, or when wallet2 fails. Call while no other wallet is
    /// open: wallet2 runs one at a time.
    func addressFromCredentials() -> String? {
        if let credentialsPrimaryAddress { return credentialsPrimaryAddress }
        switch wallet {
        case .watch, .trezor:
            return nil
        case let .bip39(seed, _), let .legacy(seed, _), let .polyseed(seed, _):
            guard !seed.isEmpty else { return nil }
        }
        guard let walletManagerPointer else { return nil }
        var random = SystemRandomNumberGenerator()
        let hex = (0..<32).map { _ in String(format: "%02x", UInt8.random(in: .min ... .max, using: &random)) }.joined()
        guard let password = strdup(hex) else { return nil }
        defer {
            memset(password, 0, strlen(password))
            free(password)
        }
        let made = try? "".withCString { try createWalletFromCredentials(at: $0, password: UnsafePointer(password)) }
        guard let ptr = made ?? nil else {
            NSLog("[MoneroCore] The address check could not make a wallet from the credentials")
            return nil
        }
        let status = MONERO_Wallet_status(ptr)
        let address = stringFromCString(MONERO_Wallet_address(ptr, 0, 0)) ?? ""
        MONERO_WalletManager_closeWallet(walletManagerPointer, ptr, false)
        guard status == 0, !address.isEmpty, !NullKeyAddress.isNullKey(address) else {
            NSLog("[MoneroCore] The address check could not read an address from the credentials (status=\(status))")
            return nil
        }
        credentialsPrimaryAddress = address
        return address
    }

    /// Create the wallet2 files at `path` (default `cWalletPath`) with
    /// `password` (default `cWalletPassword`) from the in-memory
    /// credentials. Callable only while `wallet` still holds them (before
    /// `wallet.clear()` runs at the end of a successful open).
    private func createWalletFromCredentials(at path: UnsafePointer<CChar>? = nil, password: UnsafePointer<CChar>? = nil) throws -> UnsafeMutableRawPointer? {
        guard let walletManagerPointer, let cWalletPath = path ?? UnsafePointer(cWalletPath) else { return nil }
        let cWalletPassword = password ?? UnsafePointer(self.cWalletPassword)

        var recoveredWalletPtr: UnsafeMutableRawPointer?

        switch wallet {
        case let .bip39(mnemonic, passphrase):
            // An empty list derives PBKDF2("") — the same wallet on every
            // phone, so anyone could spend from it.
            guard !Self.isEmptySeed(mnemonic) else { throw MoneroKitError.invalidSeed }
            // Recover directly from the derived spend key instead of going
            // spend key → 25 words → wallet2 words_to_bytes → spend key.
            // The words leg ran through Wallet::bytesToWords, a fork addition
            // the current library builds stub out to return "" — the empty
            // mnemonic made wallet2's recovery fail and every BIP39 wallet
            // came up keyless (the null-address burn bug).
            // `recoverDeterministicWalletFromSpendKey` calls
            // wallet2::generate(spendkey, recover=true), the exact operation
            // a 25-word restore performs after decoding, so keys are
            // identical to what the words path produced when it worked.
            let spendKeyHex = try spendKeyHexFromBip39(mnemonic: mnemonic, passphrase: passphrase)

            recoveredWalletPtr = MONERO_WalletManager_createDeterministicWalletFromSpendKey(
                walletManagerPointer,
                cWalletPath,
                cWalletPassword,
                "English",
                networkType.rawValue,
                restoreHeight,
                (spendKeyHex as NSString).utf8String,
                1
            )

        case let .legacy(mnemonic, passphrase):
            guard !Self.isEmptySeed(mnemonic) else { throw MoneroKitError.invalidSeed }
            // NFC: wallet2 matches words byte for byte against its NFC word
            // lists. NFKD split accented, umlauted, dakuten and й/ё letters,
            // so Spanish, German, Japanese and Russian restores with such a
            // word failed.
            let seed = mnemonic.joined(separator: " ").precomposedStringWithCanonicalMapping

            recoveredWalletPtr = MONERO_WalletManager_recoveryWallet(
                walletManagerPointer,
                cWalletPath,
                cWalletPassword,
                (seed as NSString).utf8String,
                networkType.rawValue,
                restoreHeight,
                1,
                passphrase
            )

        case let .polyseed(mnemonic, passphrase):
            guard !Self.isEmptySeed(mnemonic) else { throw MoneroKitError.invalidSeed }
            let seed = mnemonic.joined(separator: " ").decomposedStringWithCompatibilityMapping

            recoveredWalletPtr = MONERO_WalletManager_createWalletFromPolyseed(
                walletManagerPointer,
                cWalletPath,
                cWalletPassword,
                networkType.rawValue,
                (seed as NSString).utf8String,
                passphrase,
                false,
                restoreHeight,
                1
            )

        case let .watch(address, viewKey):
            recoveredWalletPtr = MONERO_WalletManager_createWalletFromKeys(
                walletManagerPointer,
                cWalletPath,
                cWalletPassword,
                "",
                networkType.rawValue,
                restoreHeight,
                (address as NSString).utf8String,
                (viewKey as NSString).utf8String,
                "",
                1
            )

        case let .trezor(deviceName):
            recoveredWalletPtr = MONERO_WalletManager_createWalletFromDevice(
                walletManagerPointer,
                cWalletPath,
                cWalletPassword,
                networkType.rawValue,
                (deviceName as NSString).utf8String,
                restoreHeight,
                Self.deviceSubaddressLookaheadArgument,
                "",
                "",
                1
            )
        }

        return recoveredWalletPtr
    }

    /// wallet2's subaddress lookahead of a device (Trezor) wallet: accounts
    /// and addresses past the last used one that the scan knows. Receive
    /// makes addresses on the view wallet (50 x 200) and stops 190 past the
    /// last paid one, so the device wallet needs 200 too. With wallet2's own
    /// 5 x 20 it never saw a payment to an address 20 or more places ahead,
    /// and no Trezor send could spend it. A Trezor wallet holds the view
    /// key, so wallet2 computes these keys on the phone: no device prompt.
    /// Keep the second number at 200 or less: at create wallet2 takes a
    /// value above its default before the keys exist.
    static let deviceSubaddressLookahead: (major: UInt32, minor: UInt32) = (5, 200)

    /// The value for `MONERO_WalletManager_createWalletFromDevice`.
    static var deviceSubaddressLookaheadArgument: String {
        "\(deviceSubaddressLookahead.major):\(deviceSubaddressLookahead.minor)"
    }

    /// The lookahead to set after each open, or nil to keep wallet2's. The
    /// keys file of a device wallet made before this rule holds 5 x 20, and
    /// wallet2 reads that at each open.
    static func subaddressLookaheadAfterOpen(for wallet: MoneroWallet) -> (major: UInt32, minor: UInt32)? {
        if case .trezor = wallet { return deviceSubaddressLookahead }
        return nil
    }

    /// The second number of wallet2's own lookahead of a device wallet
    /// (5 x 20). A file made with it always knew the addresses 0...19, so
    /// it can only have missed a payment to address 20 or above.
    static let oldDeviceSubaddressLookaheadMinor = 20

    /// wallet2 cache attribute of a device wallet file. `done`: every block
    /// that the file scanned, it scanned with the 5 x 200 table. `reset`:
    /// the same, after the one rescan, and the key images of the device are
    /// owed again. No value: a file from before the 5 x 200 lookahead that
    /// was not scanned again. The attribute is part of the cache file, so
    /// it reaches the disk in the same write as the scan state it describes.
    static let deviceScanMarkKey = "one.monero.deviceLookahead"

    enum DeviceScanMark: String {
        case reset
        case done
    }

    static func deviceScanMark(_ walletPtr: UnsafeMutableRawPointer) -> DeviceScanMark? {
        DeviceScanMark(rawValue: stringFromCString(MONERO_Wallet_getCacheAttribute(walletPtr, deviceScanMarkKey)) ?? "")
    }

    @discardableResult
    static func setDeviceScanMark(_ mark: DeviceScanMark, _ walletPtr: UnsafeMutableRawPointer) -> Bool {
        MONERO_Wallet_setCacheAttribute(walletPtr, deviceScanMarkKey, mark.rawValue)
    }

    /// True when the view wallet holds a confirmed payment that a device
    /// wallet file with wallet2's old lookahead scanned past: its address
    /// is 20 or above, its block is one that the file scanned (from
    /// `refreshHeight` up to below `scannedHeight`), and the file's history
    /// (`held`: every transaction hash that wallet2 lists) does not have it.
    static func deviceFileMisses(_ payments: [ViewWalletPayment], held: Set<String>, refreshHeight: UInt64, scannedHeight: UInt64) -> Bool {
        payments.contains { payment in
            payment.addressIndex >= oldDeviceSubaddressLookaheadMinor
                && payment.height > 0 && payment.height >= refreshHeight && payment.height < scannedHeight
                && !held.contains(payment.hash)
        }
    }

    /// True when the open device (Trezor) wallet file needs the one rescan:
    /// it has no scan mark, and it lacks one of `payments` (see
    /// `deviceFileMisses`). False for every other wallet. Call it when the
    /// wallet is synced.
    func deviceWalletMisses(_ payments: [ViewWalletPayment]) -> Bool {
        guard walletOpenedCleanly, case .trezor = wallet, let walletPtr = walletPointer, !payments.isEmpty,
              Self.deviceScanMark(walletPtr) == nil else { return false }
        // The height first: a block scanned after this read only adds to
        // the history that is read next.
        let scannedHeight = MONERO_Wallet_blockChainHeight(walletPtr)
        var held = Set<String>()
        // On the refresh queue: `fetchTransactions` rebuilds the same
        // wallet2 history list there, and a rebuild frees its entries.
        refreshQueue.sync {
            let history = MONERO_Wallet_history(walletPtr)
            MONERO_TransactionHistory_refresh(history)
            for i in 0 ..< MONERO_TransactionHistory_count(history) {
                let info = MONERO_TransactionHistory_transaction(history, i)
                if let hash = stringFromCString(MONERO_TransactionInfo_hash(info)) { held.insert(hash) }
            }
        }
        return Self.deviceFileMisses(payments, held: held,
                                     refreshHeight: MONERO_Wallet_getRefreshFromBlockHeight(walletPtr), scannedHeight: scannedHeight)
    }

    /// True when the open device wallet was scanned again and no key image
    /// sync worked since: wallet2 dropped the key images with the scan
    /// state, so the balance counts spent outputs until the device gives
    /// them again.
    var deviceKeyImagesOwed: Bool {
        guard case .trezor = wallet, let walletPtr = walletPointer else { return false }
        return Self.deviceScanMark(walletPtr) == .reset
    }

    /// True when the file scanned at least one block from its refresh height on.
    static func deviceFileScannedBlocks(scannedHeight: UInt64, refreshHeight: UInt64) -> Bool {
        scannedHeight > 1 && scannedHeight > refreshHeight
    }

    /// The one rescan of a device (Trezor) wallet file from before the
    /// 5 x 200 lookahead. Such a file scanned past a payment to an address
    /// 20 or more places ahead, and wallet2 never looks at a scanned block
    /// again. The caller asks for it (`rescanOldDeviceFile`) after
    /// `deviceWalletMisses` said yes.
    ///
    /// wallet2's soft rescan forgets the scanned blocks, the outputs and
    /// the key images. It keeps the tx keys of past sends, the labels, the
    /// notes and the address table. With refresh off, `rescanBlockchain`
    /// runs in this call and no other refresh can take its rescan flag;
    /// its block loop does not run (monero_c's wallet2 pulls no blocks
    /// while refresh is off), so it only pulls block hashes up to the
    /// refresh height. The refresh thread then scans from there, with the
    /// progress that every first sync shows.
    ///
    /// wallet2 skips the whole call, with no error, when the node is not
    /// reachable. So the proof of the reset is the scanned height: only a
    /// reset makes it lower. The mark is set after that proof and stored
    /// in the same cache write as the reset state. Until that write a kill
    /// leaves the old file, and the next session asks again.
    private func resetOldDeviceFileScan(_ walletPtr: UnsafeMutableRawPointer) {
        guard rescanOldDeviceFile, walletOpenedCleanly, case .trezor = wallet,
              Self.deviceScanMark(walletPtr) == nil else { return }
        let before = MONERO_Wallet_blockChainHeight(walletPtr)
        let refreshHeight = MONERO_Wallet_getRefreshFromBlockHeight(walletPtr)
        guard Self.deviceFileScannedBlocks(scannedHeight: before, refreshHeight: refreshHeight) else {
            // No scanned block: nothing to scan again.
            Self.setDeviceScanMark(.done, walletPtr)
            return
        }
        let mayStart: Bool = scanResetLock.withLock {
            guard !stopAsked else { return false }
            scanResetPointer = walletPtr
            return true
        }
        guard mayStart else { return }
        MONERO_Wallet_pauseRefresh(walletPtr)
        _ = MONERO_Wallet_rescanBlockchain(walletPtr)
        scanResetLock.withLock { scanResetPointer = nil }
        let after = MONERO_Wallet_blockChainHeight(walletPtr)
        guard after < before else {
            NSLog("[MoneroCore] Device wallet scan not reset (the node gave no answer); the next session asks again")
            logger?.info("Device wallet scan not reset: the node gave no answer")
            return
        }
        Self.setDeviceScanMark(.reset, walletPtr)
        let stored = MONERO_Wallet_store(walletPtr, cWalletPath)
        NSLog("[MoneroCore] Device wallet scan reset for the larger address table: height %llu -> %llu (stored=\(stored))", before, after)
        logger?.info("Device wallet scan reset for the larger address table: height \(before) -> \(after), stored=\(stored)")
    }

    /// Connect wallet to daemon. Requires wallet to be opened first via openWallet().
    /// This is the slow part — network connection to the remote node.
    private func connectDaemon() {
        guard let walletPtr = walletPointer else { return }

        let cDaemonAddress = strdup((node.url.absoluteString as NSString).utf8String)
        let cDaemonLogin = strdup(((node.login ?? "") as NSString).utf8String)
        let cDaemonPassword = strdup(((node.password ?? "") as NSString).utf8String)
        let cProxy = strdup(((node.proxy ?? "") as NSString).utf8String)
        // use_ssl=true makes wallet2 demand a certificate-verified TLS
        // connection (fail closed); use_ssl=false keeps wallet2's autodetect
        // (TLS first, peer never verified, plain only if the node offers no
        // TLS). iOS has no system CA store OpenSSL can read, so verification
        // runs against the bundled roots via MONERO_TLS_CA_FILE.
        //
        // Only requireVerifiedTLS turns verification on, never the https
        // scheme alone: public https nodes such as nodes.hashvault.pro and
        // node.sethforprivacy.com serve monerod's self-signed certificate,
        // and verification drops them (wallet2 v0.18.5 release 4, simulator:
        // autodetect reaches all three https default nodes, use_ssl=true
        // with the bundled roots reaches only node.monero.one).
        let useSSL = node.requireVerifiedTLS
        if useSSL, let caPath = TLSRoots.bundledPEMPath {
            setenv("MONERO_TLS_CA_FILE", caPath, 1)
        }
        NSLog("[MoneroCore] Initializing wallet with daemon: \(node.url.absoluteString), useSSL=\(useSSL), proxy=\(node.proxy ?? "none")")
        let initSuccess = MONERO_Wallet_init(walletPtr, cDaemonAddress, 0, cDaemonLogin, cDaemonPassword, useSSL, false, cProxy)
        free(cProxy)
        guard initSuccess else {
            let errorCStr = MONERO_Wallet_errorString(walletPtr)
            let msg = stringFromCString(errorCStr) ?? "Unknown daemon init error"
            NSLog("[MoneroCore] ERROR initializing wallet with daemon: \(msg)")
            logger?.error("Error initializing wallet with daemon: \(msg)")
            return
        }
        NSLog("[MoneroCore] Wallet initialized successfully with daemon, self=\(Unmanaged.passUnretained(self).toOpaque())")

        // wallet2 reads a wallet with no synced blocks (a cache stored
        // before the first sync, e.g. the app was killed during a
        // restore) as a brand new wallet, and init moves its refresh
        // height to the daemon tip. The scan then starts at the tip and
        // misses every earlier transaction. Put the saved restore height
        // back before the refresh thread starts.
        let chainHeight = MONERO_Wallet_blockChainHeight(walletPtr)
        let refreshHeight = MONERO_Wallet_getRefreshFromBlockHeight(walletPtr)
        if let height = Self.refreshHeightAfterInit(blockChainHeight: chainHeight, refreshHeight: refreshHeight, restoreHeight: restoreHeight) {
            NSLog("[MoneroCore] Wallet has no synced blocks, refresh height %llu moved by init, restoring %llu", refreshHeight, height)
            logger?.info("Wallet has no synced blocks: restored the refresh height \(height) (init set \(refreshHeight))")
            MONERO_Wallet_setRefreshFromBlockHeight(walletPtr, height)
        }

        MONERO_Wallet_setTrustedDaemon(walletPtr, node.isTrusted)

        resetOldDeviceFileScan(walletPtr)
    }

    /// The refresh height to set after `MONERO_Wallet_init`, or nil when
    /// init left it alone. A wallet whose cache holds at most the genesis
    /// block scans from its saved restore height, never from the tip that
    /// wallet2's new-wallet rule picks.
    static func refreshHeightAfterInit(blockChainHeight: UInt64, refreshHeight: UInt64, restoreHeight: UInt64) -> UInt64? {
        guard blockChainHeight <= 1, refreshHeight != restoreHeight else { return nil }
        return restoreHeight
    }

    private func onSyncStateChanged() {
        // Early exit if wallet is already closed to prevent use-after-free
        guard walletPointer != nil else { return }

        globalEventQueue.async { [weak self] in
            guard let self else { return }
            delegate?.walletStateDidChange(state: state)
        }

        switch state {
        case .connecting, .notSynced: ()

        case .synced:
            // Stop polling only. `stop()` here also paused wallet2's refresh
            // and cleared this callback, so an open synced wallet never saw
            // another block and its confirmations froze.
            stateManager.stopPolling()
            refreshQueue.async { [weak self] in
                self?.refresh()
                self?.stateManager.walletStored()
            }

        case .syncing:
            if stateManager.chunkOfBlocksSynced {
                refreshQueue.async { [weak self] in
                    self?.refresh(isSyncChunk: true)
                    self?.stateManager.walletStored()
                }
            }

        case let .idle(daemonReachable):
            if daemonReachable {
                startWalletServices()
            } else {
                stopWalletServices()
                // The wallet stays open while the network is down. Bind the
                // callbacks again, or the .idle(daemonReachable: true) of the
                // returning network never reaches this switch and the wallet
                // never syncs again.
                bindCallbacks()
            }
        }
    }

    private func storeWallet(walletPointer: UnsafeMutableRawPointer) {
        _ = MONERO_Wallet_store(walletPointer, cWalletPath)
    }

    private func updateBalance(walletPointer: UnsafeMutableRawPointer) {
        let allBalance = MONERO_Wallet_balance(walletPointer, account)
        let unlocked = MONERO_Wallet_unlockedBalance(walletPointer, account)
        // Intentionally no NSLog of balance values. See note in
        // setupWalletKit re: address+balance correlation in syslog.
        balance = Balance(all: allBalance, unlocked: unlocked)
    }

    private func fetchSubaddresses(walletPointer: UnsafeMutableRawPointer) {
        let fetchedAddresses = walletSubaddresses(walletPointer: walletPointer)

        // Don't propagate if C++ returned no valid addresses — it's not ready yet
        guard !fetchedAddresses.isEmpty else { return }
        subAddresses = fetchedAddresses
    }

    /// The open wallet's subaddresses as wallet2 derives them. Empty when
    /// no wallet is open. Call on the lifecycle queue.
    func walletSubaddresses() -> [SubAddress] {
        guard let walletPointer else { return [] }
        return walletSubaddresses(walletPointer: walletPointer)
    }

    private func walletSubaddresses(walletPointer: UnsafeMutableRawPointer) -> [SubAddress] {
        var fetchedAddresses: [SubAddress] = []
        let count = MONERO_Wallet_numSubaddresses(walletPointer, account)

        for i in 0 ..< count {
            // The null-key check keeps a keyless wallet2 object (keys file
            // never loaded) from pushing the burn address into storage —
            // it base58-encodes as a non-empty, superficially valid string.
            if let address = stringFromCString(MONERO_Wallet_address(walletPointer, UInt64(account), UInt64(i))),
               !address.isEmpty, !NullKeyAddress.isNullKey(address) {
                let label = stringFromCString(MONERO_Wallet_getSubaddressLabel(walletPointer, account, UInt32(i))) ?? ""
                fetchedAddresses.append(.init(address: address, index: i, label: label))
            }
        }
        return fetchedAddresses
    }

    private func fetchTransactions(walletPointer: UnsafeMutableRawPointer, skipNotes: Bool = false) {
        let historyPtr = MONERO_Wallet_history(walletPointer)
        MONERO_TransactionHistory_refresh(historyPtr)

        let count = MONERO_TransactionHistory_count(historyPtr)
        var fetchedTransactions: [Transaction] = []

        for i in 0 ..< count {
            let txInfoPtr = MONERO_TransactionHistory_transaction(historyPtr, i)

            guard let direction = Transaction.Direction(rawValue: MONERO_TransactionInfo_direction(txInfoPtr)) else { continue }
            let hash = stringFromCString(MONERO_TransactionInfo_hash(txInfoPtr)) ?? "N/A"

            var transfers: [Transfer] = []
            let transferCount = MONERO_TransactionInfo_transfers_count(txInfoPtr)

            if transferCount > 0 {
                for j in 0 ..< transferCount {
                    let transferAmount = MONERO_TransactionInfo_transfers_amount(txInfoPtr, j)
                    let address = stringFromCString(MONERO_TransactionInfo_transfers_address(txInfoPtr, j)) ?? ""
                    transfers.append(Transfer(address: address, amount: transferAmount))
                }
            }

            var subaddrIndices: [Int] = []
            if let subaddrIndicesStr = stringFromCString(MONERO_TransactionInfo_subaddrIndex(txInfoPtr, " ")) {
                subaddrIndices = subaddrIndicesStr.split(separator: " ").compactMap { Int($0) }
            }

            var note: String?
            if !skipNotes {
                note = stringFromCString(MONERO_Wallet_getUserNote(walletPointer, hash))
                if let _note = note, _note.isEmpty { note = nil }
            }

            let transaction = Transaction(
                direction: direction,
                isPending: MONERO_TransactionInfo_isPending(txInfoPtr),
                isFailed: MONERO_TransactionInfo_isFailed(txInfoPtr),
                amount: MONERO_TransactionInfo_amount(txInfoPtr),
                fee: MONERO_TransactionInfo_fee(txInfoPtr),
                subaddrIndices: subaddrIndices,
                subaddrAccount: MONERO_TransactionInfo_subaddrAccount(txInfoPtr),
                blockHeight: MONERO_TransactionInfo_blockHeight(txInfoPtr),
                confirmations: MONERO_TransactionInfo_confirmations(txInfoPtr),
                hash: hash,
                timestamp: Date(timeIntervalSince1970: TimeInterval(MONERO_TransactionInfo_timestamp(txInfoPtr))),
                note: note,
                transfers: transfers
            )

            if transaction.subaddrAccount == account {
                fetchedTransactions.append(transaction)
            }
        }

        transactions = fetchedTransactions.sorted(by: { $0.timestamp > $1.timestamp })

        // Biggest number of confirmations amoung unconfirmed (less than 10 blocks) transactions
        var biggestConfirmations: UInt64 = 0
        var hasUnconfirmedTransactions = false

        for transaction in transactions {
            if transaction.confirmations >= Kit.confirmationsThreshold {
                continue
            }

            if transaction.confirmations > biggestConfirmations {
                biggestConfirmations = transaction.confirmations
                hasUnconfirmedTransactions = true
            }
        }

        if hasUnconfirmedTransactions, biggestConfirmations < Kit.confirmationsThreshold,
           stateManager.walletHeight >= biggestConfirmations {
            walletListener.setLockedBalanceHeight(height: stateManager.walletHeight - biggestConfirmations)
        }
    }

    private func startCore() {
        guard walletPointer == nil else { return }
        // wallet2 runs one wallet at a time: wait for a re-key of another
        // wallet's files to end (`Kit.rekeyWalletFile`).
        if !holdsFileGate {
            WalletFileGate.shared.beginWalletOpen()
            holdsFileGate = true
        }
        defer {
            if walletPointer == nil { releaseFileGate() }
        }
        do {
            try openWallet()

            // After wallet is open, read the actual refresh height set by the C++ library.
            // For Polyseed wallets this is the decoded birthday — use it instead of whatever
            // was passed in, so progress calculations and UI display are correct.
            if let wp = walletPointer {
                let cppHeight = MONERO_Wallet_getRefreshFromBlockHeight(wp)
                if cppHeight > 0 && cppHeight != restoreHeight {
                    #if DEBUG
                    NSLog("[MoneroCore] C++ refreshFromBlockHeight=%llu (was %llu), updating", cppHeight, restoreHeight)
                    #endif
                    restoreHeight = cppHeight
                    stateManager.updateRestoreHeight(cppHeight)
                    delegate?.restoreHeightUpdated(height: cppHeight)
                }
            }
        } catch {
            stateManager.state = .notSynced(error: .startError(error.localizedDescription))
        }
    }

    private func stopCore() {
        guard let wmp = walletManagerPointer, let wp = walletPointer else { return }

        NSLog("[MoneroCore] stopCore() called - closing wallet, self=\(Unmanaged.passUnretained(self).toOpaque())")
        let t0 = Date()
        // Store on close for cleanly-opened wallets. Tx keys created since
        // the last chunk store (up to 2000 blocks / anything sent while
        // synced) live only in memory until a store — closing without one
        // silently discards them, and tx keys are not reconstructible by a
        // rescan.
        //
        // Never let closeWallet do the store itself: WalletImpl::close(true)
        // calls wallet2::store() with no lock while wallet2's own refresh
        // thread may still be processing blocks, and serializing the hash
        // chain under a concurrent mutation crashed on wallet switch during
        // sync (SIGSEGV in do_serialize_container<deque<crypto::hash>> from
        // close(bool)). MONERO_Wallet_store goes through WalletImpl::store,
        // whose LOCK_REFRESH stops the in-flight cycle, takes both refresh
        // mutexes and stores under them. Pausing first keeps LOCK_REFRESH
        // from restarting the refresh thread when it leaves scope.
        MONERO_Wallet_pauseRefresh(wp)
        var stored = false
        if walletOpenedCleanly {
            stored = MONERO_Wallet_store(wp, cWalletPath)
            if !stored {
                let err = stringFromCString(MONERO_Wallet_errorString(wp)) ?? "unknown"
                NSLog("[MoneroCore] store before close failed: \(err)")
            }
        }
        MONERO_WalletManager_closeWallet(wmp, wp, false)
        let ms = Date().timeIntervalSince(t0) * 1000
        NSLog("[MoneroCore] closeWallet returned after %.0fms (stored=\(stored))", ms)
        walletPointer = nil
        walletOpenedCleanly = false
        releaseFileGate()
    }

    private func releaseFileGate() {
        guard holdsFileGate else { return }
        holdsFileGate = false
        WalletFileGate.shared.endWalletOpen()
    }

    private func startWalletServices() {
        guard let walletPointer else { return }

        stateManager.state = .connecting(waiting: false)

        startStateManager()
        walletListener.start(walletPointer: walletPointer)
    }

    private func stopWalletServices() {
        NSLog("[MoneroCore] stopWalletServices() called, self=\(Unmanaged.passUnretained(self).toOpaque())")

        // Stop wallet listener first
        let t1 = Date()
        walletListener.stop()
        NSLog("[MoneroCore] walletListener.stop() took %.0fms", Date().timeIntervalSince(t1) * 1000)

        // Stop state manager (this cancels timers, drains its own queue/worker,
        // and clears the onSyncStateChanged callback).
        let t2 = Date()
        stateManager.stop()
        NSLog("[MoneroCore] stateManager.stop() took %.0fms", Date().timeIntervalSince(t2) * 1000)

        // Drain refreshQueue before stopCore() frees the wallet pointer.
        // onSyncStateChanged dispatches `self?.refresh()` onto refreshQueue,
        // which captures walletPtr at the top of the block and uses it
        // through updateBalance/fetchSubaddresses/fetchTransactions/
        // storeWallet. Without this barrier, a refresh in flight can still
        // be mid-store when closeWallet frees the pointer, and
        // WalletImpl::store's call_befor_die destructor reads the freed
        // wallet object and crashes on dereference.
        let t4 = Date()
        refreshQueue.sync(flags: .barrier) { }
        NSLog("[MoneroCore] refreshQueue barrier took %.0fms", Date().timeIntervalSince(t4) * 1000)
    }

    /// Abort the daemon request in flight before anything waits on it.
    ///
    /// wallet2's refresh holds its daemon RPC mutex for a whole
    /// getblocks.bin request. On a silent node the read ends only at the
    /// 3 min 30 s idle timeout, and the stop waits for it: the state
    /// manager's worker sits on the same mutex in daemonBlockChainHeight,
    /// and the store and closeWallet in stopCore() wait for the refresh.
    /// wallet2::shutdown() wakes the blocked read at once and takes no
    /// lock. It is sticky (the wallet never reconnects), so only stop()
    /// calls it, on the path that always ends in closeWallet. Never call
    /// it from stopWalletServices(): the network-down path runs that and
    /// keeps the wallet open. Store and close make no daemon request and
    /// still work after it.
    ///
    /// The listener stops first, so no new block restarts polling, and
    /// polling stops before the abort, so the failed requests it causes
    /// never publish an error state for a wallet that is closing. Both
    /// stops are quick and stopWalletServices() repeats them as no-ops.
    private func abortDaemonRequests() {
        guard let walletPointer else { return }
        walletListener.stop()
        stateManager.stopPolling()
        let t0 = Date()
        MONERO_Wallet_abortDaemonRequests(walletPointer)
        NSLog("[MoneroCore] abortDaemonRequests took %.0fms", Date().timeIntervalSince(t0) * 1000)
    }

    /// Open the wallet without connecting to daemon or starting services.
    /// After this, walletPointer is set and address derivation works.
    func prepare() {
        guard walletManagerPointer != nil else {
            logger?.error("Error: Could not get WalletManager instance.")
            return
        }

        stateManager.validateReachable()
        startCore()
    }

    /// Connect to the daemon node. Call after prepare() and address derivation.
    /// This is the slow part — network roundtrip to the remote node.
    func connectToDaemon() {
        connectDaemon()
    }

    /// Start the refresh thread and state polling. Must call connectToDaemon() first.
    func startServices() {
        startWalletServices()
    }

    func start() {
        prepare()
        connectToDaemon()
        startServices()
    }

    func stop() {
        NSLog("[MoneroCore] stop() called, self=\(Unmanaged.passUnretained(self).toOpaque())")
        abortDaemonRequests()
        // A stop asked for during a send started a helper that turns the
        // wallet offline. It ends right after the abort; wait for it before
        // the wallet closes.
        commitGate.waitForHelper()
        stopWalletServices()
        stopCore()
    }

    /// A stop was asked for. Called on the caller's thread, before the stop
    /// queues behind a send's commit; returns at once. See `CommitGate`.
    func stopRequested() {
        commitGate.close()
        // A scan reset in flight waits on the node, and the stop queues
        // behind it: wake it as `stop()` wakes a refresh. The abort is
        // sticky, and this path always ends in closeWallet. The lock keeps
        // the wallet open for this call: the reset gives the pointer back
        // under the same lock before anything can close the wallet.
        scanResetLock.withLock {
            stopAsked = true
            guard let scanResetPointer else { return }
            MONERO_Wallet_abortDaemonRequests(scanResetPointer)
        }
    }

    /// A new start: sends go through again.
    func startRequested() {
        commitGate.reopen()
        scanResetLock.withLock { stopAsked = false }
    }

    func refresh(isSyncChunk: Bool = false) {
        guard let walletPtr = walletPointer else { return }
        updateBalance(walletPointer: walletPtr)
        fetchSubaddresses(walletPointer: walletPtr)
        fetchTransactions(walletPointer: walletPtr, skipNotes: isSyncChunk)
        storeWallet(walletPointer: walletPtr)
    }

    /// Restart sync state manager to check for new blocks
    /// Call this after pull-to-refresh or background wake to detect new blockchain activity
    func startSync() {
        // Only restart if wallet is open
        guard let walletPtr = walletPointer else { return }

        // Kick off wallet2's background refresh to actually download new blocks
        MONERO_Wallet_startRefresh(walletPtr)

        // Restart the state manager to poll sync progress
        startStateManager()
    }

    /// Pause sync — stops refresh thread and state manager polling
    /// Unlike stop(), this preserves pointers and callbacks so sync can resume
    func pauseSync() {
        guard let walletPtr = walletPointer else { return }
        MONERO_Wallet_pauseRefresh(walletPtr)
        stateManager.pause()
    }

    func setConnectingState(waiting: Bool) {
        stateManager.state = .connecting(waiting: waiting)
    }

    func address(index: Int) -> String {
        guard let walletPtr = walletPointer else { return "" }
        return stringFromCString(MONERO_Wallet_address(walletPtr, UInt64(account), UInt64(index))) ?? ""
    }

    /// Returns the per-transaction secret key for `txId`. Combined with the
    /// recipient address, this lets anyone verify the payment with
    /// wallet2's `check_tx_key` without exposing the sender's view key.
    /// Returns nil if the wallet doesn't know the key (e.g. incoming tx,
    /// or outgoing tx from a different wallet).
    func getTxKey(txId: String) -> String? {
        guard let walletPtr = walletPointer else { return nil }
        guard let key = stringFromCString(MONERO_Wallet_getTxKey(walletPtr, txId)), !key.isEmpty else {
            return nil
        }
        return key
    }

    /// Returns the legacy 25-word Electrum-style seed from the running wallet.
    /// Works for any wallet type — wallet2 always knows the legacy seed internally.
    func getLegacySeed() -> String? {
        guard let walletPtr = walletPointer else { return nil }
        return stringFromCString(MONERO_Wallet_seed(walletPtr, ""))
    }

    /// Returns the polyseed (16 words) if the wallet was created with one.
    /// Returns nil for BIP39/legacy wallets.
    func getPolyseed() -> String? {
        guard let walletPtr = walletPointer else { return nil }
        let result = stringFromCString(MONERO_Wallet_getPolyseed(walletPtr, ""))
        // wallet2 returns empty string if not a polyseed wallet
        guard let result, !result.isEmpty else { return nil }
        return result
    }

    // MARK: - Hardware-wallet sync primitives
    //
    // The dual-cache architecture keeps a SOFTWARE/watch_only wallet
    // running 24/7 (no device needed) for incoming-tx visibility, and
    // a separate TREZOR-bound wallet that opens only during reconnect
    // sessions to run `cold_key_image_sync` against the device. The
    // session-time wallet uses the methods below.

    /// Re-establish the device transport on a hardware-bound wallet.
    /// wallet2's internal Trezor / Ledger state caches a device handle
    /// that may have gone stale (BLE drop, app suspend). Call this after
    /// the BLE bridge is back up.
    @discardableResult
    func reconnectDevice() -> Bool {
        guard let walletPtr = walletPointer else { return false }
        return MONERO_Wallet_reconnectDevice(walletPtr)
    }

    /// Backing device for the wallet's spend key. SOFTWARE means a normal
    /// seed-derived wallet or watch-only wallet; LEDGER/TREZOR mean the
    /// keys file was created with `restore_from_device` and wallet2
    /// expects a live device transport.
    func getDeviceType() -> DeviceType {
        guard let walletPtr = walletPointer else { return .software }
        return DeviceType(rawValue: MONERO_Wallet_getDeviceType(walletPtr)) ?? .software
    }

    /// Latest wallet2 status + error string. Returns ("status code",
    /// "<msg>") or nil if no wallet open. Useful right after a
    /// failed cold-sign call to capture the real wallet2 error.
    func latestStatus() -> (code: Int32, message: String)? {
        guard let walletPtr = walletPointer else { return nil }
        let status = MONERO_Wallet_status(walletPtr)
        let msg = stringFromCString(MONERO_Wallet_errorString(walletPtr)) ?? ""
        return (status, msg)
    }

    /// Run wallet2's cold-key-image sync for HW-backed wallets. The
    /// wallet itself iterates its `m_transfers` and asks the device
    /// for key images, then internally imports them. Caller must
    /// ensure the bridge HTTP server is running and the device is
    /// reachable before invoking.
    /// Returns true on success — the spent/unspent counts are not
    /// surfaced to Swift since the C wrapper takes them by value
    /// (a wallet2_api_c bug we don't currently fix here).
    @discardableResult
    func coldKeyImageSync() -> Bool {
        guard let walletPtr = walletPointer else { return false }
        let result = MONERO_Wallet_coldKeyImageSync(walletPtr, 0, 0)
        // UINT64_MAX means wallet2 threw (device timeout / BLE drop /
        // protocol error). The exception leaves the wallet status
        // untouched, so this sentinel is the only failure signal.
        if result == UInt64.max {
            NSLog("[MoneroCore] coldKeyImageSync threw inside wallet2 — device did not complete key-image sync")
            return false
        }
        // wallet2 returns the number of imported key images on
        // success, 0 if nothing imported (which is also valid for
        // a wallet with no transfers). Treat any non-error status
        // as success.
        let status = MONERO_Wallet_status(walletPtr)
        if status != 0 {
            return false
        }
        // The device gave its key images again after the one rescan. The
        // next store writes the mark.
        if Self.deviceScanMark(walletPtr) == .reset {
            Self.setDeviceScanMark(.done, walletPtr)
        }
        return true
    }

    enum DeviceType: Int32 {
        case software = 0
        case ledger = 1
        case trezor = 2
    }

    /// Add a new subaddress to the wallet
    /// - Parameter label: Optional label for the subaddress
    /// - Returns: The index and address of the newly created subaddress
    func addSubaddress(label: String = "") -> (index: Int, address: String)? {
        guard let walletPtr = walletPointer else { return nil }

        // Pause refresh thread — wallet2 isn't thread-safe for addSubaddress
        // while refresh is running, causing an abort in the C++ layer
        MONERO_Wallet_pauseRefresh(walletPtr)
        defer { MONERO_Wallet_startRefresh(walletPtr) }

        // Get current count before adding
        let countBefore = MONERO_Wallet_numSubaddresses(walletPtr, account)

        // Add the new subaddress
        MONERO_Wallet_addSubaddress(walletPtr, account, label)

        // Check if the operation caused an error (e.g. thread contention during sync)
        let status = MONERO_Wallet_status(walletPtr)
        if status != 0 {
            let errorStr = stringFromCString(MONERO_Wallet_errorString(walletPtr)) ?? "unknown"
            NSLog("[MoneroCore] addSubaddress failed with status=\(status): \(errorStr)")
            return nil
        }

        // Get the new count to verify
        let countAfter = MONERO_Wallet_numSubaddresses(walletPtr, account)

        // The new index is countBefore (0-indexed)
        let newIndex = Int(countBefore)

        // Get the address for the new subaddress
        guard let newAddress = stringFromCString(MONERO_Wallet_address(walletPtr, UInt64(account), UInt64(newIndex))) else {
            return nil
        }

        // Refresh subaddresses list
        fetchSubaddresses(walletPointer: walletPtr)

        NSLog("[MoneroCore] addSubaddress: created index=\(newIndex), countBefore=\(countBefore), countAfter=\(countAfter)")

        return (index: newIndex, address: newAddress)
    }

    /// Read the label for a subaddress directly from wallet2's in-memory state
    /// (sourced from the `.keys` cache on disk).
    func getSubaddressLabel(index: Int) -> String {
        guard let walletPtr = walletPointer else { return "" }
        return stringFromCString(MONERO_Wallet_getSubaddressLabel(walletPtr, account, UInt32(index))) ?? ""
    }

    /// Set a label on an existing subaddress and persist to the wallet cache.
    /// - Returns: true on success
    @discardableResult
    func setSubaddressLabel(index: Int, label: String) -> Bool {
        guard let walletPtr = walletPointer else { return false }

        MONERO_Wallet_setSubaddressLabel(walletPtr, account, UInt32(index), label)

        let status = MONERO_Wallet_status(walletPtr)
        if status != 0 {
            let errorStr = stringFromCString(MONERO_Wallet_errorString(walletPtr)) ?? "unknown"
            NSLog("[MoneroCore] setSubaddressLabel failed status=\(status): \(errorStr)")
            return false
        }

        _ = MONERO_Wallet_store(walletPtr, cWalletPath)
        fetchSubaddresses(walletPointer: walletPtr)
        return true
    }

    /// Signs a transaction and returns it unbroadcast, with its final txids.
    func prepareSend(to address: String, amount: SendAmount, priority: SendPriority = .default, memo: String? = nil) throws -> PreparedTransaction {
        try Self.checkSend(to: address, amount: amount)
        guard let walletPtr = walletPointer else {
            NSLog("[MoneroCore] send: walletPointer is nil")
            throw MoneroCoreError.walletNotInitialized
        }

        // Recipient prefix + exact amount + timestamp is a strong selector
        // against a chain explorer, and the unified log is readable via
        // sysdiagnose, a tethered Mac, or MDM. Same reasoning as the primary
        // address and balance logs removed above — keep it out of Release.
        #if DEBUG
        NSLog("[MoneroCore] send: creating transaction to \(address.prefix(16))..., amount=\(amount.value), priority=\(priority.rawValue)")
        #endif
        let cAddress = (address as NSString).utf8String
        let pendingTxPtr = MONERO_Wallet_createTransaction(walletPtr, cAddress, "", amount.value, 0, Int32(priority.rawValue), account, "", "")

        guard let txPtr = pendingTxPtr else {
            let error = stringFromCString(MONERO_Wallet_errorString(walletPtr)) ?? "Unknown transaction creation error"
            NSLog("[MoneroCore] send: createTransaction returned nil, error='\(error)'")
            throw MoneroCoreError.transactionSendFailed(error)
        }

        let status = MONERO_PendingTransaction_status(txPtr)
        let txError = stringFromCString(MONERO_PendingTransaction_errorString(txPtr)) ?? ""
        NSLog("[MoneroCore] send: transaction created, status=\(status), error='\(txError)'")

        guard status == 0 else {
            NSLog("[MoneroCore] send: transaction status non-zero, failing")
            throw MoneroCoreError.match(txError) ?? MoneroCoreError.transactionSendFailed(txError)
        }

        let txids = (stringFromCString(MONERO_PendingTransaction_txid(txPtr, "|")) ?? "")
            .split(separator: "|").map(String.init).filter { !$0.isEmpty }
        guard !txids.isEmpty else {
            NSLog("[MoneroCore] send: signed transaction has no txid, failing")
            throw MoneroCoreError.transactionSendFailed("Signed transaction has no txid")
        }
        return PreparedTransaction(
            txids: txids,
            amount: MONERO_PendingTransaction_amount(txPtr),
            fee: MONERO_PendingTransaction_fee(txPtr),
            address: address,
            pointer: txPtr,
            walletGeneration: walletGeneration,
            memo: memo
        )
    }

    /// The transaction from `prepareSend` can still be committed: the
    /// wallet open it was signed in is still open, and it was not sent.
    func isPrepared(_ prepared: PreparedTransaction) -> Bool {
        walletPointer != nil && prepared.walletGeneration == walletGeneration && !prepared.isUsed
    }

    /// Broadcasts a transaction from `prepareSend`. Throws
    /// `walletNotInitialized`, with nothing sent, when the wallet it was
    /// signed in has closed, and `transactionSendFailed` when it was
    /// committed before.
    func commit(_ prepared: PreparedTransaction) throws {
        guard let walletPtr = walletPointer, prepared.walletGeneration == walletGeneration else {
            NSLog("[MoneroCore] send: the wallet closed after signing, nothing sent")
            throw MoneroCoreError.walletNotInitialized
        }
        guard !prepared.isUsed else {
            throw MoneroCoreError.transactionSendFailed("Transaction already sent")
        }
        // A stop asked for before the commit wins: the wallet is closing.
        guard commitGate.begin(walletPointer: walletPtr, transactionCount: prepared.txids.count) else {
            NSLog("[MoneroCore] send: the wallet is stopping, nothing sent")
            throw MoneroCoreError.walletNotInitialized
        }
        prepared.isUsed = true
        let txPtr = prepared.pointer

        if let memo = prepared.memo, let txId = prepared.txids.first {
            MONERO_Wallet_setUserNote(walletPtr, (txId as NSString).utf8String, (memo as NSString).utf8String)
        }

        NSLog("[MoneroCore] send: committing transaction...")
        // A stop that comes now waits for this call (it queues behind it on
        // the kit's lifecycle queue) and never cuts it: see `CommitGate`.
        let committed = MONERO_PendingTransaction_commit(txPtr, "", false)
        let stopping = commitGate.end()
        guard committed else {
            let error = stringFromCString(MONERO_PendingTransaction_errorString(txPtr)) ?? "Unknown commit error"
            NSLog("[MoneroCore] send: commit failed, error='\(error)'")
            // wallet2 sends several transactions one by one and drops each
            // one the node took. A refusal of a later one comes after the
            // first went out: the error must not read as "nothing sent".
            let total = prepared.txids.count
            let left = Int(MONERO_PendingTransaction_txCount(txPtr))
            if total > 1, left < total {
                NSLog("[MoneroCore] send: \(total - left) of \(total) transactions went out before the commit failed")
                // The tx keys of the part that went out exist only in
                // wallet2's memory until a store: store before the throw.
                storeWallet(walletPointer: walletPtr)
                throw MoneroCoreError.transactionCommitFailed(MoneroCoreError.partialCommitMessage(sent: total - left, total: total))
            }
            throw MoneroCoreError.transactionCommitFailed(error)
        }
        NSLog("[MoneroCore] send: transaction committed successfully")

        // Pull the fresh outgoing tx into storage immediately so any
        // caller that reads `kit.transactions(...)` right after `send`
        // returns sees it. `startStateManager()` does refresh on its
        // own polling thread, but the dispatch is async — by the time
        // it runs, the hardware-session driver has already snapshotted
        // tx history (to persist the outgoing entry while the FULL
        // wallet is still open). Without this synchronous fetch the
        // snapshot is missing the just-sent tx and the home screen
        // shows the change UTXO as a Received row until the next
        // refresh tick.
        fetchTransactions(walletPointer: walletPtr)
        updateBalance(walletPointer: walletPtr)

        // Persist the wallet cache right away: the commit just minted this
        // transaction's tx key, which exists nowhere but in-memory wallet2
        // state until a store. A crash/kill before the next chunk store
        // would lose it permanently.
        storeWallet(walletPointer: walletPtr)

        // The stop runs next and closes the wallet: no new sync.
        guard !stopping else {
            NSLog("[MoneroCore] send: a stop is pending, no sync after the send")
            return
        }
        startStateManager()
    }

    @discardableResult
    func send(to address: String, amount: SendAmount, priority: SendPriority = .default, memo: String? = nil) throws -> PreparedTransaction {
        let prepared = try prepareSend(to: address, amount: amount, priority: priority, memo: memo)
        try commit(prepared)
        return prepared
    }

    func estimateFee(address: String, amount: SendAmount, priority: SendPriority = .default) throws -> UInt64 {
        guard let walletPtr = walletPointer else {
            NSLog("[MoneroCore] estimateFee: walletPointer is nil, self=\(Unmanaged.passUnretained(self).toOpaque())")
            throw MoneroCoreError.walletNotInitialized
        }

        let cAddress = (address as NSString).utf8String
        let cAmount = ("\(amount.value)" as NSString).utf8String
        #if DEBUG
        NSLog("[MoneroCore] estimateFee: calling with amount=\(amount.value), priority=\(priority.rawValue)")
        #endif
        let fee = MONERO_Wallet_estimateTransactionFee(walletPtr, cAddress, "", cAmount, "", Int32(priority.rawValue))
        let error = stringFromCString(MONERO_Wallet_errorString(walletPtr)) ?? ""
        NSLog("[MoneroCore] estimateFee: fee=\(fee), error='\(error)'")
        if !error.isEmpty, error != "No error" {
            throw MoneroCoreError.match(error) ?? MoneroCoreError.transactionEstimationFailed(error)
        }
        return fee
    }

    struct Transaction {
        public enum Direction: Int32 {
            case `in` = 0
            case out = 1
        }

        let direction: Direction
        let isPending: Bool
        let isFailed: Bool
        let amount: Int64
        let fee: UInt64
        let subaddrIndices: [Int]
        let subaddrAccount: UInt32
        let blockHeight: UInt64
        let confirmations: UInt64
        let hash: String
        let timestamp: Date
        let note: String?
        var transfers: [Transfer]
    }

    struct SubAddress {
        let address: String
        let index: Int
        let label: String
    }

    struct Balance: Equatable {
        // CRITICAL: Use UInt64 to prevent integer overflow on 32-bit systems
        // or for very large balances (> 2^63 piconero = ~9.2 million XMR)
        let all: UInt64
        let unlocked: UInt64

        static func == (lhs: Balance, rhs: Balance) -> Bool {
            lhs.all == rhs.all && lhs.unlocked == rhs.unlocked
        }
    }
}

extension MoneroCore {
    private static func resolveMnemonic(mnemonic: MoneroWallet) throws -> (String, String) {
        let resolvedSeedPhrase: String
        let resolvedPassphrase: String

        switch mnemonic {
        case let .bip39(mnemonic, passphrase):
            resolvedSeedPhrase = try legacySeedFromBip39(mnemonic: mnemonic, passphrase: passphrase)
            resolvedPassphrase = ""

        case let .legacy(mnemonic, passphrase):
            // NFC, as in createWalletFromCredentials.
            resolvedSeedPhrase = mnemonic.joined(separator: " ").precomposedStringWithCanonicalMapping
            resolvedPassphrase = passphrase

        case let .polyseed(mnemonic, passphrase):
            resolvedSeedPhrase = mnemonic.joined(separator: " ").decomposedStringWithCompatibilityMapping
            resolvedPassphrase = passphrase

        case .watch:
            resolvedSeedPhrase = ""
            resolvedPassphrase = ""

        case .trezor:
            resolvedSeedPhrase = ""
            resolvedPassphrase = ""
        }

        return (resolvedSeedPhrase, resolvedPassphrase)
    }

    /// wallet2's address check, and never a burn address
    /// (`NullKeyAddress.isNullKey`). The current wallet2 refuses those too
    /// (BurnAddressTests); the kit's own check keeps a library change from
    /// letting one through.
    static func isValid(address: String, networkType: NetworkType) -> Bool {
        guard !NullKeyAddress.isNullKey(address) else { return false }
        return MONERO_Wallet_addressValid((address as NSString).utf8String, networkType.rawValue)
    }

    /// No words, or only empty or blank ones.
    static func isEmptySeed(_ words: [String]) -> Bool {
        words.joined().trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Refuses, before wallet2 builds anything, a burn address
    /// (`NullKeyAddress.isNullKey`) and an amount of 0 or less: wallet2
    /// reads an amount of 0 as a sweep of the whole balance (only
    /// `.all` asks for that). Every send path runs this.
    static func checkSend(to address: String, amount: SendAmount) throws {
        guard !NullKeyAddress.isNullKey(address) else {
            NSLog("[MoneroCore] send: refused a burn address")
            throw MoneroCoreError.transactionSendFailed("Invalid address")
        }
        if case let .value(value) = amount, value <= 0 {
            NSLog("[MoneroCore] send: refused an amount of \(value) piconero")
            throw MoneroCoreError.transactionSendFailed("Invalid amount")
        }
    }

    static func isValid(viewKey: String, address: String, isViewKey: Bool, networkType: NetworkType) -> Bool {
        MONERO_Wallet_keyValid((viewKey as NSString).utf8String, (address as NSString).utf8String, isViewKey, networkType.rawValue)
    }

    static func key(wallet: MoneroWallet, privateKey: Bool = false, spendKey: Bool = false) throws -> String? {
        switch wallet {
        case .bip39, .legacy, .polyseed:
            let (resolvedSeedPhrase, resolvedPassphrase) = try resolveMnemonic(mnemonic: wallet)

            guard !resolvedSeedPhrase.isEmpty else {
                return nil
            }

            let cSeed = strdup((resolvedSeedPhrase as NSString).utf8String)
            let cPassphrase = strdup((resolvedPassphrase as NSString).utf8String)
            let keyPtr = MONERO_Wallet_generateKey(cSeed, cPassphrase, privateKey, spendKey)

            return stringFromCString(keyPtr)

        case let .watch(_, viewKey):
            if privateKey, !spendKey {
                return viewKey
            } else {
                return ""
            }

        case .trezor:
            // Trezor wallet keys live on-device — never returned from the
            // host process. Caller should use Kit.secretViewKey or read the
            // primary address from wallet2 once the device session populates
            // them.
            return nil
        }
    }

    static func address(wallet: MoneroWallet, account: UInt32, index: UInt32, networkType: NetworkType) throws -> String {
        switch wallet {
        case .bip39, .legacy, .polyseed:
            let (resolvedSeedPhrase, resolvedPassphrase) = try resolveMnemonic(mnemonic: wallet)

            let testnet = networkType != .mainnet
            let cAddressString = MONERO_Wallet_generateAddress(resolvedSeedPhrase, resolvedPassphrase, account, index, testnet)

            return stringFromCString(cAddressString) ?? ""

        case let .watch(address, _):
            if account == 0, index == 0 {
                return address
            } else {
                return ""
            }

        case .trezor:
            // Address derivation requires a live device session. Empty until
            // wallet2 has the device handshake to ask for it.
            return ""
        }
    }
}

protocol MoneroCoreDelegate: AnyObject {
    func balanceDidChange(balance: MoneroCore.Balance)
    func transactionsDidChange(transactions: [MoneroCore.Transaction])
    func subAddresssesDidChange(subAddresses: [MoneroCore.SubAddress])
    func walletStateDidChange(state: WalletState)
    func restoreHeightUpdated(height: UInt64)
}
