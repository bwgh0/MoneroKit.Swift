import BigInt
import CMonero
import Foundation
import HdWalletKit
import HsToolKit

private let saltPrefix = "mnemonic"
private let coinType: UInt32 = 128
private let ed25519CurveOrderHex = "1000000000000000000000000000000014DEF9DEA2F79CD65812631A5CF5D3ED"

func stringFromCString(_ cString: UnsafePointer<Int8>!) -> String? {
    guard let cString else { return nil }
    let swiftString = String(cString: cString)
    MONERO_free(UnsafeMutableRawPointer(mutating: cString))
    return swiftString
}

/// wallet2 renders a syntactically valid address even when its account keys
/// were never loaded (a failed `.keys` read leaves them default-constructed,
/// i.e. all zero bytes). No private key exists for that address — an all-zero
/// public key has no corresponding scalar — so funds sent to it are burned.
/// These are the exact base58 renderings of net-byte + 64 zero bytes +
/// checksum; anything matching them must never be shown, stored, or accepted
/// as a receive address.
public enum NullKeyAddress {
    public static let mainnet = "41d7FXjswpK1111111111111111111111111111111111111111111111111111111111111111111111111111112KhNi4"
    public static let testnet = "9sAejnQ9EBR1111111111111111111111111111111111111111111111111111111111111111111111111111115GTCxb"

    /// A 64-char all-zero hex string — what wallet2 returns for a secret key
    /// that was never loaded.
    public static let zeroSecretKey = String(repeating: "0", count: 64)

    /// True for a burn address: its public spend key or view key is all
    /// zero, the identity point or another point of order 2, 4 or 8. No
    /// wallet can own such a key, or every wallet can (the identity spend
    /// key of the public "abbey" seed), so money sent to it is lost.
    /// Standard, integrated and subaddress forms on every network. A real
    /// wallet's keys are never small-order, so this never matches one.
    public static func isNullKey(_ address: String) -> Bool {
        if address == mainnet || address == testnet { return true }
        guard let keys = publicKeys(of: address) else { return false }
        return isSmallOrder(keys.spend) || isSmallOrder(keys.view)
    }

    /// The public spend and view keys of a base58 address (95 characters:
    /// standard or subaddress; 106: integrated). Nil for any other shape.
    /// The checksum is not checked: wallet2's own check does that.
    static func publicKeys(of address: String) -> (spend: ArraySlice<UInt8>, view: ArraySlice<UInt8>)? {
        guard address.utf8.count == 95 || address.utf8.count == 106,
              let bytes = MoneroBase58.decode(address),
              bytes.count == 69 || bytes.count == 77,
              bytes[0] < 0x80 else { return nil }
        return (bytes[1 ..< 33], bytes[33 ..< 65])
    }

    /// The encodings of the 8 small-order points, with the sign bit
    /// cleared, plus their non-canonical forms p and p + 1 (libsodium's
    /// list). A key matches when it equals one of them with its own sign
    /// bit cleared.
    private static let smallOrderKeys: [[UInt8]] = [
        [UInt8](repeating: 0, count: 32),
        [0x01] + [UInt8](repeating: 0, count: 31),
        [0x26, 0xe8, 0x95, 0x8f, 0xc2, 0xb2, 0x27, 0xb0, 0x45, 0xc3, 0xf4, 0x89, 0xf2, 0xef, 0x98, 0xf0,
         0xd5, 0xdf, 0xac, 0x05, 0xd3, 0xc6, 0x33, 0x39, 0xb1, 0x38, 0x02, 0x88, 0x6d, 0x53, 0xfc, 0x05],
        [0xc7, 0x17, 0x6a, 0x70, 0x3d, 0x4d, 0xd8, 0x4f, 0xba, 0x3c, 0x0b, 0x76, 0x0d, 0x10, 0x67, 0x0f,
         0x2a, 0x20, 0x53, 0xfa, 0x2c, 0x39, 0xcc, 0xc6, 0x4e, 0xc7, 0xfd, 0x77, 0x92, 0xac, 0x03, 0x7a],
        [0xec] + [UInt8](repeating: 0xff, count: 30) + [0x7f],
        [0xed] + [UInt8](repeating: 0xff, count: 30) + [0x7f],
        [0xee] + [UInt8](repeating: 0xff, count: 30) + [0x7f],
    ]

