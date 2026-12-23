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
    /// JSON: the id of each hold → the last day the bank listed it.
    static let holdsListedKey = "holds_listed"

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
        // "Sapphire Checking" and "Platinum Savings" are named like cards but aren't.
        let deposit = has(["checking", "savings"])
        if has(["brokerage", "ira", "401k", "401(k)", "roth", "invest", "hsa", "529"]) { return "investment" }
        if has(["card", "credit", "visa", "mastercard", "amex"])
            || !deposit && has(["platinum", "sapphire", "quicksilver", "venture", "discover it", "freedom"]) {
            return "credit"
        }
        if has(["loan", "mortgage"]) || !deposit && has(["auto"]) { return "loan" }
        if brokerage { return "investment" }
        // Overdrawn, not a card.
        if deposit { return "depository" }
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

    /// `undated` is the day for a transaction the bank gave none.
    static func toTxn(account: String, _ t: STxn, undated: Day, calendar: Calendar) -> Txn? {
        guard !t.id.isEmpty, let amount = t.amount.cents else { return nil }
        let date = unixDay(t.posted, calendar: calendar)
            ?? t.transactedAt.flatMap { unixDay($0, calendar: calendar) } ?? undated
        let payee = t.payee.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        let name = t.description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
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

    /// Pairs rows of equal amount, each used once: name matches first, then nearest date.
    /// Returns indexes into `old` and `new`. `gap` gives the days between a pair, or nil if
    /// it can't match. `allow` decides if a pair with different names may match, given its
    /// indexes and that gap.
    static func pairUp(_ old: [Txn], _ new: [Txn], gap: (Txn, Txn) throws -> Int?,
                       allow: (Int, Int, Int) -> Bool) rethrows -> [(old: Int, new: Int)] {
        // (1 if the names differ, days apart, old, new)
        var pairs: [(Int, Int, Int, Int)] = []
        for (i, o) in old.enumerated() {
            for (j, n) in new.enumerated() where n.amountCents == o.amountCents {
                guard let apart = try gap(o, n) else { continue }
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

    /// Days `date` lies outside `from...to`, negative before it.
    static func daysOutside(_ date: Day, from: Day, to: Day) -> Int {
        min(date - from, 0) + max(date - to, 0)
    }

    /// Pairs a hold with a posted row of another amount: a tip was added, or a gas pump held
    /// a fixed amount. Only if nothing else fits either row, since the amounts no longer tell
    /// two visits apart. Returns indexes into `holds` and `posted`. `daysAfter` gives the
    /// days from a hold to a posted row.
    static func pairChanged(_ holds: [Txn], _ posted: [Txn],
                            daysAfter: (Txn, Txn) -> Int) -> [(hold: Int, posted: Int)] {
        func fits(_ o: Txn, _ n: Txn) -> Bool {
            let days = daysAfter(o, n)
            let (held, amount) = (o.amountCents, n.amountCents)
            if held == amount { return abs(days) <= pendingNamedDays }
            // Not before the hold, but a time zone can put it a day early.
            guard (-1...pendingMatchDays).contains(days) else { return false }
            // Up to 35% over for a tip, 5% under for an exchange rate. Money in has no tips,
            // and multiplying an amount beyond the limit would overflow.
            let tip = (Cents.min / 135..<0).contains(held)
                && amount >= held * 135 / 100 && amount <= held * 95 / 100
            // Pumps hold whole dollars, such as $1 or $175, whatever is bought.
            func pump() -> Bool { held < 0 && amount < 0 && held % 100 == 0 && isGasStation(o) }
            return (tip || pump()) && sameMerchant(o, n)
        }
        var pairs: [(hold: Int, posted: Int)] = []
        for (i, o) in holds.enumerated() {
            for (j, n) in posted.enumerated() where fits(o, n) { pairs.append((hold: i, posted: j)) }
        }
        return pairs.filter { pair in
            holds[pair.hold].amountCents != posted[pair.posted].amountCents
                && pairs.filter { $0.hold == pair.hold || $0.posted == pair.posted }.count == 1
        }
    }

    /// True if a category was picked by hand or a note added.
    static func isEdited(_ t: Txn) -> Bool { t.categorySource == .user || t.notes != nil }

    /// True if both have a category picked by hand, or both a note: moving one would lose
    /// the other.
    static func bothEdited(_ a: Txn, _ b: Txn) -> Bool {
        a.categorySource == .user && b.categorySource == .user || a.notes != nil && b.notes != nil
    }

    /// Deletes `old`, moving its user category and notes to `new` where that has none.
    static func replaceTxn(_ db: Database, _ old: Txn, with new: Txn) throws {
        if old.categorySource == .user && new.categorySource != .user {
            try db.moveTxnCategory(old, to: new.id)
        }
        if let notes = old.notes, new.notes == nil { try db.setTxnNotes(new.id, notes) }
        try db.deleteTxn(old.id)
    }

    /// Writes one `/accounts` response. Pending rows the Bridge dropped are deleted; their
    /// user category and notes move to the posted replacement. Without one, a row carrying
    /// either waits `pendingMatchDays` for it, or longer while an error names no bank. An
    /// account without a transaction list keeps its rows. New posted rows replace the same
    /// transaction imported from a file by the desktop app.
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
            let listed = try db.meta(holdsListedKey) ?? ""
            var lastListed = (try? JSONDecoder().decode([String: String].self, from: Data(listed.utf8))) ?? [:]

            let known = try db.items()
            func isBlank(_ name: String) -> Bool {
                name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            // A blank name is in every message, or in none.
            let institutions = (known.map(\.institutionName) + set.accounts.map(\.org.displayName))
                .filter { !isBlank($0) }.map { $0.lowercased() }
            // An error that names no bank could be about any of them.
            let unattributed = messages.contains { message in
                let text = message.lowercased()
                return !institutions.contains { text.contains($0) }
            }
            func errorNaming(_ institution: String) -> String? {
                if isBlank(institution) { return nil }
                return messages.first { $0.lowercased().contains(institution.lowercased()) }
            }

            for a in set.accounts {
                let item = itemID(a)
                let institution = a.org.displayName
                try db.upsertItem(id: item, institutionID: a.org.domain, name: institution)
                let problem = errorNaming(institution)
                // A bank that sent no list for an account must be asked for these days again.
                let complete = !set.accounts.contains { itemID($0) == item && $0.transactions == nil }
                let synced: String? = problem == nil && !unattributed && complete ? now : nil
                try db.run("""
                    UPDATE items SET last_sync = COALESCE(?, last_sync), status = ?, error = ? WHERE item_id = ?
                    """, synced, problem == nil ? "ok" : "error", problem, item)

                let id = accountID(a)
                let saved = try db.account(id)
                let balance: Cents
                if let read = a.balance.cents {
                    balance = read
                } else {
                    report.errors.append("\(institution) \(a.name): balance not updated, could not read it")
                    balance = saved?.balanceCents ?? 0
                }
                // Without a name, an account keeps the one it had, with the kind guessed from it.
                let unnamed = isBlank(a.name)
                let (name, mask) = unnamed ? (saved?.name ?? "Account", saved?.mask) : splitMask(a.name)
                try db.upsertAccount(Account(
                    id: id, itemID: item, institution: institution, name: name, mask: mask,
                    kind: unnamed && saved != nil ? saved!.kind
                        : guessKind(name: a.name, institution: institution, balance: balance),
                    balanceCents: balance, availableCents: a.availableBalance?.cents,
                    currency: a.currency.flatMap { $0.count == 3 ? $0 : nil } ?? "USD",
                    updatedAt: now))
                if a.balance.cents != nil {
                    try db.snapshotBalance(account: id, day: today, cents: balance)
                }
                report.accounts += 1

                var seen = Set<String>()
                var newIDs = Set<String>()
                // Holds that posted under their own id, as they were before.
                var ownHolds: [String: Txn] = [:]
                var unreadable = 0
                for st in a.transactions ?? [] {
                    let txnID = "\(id):\(st.id)"
                    let stored = try db.txn(txnID)
                    seen.insert(txnID)
                    // Without a date, the day it was first seen.
                    guard let t = toTxn(account: id, st, undated: stored?.date ?? today, calendar: calendar) else {
                        unreadable += 1
                        continue
                    }
                    if t.pending {
                        lastListed[t.id] = today.iso
                    } else if stored == nil {
                        newIDs.insert(t.id)
                    } else if let stored, stored.pending {
                        ownHolds[t.id] = stored
                    }
                    try db.upsertTxn(t)
                    report.updated += 1
                }
                if unreadable > 0 {
                    report.errors.append(
                        "\(institution) \(a.name): skipped \(unreadable) transactions with unreadable amounts")
                }

                var rows = try db.txns(account: id, through: today + importMatchDays)
                let imported = rows.filter { $0.source == "ofx" || $0.source == "csv" }
                let targets = rows.filter {
                    !$0.pending && $0.source == "simplefin"
                        && (cleanup || ownHolds[$0.id] != nil || newIDs.contains($0.id))
                }
                func fileGap(_ copy: Txn, _ kept: Txn) throws -> Int? {
                    guard let hold = ownHolds[kept.id] else {
                        let apart = abs(kept.date - copy.date)
                        return apart <= importMatchDays ? apart : nil
                    }
                    // A copy has the day of the hold or of the posting. The import compared one
                    // added after a hold like it with that hold already: it is another purchase.
                    guard copy.date == hold.date || copy.date == kept.date else { return nil }
                    let compared = hold.amountCents == copy.amountCents
                        && abs(hold.date - copy.date) <= importMatchDays && sameMerchant(hold, copy)
                    return try !compared || db.addedBefore(copy.id, hold.id) ? 0 : nil
                }
                // A file and the bank can name one purchase differently, but then it must
                // be the same day with a word in common: an equal amount is often another
                // purchase, such as two fares.
                var hadCopy = Set<String>()
                let filePairs = try pairUp(imported, targets, gap: fileGap) { i, j, apart in
                    apart == 0 && sharesWord(imported[i].name, targets[j].name)
                }
                for pair in filePairs {
                    let (copy, kept) = (imported[pair.old], targets[pair.new])
                    try replaceTxn(db, copy, with: kept)
                    hadCopy.insert(kept.id)
                }

                // A bank that reported an error sent no pending rows; that is not news.
                if problem != nil || a.transactions == nil { continue }
                // With what the copies passed on.
                if !hadCopy.isEmpty { rows = try db.txns(account: id, through: today + importMatchDays) }
                // The posted row can arrive a sync before the pending one is dropped, so
                // rows already stored count too, if nothing was set on them and the name fits.
                let listedRows = rows.filter { !$0.pending && $0.source == "simplefin" && seen.contains($0.id) }
                var posted = listedRows.filter { newIDs.contains($0.id) }
                let fresh = posted.count
                posted += listedRows.filter { !newIDs.contains($0.id) && !isEdited($0) }
                let holds = rows.filter { $0.pending && $0.source == "simplefin" }
                let dropped = holds.filter {
                    !seen.contains($0.id)
                        // Rows before `earliest` can no longer be requested.
                        && ($0.date >= windowStart || $0.date < earliest)
                }
                let edited = dropped.filter(isEdited)
                for old in dropped where !isEdited(old) {
                    try db.deleteTxn(old.id)
                }
                // A hold can post on any day the bank listed it, or later.
                func lastDay(_ hold: Txn) -> Day { lastListed[hold.id].flatMap { Day(iso: $0) } ?? hold.date }
                func daysAfter(_ hold: Txn, _ t: Txn) -> Int {
                    daysOutside(t.date, from: hold.date, to: lastDay(hold))
                }
                func holdGap(_ hold: Txn, _ t: Txn) -> Int? {
                    let apart = abs(daysAfter(hold, t))
                    guard apart <= pendingNamedDays && !bothEdited(hold, t) else { return nil }
                    // The row that takes the place of a hold mostly comes as the hold goes.
                    return apart + (newIDs.contains(t.id) ? 0 : 100)
                }
                // A row that had a copy stood beside the hold, so with another name it is
                // another purchase.
                var pairs = pairUp(edited, posted, gap: holdGap) { _, j, apart in
                    j < fresh && apart <= pendingMatchDays && !hadCopy.contains(posted[j].id)
                }
                // After an error that names no bank, a missing hold can still be pending.
                if !unattributed {
                    for pair in pairChanged(holds, posted, daysAfter: daysAfter)
                    where pair.posted < fresh && !bothEdited(holds[pair.hold], posted[pair.posted]) {
                        if let i = edited.firstIndex(where: { $0.id == holds[pair.hold].id }) {
                            pairs.append((old: i, new: pair.posted))
                        }
                    }
                }
                for pair in pairs {
                    try replaceTxn(db, edited[pair.old], with: posted[pair.new])
                }
                let paired = Set(pairs.map(\.old))
                for (i, old) in edited.enumerated()
                where today - lastDay(old) > pendingMatchDays && !unattributed && !paired.contains(i) {
                    try db.deleteTxn(old.id)
                }
            }
            // A bank without accounts here has the error the Bridge names it in, or, when it was
            // removed there, none: an old one would hold the window open for good.
            let present = Set(set.accounts.map(itemID))
            for bank in known where !present.contains(bank.id) {
                let problem = errorNaming(bank.institutionName)
                if problem == nil && unattributed { continue }
                try db.run("UPDATE items SET status = ?, error = ? WHERE item_id = ?",
                           problem == nil ? "ok" : "error", problem, bank.id)
            }
            if cleanup { try db.setMeta(importCleanupKey, "1") }
            let stillHeld = try lastListed.filter { try db.txn($0.key)?.pending == true }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            let nowListed = String(decoding: try encoder.encode(stillHeld), as: UTF8.self)
            if nowListed != listed { try db.setMeta(holdsListedKey, nowListed) }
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
