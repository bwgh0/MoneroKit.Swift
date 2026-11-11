import CryptoKit
import Foundation
import Security
@testable import MoneroKit
import XCTest

/// The bundled TLS roots (tls-roots.pem) that wallet2 verifies
/// *.node.monero.one against when a node has requireVerifiedTLS.
///
/// The chain fixtures in Resources/tls-chains are the certificates the
/// servers sent (openssl s_client -showcerts, 2026-11-10):
/// - chain-ye / chain-yr: Let's Encrypt's valid.ye / valid.yr test sites.
///   They send the short chain (leaf, YE2 or YR1) that ends at Root YE or
///   Root YR with no cross-sign, so only the generation Y roots carry them.
/// - chain-x1 / chain-x2: the valid.x1 / valid.x2 test sites (leaf, YR1 or
///   YE1, then Root YR or Root YE cross-signed by X1 or X2).
/// - chain-us-node / chain-eu-node: our nodes, as served today.
/// - self-signed-node / chain-impostor: generated for this test. The
///   impostor is a self-made CA named "Root YE" that issues node.monero.one.
///
/// The test sites' leaves live 6 days, so every evaluation runs at a fixed
/// date inside all fixtures' validity. These tests use Apple's verifier;
/// the same fixtures pass and fail the same way under OpenSSL 3
/// (`openssl verify -attime -purpose sslserver`, release log 2026-11-10).
final class TLSRootsTests: XCTestCase {

    /// SHA-256 of each root's DER, from letsencrypt.org/certificates and
    /// checked against the same certificate on crt.sh.
    private static let pinnedRoots: [String: String] = [
        "ISRG Root X1": "96bcec06264976f37460779acf28c5a7cfe8a3c0aae11a8ffcee05c0bddf08c6",
        "ISRG Root X2": "69729b8e15a86efc177a57afb7171dfc64add28c2fca8cf1507e34453ccb1470",
        "Root YE": "e14ffcad5b0025731006caa43a121a22d8e9700f4fb9cf852f02a708aa5d5666",
        "Root YR": "e57b7e6f150c419102e8d5c055729ff967b9d1a829bf00cec89ca604ebf4a86f",
    ]

    /// 2026-11-11 12:00 UTC: inside every fixture's validity window.
    private static let verifyDate = Date(timeIntervalSince1970: 1_794_398_400)

    // MARK: - The bundle

    func testBundleHoldsExactlyTheFourPinnedISRGRoots() throws {
        let roots = try bundledRoots()
        XCTAssertEqual(roots.count, 4)
        var byName: [String: String] = [:]
        for root in roots {
            let name = try XCTUnwrap(SecCertificateCopySubjectSummary(root) as String?)
            byName[name] = sha256Hex(root)
        }
        XCTAssertEqual(byName, Self.pinnedRoots)
    }

    func testEachBundledRootIsSelfSignedAndAnchorsItself() throws {
        for root in try bundledRoots() {
            let name = SecCertificateCopySubjectSummary(root) as String? ?? "?"
            XCTAssertTrue(evaluate([root], anchors: [root], host: nil), "\(name) does not verify as its own anchor")
        }
    }

    // MARK: - Chains that end at each root

    func testChainEndingAtRootYEVerifies() throws {
        let chain = try fixture("chain-ye")
        XCTAssertEqual(chain.count, 2, "fixture should be the short chain: leaf, YE2")
        XCTAssertTrue(evaluate(chain, anchors: try bundledRoots(), host: "valid.ye.test-certs.letsencrypt.org"))
        // X1 and X2 alone do not carry it: the new root is what verifies it.
        XCTAssertFalse(evaluate(chain, anchors: try bundledRoots(named: ["ISRG Root X1", "ISRG Root X2"]),
                                host: "valid.ye.test-certs.letsencrypt.org"))
    }

    func testChainEndingAtRootYRVerifies() throws {
        let chain = try fixture("chain-yr")
        XCTAssertEqual(chain.count, 2, "fixture should be the short chain: leaf, YR1")
        XCTAssertTrue(evaluate(chain, anchors: try bundledRoots(), host: "valid.yr.test-certs.letsencrypt.org"))
        XCTAssertFalse(evaluate(chain, anchors: try bundledRoots(named: ["ISRG Root X1", "ISRG Root X2"]),
                                host: "valid.yr.test-certs.letsencrypt.org"))
    }

