import Foundation
import HsToolKit

public class Kit {
    public static let confirmationsThreshold: UInt64 = 10

    private let moneroCore: MoneroCore
    private let storage: GrdbStorage
    private let kitId = UUID().uuidString
    /// Opens, connects, stops and sends run here, and the user waits on
    /// each of them, so user-initiated. At `.background` the wallet open
    /// and wallet2's daemon init (which generates a 4096-bit RSA key for
    /// its TLS context) starved whenever the CPU was busy: a new wallet sat
    /// on "Connecting" with no address for a minute or more. wallet2's own
    /// refresh and scan threads are plain pthreads at default QoS and are
    /// not affected by this value.
    private let lifecycleQueue = DispatchQueue(label: "io.horizontalsystems.monero_kit.kit_lifecycle_queue", qos: .userInitiated)
    private var started = false
    /// Set by `stop()` / `stopAsync()` before they queue, cleared by
    /// `start()`. `_start` waits on `lifecycleQueue` while another kit
    /// holds the one running slot, so a stop queued behind it would wait
    /// for that kit to stop first. The flag ends the wait at once.
    private let stopLock = NSLock()
    private var stopRequestedFlag = false
    private var stopRequested: Bool {
        get { stopLock.withLock { stopRequestedFlag } }
        set { stopLock.withLock { stopRequestedFlag = newValue } }
    }

    public weak var delegate: MoneroKitDelegate?

    /// The primary address the caller keeps outside the wallet files.
    private let expectedPrimaryAddress: String?
    /// The addresses wallet2 derived in this session, by subaddress index.
    /// GRDB rows sit in the app container, where another app could rewrite
    /// them, so an address row is served only when it matches.
    private let walletAddressLock = NSLock()
    private var walletAddresses: [Int: String] = [:]
    private var walletFileKeyed = false
    private var credentialsAddress: String?
    private var deviceOpenErrorText: String?

    /// Shortest `walletPassword` the kit accepts: 32 bytes of randomness as
    /// hex is 64 characters; 32 leaves room for other encodings of at least
    /// 128 bits.
    public static let minimumWalletPasswordLength = 32

    /// - Parameters:
    ///   - walletId: Names the wallet's directory. It is not a secret (it
    ///     shows in the file path), so it is never the password.
    ///   - walletPassword: Encrypts the wallet2 `.keys` file, which holds the
    ///     private spend key. Keep it outside the wallet files, for example
    ///     as a random per-wallet secret in the Keychain. A file from an older
    ///     build, encrypted with `walletId`, opens with that and is re-keyed
    ///     to this password; if that fails, it stays as it was and the next
    ///     open tries again.
    ///   - allowLegacyPassword: False once the caller knows the file was
    ///     re-keyed. Then a file that opens only with `walletId` was put
    ///     there by someone else: it is moved aside and the wallet is made
    ///     again from `wallet`.
    ///   - expectedPrimaryAddress: The wallet's primary address, kept outside
    ///     the wallet files (for example in the Keychain). A file that opens
    ///     to another address is moved aside the same way (a hardware wallet
    ///     fails to open instead). Until the wallet opens, the address getters
    ///     return this address, never a stored row. Nil when not known yet.
    ///   - rescanOldDeviceFile: True after `deviceWalletMisses` said yes for
    ///     this device (Trezor) wallet: wallet2 scans the file again from
    ///     its first block, once. The file and its tx keys stay. It does
    ///     nothing for another wallet, and nothing after the one rescan.
    public init(wallet: MoneroWallet, account: UInt32, restoreHeight: UInt64 = 0, walletId: String, walletPassword: String, allowLegacyPassword: Bool = true, expectedPrimaryAddress: String? = nil, node: Node, networkType: NetworkType = .mainnet, rescanOldDeviceFile: Bool = false, reachabilityManager: ReachabilityManager, logger: Logger?, moneroCoreLogLevel: Int32? = nil) throws {
        // Fail closed: never encrypt the spend key with a short or derived value.
        guard walletPassword.utf8.count >= Self.minimumWalletPasswordLength, walletPassword != walletId else {
            throw MoneroKitError.weakWalletPassword
        }
        var expectedPrimaryAddress = expectedPrimaryAddress.flatMap { $0.isEmpty || NullKeyAddress.isNullKey($0) ? nil : $0 }
        // A view-only wallet's credentials hold its address.
        if expectedPrimaryAddress == nil, case let .watch(address, _) = wallet, !address.isEmpty {
            expectedPrimaryAddress = address
        }
        self.expectedPrimaryAddress = expectedPrimaryAddress

        let baseDirectoryName = "MoneroKit/\(walletId)/network_\(networkType.rawValue)"
        let baseDirectoryUrl = try FileHandler.directoryURL(for: baseDirectoryName)

        let databasePath = baseDirectoryUrl.appendingPathComponent("storage").path
        storage = GrdbStorage(databaseFilePath: databasePath)

        let walletDirectoryName = "\(baseDirectoryName)/monero_core"
        // Clear a leftover wallet2 cache only when this walletId has never
        // had a database — a genuinely new wallet must honor `restoreHeight`
        // instead of silently resuming an orphaned cache from an earlier
        // incarnation. Never remove it just because the heights row is
        // missing or unreadable: the wallet2 cache is the sole holder of
        // per-transaction keys, and a transient GRDB failure (WAL corruption
        // after a crash, pool contention with an async teardown) must not
        // destroy them. GRDB is derived data — it rebuilds from the wallet2
        // cache on the next refresh; the reverse is impossible.
        if storage.databaseWasFreshlyCreated, storage.getBlockHeights() == nil {
            try FileHandler.remove(for: walletDirectoryName)
        }

        let walletPath = try FileHandler.directoryURL(for: walletDirectoryName).appendingPathComponent("wallet").path
        let logger = logger ?? Logger(minLogLevel: .verbose)

        moneroCore = MoneroCore(
            wallet: wallet,
            account: account,
            walletPath: walletPath,
            walletPassword: walletPassword,
            legacyWalletPassword: allowLegacyPassword ? walletId : nil,
            expectedPrimaryAddress: expectedPrimaryAddress,
            node: node,
            restoreHeight: restoreHeight,
            rescanOldDeviceFile: rescanOldDeviceFile,
            networkType: networkType,
            reachabilityManager: reachabilityManager,
            logger: logger,
            moneroCoreLogLevel: moneroCoreLogLevel
        )

        moneroCore.delegate = self

        let existingAddresses = storage.getAllAddresses()
        if existingAddresses.isEmpty {
            // Try static address derivation - works for BIP39 and legacy, but NOT polyseed
            // For polyseed, addresses will be populated after wallet opens via start()
            do {
                let primaryAddress = try MoneroCore.address(wallet: wallet, account: account, index: 0, networkType: networkType)
                // Library builds that stub the static derivation return ""
                // rather than throwing — never seed storage with an empty or
                // null-key row; the runtime populates the real address after
                // `start()` instead.
                if !primaryAddress.isEmpty, !NullKeyAddress.isNullKey(primaryAddress) {
                    // Derived from `wallet`, not from the files: trusted.
                    rememberWalletAddresses([(0, primaryAddress)], replacing: false)
                    storage.add(subAddress: SubAddress(address: primaryAddress, index: 0))
                }
            } catch {
                // Static address derivation failed (likely polyseed)
                // Addresses will be populated when wallet opens via start()
            }
        }
    }

