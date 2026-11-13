import CMonero
import HdWalletKit
import XCTest
@testable import MoneroKit

/// Seed passphrase goldens. Each expected value comes from a reference tool,
/// not from this kit:
///
/// - Addresses, spend keys and "effective" 25-word phrases: the official
///   monero-wallet-rpc v0.18.4.6, `restore_deterministic_wallet` with
///   `seed_offset`, then `query_key` (offline, mainnet). The request body
///   is raw UTF-8: epee does not join \u surrogate pairs, so an escaped
///   emoji reaches wallet2 as other bytes.
/// - Polyseed encryption and keygen: the polyseed library at the monero_c
///   pin (external/polyseed 3ef3669) built natively for macOS, with
///   CommonCrypto PBKDF2-SHA256. The library's own tests use a dummy PBKDF2,
///   so it publishes no encrypted-phrase vector.
/// - Polyseed with an offset (Feather): monero-wallet-rpc restoring the
///   Electrum words of the native `polyseed_keygen` key with the offset.
///   wallet2's `create_from_polyseed` applies the same `decrypt_key`.
/// - BIP39 "TREZOR": the official BIP39 vector (trezor/python-mnemonic
///   vectors.json) for the PBKDF2 seed; the spend key from an independent
///   pure-Python BIP32 derivation of the pinned scheme, which gives the
///   existing no-passphrase golden (Bip39DerivationTests) as well.
final class SeedPassphraseTests: XCTestCase {

    // MARK: Vectors

    /// LegacyLanguageAddressTests.englishGolden.
    static let legacyWords = "sequence atlas unveil summon pebbles tuesday beer rudely snake rockets different fuselage woven tagged bested dented vegan hover rapid fawns obvious muppet randomly seasons randomly"
    static let legacySpendKey = "b0ef6bd527b9b23b9ceef70dc8b4cd1ee83ca14541964e764ad23f5151204f0f"

    struct OffsetVector {
        let passphrase: String
        let spendKey: String
        let effectiveWords: String
        let address: String
    }

    static let legacyPassword = OffsetVector(
        passphrase: "password",
        spendKey: "c89db86471d67dd2b4fd50cf6981598a07e3d6bad18672e1d57505bada9dd10a",
        effectiveWords: "atom dual oneself aching rigid money dejected scamper navy axle acoustic much waist nobody fossil lectures below womanly aching jerseys cowl magically cuffs double acoustic",
        address: "421Vsiy2LPfQ6ysDPS3vMyg5HTxDQvYjVKBmG4zVknn11Ah4TRuyqYrHLN1Y4x5ymM3UWzRBXamadcUwwM5ZRLpRR2Xf3US"
    )

    /// NFC, with a character outside the BMP: the offset is the raw UTF-8.
    static let legacyUnicode = OffsetVector(
        passphrase: "Gr\u{00FC}\u{00DF}e, Zo\u{00EB} \u{1F511}",
        spendKey: "3e8008308360ec0b3cfe84a28f3a157b757cb2e09d08f502202e6b68bc63bb03",
        effectiveWords: "abbey speedy yoga degrees thirsty ungainly also gills wiggle sushi tossed gone fawns calamity adventure exult altitude answers haystack wobbly hoax afield rated return degrees",
        address: "44brnfse17hd22wHkBmwXh7wBsXwGKV3y4FXgGCPkipADWbjEv4eQMpY3G7gYg7s1H6aAWdbTXJjR1yvUuHbk3uqLyd5rSw"
    )

    /// polyseed `ref_en1` (LegacyLanguageAddressTests.polyseedEnglish).
    static let polyseedWords = "raven tail swear infant grief assist regular lamp duck valid someone little harsh puppy airport language"
    static let polyseedAddress = "47AjPj7DVPQVGGXJXbbTMZWcKQDejGHYZChVkeujy8qPLjKkgdsxge4DzvkRMgU4sDUigGLuBN9stKBMowhuXH2HJHWAuRf"
    static let polyseedKeygen = "21268a76048a3b25a4a9ac179d86b12fab5800b8d858da9facf4b0a778dc2840"
    /// `polyseed_crypt(ref_en1, "password")`.
    static let polyseedEncrypted = "soup festival edge attend unusual hawk slush grocery lady still knock way bubble shallow receive admit"

