import CMonero
import Foundation

/// Seed passphrase derivations, in memory: no wallet and no files, so a
/// passphrase never reaches the disk. Each one is the reference tool's own
/// definition:
///
/// - 25 words: the wallet2 seed offset (`cryptonote::decrypt_key`), as
///   monero-wallet-cli and Feather restore a seed with an offset.
/// - 16 words: `polyseed_crypt` from the polyseed library (the encrypted
///   feature bit), and the wallet2 offset on `polyseed_keygen` for a plain
///   phrase with a passphrase (Feather, and Cake for a plain phrase).
/// - 24 words: the BIP39 passphrase in the PBKDF2 salt, then the pinned
///   `spendKeyHexFromBip39` path.
///
/// The goldens in SeedPassphraseTests pin each one against
/// monero-wallet-rpc and a native build of the polyseed library.
public enum SeedPassphrase {
    /// The longest passphrase, in bytes of its NFKD form, that
    /// `polyseedCrypt` accepts. The library normalizes into a 360-byte
    /// buffer (`POLYSEED_STR_SIZE`); this leaves room for differences
    /// between Unicode versions.
    public static let polyseedPassphraseLimit = 256

    /// wallet2 seed offset: `sc_reduce32(key - cn_slow_hash(passphrase))`.
    /// The passphrase goes in as its UTF-8 bytes, not normalized, as wallet2
    /// reads it. Nil when `spendKey` is not 32 bytes.
    public static func seedOffset(spendKey: [UInt8], passphrase: String) -> [UInt8]? {
        guard spendKey.count == 32 else { return nil }
        var bytes = Array(passphrase.utf8)
        defer { wipe(&bytes) }
        var out = [UInt8](repeating: 0, count: 32)
        let ok = bytes.withUnsafeBufferPointer { pass in
            pass.withMemoryRebound(to: CChar.self) { chars in
                // An empty array has no base address; wallet2 hashes 0 bytes.
                let empty: [CChar] = [0]
                return empty.withUnsafeBufferPointer { fallback in
                    MONERO_seedOffsetKey(spendKey, chars.baseAddress ?? fallback.baseAddress, chars.count, &out)
                }
            }
        }
        return ok ? out : nil
    }

    /// True: the phrase carries the polyseed encrypted feature bit. Nil
    /// when it does not decode as a polyseed.
    public static func polyseedIsEncrypted(_ phrase: String) -> Bool? {
        switch MONERO_polyseed_isEncrypted(phrase) {
        case 1: return true
        case 0: return false
        default: return nil
        }
    }

    /// `polyseed_crypt`: encrypts a plain phrase, or decrypts an encrypted
    /// one, with `passphrase`, in the phrase's own language. Nil when the
    /// phrase does not decode or the passphrase is over the limit.
    public static func polyseedCrypt(_ phrase: String, passphrase: String) -> String? {
        guard passphrase.decomposedStringWithCompatibilityMapping.utf8.count <= polyseedPassphraseLimit else {
            return nil
        }
        guard let pointer = MONERO_polyseed_crypt(phrase, passphrase) else { return nil }
        defer {
            let mutable = UnsafeMutablePointer(mutating: pointer)
            memset_s(mutable, strlen(pointer), 0, strlen(pointer))
            MONERO_free(mutable)
        }
        return String(cString: pointer)
    }

    /// `polyseed_keygen`: the phrase's 32-byte secret spend key, before
    /// wallet2 reduces it. Nil when the phrase does not decode.
    public static func polyseedSpendKey(_ phrase: String) -> [UInt8]? {
        var out = [UInt8](repeating: 0, count: 32)
        return MONERO_polyseed_keygen(phrase, &out) ? out : nil
    }

    /// The secret spend key of the wallet that wallet2 makes from a Polyseed
    /// phrase as it is, with no passphrase applied: the keygen key, reduced.
    /// For an encrypted phrase this is the wallet of the still-encrypted
    /// data, the one a restore with no passphrase opens. Nil when the phrase
    /// does not decode.
    public static func polyseedWalletKey(_ phrase: String) -> [UInt8]? {
        guard let key = polyseedSpendKey(phrase) else { return nil }
        return reduceECKey(key)
    }

    /// The BIP39 spend key with a passphrase (PBKDF2 salt
    /// "mnemonic" + NFKD(passphrase), then m/44'/128'/0'/0/0 mod l), as
    /// 32 little-endian bytes.
    public static func bip39SpendKey(mnemonic: [String], passphrase: String) throws -> [UInt8] {
        let hex = try spendKeyHexFromBip39(mnemonic: mnemonic, passphrase: passphrase)
        guard let bytes = Data(hexString: hex), bytes.count == 32 else { throw MoneroKitError.invalidSeed }
        return Array(bytes)
    }

    private static func wipe(_ bytes: inout [UInt8]) {
        let count = bytes.count
        bytes.withUnsafeMutableBytes { raw in
            if let base = raw.baseAddress { memset_s(base, count, 0, count) }
        }
    }
}

private extension Data {
    init?(hexString: String) {
        guard hexString.count % 2 == 0 else { return nil }
        var data = Data(capacity: hexString.count / 2)
        var index = hexString.startIndex
        while index < hexString.endIndex {
            let next = hexString.index(index, offsetBy: 2)
            guard let byte = UInt8(hexString[index..<next], radix: 16) else { return nil }
            data.append(byte)
            index = next
        }
        self = data
    }
}