    deinit {
        guard started else { return }
        started = false
        let core = moneroCore
        let id = kitId
        lifecycleQueue.async {
            core.stop()
            KitManager.shared.removeRunning(kitId: id)
        }
    }

    // Methods interacting with wallet cache in storage

    /// The actual refresh-from-block-height as set by the C++ wallet.
    /// For Polyseed wallets, this is decoded from the seed's embedded birthday.
    public var refreshFromBlockHeight: UInt64 {
        moneroCore.actualRefreshFromBlockHeight
    }

    public var lastBlockInfo: UInt64 {
        var walletHeight = moneroCore.blockHeights?.0
        if walletHeight == nil {
            walletHeight = storage.getBlockHeights().map { UInt64($0.walletHeight) }
        }

        return walletHeight ?? 0
    }

    /// Current block heights: (walletHeight, daemonHeight)
    /// Returns nil if heights are not yet available (still connecting)
    public var blockHeights: (walletHeight: UInt64, daemonHeight: UInt64)? {
        if let heights = moneroCore.blockHeights {
            return (walletHeight: heights.0, daemonHeight: heights.1)
        }
        // Fallback to storage if runtime heights not available
        if let stored = storage.getBlockHeights() {
            return (walletHeight: UInt64(stored.walletHeight), daemonHeight: UInt64(stored.daemonHeight))
        }
        return nil
    }

    public var walletState: WalletState {
        moneroCore.state
    }

    public var balanceInfo: BalanceInfo {
        let balanceRecord = storage.getBalance()
        return balanceRecord.map { BalanceInfo(balance: $0) } ?? .init(all: 0, unlocked: 0)
    }

    // The address getters filter the null-key address (what wallet2 renders
    // when its account keys were never loaded) so a storage row poisoned by
    // an earlier keyless open can never reach a Receive screen — funds sent
    // to it are unrecoverable. Returning "" lets the UI treat it as
    // "address unavailable" instead.

    /// Highest-index address with no incoming transactions, or the primary
    /// address when every stored address has been used. A stored row counts
    /// only when wallet2 derived the same address for its index.
    public var receiveAddress: String {
        if let unused = storage.getLastUnusedAddress(), let address = walletAddress(index: unused.index),
           address == unused.address {
            return address
        }
        return primaryAddress
    }

