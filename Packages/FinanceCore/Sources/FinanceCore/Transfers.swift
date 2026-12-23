// Marks transfers between your own accounts so they aren't spending or income.

import Foundation

public enum Transfers {
    static let pairWindowDays = 5
    static let paymentWords = [
        "PAYMENT", "PMT", "PYMT", "TRANSFER", "XFER", "AUTOPAY", "ACH", "EPAY", "E-PAYMENT", "EPAYMENT",
        "PAYMENTS", "CRCARDPMT", "PYMNTS", "AUTOPAYMENT", "TRANSFERS", "ADVANCE", "DISBURSEMENT",
    ]

    static func looksLikePayment(_ t: Txn) -> Bool {
        let name = normalizeMerchant(t.name)
        return paymentWords.contains { containsWord(name, $0) }
    }

    /// Recomputes `isTransfer` for all transactions. Returns how many are transfers.
    @discardableResult
    public static func detect(_ db: Database) throws -> Int {
        let kinds = Dictionary(try db.accounts().map { ($0.id, $0.kind) }, uniquingKeysWith: { a, _ in a })
        // Oldest first, then in the order they were stored, as in the desktop app: equally
        // good pairs below go to the first row, so the order decides which rows pair.
        let byID = Dictionary(try db.allTxns().map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let txns = try db.query("SELECT id FROM transactions ORDER BY date, rowid") { $0.text(0) }
            .compactMap { byID[$0] }
        func liability(_ t: Txn) -> Bool { kinds[t.accountID].map(isLiabilityType) ?? false }
        func loan(_ t: Txn) -> Bool { kinds[t.accountID] == "loan" }
        var payments: [Int: Bool] = [:]
        func payment(_ i: Int) -> Bool {
            if let known = payments[i] { return known }
            let found = looksLikePayment(txns[i])
            payments[i] = found
            return found
        }

        // Pair opposite amounts across accounts within the window. One side must be
        // credit/loan or read like a payment, so a purchase and unrelated refund don't pair.
        var byAmount: [Cents: [Int]] = [:]
        for (i, t) in txns.enumerated() where !t.pending && t.amountCents > 0 {
            byAmount[t.amountCents, default: []].append(i)
        }
        // (0 if it reads like a payment, days apart, outflow, inflow)
        var pairs: [(Int, Int, Int, Int)] = []
        for (i, out) in txns.enumerated() where !out.pending && out.amountCents < 0 {
            for j in byAmount[-out.amountCents] ?? [] {
                let inn = txns[j]
                let gap = abs(inn.date - out.date)
                if inn.accountID == out.accountID || gap > pairWindowDays { continue }
                let isPayment = payment(j) || payment(i)
                // Money into a card or loan from elsewhere is a payment, and money out of
                // a loan is its payout; a card purchase next to an equal deposit is neither.
                let payout = loan(out) && !liability(inn)
                if isPayment || payout || (liability(inn) && !liability(out)) {
                    pairs.append((isPayment ? 0 : 1, gap, i, j))
                }
            }
        }
        // Best pairs first, so a check does not claim the inflow of a card payment.
        pairs.sort { $0 < $1 }
        var transfer = Set<Int>()
        for (_, _, i, j) in pairs where !transfer.contains(i) && !transfer.contains(j) {
            transfer.insert(i)
            transfer.insert(j)
        }

        try db.transaction {
            for (i, t) in txns.enumerated() {
                let now = transfer.contains(i)
                if now != t.isTransfer { try db.setTxnTransfer(t.id, now) }
            }
        }
        return transfer.count
    }
}
