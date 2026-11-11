import Foundation

/// The trust anchors for nodes with `Node.requireVerifiedTLS`.
///
/// iOS has no system CA store that wallet2's OpenSSL can read, so MoneroCore
/// hands this PEM file to wallet2 through `MONERO_TLS_CA_FILE` (monero_c
/// patch 0023). It holds the four ISRG roots that Let's Encrypt chains to:
/// ISRG Root X1 (RSA), ISRG Root X2 (ECDSA), and the generation Y roots
/// Root YR (RSA) and Root YE (ECDSA). The *.node.monero.one certificates come
/// from Let's Encrypt; with Root YE and Root YR here they keep verifying when
/// Let's Encrypt drops the X1/X2 cross-signs from its default chains.
/// TLSRootsTests pins the SHA-256 fingerprint of each root.
enum TLSRoots {
    static var bundledPEMPath: String? {
        Bundle.module.path(forResource: "tls-roots", ofType: "pem")
    }
}
