// Pulls balances and transactions from SimpleFIN Bridge into SQLite, then
// re-runs transfer detection and categorization.

import Foundation

public struct SyncReport: Sendable {
    public var accounts = 0
    public var updated = 0
    public var errors: [String] = []

    public var summary: String {
        ([ "\(accounts) accounts · \(updated) transactions updated"] + errors).joined(separator: " · ")
    }
}

public enum Sync {
    /// Days re-fetched before the last sync, for late and pending changes.
    static let overlapDays = 7
    static let pendingMatchDays = 7

    static func unixDay(_ ts: Int64, calendar: Calendar) -> Day? {
        ts > 0 ? Day(Date(timeIntervalSince1970: TimeInterval(ts)), calendar: calendar) : nil
    }

    public static func itemID(_ a: SAccount) -> String { "sfin:\(a.org.key)" }
    public static func accountID(_ a: SAccount) -> String { "sfin:\(a.id)" }

    /// SimpleFIN has no account types; guess from names and balance sign.
    public static func guessKind(name: String, institution: String, balance: Cents) -> String {
        let n = name.lowercased()
        let inst = institution.lowercased()
        let brokerage = ["investments", "brokerage", "vanguard", "schwab", "robinhood", "etrade", "e*trade"]
            .contains { inst.contains($0) }
        func has(_ words: [String]) -> Bool { words.contains { n.contains($0) } }
        if has(["brokerage", "ira", "401k", "401(k)", "roth", "invest", "hsa", "529"]) { return "investment" }
        if has(["card", "credit", "visa", "mastercard", "amex", "platinum", "sapphire", "quicksilver",
                "venture", "discover it", "freedom"]) { return "credit" }
        if has(["loan", "mortgage", "auto"]) { return "loan" }
        if brokerage { return "investment" }
        return balance < 0 ? "credit" : "depository"
    }

    private static let maskRegex = try! NSRegularExpression(
        pattern: #"(?:\s*(?:\.{2,}|x+|\*+)\d{3,4}|\s*\((?:\.{2,}|x+|\*+)?\d{3,4}\))+\s*$"#)

    /// Banks put the last digits in the name: "Blue Cash Everyday® (1009)",
    /// "Clear Access Banking ...2213 (2213)". Returns (clean name, mask).
    public static func splitMask(_ name: String) -> (String, String?) {
        let ns = name as NSString
        guard let m = maskRegex.firstMatch(in: name, range: NSRange(location: 0, length: ns.length)),
              m.range.location > 0
        else { return (name, nil) }
        let tail = ns.substring(from: m.range.location)
        let last = tail.split(whereSeparator: { !($0.isASCII && $0.isNumber) }).last.map { String($0.suffix(4)) }
        let clean = ns.substring(to: m.range.location)
        return (String(clean.reversed().drop(while: \.isWhitespace).reversed()), last)
    }

    static func toTxn(account: String, _ t: STxn, today: Day, calendar: Calendar) -> Txn? {
        guard let amount = t.amount.cents else { return nil }
        let date = unixDay(t.posted, calendar: calendar)
            ?? t.transactedAt.flatMap { unixDay($0, calendar: calendar) } ?? today
        let payee = t.payee.flatMap { $0.trimmingCharacters(in: .whitespaces).isEmpty ? nil : $0 }
        let name = t.description.trimmingCharacters(in: .whitespaces).isEmpty
            ? (payee ?? t.memo ?? "") : t.description
        return Txn(id: "\(account):\(t.id)", accountID: account, date: date, name: name, merchantName: payee,
                   amountCents: amount, pending: t.pending || t.posted == 0, source: "simplefin")
    }

    /// Writes one `/accounts` response. Dropped pending rows are deleted; their
    /// user category and notes move to the posted replacement.
    @discardableResult
    public static func apply(_ db: Database, _ set: AccountSet, windowStart: Day, today: Day,
                             calendar: Calendar = .current) throws -> SyncReport {
        var report = SyncReport(errors: set.messages)
        let now = timestamp()
        try db.transaction {
            for a in set.accounts {
                let item = itemID(a)
                let institution = a.org.displayName
                try db.upsertItem(id: item, institutionID: a.org.domain, name: institution)
                let problem = report.errors.first { $0.lowercased().contains(institution.lowercased()) }
                try db.run("UPDATE items SET last_sync = ?, status = ?, error = ? WHERE item_id = ?",
                           now, problem == nil ? "ok" : "error", problem, item)

                let id = accountID(a)
                let balance = a.balance.cents ?? 0
                let (name, mask) = splitMask(a.name)
                try db.upsertAccount(Account(
                    id: id, itemID: item, institution: institution, name: name, mask: mask,
                    kind: guessKind(name: a.name, institution: institution, balance: balance),
                    balanceCents: balance, availableCents: a.availableBalance?.cents,
                    currency: a.currency.flatMap { $0.count == 3 ? $0 : nil } ?? "USD",
                    updatedAt: now))
                try db.snapshotBalance(account: id, day: today, cents: balance)
                report.accounts += 1

                var seen = Set<String>()
                var postedNew: [Txn] = []
                for st in a.transactions {
                    guard let t = toTxn(account: id, st, today: today, calendar: calendar) else { continue }
                    seen.insert(t.id)
                    if !t.pending, try db.txn(t.id) == nil { postedNew.append(t) }
                    try db.upsertTxn(t)
                    report.updated += 1
                }

                let stale = try db.txns(account: id, from: windowStart, before: today + 1)
                    .filter { $0.pending && $0.source == "simplefin" && !seen.contains($0.id) }
                for old in stale {
                    if old.categorySource == .user || old.notes != nil,
                       let i = postedNew.firstIndex(where: {
                           $0.amountCents == old.amountCents && abs($0.date - old.date) <= pendingMatchDays
                       }) {
                        let p = postedNew.remove(at: i)
                        try db.run("UPDATE transactions SET category_id = ?, category_source = ?, notes = ? WHERE id = ?",
                                   old.categoryID, old.categorySource.rawValue, old.notes, p.id)
                    }
                    try db.deleteTxn(old.id)
                }
            }
        }
        return report
    }

    /// A week before the last sync, capped at the Bridge window.
    public static func windowStart(_ db: Database, today: Day, calendar: Calendar = .current) throws -> Day {
        let earliest = today - SimpleFIN.maxWindowDays
        guard let raw = try db.meta("last_sync"), let last = parseTimestamp(raw) else {
            return earliest
        }
        return max(Day(last, calendar: calendar) - overlapDays, earliest)
    }

    /// Applies a fetched response and recomputes. Fetch is separate so the
    /// database never crosses actors.
    public static func finish(_ db: Database, _ set: AccountSet, windowStart: Day, today: Day) throws -> SyncReport {
        let report = try apply(db, set, windowStart: windowStart, today: today)
        try db.setMeta("last_sync", timestamp())
        try postProcess(db)
        return report
    }

    /// Marks every bank as needing attention after the Bridge refused access.
    public static func markFailed(_ db: Database, _ error: BridgeError) throws {
        if error == .revoked || error == .paymentRequired {
            try db.run("UPDATE items SET status = 'relink', error = ?", error.localizedDescription)
        }
    }

    /// Run after any data change: transfer detection, then categorization.
    public static func postProcess(_ db: Database) throws {
        try Transfers.detect(db)
        try Categorizer.applyAll(db)
    }
}