    /// Primary address (index 0): the one wallet2 derived in this session,
    /// else `expectedPrimaryAddress` until the wallet opens. Never a stored
    /// row. Empty when neither is known.
    public var primaryAddress: String {
        if let address = walletAddress(index: 0) { return address }
        return expectedPrimaryAddress ?? ""
    }

    /// The primary address wallet2 derived from the file in this session.
    /// Empty before the wallet opens. Unlike `primaryAddress`, never the
    /// caller's expected address: save this one.
    public var openedPrimaryAddress: String {
        walletAddress(index: 0) ?? ""
    }

    /// wallet2's error text when a hardware wallet did not open cleanly in
    /// this session (for example "Device wallet does not match wallet
    /// address": the connected device holds other keys than the file).
    /// Empty when the wallet opened cleanly and before it opens. It is set
    /// before `openedPrimaryAddress`.
    public var deviceOpenError: String {
        walletAddressLock.withLock { deviceOpenErrorText } ?? ""
    }

    /// True once the wallet opened and its files open with `walletPassword`
    /// only: they were made with it, or re-keyed to it in this session.
    /// False before the wallet opens, and while a re-key has not happened.
    public var walletFileUsesWalletPassword: Bool {
        walletAddressLock.withLock { walletFileKeyed }
    }

    /// True once the wallet opened to the primary address that its
    /// credentials give (a view-only wallet's own address, or the one
    /// wallet2 makes from the seed), so the address does not come from the
    /// files alone. False before the wallet opens, for a hardware wallet,
    /// and when the kit did not make that address in this session (the
    /// caller passed `expectedPrimaryAddress`, which the file then matched).
    public var openedAddressMatchesCredentials: Bool {
        let opened = openedPrimaryAddress
        return !opened.isEmpty && walletAddressLock.withLock { credentialsAddress } == opened
    }

    private func noteWalletFileKeyed() {
        let open = moneroCore.getWalletPointer() != nil
        let keyed = open && moneroCore.walletFileUsesPassword
        let fromCredentials = open ? moneroCore.credentialsPrimaryAddress : nil
        let openError = open ? moneroCore.deviceOpenError : nil
        walletAddressLock.withLock {
            walletFileKeyed = keyed
            credentialsAddress = fromCredentials
            deviceOpenErrorText = openError
        }
    }

    private func walletAddress(index: Int) -> String? {
        walletAddressLock.withLock { walletAddresses[index] }
    }

    /// Remember what wallet2 derived. `replacing` drops indices it did not
    /// list (a new list from wallet2), else they are added.
    private func rememberWalletAddresses(_ addresses: [(index: Int, address: String)], replacing: Bool) {
        let valid = addresses.filter { !$0.address.isEmpty && !NullKeyAddress.isNullKey($0.address) }
        guard !valid.isEmpty else { return }
        walletAddressLock.withLock {
            if replacing { walletAddresses = [:] }
            for entry in valid { walletAddresses[entry.index] = entry.address }
        }
    }

    /// Read wallet2's own subaddress list into `walletAddresses`, and write
    /// it to storage when a stored row disagrees with it or is missing.
    /// Call on `lifecycleQueue` after the wallet opened.
    private func adoptWalletAddresses() {
        let fromWallet = moneroCore.walletSubaddresses()
        guard !fromWallet.isEmpty else { return }
        rememberWalletAddresses(fromWallet.map { ($0.index, $0.address) }, replacing: true)
        let stored = storage.getAllAddresses()
        let storedIndices = Set(stored.map(\.index))
        let storedMatches = stored.allSatisfy { walletAddress(index: $0.index) == $0.address }
            && fromWallet.allSatisfy { storedIndices.contains($0.index) }
        if !storedMatches {
            NSLog("[Kit] stored address rows differ from the wallet: rewriting them")
            let rows = SubAddress.carryingCounts(
                fromWallet.map { SubAddress(address: $0.address, index: $0.index, label: $0.label) },
                from: stored.filter { walletAddress(index: $0.index) == $0.address }
            )
            storage.update(subAddresses: rows)
        }
    }

    /// Primary address directly from wallet2 runtime - use for light wallet mode
    /// This ensures the address matches what wallet2 actually uses internally
    public var runtimePrimaryAddress: String {
        let address = moneroCore.address(index: 0)
        return NullKeyAddress.isNullKey(address) ? "" : address
    }

    public var usedAddresses: [SubAddress] {
        enrichedAddresses()
    }

    /// True when this wallet was created from address + view key and has no
    /// spend key — signing transactions is impossible.
    public var isWatchOnly: Bool {
        moneroCore.isWatchOnly
    }

    /// The wallet's private view key (64 hex chars). Share to create a
    /// read-only wallet elsewhere; cannot be used to spend funds.
    /// Returns nil for an all-zero key — that means the wallet's keys were
    /// never loaded, and exporting it would hand out a broken watch key.
    public var secretViewKey: String? {
        guard let key = moneroCore.secretViewKey, key != NullKeyAddress.zeroSecretKey else { return nil }
        return key
    }