    func testChainEndingAtISRGRootX1Verifies() throws {
        let chain = try fixture("chain-x1")
        XCTAssertTrue(evaluate(chain, anchors: try bundledRoots(named: ["ISRG Root X1"]),
                               host: "valid.x1.test-certs.letsencrypt.org"))
        XCTAssertTrue(evaluate(chain, anchors: try bundledRoots(), host: "valid.x1.test-certs.letsencrypt.org"))
    }

    func testChainEndingAtISRGRootX2Verifies() throws {
        let chain = try fixture("chain-x2")
        XCTAssertTrue(evaluate(chain, anchors: try bundledRoots(named: ["ISRG Root X2"]),
                               host: "valid.x2.test-certs.letsencrypt.org"))
        XCTAssertTrue(evaluate(chain, anchors: try bundledRoots(), host: "valid.x2.test-certs.letsencrypt.org"))
    }

    // MARK: - Our nodes

    func testOurNodeChainsStillVerify() throws {
        let roots = try bundledRoots()
        let us = try fixture("chain-us-node")
        let eu = try fixture("chain-eu-node")
        XCTAssertTrue(evaluate(us, anchors: roots, host: "us.node.monero.one"))
        XCTAssertTrue(evaluate(us, anchors: roots, host: "node.monero.one"))
        XCTAssertTrue(evaluate(eu, anchors: roots, host: "eu.node.monero.one"))
        XCTAssertTrue(evaluate(eu, anchors: roots, host: "node.monero.one"))
    }

    // MARK: - Refusals

    func testSelfSignedNodeCertificateIsRefused() throws {
        let cert = try fixture("self-signed-node")
        XCTAssertEqual(cert.count, 1)
        XCTAssertFalse(evaluate(cert, anchors: try bundledRoots(), host: "node.monero.one"))
    }

    func testImpostorRootNamedRootYEIsRefused() throws {
        let chain = try fixture("chain-impostor")
        XCTAssertEqual(chain.count, 2)
        XCTAssertFalse(evaluate(chain, anchors: try bundledRoots(), host: "node.monero.one"))
    }

    // MARK: - Helpers

    private func evaluate(_ chain: [SecCertificate], anchors: [SecCertificate], host: String?) -> Bool {
        let policy = host.map { SecPolicyCreateSSL(true, $0 as CFString) } ?? SecPolicyCreateBasicX509()
        var trust: SecTrust?
        guard SecTrustCreateWithCertificates(chain as CFArray, policy, &trust) == errSecSuccess,
              let trust else { return false }
        SecTrustSetAnchorCertificates(trust, anchors as CFArray)
        SecTrustSetAnchorCertificatesOnly(trust, true)
        SecTrustSetNetworkFetchAllowed(trust, false)
        SecTrustSetVerifyDate(trust, Self.verifyDate as CFDate)
        var error: CFError?
        return SecTrustEvaluateWithError(trust, &error)
    }

    private func bundledRoots(named names: Set<String>? = nil) throws -> [SecCertificate] {
        let path = try XCTUnwrap(TLSRoots.bundledPEMPath, "tls-roots.pem missing from the MoneroKit bundle")
        let roots = try parsePEM(String(contentsOfFile: path, encoding: .utf8))
        guard let names else { return roots }
        let picked = roots.filter { names.contains(SecCertificateCopySubjectSummary($0) as String? ?? "") }
        XCTAssertEqual(picked.count, names.count)
        return picked
    }

    private func fixture(_ name: String) throws -> [SecCertificate] {
        let url = try XCTUnwrap(
            Bundle.module.url(forResource: name, withExtension: "pem", subdirectory: "tls-chains"),
            "fixture \(name).pem missing"
        )
        return try parsePEM(String(contentsOf: url, encoding: .utf8))
    }

    private func parsePEM(_ pem: String) throws -> [SecCertificate] {
        var certs: [SecCertificate] = []
        var body: String?
        for line in pem.split(whereSeparator: \.isNewline).map({ $0.trimmingCharacters(in: .whitespaces) }) {
            if line == "-----BEGIN CERTIFICATE-----" {
                body = ""
            } else if line == "-----END CERTIFICATE-----" {
                let der = try XCTUnwrap(body.flatMap { Data(base64Encoded: $0) }, "bad base64 in PEM")
                certs.append(try XCTUnwrap(SecCertificateCreateWithData(nil, der as CFData), "not a certificate"))
                body = nil
            } else if body != nil {
                body! += line
            }
        }
        return certs
    }

    private func sha256Hex(_ cert: SecCertificate) -> String {
        let der = SecCertificateCopyData(cert) as Data
        return SHA256.hash(data: der).map { String(format: "%02x", $0) }.joined()
    }
}