    static func isSmallOrder(_ key: ArraySlice<UInt8>) -> Bool {
        guard key.count == 32 else { return false }
        let masked = Array(key.dropLast()) + [key[key.endIndex - 1] & 0x7f]
        return smallOrderKeys.contains(masked)
    }
}

/// Monero's base58: 8-byte blocks as 11 characters, the last partial
/// block as fewer.
enum MoneroBase58 {
    private static let alphabet = Array("123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz".utf8)
    /// Encoded width for a block of 0...8 bytes.
    private static let encodedSizes = [0, 2, 3, 5, 6, 7, 9, 10, 11]

    static func decode(_ string: String) -> [UInt8]? {
        let chars = Array(string.utf8)
        var out: [UInt8] = []
        out.reserveCapacity(chars.count * 8 / 11 + 8)
        var start = 0
        while start < chars.count {
            let block = chars[start ..< min(start + 11, chars.count)]
            guard let size = encodedSizes.firstIndex(of: block.count) else { return nil }
            var number: UInt64 = 0
            for char in block {
                guard let digit = alphabet.firstIndex(of: char) else { return nil }
                let (product, productOverflow) = number.multipliedReportingOverflow(by: 58)
                let (sum, sumOverflow) = product.addingReportingOverflow(UInt64(digit))
                guard !productOverflow, !sumOverflow else { return nil }
                number = sum
            }
            if size < 8, number >> (8 * UInt64(size)) != 0 { return nil }
            for shift in (0 ..< size).reversed() {
                out.append(UInt8(truncatingIfNeeded: number >> (8 * UInt64(shift))))
            }
            start += 11
        }
        return out
    }
}

/// Monero secret spend key (32-byte little-endian scalar, hex) for a BIP39
/// mnemonic: PBKDF2 seed → BIP44 m/44'/128'/0'/0/0 secp256k1 key → reduced
/// mod the ed25519 group order. This is the wallet-defining derivation for
/// `.bip39` wallets — the golden test in Bip39DerivationTests pins it, and
/// every wallet created since the scheme shipped depends on it not moving.
func spendKeyHexFromBip39(mnemonic: [String], passphrase: String = "") throws -> String {
    // PBKDF2 of an empty phrase is one fixed key: every such wallet would
    // be the same wallet.
    guard !MoneroCore.isEmptySeed(mnemonic) else { throw MoneroKitError.invalidSeed }
    guard let seed = Mnemonic.seed(mnemonic: mnemonic, prefix: saltPrefix, passphrase: passphrase) else {
        throw MoneroKitError.invalidSeed
    }

    let hdWallet = HDWallet(seed: seed, coinType: coinType, xPrivKey: HDExtendedKeyVersion.xprv.rawValue)
    let secp256kPrivateKey = try hdWallet.privateKey(account: 0, index: 0, chain: .external).raw
    return Data(reduceECKey(secp256kPrivateKey.bytes)).hs.hex
}

func legacySeedFromBip39(mnemonic: [String], passphrase: String = "") throws -> String {
    let spendKeyHex = try spendKeyHexFromBip39(mnemonic: mnemonic, passphrase: passphrase)

    // `!isEmpty` matters: bytesToWords is a fork addition to wallet2, and a
    // library build that lacks it stubs it with "". Treating that as a valid
    // seed sends an empty mnemonic into wallet2's recovery, which fails and
    // leaves a keyless wallet — fail here instead.
    guard let legacySeed = legacySeedFromKey(key: spendKeyHex), !legacySeed.isEmpty else {
        throw MoneroKitError.invalidSeed
    }

    return legacySeed
}

func legacySeedFromKey(key: String) -> String? {
    let wordsCString = MONERO_Wallet_bytesToWords(key)
    return stringFromCString(wordsCString)
}

func reduceECKey(_ buffer: [UInt8]) -> [UInt8] {
    let curveOrder = BigUInt(ed25519CurveOrderHex, radix: 16)!
    let bigNumber = readBytes(buffer)

    var result = bigNumber % curveOrder

    // Convert result (BigUInt) to little-endian [UInt8] with 32 bytes
    var resultBuffer = [UInt8](repeating: 0, count: 32)
    for i in 0 ..< 32 {
        resultBuffer[i] = UInt8(result & 0xFF)
        result >>= 8
    }

    return resultBuffer
}

func readBytes(_ bytes: [UInt8]) -> BigUInt {
    var result = BigUInt(0)
    for (i, byte) in bytes.enumerated() {
        result += BigUInt(byte) << (8 * i)
    }
    return result
}
