import CMonero
import Foundation

/// What `Kit.rekeyWalletFile` did to one wallet file set.
public enum WalletFileRekeyResult: Equatable {
    /// No `.keys` file for this wallet id and network.
    case noWalletFile
    /// The file opens with `walletPassword` already. Nothing was written.
    /// `primaryAddress` is the address wallet2 read from the file, nil when
    /// the file did not open in full.
    case alreadyRekeyed(primaryAddress: String?)
    /// The file opened with the legacy password (the wallet id) and now
    /// opens with `walletPassword` only. `primaryAddress` is the address
    /// wallet2 read from the file.
    case rekeyed(primaryAddress: String)
    /// A Kit has a wallet open, and wallet2 runs one wallet at a time.
    /// Nothing was written. Try again when no wallet is open.
    case busy
    /// The keys live on a hardware device. Opening the file talks to the
    /// device, so it is re-keyed when its Kit opens it.
    case deviceWallet
    /// Neither password opens the file, the file cannot be read, or it
    /// opens without keys. Nothing was written.
    case unreadable
    /// The file opens with the legacy password to another primary address
    /// than `expectedPrimaryAddress`: it is not this wallet's file. Nothing
    /// was written. The wallet's Kit moves it aside when it opens.
    case otherWallet
    /// The re-key did not finish. The files are as they were: the legacy
    /// password still opens them, and the next try starts again.
    case failed
}

/// wallet2 runs one wallet at a time in this process: two live wallet2
/// objects share process-global C++ state. A Kit opens its wallet through
/// `beginWalletOpen`, and `Kit.rekeyWalletFile` runs only while no Kit has a
/// wallet open. A Kit that opens during a re-key waits for it (one wallet,
/// about a second).
final class WalletFileGate {
    static let shared = WalletFileGate()

    private let condition = NSCondition()
    private var openWallets = 0
    private var rekeying = false

    func beginWalletOpen() {
        condition.lock()
        while rekeying { condition.wait() }
        openWallets += 1
        condition.unlock()
    }

    func endWalletOpen() {
        condition.lock()
        openWallets = max(0, openWallets - 1)
        condition.broadcast()
        condition.unlock()
    }

    /// True when no Kit has a wallet open. Then a re-key holds the gate
    /// until `endRekey`.
    func tryBeginRekey() -> Bool {
        condition.lock()
        defer { condition.unlock() }
        guard openWallets == 0, !rekeying else { return false }
        rekeying = true
        return true
    }

    func endRekey() {
        condition.lock()
        rekeying = false
        condition.broadcast()
        condition.unlock()
    }
}

/// Re-encrypts wallet2 files that an older build encrypted with the wallet
/// id (the folder name, so readable from the app container).
///
/// wallet2's change_password writes `wallet.keys` and then the cache file
/// `wallet`, each through a `.new` file and a rename. The cache key comes
/// from the password (wallet2 `setup_keys`), so a crash between the two
/// writes leaves the keys under the new password and the cache under the
/// old one, and neither password opens the pair. So the two files are
/// copied to `rekey-backup` before the change, and the copy is deleted only
/// when the new password opens the file and the old one does not, and the
/// files are synced to disk (wallet2 writes them with no sync). A copy
/// that a crash left behind goes back (`recoverInterruptedRekey`) before
/// the next open when neither password opens the live pair, and the re-key
/// runs again.
enum WalletFileRekey {
    static let backupFolderName = "rekey-backup"
    /// In the backup: the cache file did not exist when the backup was made.
    static let noCacheMarker = "no-cache"

    struct Files {
        /// `.../monero_core/wallet`, the path wallet2 opens.
        let walletPath: String

        var keysPath: String { walletPath + ".keys" }
        var directory: URL { URL(fileURLWithPath: walletPath).deletingLastPathComponent() }
        var cacheName: String { URL(fileURLWithPath: walletPath).lastPathComponent }
        var keysName: String { cacheName + ".keys" }
        var backup: URL { directory.appendingPathComponent(WalletFileRekey.backupFolderName, isDirectory: true) }
        /// A backup being copied, or one being deleted. It counts only
        /// while its name is `backup`.
        var stagedBackup: URL { directory.appendingPathComponent(WalletFileRekey.backupFolderName + ".partial", isDirectory: true) }