    /// Storage has no `label` column — wallet2's `.keys` cache is the source of
    /// truth for labels. Re-populate labels on every read so they survive app
    /// restarts and aren't wiped when storage-sourced paths fire the delegate.
    private func enrichedAddresses() -> [SubAddress] {
        // Filter on read as well as write: rows poisoned with the null-key
        // address by an older release must not resurface after upgrade.
        // Only rows wallet2 derived in this session count. Before the wallet
        // opens, only the expected primary address shows.
        var addresses = storage.getAllAddresses().filter { !NullKeyAddress.isNullKey($0.address) && walletAddress(index: $0.index) == $0.address }
        if addresses.isEmpty, walletAddress(index: 0) == nil, let expectedPrimaryAddress {
            let stored = storage.getAddress(index: 0)
            addresses = [SubAddress(
                address: expectedPrimaryAddress,
                index: 0,
                transactionsCount: stored?.address == expectedPrimaryAddress ? stored?.transactionsCount ?? 0 : 0
            )]
        }
        for addr in addresses {
            addr.label = moneroCore.getSubaddressLabel(index: addr.index)
        }
        return addresses
    }

    public var statusInfo: [(String, Any)] {
        var status = [(String, Any)]()

        let (walletHeight, daemonHeight) = moneroCore.blockHeights.map { ("\($0)", "\($1)") } ?? ("n/a", "n/a")
        let lastSyncedWalletHeight = storage.getBlockHeights().map { "\($0.walletHeight)" } ?? "n/a"
        status.append(("Wallet Status", walletState.description))
        status.append(("Last Block Height", "\(lastBlockInfo)"))
        status.append(("Last Synced Wallet Height", lastSyncedWalletHeight))
        status.append(("Wallet Height", walletHeight))
        status.append(("Daemon Height", daemonHeight))
        status.append(("Kit started", started ? "yes" : "no"))
        status.append(("Node", moneroCore.node.description))

        return status
    }

    public func transactions(fromHash: String? = nil, descending: Bool, type: TransactionFilterType?, limit: Int?) -> [TransactionInfo] {
        var resolvedTimestamp: Int?

        if let fromHash, let transaction = storage.transaction(byHash: fromHash) {
            resolvedTimestamp = transaction.timestamp
        }

        return storage
            .transactions(fromTimestamp: resolvedTimestamp, descending: descending, type: type, limit: limit)
            .map { TransactionInfo(transaction: $0) }
    }

    // Methods interacting with moneroCore

    private func _start() {
        guard !started else { return }
        started = true

        var kitState = KitManager.shared.checkAndGetInitialState(kitId: kitId)

        while kitState == .waiting {
            if stopRequested {
                // Stopped while it waited for the slot: it never ran.
                KitManager.shared.removeWaiting(kitId: kitId)
                started = false
                return
            }
            moneroCore.setConnectingState(waiting: true)
            Thread.sleep(forTimeInterval: 1.0)
            kitState = KitManager.shared.checkAndGetState(kitId: kitId)
        }

        if kitState == .running {
            moneroCore.setConnectingState(waiting: false)

            // Phase 1: Create/recover wallet object (fast, no network)
            moneroCore.prepare()

            // Addresses come from wallet2 at once — wallet pointer is set,
            // no daemon needed. Stored rows that wallet2 does not confirm
            // are rewritten from its list.
            noteWalletFileKeyed()
            adoptWalletAddresses()
            let addresses = enrichedAddresses()
            NSLog("[Kit] _start: %d addresses from the wallet. Notifying delegate.", addresses.count)
            if !addresses.isEmpty {
                // Fire the delegate so the UI picks up labels from wallet2's
                // cache (GRDB doesn't persist labels).
                delegate?.subAddressesUpdated(subaddresses: addresses)
            }

            // Phase 2: Connect to daemon (slow — network roundtrip)
            moneroCore.connectToDaemon()

            // Phase 3: Start refresh thread and state polling
            moneroCore.startServices()
        }
    }

    private func _stop() {
        guard started else { return }
        started = false
        moneroCore.stop()
        KitManager.shared.removeRunning(kitId: kitId)
    }

    private func _restart() {
        if case .idle = moneroCore.state { return }

        _stop()

        if !KitManager.shared.waitingKitExists() {
            _start()
        }
    }

    public func start() {
        stopRequested = false
        moneroCore.startRequested()
        // Use strong self to prevent deallocation during async startup
        // The Kit MUST remain alive while wallet2 is initializing
        lifecycleQueue.async { [self] in self._start() }
    }