    static let polyseedOffset = OffsetVector(
        passphrase: "password",
        spendKey: "7258f5eefe7dcfb339e21ef0a265a05ccafe352d6949fe0a38987610025aab0b",
        effectiveWords: "gauze problems online extra films zinger onward godfather faulty daytime weird gasp hiker exotic joking vowels rejoices saved input ugly waffle giddy hockey ivory ugly",
        address: "49W8oi73Wh19bcrmXyunPeK4ynXcFjmsJdtRFBeTmMSwANiL2edNeyFDbe1iY48ZjCFLRRqs4tyb7U4FVKFk3G547D439DG"
    )

    static let bip39Words = Array(repeating: "abandon", count: 23) + ["art"]
    static let bip39Trezor = OffsetVector(
        passphrase: "TREZOR",
        spendKey: "f16587f6d1a232ba75f45cef51ccb452d0a883698aa6d17914717e3e518a9b0f",
        effectiveWords: "orphans afar wonders suffice hectare because fossil earth copy mohawk hawk pyramid beer piloted aspire yellow adept liar tutor jolted quote irony kiosk meant kiosk",
        address: "451xHkV2YE6F2bPjYrGXUDDBFPZ4WirAWSkAUp2ATCHA4FjZVQLUEUyctc2JCHMdMeiLpkSFqkmM6HrCpJSLGeC75EVqMiq"
    )

    // MARK: Harness