        func live(_ name: String) -> URL { directory.appendingPathComponent(name) }
    }

    /// What wallet2 says of one password for a `.keys` file.
    enum PasswordCheck: Equatable {
        case opens
        /// The password does not open the file, or the file is there and
        /// readable but corrupt, so that no password opens it.
        case doesNotOpen
        /// The file is gone or cannot be read. This says nothing about the
        /// password: a caller writes, moves and re-makes no file on it, and
        /// an open stops with an error that a later start tries again.
        case unreadable
    }

    /// Never aborts: a folder removed while a Kit opens it (Reset Sync
    /// Data, the launch cache sweep) gives `.unreadable`.
    static func checkPassword(_ password: UnsafePointer<CChar>, keysPath: String, walletManager: UnsafeMutableRawPointer) -> PasswordCheck {
        guard canRead(keysPath) else { return .unreadable }
        // no_spend_key: a view-only or device wallet stores no spend key,
        // and the view key alone proves the password decrypted the file.
        switch MONERO_WalletManager_checkWalletPassword(walletManager, keysPath, password, true, 1) {
        case 1: return .opens
        case 0: return .doesNotOpen
        default:
            // wallet2 threw: the file went away or could not be read, or it
            // cannot be parsed. Only a file that this process still reads
            // is a corrupt one.
            return canRead(keysPath) ? .doesNotOpen : .unreadable
        }
    }

    /// True when the backup holds a cache and the live cache has its bytes.
    private static func cacheIsTheBackupCopy(_ files: Files) -> Bool {
        FileManager.default.contentsEqual(atPath: files.backup.appendingPathComponent(files.cacheName).path, andPath: files.walletPath)
    }

    private static func canRead(_ path: String) -> Bool {
        (try? Data(contentsOf: URL(fileURLWithPath: path))) != nil
    }

    enum Outcome: Equatable {
        /// The file opens with the new password and not with the old one.
        case rekeyed
        /// Nothing was written and the wallet object is as it was.
        case notStarted
        /// The change failed and the backup went back on disk, or, when the
        /// files could not be read back, the files and the backup stay for
        /// the next open's `recoverInterruptedRekey`. The wallet object can
        /// hold keys under the new password in memory: close it without a
        /// store.
        case reverted
    }

    // MARK: - Re-key an open wallet

    /// Re-key the files of `walletPtr`, which opened with `legacyPassword`.
    /// The caller holds the wallet open and no other wallet2 object uses
    /// these files.
    static func rekey(
        walletPtr: UnsafeMutableRawPointer,
        files: Files,
        password: UnsafePointer<CChar>,
        legacyPassword: UnsafePointer<CChar>,
        walletManager: UnsafeMutableRawPointer
    ) -> Outcome {
        guard hasRoom(for: files) else {
            NSLog("[MoneroCore] Rekey not started: too little free space")
            return .notStarted
        }
        guard makeBackup(files) else {
            NSLog("[MoneroCore] Rekey not started: the backup copy failed")
            return .notStarted
        }

        let changed = MONERO_Wallet_setPassword(walletPtr, password)
        let status = MONERO_Wallet_status(walletPtr)
        let newCheck = checkPassword(password, keysPath: files.keysPath, walletManager: walletManager)
        let legacyCheck = checkPassword(legacyPassword, keysPath: files.keysPath, walletManager: walletManager)

        if changed, status == 0, newCheck == .opens, legacyCheck == .doesNotOpen {
            // The files open with the new password also when the sync fails
            // and the backup stays.
            removeBackupAfterSync(files)
            NSLog("[MoneroCore] Wallet password migration done")
            return .rekeyed
        }

        let msg = stringFromCString(MONERO_Wallet_errorString(walletPtr)) ?? "unknown"
        if newCheck == .unreadable || legacyCheck == .unreadable {
            // No answer from the files: write nothing more. The backup stays
            // and the next open decides with it.
            NSLog("[MoneroCore] Wallet password migration not checked: the files could not be read back (status=\(status)): \(msg); leaving the backup")
            return .reverted
        }
        NSLog("[MoneroCore] Wallet password migration failed (status=\(status), new opens: \(newCheck == .opens), legacy opens: \(legacyCheck == .opens)): \(msg); putting the backup back")
        restoreBackup(files)
        return .reverted
    }