    /// Open the wallet (run `prepare()` — wallet2 reads the keys file
    /// and, for hardware-backed wallets, talks to the device through
    /// the bridge to populate the keys + primary address) but DO NOT
    /// connect to a daemon or start the refresh thread.
    ///
    /// This is the path to use for transient sidecars in the cold-sign
    /// blob exchange flow. wallet2's `import_outputs` throws
    /// "Hot wallets cannot import outputs" when
    /// `m_has_ever_refreshed_from_node` is true, and that flag is set
    /// the first time a refresh runs. So sidecars must be opened —
    /// device session, key images, sign — and torn down without ever
    /// having refreshed. `prepareOnly()` is that path.
    ///
    /// Returns once `prepare()` has run on `lifecycleQueue`. After
    /// that the caller can read `runtimePrimaryAddress` and then
    /// `stopAsync()`. (The blob-exchange `exportKeyImagesUR` /
    /// `importOutputsUR` path the original doc mentioned was removed
    /// in favor of `coldKeyImageSync` — this helper is now only used
    /// by sidecar-style transient wallets.)
    public func prepareOnly() async {
        await withCheckedContinuation { continuation in
            lifecycleQueue.async { [weak self] in
                guard let self else {
                    continuation.resume()
                    return
                }
                guard !started else {
                    continuation.resume()
                    return
                }
                started = true
                _ = KitManager.shared.checkAndGetInitialState(kitId: kitId)
                moneroCore.prepare()
                noteWalletFileKeyed()
                rememberWalletAddresses(moneroCore.walletSubaddresses().map { ($0.index, $0.address) }, replacing: true)
                continuation.resume()
            }
        }
    }

    /// A send's commit in flight is never cut: the stop waits for it (it
    /// queues behind it), and the wallet opens no new node connection
    /// meanwhile. A send that has not started yet sends nothing.
    public func stop() {
        stopRequested = true
        moneroCore.stopRequested()
        lifecycleQueue.async { [weak self] in self?._stop() }
    }

    /// Async stop that resolves only after `_stop()` has fully run on the
    /// lifecycle queue (which includes joining wallet2's refresh thread via
    /// `MONERO_WalletManager_closeWallet`). Call this when the next action
    /// — switching wallets, going to background — must not begin until the
    /// previous wallet's C++ side is fully torn down. The fire-and-forget
    /// `stop()` returns immediately and races whatever you do next.
    public func stopAsync() async {
        stopRequested = true
        moneroCore.stopRequested()
        await withCheckedContinuation { continuation in
            lifecycleQueue.async { [weak self] in
                self?._stop()
                continuation.resume()
            }
        }
    }

    /// Hop onto `lifecycleQueue` so wallet2 only ever runs on one thread.
    /// Calling these directly from the caller's thread (especially Swift
    /// cooperative pool tasks) races wallet2's own internal threads and
    /// corrupts shared state — observed as a SIGSEGV in
    /// `_platform_memmove` from `ostream::write` when two paths touched
    /// the wallet2 logger/store concurrently.
    public func refresh() {
        lifecycleQueue.async { [weak self] in
            guard let self else { return }
            guard KitManager.shared.isRunning(kitId: self.kitId) else { return }

            switch self.moneroCore.state {
            case .connecting, .syncing, .synced: self.moneroCore.refresh()
            case .notSynced: self._restart()
            case .idle: ()
            }
        }
    }

    public func restart() {
        lifecycleQueue.async { [weak self] in self?._restart() }
    }

    /// Restart sync state checking to detect new blocks
    /// Call this after a period of inactivity to check for new blockchain activity
    public func startSync() {
        lifecycleQueue.async { [weak self] in self?.moneroCore.startSync() }
    }

    /// Pause sync — stops refresh thread and state polling
    public func pauseSync() {
        lifecycleQueue.async { [weak self] in self?.moneroCore.pauseSync() }
    }

    /// Async variant of `pauseSync` that resolves only after the pause has
    /// actually run on `lifecycleQueue`. Use when the caller must finish
    /// before something else happens — e.g. iOS suspending the process in
    /// the background under a `beginBackgroundTask` assertion.
    public func pauseSyncAsync() async {
        await withCheckedContinuation { continuation in
            lifecycleQueue.async { [weak self] in
                self?.moneroCore.pauseSync()
                continuation.resume()
            }
        }
    }

    /// Signs and broadcasts. Returns the sent transaction with its txids.
    @discardableResult
    public func send(to address: String, amount: SendAmount, priority: SendPriority = .default, memo: String?) throws -> PreparedTransaction {
        // Serialize through `lifecycleQueue` so the inline
        // `fetchTransactions` + `updateBalance` that `MoneroCore.send`
        // now performs after commit (so callers can immediately read
        // the just-broadcast tx) doesn't race a concurrent refresh
        // or estimateFee on the same wallet pointer.
        try MoneroCore.checkSend(to: address, amount: amount)
        return try onLifecycleQueue { try moneroCore.send(to: address, amount: amount, priority: priority, memo: memo) }
    }

