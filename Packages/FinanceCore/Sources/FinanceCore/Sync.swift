// SimpleFIN into SQLite, then transfer detection and categorization.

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
    /// How far apart a file's row and the bank's row of one transaction can be dated.
    static let importMatchDays = 2
    /// A hold with the same name as its posted row can post this much later.
    static let pendingNamedDays = 30
    /// Set once rows imported before bank sync deduped them were checked.
    static let importCleanupKey = "import_cleanup"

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
        // Overdrawn, not a card.
        if has(["checking", "savings"]) { return "depository" }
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

    static func sameMerchant(_ a: Txn, _ b: Txn) -> Bool {
        func names(_ t: Txn) -> [String] {
            [t.name, t.merchantName].compactMap { $0 }.map(normalizeMerchant).filter { !$0.isEmpty }
        }
        let other = names(b)
        return names(a).contains { x in other.contains { y in x.contains(y) || y.contains(x) } }
    }

    /// Pairs rows of equal amount within `days`, each used once: name matches first,
    /// then nearest date. Returns indexes into `old` and `new`. `allow` decides if a pair
    /// with different names may match, given its indexes and days apart.
    static func pairUp(_ old: [Txn], _ new: [Txn], days: Int,
                       allow: (Int, Int, Int) -> Bool) -> [(old: Int, new: Int)] {
        // (1 if the names differ, days apart, old, new)
        var pairs: [(Int, Int, Int, Int)] = []
        for (i, o) in old.enumerated() {
            for (j, n) in new.enumerated() where n.amountCents == o.amountCents {
                let apart = abs(n.date - o.date)
                if apart > days { continue }
                let otherName = !sameMerchant(o, n)
                if !otherName || allow(i, j, apart) { pairs.append((otherName ? 1 : 0, apart, i, j)) }
            }
        }
        pairs.sort { $0 < $1 }
        var usedOld = Set<Int>()
        var usedNew = Set<Int>()
        var out: [(old: Int, new: Int)] = []
        for (_, _, i, j) in pairs where !usedOld.contains(i) && !usedNew.contains(j) {
            usedOld.insert(i)
            usedNew.insert(j)
            out.append((old: i, new: j))
        }
        return out
    }

    /// Deletes `old`, moving its user category and notes to `newID`.
    static func replaceTxn(_ db: Database, _ old: Txn, with newID: String) throws {
        if old.categorySource == .user {
            try db.setTxnCategory(newID, old.categoryID, source: .user)
        }
        if let notes = old.notes {
            try db.run("UPDATE transactions SET notes = ? WHERE id = ?", notes, newID)
        }
        try db.deleteTxn(old.id)
    }

    /// Writes one `/accounts` response. Pending rows the Bridge dropped are deleted; their
    /// user category and notes move to the posted replacement. Without one, a row carrying
    /// either waits `pendingMatchDays` for it. New posted rows replace the same transaction
    /// imported from a file by the desktop app.
    @discardableResult
    public static func apply(_ db: Database, _ set: AccountSet, windowStart: Day, today: Day,
                             calendar: Calendar = .current) throws -> SyncReport {
        let messages = set.messages
        var report = SyncReport(errors: messages)
        let now = timestamp()
        let earliest = today - SimpleFIN.maxWindowDays
        try db.transaction {
            // Older versions kept a file's copy of a transaction the bank sent later.
            let cleanup = try db.meta(importCleanupKey) == nil

            let institutions = (try db.items().map(\.institutionName) + set.accounts.map(\.org.displayName))
                .map { $0.lowercased() }
            // An error that names no bank could be about any of them.
            let unattributed = messages.contains { message in
                let text = message.lowercased()
                return !institutions.contains { text.contains($0) }
            }

            for a in set.accounts {
                let item = itemID(a)
                let institution = a.org.displayName
                try db.upsertItem(id: item, institutionID: a.org.domain, name: institution)
                let problem = messages.first { $0.lowercased().contains(institution.lowercased()) }
                let synced: String? = problem == nil && !unattributed ? now : nil
                try db.run("""
                    UPDATE items SET last_sync = COALESCE(?, last_sync), status = ?, error = ? WHERE item_id = ?
                    """, synced, problem == nil ? "ok" : "error", problem, item)

                let id = accountID(a)
                let balance: Cents
                if let read = a.balance.cents {
                    balance = read
                } else {
                    report.errors.append("\(institution) \(a.name): balance not updated, could not read it")
                    balance = try db.account(id)?.balanceCents ?? 0
                }
                let (name, mask) = splitMask(a.name)
                try db.upsertAccount(Account(
                    id: id, itemID: item, institution: institution, name: name, mask: mask,
                    kind: guessKind(name: a.name, institution: institution, balance: balance),
                    balanceCents: balance, availableCents: a.availableBalance?.cents,
                    currency: a.currency.flatMap { $0.count == 3 ? $0 : nil } ?? "USD",
                    updatedAt: now))
                if a.balance.cents != nil {
                    try db.snapshotBalance(account: id, day: today, cents: balance)
                }
                report.accounts += 1

                var seen = Set<String>()
                var postedNew: [Txn] = []
                var unreadable = 0
                for st in a.transactions {
                    seen.insert("\(id):\(st.id)")
                    guard let t = toTxn(account: id, st, today: today, calendar: calendar) else {
                        unreadable += 1
                        continue
                    }
                    if !t.pending, try db.txn(t.id) == nil { postedNew.append(t) }
                    try db.upsertTxn(t)
                    report.updated += 1
                }
                if unreadable > 0 {
                    report.errors.append(
                        "\(institution) \(a.name): skipped \(unreadable) transactions with unreadable amounts")
                }

                let rows = try db.txns(account: id, through: today + importMatchDays)
                let imported = rows.filter { $0.source == "ofx" || $0.source == "csv" }
                let targets = cleanup ? rows.filter { !$0.pending && $0.source == "simplefin" } : postedNew
                // A file and the bank can name one purchase differently, but then it must
                // be the same day with a word in common: an equal amount is often another
                // purchase, such as two fares.
                var taken = Set<String>()
                let filePairs = pairUp(imported, targets, days: importMatchDays) { i, j, apart in
                    apart == 0 && sharesWord(imported[i].name, targets[j].name)
                }
                for pair in filePairs {
                    let kept = targets[pair.new]
                    // What was set on the bank's row stays.
                    if kept.categorySource == .user || kept.notes != nil {
                        try db.deleteTxn(imported[pair.old].id)
                    } else {
                        try replaceTxn(db, imported[pair.old], with: kept.id)
                    }
                    taken.insert(kept.id)
                }

                // A bank that reported an error sent no pending rows; that is not news.
                if problem != nil { continue }
                // The posted row can arrive a sync before the pending one is dropped, so
                // rows already stored count too, if nothing was set on them and the name fits.
                var posted = postedNew.filter { !taken.contains($0.id) }
                let fresh = posted.count
                let newIDs = Set(postedNew.map(\.id))
                posted += rows.filter {
                    !$0.pending && $0.source == "simplefin" && $0.categorySource != .user && $0.notes == nil
                        && seen.contains($0.id) && !taken.contains($0.id) && !newIDs.contains($0.id)
                }
                let dropped = rows.filter {
                    $0.pending && $0.source == "simplefin" && !seen.contains($0.id)
                        // Rows before `earliest` can no longer be requested.
                        && ($0.date >= windowStart || $0.date < earliest)
                }
                let edited = dropped.filter { $0.categorySource == .user || $0.notes != nil }
                for old in dropped where !(old.categorySource == .user || old.notes != nil) {
                    try db.deleteTxn(old.id)
                }
                let pairs = pairUp(edited, posted, days: pendingNamedDays) { _, j, apart in
                    j < fresh && apart <= pendingMatchDays
                }
                for pair in pairs {
                    try replaceTxn(db, edited[pair.old], with: posted[pair.new].id)
                }
                let paired = Set(pairs.map(\.old))
                for (i, old) in edited.enumerated() where today - old.date > pendingMatchDays && !paired.contains(i) {
                    try db.deleteTxn(old.id)
                }
            }
            if cleanup { try db.setMeta(importCleanupKey, "1") }
        }
        return report
    }

    /// Day a sync time falls on here.
    static func syncedOn(_ time: String?, calendar: Calendar) -> Day? {
        time.flatMap(parseTimestamp).map { Day($0, calendar: calendar) }
    }

    /// First day to request for a bank last synced at `time`; never synced is `earliest`.
    static func startAfter(_ time: String?, earliest: Day, calendar: Calendar) -> Day {
        syncedOn(time, calendar: calendar).map { $0 - overlapDays } ?? earliest
    }

    /// First day to request: `overlapDays` before the bank that synced longest ago, or the
    /// oldest pending row if earlier, within the Bridge window. A bank without an error that
    /// the others have left behind was removed on the Bridge and does not count;
    /// `refetchStart` covers it if it comes back.
    public static func windowStart(_ db: Database, today: Day, calendar: Calendar = .current) throws -> Day {
        let earliest = today - SimpleFIN.maxWindowDays
        let items = try db.items()
        let newest = items.compactMap { syncedOn($0.lastSync, calendar: calendar) }.max()
        func removed(_ item: Item) -> Bool {
            guard item.status == "ok", let newest,
                  let day = syncedOn(item.lastSync, calendar: calendar) else { return false }
            return newest - day > 1
        }
        let oldest = items.filter { !removed($0) }
            .map { startAfter($0.lastSync, earliest: earliest, calendar: calendar) }
            .min()
        let last = try oldest ?? startAfter(db.meta("last_sync"), earliest: earliest, calendar: calendar)
        let pending = try db.query(
            "SELECT MIN(date) FROM transactions WHERE pending = 1 AND source = 'simplefin'") { $0.optText(0) }
            .first.flatMap { $0 }.flatMap { Day(iso: $0) }
        return max(pending.map { min($0, last) } ?? last, earliest)
    }

    /// The day to fetch from again when the response from `start` holds an account not seen
    /// before, which needs the earliest day, or a bank that came back. Nil if `start` covers them.
    public static func refetchStart(_ db: Database, _ set: AccountSet, start: Day, today: Day,
                                    calendar: Calendar = .current) throws -> Day? {
        let earliest = today - SimpleFIN.maxWindowDays
        guard start > earliest else { return nil }
        let known = Set(try db.accounts().map(\.id))
        let items = try db.items()
        let needed = set.accounts.map { a -> Day in
            let item = itemID(a)
            guard known.contains(accountID(a)), let stored = items.first(where: { $0.id == item })
            else { return earliest }
            return startAfter(stored.lastSync, earliest: earliest, calendar: calendar)
        }.min()
        guard let needed, max(needed, earliest) < start else { return nil }
        return max(needed, earliest)
    }

    /// Applies a fetched response. Fetching is separate so the database stays on one actor.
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