    // MARK: - Re-key a closed wallet

    /// Re-key the files at `files` with no Kit. The caller holds the gate.
    static func rekeyClosedWallet(files: Files, password: String, legacyPassword: String, expectedPrimaryAddress: String?, networkType: NetworkType) -> WalletFileRekeyResult {
        guard let walletManager = MONERO_WalletManagerFactory_getWalletManager() else { return .failed }
        guard let cPassword = strdup(password), let cLegacy = strdup(legacyPassword) else { return .failed }
        defer {
            // The passwords are secrets: zero them before the memory goes back.
            for ptr in [cPassword, cLegacy] {
                memset(ptr, 0, strlen(ptr))
                free(ptr)
            }
        }

        recoverInterruptedRekey(files: files, password: cPassword, legacyPassword: cLegacy, networkType: networkType, walletManager: walletManager)

        guard FileManager.default.fileExists(atPath: files.keysPath) else { return .noWalletFile }
        // A file that cannot be read gives .unreadable, and nothing is written.
        switch checkPassword(cPassword, keysPath: files.keysPath, walletManager: walletManager) {
        case .unreadable:
            return .unreadable
        case .opens:
            switch MONERO_WalletManager_queryWalletDevice(walletManager, files.keysPath, cPassword, 1) {
            case 0: break
            case ..<0: return .unreadable
            default: return .deviceWallet
            }
            return .alreadyRekeyed(primaryAddress: primaryAddress(files: files, password: cPassword, networkType: networkType, walletManager: walletManager))
        case .doesNotOpen:
            break
        }
        guard checkPassword(cLegacy, keysPath: files.keysPath, walletManager: walletManager) == .opens else {
            return .unreadable
        }
        // 0 is a software wallet. Opening a device wallet's file talks to
        // the device.
        switch MONERO_WalletManager_queryWalletDevice(walletManager, files.keysPath, cLegacy, 1) {
        case 0: break
        case ..<0: return .unreadable
        default: return .deviceWallet
        }

        guard let walletPtr = MONERO_WalletManager_openWallet(walletManager, files.walletPath, cLegacy, networkType.rawValue) else {
            return .failed
        }
        // store=false everywhere below: the re-key writes the files itself,
        // and a close must never write the cache again.
        guard MONERO_Wallet_status(walletPtr) == 0 else {
            MONERO_WalletManager_closeWallet(walletManager, walletPtr, false)
            return .failed
        }
        let address = stringFromCString(MONERO_Wallet_address(walletPtr, 0, 0)) ?? ""
        let viewKey = stringFromCString(MONERO_Wallet_secretViewKey(walletPtr))
        guard !address.isEmpty, !NullKeyAddress.isNullKey(address), viewKey != NullKeyAddress.zeroSecretKey else {
            MONERO_WalletManager_closeWallet(walletManager, walletPtr, false)
            return .unreadable
        }
        if let expectedPrimaryAddress, address != expectedPrimaryAddress {
            NSLog("[MoneroCore] ERROR the wallet file opens to another address than this wallet's: not re-keying it")
            MONERO_WalletManager_closeWallet(walletManager, walletPtr, false)
            return .otherWallet
        }

        let outcome = rekey(walletPtr: walletPtr, files: files, password: cPassword, legacyPassword: cLegacy, walletManager: walletManager)
        MONERO_WalletManager_closeWallet(walletManager, walletPtr, false)
        return outcome == .rekeyed ? .rekeyed(primaryAddress: address) : .failed
    }

