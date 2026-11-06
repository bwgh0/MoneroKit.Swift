import Foundation

public struct Node {
    public let url: URL
    public let isTrusted: Bool
    public let login: String?
    public let password: String?
    public let proxy: String?
    /// Demand a certificate-verified TLS connection (against the CA roots
    /// bundled with MoneroKit). Only enable for nodes whose certificate chain
    /// is known to verify against those roots; a node that fails verification
    /// is dropped, not downgraded. When false, wallet2's autodetect behavior
    /// is kept: TLS when the node offers it, but the peer is never verified.
    public let requireVerifiedTLS: Bool

    public init(url: URL, isTrusted: Bool, login: String? = nil, password: String? = nil, proxy: String? = nil, requireVerifiedTLS: Bool = false) {
        self.url = url
        self.isTrusted = isTrusted
        self.login = login
        self.password = password
        self.proxy = proxy
        self.requireVerifiedTLS = requireVerifiedTLS
    }

    public var description: String {
        let modeStr = isTrusted ? "trusted" : "untrusted"
        return "\(url.absoluteString) (\(modeStr)) \(login == nil ? "no credentials" : "has credentials")"
    }
}