    /// Signs a transaction and returns it unbroadcast. Its txids are final:
    /// save them, then call `commit(_:)`. Nothing reaches the network until
    /// the commit, and a transaction that is never committed is dropped.
    /// A hardware wallet signs on the device here.
    /// Throws `MoneroCoreError.transactionSendFailed` for a burn address
    /// (`NullKeyAddress.isNullKey`) or an amount of 0 or less, before
    /// anything is built.
    public func prepareSend(to address: String, amount: SendAmount, priority: SendPriority = .default, memo: String?) throws -> PreparedTransaction {
        try MoneroCore.checkSend(to: address, amount: amount)
        return try onLifecycleQueue { try moneroCore.prepareSend(to: address, amount: amount, priority: priority, memo: memo) }
    }

    /// Broadcasts a transaction from `prepareSend(to:amount:priority:memo:)`.
    /// Throws `MoneroCoreError.walletNotInitialized`, with nothing sent,
    /// when the wallet closed after signing, and
    /// `MoneroCoreError.transactionCommitFailed` when the broadcast failed
    /// or its result is not known.
    public func commit(_ prepared: PreparedTransaction) throws {
        try onLifecycleQueue { try moneroCore.commit(prepared) }
    }

    /// The transaction from `prepareSend(to:amount:priority:memo:)` can
    /// still be committed: the wallet it was signed in is still open in
    /// this kit, and it was not sent. False once the wallet closed or
    /// opened again, or the kit stopped.
    public func isPrepared(_ prepared: PreparedTransaction) -> Bool {
        (try? onLifecycleQueue { moneroCore.isPrepared(prepared) }) ?? false
    }

    private func onLifecycleQueue<T>(_ work: () throws -> T) throws -> T {
        var result: Result<T, Error>!
        lifecycleQueue.sync {
            guard KitManager.shared.isRunning(kitId: self.kitId) else {
                result = .failure(MoneroCoreError.walletNotInitialized)
                return
            }
            result = Result { try work() }
        }
        return try result.get()
    }

    public func estimateFee(address: String, amount: SendAmount, priority: SendPriority = .default) throws -> UInt64 {
        // Serialize through `lifecycleQueue` like every other wallet2
        // op (refresh, send, store, startSync). The raw passthrough
        // ran on whatever thread the caller was on (Swift cooperative
        // pool in practice), which let multiple concurrent
        // `estimateFee` Tasks plus a background `refresh` all race
        // wallet2's internal mutex. Crash log signature:
        // `MONERO_Wallet_estimateTransactionFee + 1344 -> abort`
        // — a C++ exception (daemon timeout, fork-rule lookup, etc.)
        // thrown while another thread held the lock, which
        // `terminate()` turned into `abort()` because nothing in
        // the C ABI wrapper caught it. `lifecycleQueue.sync` makes
        // estimate wait for any in-flight queue op (refresh,
        // store, send) before running, and serializes all estimates
        // amongst themselves.
        var result: Result<UInt64, Error>!
        lifecycleQueue.sync {
            guard KitManager.shared.isRunning(kitId: self.kitId) else {
                result = .failure(MoneroCoreError.walletNotInitialized)
                return
            }
            do {
                result = .success(try moneroCore.estimateFee(address: address, amount: amount, priority: priority))
            } catch {
                result = .failure(error)
            }
        }
        return try result.get()
    }

    /// Per-transaction secret key for the given txid, usable to prove the
    /// payment to the recipient. Returns nil if wallet doesn't know the
    /// key for this tx.
    public func getTxKey(txId: String) -> String? {
        moneroCore.getTxKey(txId: txId)
    }

    /// Returns the legacy 25-word seed from the running wallet.
    public func getLegacySeed() -> String? {
        moneroCore.getLegacySeed()
    }

    /// Returns the polyseed (16 words) if wallet was created with one. Nil otherwise.
    public func getPolyseed() -> String? {
        moneroCore.getPolyseed()
    }

    /// Create a new subaddress
    /// - Parameter label: Optional label for the subaddress
    /// - Returns: The newly created SubAddress, or nil if creation failed
    public func createSubaddress(label: String = "") -> SubAddress? {
        guard let result = moneroCore.addSubaddress(label: label), !NullKeyAddress.isNullKey(result.address) else {
            return nil
        }

        let newSubAddress = SubAddress(address: result.address, index: result.index, label: label)
        rememberWalletAddresses([(result.index, result.address)], replacing: false)
        storage.add(subAddress: newSubAddress)
        delegate?.subAddressesUpdated(subaddresses: enrichedAddresses())

        return newSubAddress
    }

    /// Update the label on an existing subaddress. Persists to the wallet cache.
    /// - Returns: true on success
    @discardableResult
    public func setSubaddressLabel(index: Int, label: String) -> Bool {
        moneroCore.setSubaddressLabel(index: index, label: label)
    }