    /// The primary address of a software wallet file that opens with
    /// `password`, or nil when it does not open in full.
    private static func primaryAddress(files: Files, password: UnsafePointer<CChar>, networkType: NetworkType, walletManager: UnsafeMutableRawPointer) -> String? {
        guard let walletPtr = MONERO_WalletManager_openWallet(walletManager, files.walletPath, password, networkType.rawValue) else { return nil }
        defer { MONERO_WalletManager_closeWallet(walletManager, walletPtr, false) }
        guard MONERO_Wallet_status(walletPtr) == 0,
              let address = stringFromCString(MONERO_Wallet_address(walletPtr, 0, 0)),
              !address.isEmpty, !NullKeyAddress.isNullKey(address) else { return nil }
        return address
    }

    // MARK: - Free space

    /// The free bytes of the volume that holds `url`, or nil when the
    /// system gives no answer. A test replaces it.
    static var freeBytes: (URL) -> Int64? = { url in
        ((try? FileManager.default.attributesOfFileSystem(forPath: url.path))?[.systemFreeSize] as? NSNumber)?.int64Value
    }

    /// The backup copies both files and wallet2 writes both again. On a
    /// full disk the keys write can work and the cache write can fail, so
    /// with less free space than 2 times their size no re-key starts.
    static func hasRoom(for files: Files) -> Bool {
        guard let free = freeBytes(files.directory) else { return true }
        let size = [files.keysPath, files.walletPath].reduce(Int64(0)) { sum, path in
            sum + (((try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? NSNumber)?.int64Value ?? 0)
        }
        return free >= 2 * size
    }

    // MARK: - Sync to disk

    /// Ask the system to put `url` (a file or a folder) on the disk, past
    /// the drive's own cache. False when it could not. A test replaces it.
    static var syncToDisk: (URL) -> Bool = { url in
        let fd = open(url.path, O_RDONLY)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        // F_FULLFSYNC also empties the drive's cache. Not every volume has
        // it: fsync is the next best.
        if fcntl(fd, F_FULLFSYNC) == 0 { return true }
        return fsync(fd) == 0
    }

    /// wallet2 writes the keys file and the cache with no sync. Before the
    /// backup goes they are the only copy, so they must be on the disk:
    /// the keys file, the cache when there is one, then the folder (the
    /// writes end in renames).
    static func syncLiveFiles(_ files: Files) -> Bool {
        guard syncToDisk(files.live(files.keysName)) else { return false }
        let cache = files.live(files.cacheName)
        if FileManager.default.fileExists(atPath: cache.path), !syncToDisk(cache) { return false }
        return syncToDisk(files.directory)
    }

    /// Remove the backup only when the live files are on the disk. When
    /// the sync fails the backup stays, and the next open's
    /// `recoverInterruptedRekey` decides with it.
    static func removeBackupAfterSync(_ files: Files) {
        guard syncLiveFiles(files) else {
            NSLog("[MoneroCore] The wallet files could not be synced to disk: leaving the rekey backup")
            return
        }
        removeBackup(files)
    }

    // MARK: - Backup

    /// Copy `wallet.keys` and `wallet` to `backup`. False when a backup is
    /// already there (it can be the only good copy) or the copy failed.
    static func makeBackup(_ files: Files) -> Bool {
        let fm = FileManager.default
        guard !fm.fileExists(atPath: files.backup.path) else { return false }
        try? fm.removeItem(at: files.stagedBackup)
        do {
            try fm.createDirectory(at: files.stagedBackup, withIntermediateDirectories: false)
            try fm.copyItem(at: files.live(files.keysName), to: files.stagedBackup.appendingPathComponent(files.keysName))
            if fm.fileExists(atPath: files.live(files.cacheName).path) {
                try fm.copyItem(at: files.live(files.cacheName), to: files.stagedBackup.appendingPathComponent(files.cacheName))
            } else {
                try Data().write(to: files.stagedBackup.appendingPathComponent(noCacheMarker))
            }
            try fm.moveItem(at: files.stagedBackup, to: files.backup)
            return true
        } catch {
            try? fm.removeItem(at: files.stagedBackup)
            return false
        }
    }

    /// One rename takes the backup out of use, then the delete runs: a
    /// kill in the middle of the delete leaves no half backup.
    static func removeBackup(_ files: Files) {
        let fm = FileManager.default
        try? fm.removeItem(at: files.stagedBackup)
        if rename(files.backup.path, files.stagedBackup.path) != 0 {
            try? fm.removeItem(at: files.backup)
        }
        try? fm.removeItem(at: files.stagedBackup)
    }

    /// Put the backup's files in place of the live ones. Each file goes
    /// back through a copy and a rename, so a crash here leaves the whole
    /// backup for the next try. The backup goes only when every file is back
    /// and on the disk.
    @discardableResult
    static func restoreBackup(_ files: Files) -> Bool {
        let fm = FileManager.default
        let savedKeys = files.backup.appendingPathComponent(files.keysName)
        guard fm.fileExists(atPath: savedKeys.path) else {
            // Not a backup this code made: leave everything as it is.
            return false
        }
        var restored = put(savedKeys, over: files.live(files.keysName))
        if fm.fileExists(atPath: files.backup.appendingPathComponent(noCacheMarker).path) {
            // No cache before the re-key: drop the one the re-key wrote.
            if fm.fileExists(atPath: files.live(files.cacheName).path) {
                restored = restored && (try? fm.removeItem(at: files.live(files.cacheName))) != nil
            }
        } else {
            let savedCache = files.backup.appendingPathComponent(files.cacheName)
            restored = restored && fm.fileExists(atPath: savedCache.path) && put(savedCache, over: files.live(files.cacheName))
        }
        if restored {
            removeBackupAfterSync(files)
        }
        return restored
    }

    private static func put(_ saved: URL, over live: URL) -> Bool {
        let fm = FileManager.default
        let temp = live.appendingPathExtension("rekey-restore")
        try? fm.removeItem(at: temp)
        guard (try? fm.copyItem(at: saved, to: temp)) != nil else { return false }
        guard rename(temp.path, live.path) == 0 else {
            try? fm.removeItem(at: temp)
            return false
        }
        return true
    }

    /// A re-key that a crash stopped left a backup. When the live files
    /// open with `password` (wallet2 wrote both), the backup goes. It goes
    /// too when they open with `legacyPassword` (wallet2 wrote none, or the
    /// wallet ran on and stored a newer cache): the open that follows
    /// re-keys them again. Only files that open with neither get the
    /// backup back. Call before any wallet2 object opens these files.
    /// `deviceWallet` is for tests, which cannot make a device wallet's file.
    static func recoverInterruptedRekey(files: Files, password: UnsafePointer<CChar>, legacyPassword: UnsafePointer<CChar>? = nil, networkType: NetworkType, walletManager: UnsafeMutableRawPointer, deviceWallet: Bool? = nil) {
        let fm = FileManager.default
        // A copy that never finished (the re-key never started), or a
        // backup whose delete a kill stopped.
        try? fm.removeItem(at: files.stagedBackup)
        guard fm.fileExists(atPath: files.backup.path) else { return }

        var check = liveFilesOpen(files: files, password: password, networkType: networkType, walletManager: walletManager, deviceWallet: deviceWallet)
        if check == .doesNotOpen, let legacyPassword {
            let legacyCheck = liveFilesOpen(files: files, password: legacyPassword, legacy: true, networkType: networkType, walletManager: walletManager, deviceWallet: deviceWallet)
            if legacyCheck != .doesNotOpen { check = legacyCheck }
        }
        switch check {
        case .opens:
            NSLog("[MoneroCore] The wallet files open: removing the backup of an interrupted rekey")
            removeBackupAfterSync(files)
        case .doesNotOpen:
            NSLog("[MoneroCore] An interrupted rekey had not finished: putting its backup back")
            restoreBackup(files)
        case .unreadable:
            // No answer from the live files: the next open tries again.
            NSLog("[MoneroCore] An interrupted rekey left a backup, and the live files could not be read: leaving both")
        }
    }

    /// `legacy`: `password` is the one from before the re-key.
    private static func liveFilesOpen(files: Files, password: UnsafePointer<CChar>, legacy: Bool = false, networkType: NetworkType, walletManager: UnsafeMutableRawPointer, deviceWallet: Bool? = nil) -> PasswordCheck {
        // No live keys file: the backup is the wallet.
        guard FileManager.default.fileExists(atPath: files.keysPath) else { return .doesNotOpen }
        let check = checkPassword(password, keysPath: files.keysPath, walletManager: walletManager)
        guard check == .opens else { return check }
        let device = deviceWallet.map { $0 ? 1 : 0 } ?? MONERO_WalletManager_queryWalletDevice(walletManager, files.keysPath, password, 1)
        if device < 0 { return .unreadable }
        if device != 0 {
            // A device wallet's open talks to the device, so the files
            // decide. wallet2 writes the keys file first, then the cache
            // through one rename: a cache that is still the backup's copy
            // was not re-keyed, and the backup goes back. Under the legacy
            // password nothing tells a newer cache from a re-keyed one: the
            // backup goes back, as before.
            return legacy || cacheIsTheBackupCopy(files) ? .doesNotOpen : .opens
        }
        guard let walletPtr = MONERO_WalletManager_openWallet(walletManager, files.walletPath, password, networkType.rawValue) else { return .doesNotOpen }
        let opened = MONERO_Wallet_status(walletPtr) == 0
        MONERO_WalletManager_closeWallet(walletManager, walletPtr, false)
        return opened ? .opens : .doesNotOpen
    }
}

public extension Kit {
    /// True when `walletId` has wallet2 files for `networkType`: a keys
    /// file, or the backup of a re-key that did not finish.
    static func walletFileExists(walletId: String, networkType: NetworkType = .mainnet) -> Bool {
        guard let directory = try? FileHandler._url(for: "MoneroKit/\(walletId)/network_\(networkType.rawValue)/monero_core") else { return false }
        let files = WalletFileRekey.Files(walletPath: directory.appendingPathComponent("wallet").path)
        return FileManager.default.fileExists(atPath: files.keysPath) || FileManager.default.fileExists(atPath: files.backup.path)
    }

