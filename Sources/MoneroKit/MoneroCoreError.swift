import Foundation

public enum MoneroCoreError: Error, LocalizedError {
    case walletNotInitialized
    case walletStatusError(String?)
    case insufficientFunds(String)
    case transactionEstimationFailed(String)
    case transactionSendFailed(String)
    case transactionCommitFailed(String)

    public var errorDescription: String? {
        switch self {
        case .walletNotInitialized:
            return "Wallet isn't initialized."
        case .walletStatusError(let msg):
            return msg ?? "Wallet returned an error."
        case .insufficientFunds(let balance):
            return "Insufficient funds — wallet has only \(balance) XMR available."
        case .transactionEstimationFailed(let msg):
            return "Couldn't estimate fee: \(msg)"
        case .transactionSendFailed(let msg):
            return "Couldn't build transaction: \(msg)"
        case .transactionCommitFailed(let msg):
            return "Couldn't broadcast transaction: \(msg)"
        }
    }

    /// The node refused the first transaction that did not go out: the rest
    /// did not go out.
    private static let partialCommitTail = " transactions went out, then the send stopped"
    /// Any other error for that transaction: the rest may have gone out too.
    private static let partialCommitUnconfirmedTail = " transactions went out, then the node did not confirm the rest"

    /// The text of `transactionCommitFailed` when a send of several
    /// transactions stopped after a part of them went out.
    /// `firstUnsentError` is wallet2's error for the first transaction that
    /// did not go out. It picks the tail and never goes into the text: its
    /// "was rejected by daemon" would read as a refusal of the whole send.
    static func partialCommitMessage(sent: Int, total: Int, firstUnsentError: String) -> String {
        "\(sent) of \(total)" + (nodeRefused(firstUnsentError) ? partialCommitTail : partialCommitUnconfirmedTail)
    }

    /// wallet2's commit error for a transaction that the node answered and
    /// refused (`tx_rejected` or `daemon_busy`). A "double spend" refusal
    /// does not count: an earlier try whose answer was lost may have spent
    /// the outputs. Same rule as Android.
    static func nodeRefused(_ error: String) -> Bool {
        let text = error.lowercased()
        if text.contains("double spend") { return false }
        return text.contains("was rejected by daemon") || text.hasPrefix("daemon is busy")
    }

    /// True for the commit error of a send of several transactions that
    /// stopped after a part of them went out.
    public var isPartialCommit: Bool {
        guard case let .transactionCommitFailed(message) = self else { return false }
        return message.hasSuffix(Self.partialCommitTail) || message.hasSuffix(Self.partialCommitUnconfirmedTail)
    }

    /// True for a partial commit where the node refused the first transaction
    /// that did not go out, so only the part went out. False for every other
    /// partial commit: the rest may have gone out too.
    public var partialCommitWasRefused: Bool {
        guard case let .transactionCommitFailed(message) = self else { return false }
        return message.hasSuffix(Self.partialCommitTail)
    }

    static func match(_ errorStr: String) -> MoneroCoreError? {
        let pattern = #"^not enough money to transfer, overall balance only (\d+\.\d+), sent amount \d+\.\d+$"#

        do {
            let regex = try NSRegularExpression(pattern: pattern, options: [])
            let nsString = errorStr as NSString
            let results = regex.matches(in: errorStr, options: [], range: NSRange(location: 0, length: nsString.length))

            if let match = results.first {
                // Extract the captured group (balance value)
                let balanceRange = match.range(at: 1)
                if balanceRange.location != NSNotFound {
                    let balance = nsString.substring(with: balanceRange)
                    return .insufficientFunds(balance)
                }
            }
        } catch {}

        return nil
    }
}