    // MARK: - Hardware-wallet sync (TREZOR-bound wallet only)
    //
    // The dual-cache architecture opens this Kit type during reconnect
    // sessions. After refresh has populated m_transfers, the caller
    // runs `coldKeyImageSync` to ask the device for signed key images.

    /// Re-establish the device transport on a hardware-bound wallet.
    /// Call this after the BLE bridge is back up but before any operation
    /// that needs the device (signing, key-image generation).
    public func reconnectDevice() async -> Bool {
        await withCheckedContinuation { continuation in
            lifecycleQueue.async { [weak self] in
                continuation.resume(returning: self?.moneroCore.reconnectDevice() ?? false)
            }
        }
    }

    /// Cold-key-image sync for HW wallets. The wallet iterates its
    /// transfers, asks the device for key images via the bridge, and
    /// internally imports them. After this returns successfully the
    /// wallet's outgoing transactions decode correctly. Caller is
    /// responsible for the BLE/bridge being up before invoking.
    @discardableResult
    public func coldKeyImageSync() async -> Bool {
        await withCheckedContinuation { continuation in
            lifecycleQueue.async { [weak self] in
                continuation.resume(returning: self?.moneroCore.coldKeyImageSync() ?? false)
            }
        }
    }

    /// True when this device (Trezor) wallet's file scanned past one of
    /// `payments`, which its view wallet holds, and was not scanned again
    /// yet. Call it when the wallet is synced. On true: stop this kit and
    /// open the wallet again with `rescanOldDeviceFile: true`. It is false
    /// for every other wallet, and after the one rescan of a file.
    public func deviceWalletMisses(_ payments: [ViewWalletPayment]) async -> Bool {
        await withCheckedContinuation { continuation in
            lifecycleQueue.async { [weak self] in
                continuation.resume(returning: self?.moneroCore.deviceWalletMisses(payments) ?? false)
            }
        }
    }

    /// True when this device wallet was scanned again and no key image
    /// sync worked since. Never skip `coldKeyImageSync` then: until it
    /// runs, the balance counts spent outputs.
    public func deviceKeyImagesOwed() async -> Bool {
        await withCheckedContinuation { continuation in
            lifecycleQueue.async { [weak self] in
                continuation.resume(returning: self?.moneroCore.deviceKeyImagesOwed ?? false)
            }
        }
    }

    /// Every confirmed incoming payment in this wallet's stored history.
    /// Read it from the view wallet of a device (Trezor) wallet, then give
    /// it to `deviceWalletMisses` of the device wallet.
    public func viewWalletPayments() -> [ViewWalletPayment] {
        ViewWalletPayment.payments(in: transactions(fromHash: nil, descending: true, type: nil, limit: nil))
    }

    /// Latest wallet2 status code and error message. Useful for
    /// surfacing why a cold-sign import returned false. Empty strings
    /// when there's no error or no wallet open.
    /// Serialized through `lifecycleQueue` — the underlying read
    /// touches the wallet pointer and races a concurrent
    /// `coldKeyImageSync` / `refresh` mutation otherwise.
    public var latestStatus: (code: Int32, message: String) {
        var result: (Int32, String) = (0, "")
        lifecycleQueue.sync {
            result = moneroCore.latestStatus() ?? (0, "")
        }
        return result
    }

    /// Backing device for the wallet's spend key. `software` means a
    /// normal seed-derived or watch-only wallet; `ledger`/`trezor` mean
    /// the wallet was opened in device-bound mode and refresh requires
    /// a live transport.
    /// Serialized through `lifecycleQueue` — same reasoning as
    /// `latestStatus`; the wallet2 read isn't reentrant.
    public var deviceType: DeviceType {
        var raw: MoneroCore.DeviceType = .software
        lifecycleQueue.sync {
            raw = moneroCore.getDeviceType()
        }
        switch raw {
        case .software: return .software
        case .ledger:   return .ledger
        case .trezor:   return .trezor
        }
    }

    public enum DeviceType {
        case software
        case ledger
        case trezor
    }
}

extension Kit: MoneroCoreDelegate {
    func walletStateDidChange(state: WalletState) {
        delegate?.walletStateDidChange(state: state)

        // Skip storage update if kit is shutting down
        guard started else { return }

        if let (walletHeight, daemonHeight) = moneroCore.blockHeights {
            // The node reports the daemon height. `SyncStateManager` drops
            // impossible values, and the clamp keeps this write safe as well.
            storage.update(blockHeights: BlockHeights(daemonHeight: Int(clamping: daemonHeight), walletHeight: Int(walletHeight)))
        }
    }