    /// Re-key one wallet's files with no Kit, for a wallet the user has not
    /// opened yet. A file that opens with `walletId` (older builds) is
    /// re-encrypted under `walletPassword`; see `WalletFileRekey`. The
    /// caller saves `walletPassword` before this runs and runs it once at a
    /// time, off the main thread. It waits for nothing: while any Kit has a
    /// wallet open, it returns `.busy` at once. With `expectedPrimaryAddress`,
    /// a legacy file of another wallet is left as it is (`.otherWallet`).
    static func rekeyWalletFile(walletId: String, walletPassword: String, expectedPrimaryAddress: String? = nil, networkType: NetworkType = .mainnet, moneroCoreLogLevel: Int32? = 0) throws -> WalletFileRekeyResult {
        guard walletPassword.utf8.count >= minimumWalletPasswordLength, walletPassword != walletId else {
            throw MoneroKitError.weakWalletPassword
        }
        let directory = try FileHandler._url(for: "MoneroKit/\(walletId)/network_\(networkType.rawValue)/monero_core")
        let files = WalletFileRekey.Files(walletPath: directory.appendingPathComponent("wallet").path)
        let fm = FileManager.default
        guard fm.fileExists(atPath: files.keysPath) || fm.fileExists(atPath: files.backup.path) else { return .noWalletFile }

        guard WalletFileGate.shared.tryBeginRekey() else { return .busy }
        defer { WalletFileGate.shared.endRekey() }

        if let moneroCoreLogLevel {
            MONERO_WalletManagerFactory_setLogLevel(moneroCoreLogLevel)
        }
        let expected = expectedPrimaryAddress.flatMap { $0.isEmpty ? nil : $0 }
        return WalletFileRekey.rekeyClosedWallet(files: files, password: walletPassword, legacyPassword: walletId, expectedPrimaryAddress: expected, networkType: networkType)
    }
}
