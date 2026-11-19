// Marks transfers between your own accounts so they aren't spending or income.

import Foundation

public enum Transfers {
    static let pairWindowDays = 5
    static let paymentWords = ["PAYMENT", "PMT", "PYMT", "TRANSFER", "XFER", "AUTOPAY", "ACH", "EPAY", "E-PAYMENT"]

    static func looksLikePayment(_ t: Txn) -> Bool {
        let name = t.name.uppercased()
        return paymentWords.contains { name.contains($0) }
    }

    /// Recomputes `isTransfer` for all transactions. Returns how many are transfers.
    @discardableResult
    public static func detect(_ db: Database) throws -> Int {
        let kinds = Dictionary(try db.accounts().map { ($0.id, $0.kind) }, uniquingKeysWith: { a, _ in a })
        let txns = try db.allTxns()
        func liability(_ id: String) -> Bool { kinds[id].map(isLiabilityType) ?? false }

        // Pair opposite amounts across accounts. One side must be credit/loan or
        // read like a payment, so a purchase and unrelated refund don't pair.
        var byAmount: [Cents: [Int]] = [:]
        for (i, t) in txns.enumerated() where !t.pending && t.amountCents > 0 {
            byAmount[t.amountCents, default: []].append(i)
        }
        var paired = Set<Int>()
        for (i, out) in txns.enumerated() where !out.pending && out.amountCents < 0 {
            guard let candidates = byAmount[-out.amountCents] else { continue }
            let best = candidates
                .filter { j in
                    let inn = txns[j]
                    return !paired.contains(j)
                        && inn.accountID != out.accountID
                        && abs(inn.date - out.date) <= pairWindowDays
                        && (liability(inn.accountID) || liability(out.accountID)
                            || looksLikePayment(inn) || looksLikePayment(out))
                }
                .min { abs(txns[$0].date - out.date) < abs(txns[$1].date - out.date) }
            if let best {
                paired.insert(best)
                paired.insert(i)
            }
        }

        try db.transaction {
            for (i, t) in txns.enumerated() {
                let now = paired.contains(i)
                if now != t.isTransfer { try db.setTxnTransfer(t.id, now) }
            }
        }
        return paired.count
    }
}