    func subAddresssesDidChange(subAddresses: [MoneroCore.SubAddress]) {
        // Drop null-key addresses (a keyless wallet2 object renders them for
        // every index) so they can never overwrite the valid rows written at
        // Kit initialization.
        let subAddresses = SubAddress.carryingCounts(
            subAddresses
                .filter { !NullKeyAddress.isNullKey($0.address) }
                .map { SubAddress(address: $0.address, index: $0.index, label: $0.label) },
            from: storage.getAllAddresses()
        )

        if subAddresses.count == 0 {
            // Must keep at least the primary address created on Kit initialization
            return
        }
        rememberWalletAddresses(subAddresses.map { ($0.index, $0.address) }, replacing: true)
        storage.update(subAddresses: subAddresses)
        delegate?.subAddressesUpdated(subaddresses: subAddresses)
    }

    func balanceDidChange(balance: MoneroCore.Balance) {
        let balanceRecord = Balance(all: balance.all, unlocked: balance.unlocked)
        storage.update(balance: balanceRecord)
        delegate?.balanceDidChange(balanceInfo: BalanceInfo(balance: balanceRecord))
    }

    func restoreHeightUpdated(height: UInt64) {
        delegate?.restoreHeightUpdated(height: height)
    }

    func transactionsDidChange(transactions: [MoneroCore.Transaction]) {
        let transactionRecords = transactions.compactMap { transaction in
            let type = transaction.direction == .in ? TransactionType.incoming : .outgoing
            var recipientAddress: String? = nil

            if type == .incoming,
               let subAddressIndex = transaction.subaddrIndices.first,
               let address = walletAddress(index: subAddressIndex)
            {
                recipientAddress = address
            }

            return Transaction(
                hash: transaction.hash,
                type: type,
                blockHeight: transaction.blockHeight,
                amount: transaction.amount,
                fee: transaction.fee,
                isPending: transaction.isPending,
                isFailed: transaction.isFailed,
                timestamp: Transaction.unixTime(transaction.timestamp),
                note: transaction.note,
                recipientAddress: recipientAddress,
                destinations: transaction.transfers.map { TransactionDestination(address: $0.address, amount: $0.amount) },
                subaddressIndices: transaction.subaddrIndices,
                subaddressAccount: transaction.subaddrAccount
            )
        }

        storage.update(transactions: transactionRecords)

        let transactionInfos = transactionRecords.map { TransactionInfo(transaction: $0) }
        delegate?.transactionsUpdated(inserted: [], updated: transactionInfos)

        // Mark used addresses
        var usedAddresses: [Int: Int] = Dictionary()
        for transaction in transactions {
            guard transaction.direction == .in else { continue }
            for index in transaction.subaddrIndices {
                usedAddresses[index] = (usedAddresses[index] ?? 0) + 1
            }
        }

        // Every row, in one write, so an address whose receives disappeared
        // (a dropped pool transaction) goes back to zero too. Then publish the
        // list again: the earlier `subAddresssesDidChange` went out before the
        // history was read, so it carried the previous refresh's counts.
        storage.setAddressTransactionsCounts(usedAddresses)
        delegate?.subAddressesUpdated(subaddresses: enrichedAddresses())

        // The spare "lastUsed + 1" address that used to be inserted here lived
        // only in this database: wallet2 never knew it, and the next refresh
        // replaced the table and dropped it. Apps derive fresh addresses with
        // `createSubaddress()` instead.
    }
}

public extension Kit {
    static func removeAll(except excludedFiles: [String]) throws {
        try FileHandler.removeAll(except: excludedFiles)
    }

    static func isValid(address: String, networkType: NetworkType) -> Bool {
        MoneroCore.isValid(address: address, networkType: networkType)
    }

    static func isValid(viewKey: String, address: String, isViewKey: Bool, networkType: NetworkType) -> Bool {
        MoneroCore.isValid(viewKey: viewKey, address: address, isViewKey: isViewKey, networkType: networkType)
    }

    static func key(wallet: MoneroWallet, privateKey: Bool, spendKey: Bool) throws -> String? {
        try MoneroCore.key(wallet: wallet, privateKey: privateKey, spendKey: spendKey)
    }

    /// Derive address from wallet credentials without initializing Kit
    /// This is synchronous and works offline - pure cryptographic derivation
    static func address(wallet: MoneroWallet, account: UInt32 = 0, index: UInt32 = 0, networkType: NetworkType = .mainnet) throws -> String {
        try MoneroCore.address(wallet: wallet, account: account, index: index, networkType: networkType)
    }
}

public enum MoneroKitError: Error {
    case invalidWalletId
    case invalidSeed
    /// `walletPassword` is shorter than `Kit.minimumWalletPasswordLength`
    /// or equals the wallet id.
    case weakWalletPassword
}

public protocol MoneroKitDelegate: AnyObject {
    func balanceDidChange(balanceInfo: BalanceInfo)
    func subAddressesUpdated(subaddresses: [SubAddress])
    func transactionsUpdated(inserted: [TransactionInfo], updated: [TransactionInfo])
    func walletStateDidChange(state: WalletState)
    func restoreHeightUpdated(height: UInt64)
}