    private var tempDir: URL!
    private var wm: UnsafeMutableRawPointer!
    private var openWallets: [UnsafeMutableRawPointer] = []

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SeedPassphraseTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        wm = MONERO_WalletManagerFactory_getWalletManager()
        XCTAssertNotNil(wm)
    }

    override func tearDownWithError() throws {
        for wallet in openWallets {
            MONERO_WalletManager_closeWallet(wm, wallet, false)
        }
        openWallets = []
        try? FileManager.default.removeItem(at: tempDir)
    }

    private func path(_ name: String) -> String {
        tempDir.appendingPathComponent(name).path
    }

    private func open(_ wallet: UnsafeMutableRawPointer?, _ label: String) throws -> UnsafeMutableRawPointer {
        let wallet = try XCTUnwrap(wallet, "\(label): no wallet")
        openWallets.append(wallet)
        XCTAssertEqual(MONERO_Wallet_status(wallet), 0, "\(label): wallet2 status is an error")
        return wallet
    }

    private func address(_ wallet: UnsafeMutableRawPointer) -> String {
        stringFromCString(MONERO_Wallet_address(wallet, 0, 0)) ?? ""
    }

    private func seed(_ wallet: UnsafeMutableRawPointer) -> String {
        stringFromCString(MONERO_Wallet_seed(wallet, "")) ?? ""
    }

    private func hex(_ bytes: [UInt8]?) -> String? {
        bytes.map { $0.map { String(format: "%02x", $0) }.joined() }
    }

    private func bytes(_ hex: String) -> [UInt8] {
        stride(from: 0, to: hex.count, by: 2).map {
            let start = hex.index(hex.startIndex, offsetBy: $0)
            return UInt8(hex[start..<hex.index(start, offsetBy: 2)], radix: 16)!
        }
    }

    // MARK: - 25 words: wallet2 seed offset

    func testLegacyOffsetMatchesMoneroWalletRpc() throws {
        for vector in [Self.legacyPassword, Self.legacyUnicode] {
            // The kit's restore path (recoveryWallet with the offset).
            let wallet = try open(MONERO_WalletManager_recoveryWallet(
                wm, path("legacy-\(vector.spendKey.prefix(8))"), "pw", Self.legacyWords, 0, 0, 1, vector.passphrase
            ), "legacy + offset")
            XCTAssertEqual(address(wallet), vector.address, vector.passphrase)
            XCTAssertEqual(seed(wallet), vector.effectiveWords, vector.passphrase)

            // The in-memory offset gives the same key.
            XCTAssertEqual(hex(SeedPassphrase.seedOffset(spendKey: bytes(Self.legacySpendKey), passphrase: vector.passphrase)), vector.spendKey)
        }
    }

    func testEffectiveWordsOpenTheSameWallet() throws {
        for vector in [Self.legacyPassword, Self.legacyUnicode, Self.polyseedOffset, Self.bip39Trezor] {
            let wallet = try open(MONERO_WalletManager_recoveryWallet(
                wm, path("effective-\(vector.spendKey.prefix(8))"), "pw", vector.effectiveWords, 0, 0, 1, ""
            ), "effective words")
            XCTAssertEqual(address(wallet), vector.address, vector.effectiveWords)
        }
    }

    func testOffsetIsRawBytes() {
        // NFD "ü" is other bytes than NFC "ü": wallet2 does not normalize.
        let nfc = SeedPassphrase.seedOffset(spendKey: bytes(Self.legacySpendKey), passphrase: "\u{00FC}")
        let nfd = SeedPassphrase.seedOffset(spendKey: bytes(Self.legacySpendKey), passphrase: "u\u{0308}")
        XCTAssertNotNil(nfc)
        XCTAssertNotEqual(nfc, nfd)
        XCTAssertNil(SeedPassphrase.seedOffset(spendKey: [1, 2, 3], passphrase: "x"))
    }

    // MARK: - 16 words: polyseed

    func testPolyseedCryptMatchesTheReferenceLibrary() {
        XCTAssertEqual(SeedPassphrase.polyseedIsEncrypted(Self.polyseedWords), false)
        XCTAssertEqual(SeedPassphrase.polyseedCrypt(Self.polyseedWords, passphrase: "password"), Self.polyseedEncrypted)
        XCTAssertEqual(SeedPassphrase.polyseedIsEncrypted(Self.polyseedEncrypted), true)
        XCTAssertEqual(SeedPassphrase.polyseedCrypt(Self.polyseedEncrypted, passphrase: "password"), Self.polyseedWords)
        // A wrong passphrase decrypts to another valid, plain phrase.
        let wrong = SeedPassphrase.polyseedCrypt(Self.polyseedEncrypted, passphrase: "Password")
        XCTAssertNotNil(wrong)
        XCTAssertNotEqual(wrong, Self.polyseedWords)
        XCTAssertEqual(wrong.flatMap(SeedPassphrase.polyseedIsEncrypted), false)
    }

    func testPolyseedCryptNormalizesThePassphrase() {
        // The library takes NFKD of the passphrase, so NFC and NFD agree.
        let nfc = SeedPassphrase.polyseedCrypt(Self.polyseedWords, passphrase: "Gr\u{00FC}\u{00DF}e")
        let nfd = SeedPassphrase.polyseedCrypt(Self.polyseedWords, passphrase: "Gru\u{0308}\u{00DF}e")
        XCTAssertNotNil(nfc)
        XCTAssertEqual(nfc, nfd)
        XCTAssertEqual(nfc.flatMap { SeedPassphrase.polyseedCrypt($0, passphrase: "Gru\u{0308}\u{00DF}e") }, Self.polyseedWords)
    }

    func testPolyseedCryptRefusesOverlongPassphrasesAndBadPhrases() {
        XCTAssertNil(SeedPassphrase.polyseedCrypt(Self.polyseedWords, passphrase: String(repeating: "a", count: 257)))
        XCTAssertNotNil(SeedPassphrase.polyseedCrypt(Self.polyseedWords, passphrase: String(repeating: "a", count: 256)))
        XCTAssertNil(SeedPassphrase.polyseedCrypt("raven tail swear", passphrase: "password"))
        XCTAssertNil(SeedPassphrase.polyseedIsEncrypted("raven tail swear"))
        XCTAssertNil(SeedPassphrase.polyseedSpendKey("raven tail swear"))
    }

    func testPolyseedKeygenMatchesTheReferenceLibrary() throws {
        XCTAssertEqual(hex(SeedPassphrase.polyseedSpendKey(Self.polyseedWords)), Self.polyseedKeygen)
        // Decrypting gives back the plain phrase, so the same wallet.
        let wallet = try open(MONERO_WalletManager_createWalletFromPolyseed(
            wm, path("polyseed-decrypted"), "pw", 0,
            try XCTUnwrap(SeedPassphrase.polyseedCrypt(Self.polyseedEncrypted, passphrase: "password")), "", false, 0, 1
        ), "decrypted polyseed")
        XCTAssertEqual(address(wallet), Self.polyseedAddress)
    }

    /// A Polyseed opened as it is (no passphrase applied) makes the wallet
    /// of `polyseedWalletKey`. That holds for plain words, and for encrypted
    /// words opened with no passphrase: a wallet of the still-encrypted
    /// data, which is not the wallet of the decrypted words.
    func testPolyseedWalletKeyIsTheKeyWallet2Makes() throws {
        var addresses: [String: String] = [:]
        for (label, phrase) in [("plain", Self.polyseedWords), ("encrypted", Self.polyseedEncrypted)] {
            let asItIs = try open(MONERO_WalletManager_createWalletFromPolyseed(
                wm, path("polyseed-as-it-is-\(label)"), "pw", 0, phrase, "", false, 0, 1
            ), "polyseed as it is, \(label)")
            let key = try XCTUnwrap(hex(SeedPassphrase.polyseedWalletKey(phrase)), label)
            let fromKey = try open(MONERO_WalletManager_createDeterministicWalletFromSpendKey(
                wm, path("polyseed-key-\(label)"), "pw", "English", 0, 0, key, 1
            ), "key wallet, \(label)")
            XCTAssertFalse(address(asItIs).isEmpty, label)
            XCTAssertEqual(address(fromKey), address(asItIs), label)
            XCTAssertEqual(seed(fromKey), seed(asItIs), "\(label): the same 25 words")
            addresses[label] = address(asItIs)
        }
        XCTAssertEqual(addresses["plain"], Self.polyseedAddress)
        XCTAssertNotEqual(addresses["encrypted"], Self.polyseedAddress, "not the wallet of the decrypted words")
        XCTAssertNil(SeedPassphrase.polyseedWalletKey("raven tail swear"))
    }

    /// Feather (and Cake, for a plain phrase): the wallet2 offset on the
    /// keygen key. wallet2's own polyseed passphrase path agrees with the
    /// reference, and so does the in-memory derivation.
    func testPolyseedOffsetMatchesTheReference() throws {
        let vector = Self.polyseedOffset
        let wallet = try open(MONERO_WalletManager_createWalletFromPolyseed(
            wm, path("polyseed-offset"), "pw", 0, Self.polyseedWords, vector.passphrase, false, 0, 1
        ), "polyseed + offset")
        XCTAssertEqual(address(wallet), vector.address)

        let key = try XCTUnwrap(SeedPassphrase.polyseedSpendKey(Self.polyseedWords))
        XCTAssertEqual(hex(SeedPassphrase.seedOffset(spendKey: key, passphrase: vector.passphrase)), vector.spendKey)
    }

    // MARK: - 24 words: BIP39

    func testBip39PassphraseMatchesTheReference() throws {
        let key = try SeedPassphrase.bip39SpendKey(mnemonic: Self.bip39Words, passphrase: Self.bip39Trezor.passphrase)
        XCTAssertEqual(hex(key), Self.bip39Trezor.spendKey)
        XCTAssertEqual(
            Mnemonic.seed(mnemonic: Self.bip39Words, passphrase: "TREZOR")?.map { String(format: "%02x", $0) }.joined(),
            "bda85446c68413707090a52022edd26a1c9462295029f2e60cd7c4f2bbd3097170af7a4d73245cafa9c3cca8d561a7c3de6f5d4a10be8ed2a5e608d68f92fcc8"
        )

        let wallet = try open(MONERO_WalletManager_createDeterministicWalletFromSpendKey(
            wm, path("bip39-trezor"), "pw", "English", 0, 0, Self.bip39Trezor.spendKey, 1
        ), "bip39 + passphrase")
        XCTAssertEqual(address(wallet), Self.bip39Trezor.address)
        XCTAssertEqual(seed(wallet), Self.bip39Trezor.effectiveWords)
    }
}
