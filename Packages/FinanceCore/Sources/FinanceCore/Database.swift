// SQLite storage. Same schema as the desktop app, so finance.db works in both.

import Foundation
import SQLite3

public struct DatabaseError: Error, LocalizedError {
    public let message: String
    public var errorDescription: String? { message }
}

public let defaultCategories: [(String, CategoryKind)] = [
    ("Income", .income),
    ("Transfers", .transfer),
    ("Groceries", .expense),
    ("Dining", .expense),
    ("Gas", .expense),
    ("Auto & Transport", .expense),
    ("Shopping", .expense),
    ("Subscriptions", .expense),
    ("Utilities", .expense),
    ("Rent & Mortgage", .expense),
    ("Insurance", .expense),
    ("Healthcare", .expense),
    ("Entertainment", .expense),
    ("Travel", .expense),
    ("Personal Care", .expense),
    ("Education", .expense),
    ("Gifts & Donations", .expense),
    ("Fees & Interest", .expense),
    ("Home", .expense),
    ("Pets", .expense),
    ("Taxes", .expense),
    ("Cash & ATM", .expense),
    ("Other", .expense),
]

private let migrations = [
    """
    CREATE TABLE meta (
        key   TEXT PRIMARY KEY,
        value TEXT NOT NULL
    );
    CREATE TABLE items (
        item_id          TEXT PRIMARY KEY,
        institution_id   TEXT,
        institution_name TEXT NOT NULL,
        cursor           TEXT,
        last_sync        TEXT,
        status           TEXT NOT NULL DEFAULT 'ok',
        error            TEXT
    );
    CREATE TABLE accounts (
        id              TEXT PRIMARY KEY,
        item_id         TEXT REFERENCES items(item_id),
        institution     TEXT NOT NULL,
        name            TEXT NOT NULL,
        mask            TEXT,
        type            TEXT NOT NULL,
        subtype         TEXT,
        balance_cents   INTEGER NOT NULL DEFAULT 0,
        available_cents INTEGER,
        currency        TEXT NOT NULL DEFAULT 'USD',
        hidden          INTEGER NOT NULL DEFAULT 0,
        updated_at      TEXT
    );
    CREATE TABLE balance_history (
        account_id    TEXT NOT NULL,
        date          TEXT NOT NULL,
        balance_cents INTEGER NOT NULL,
        PRIMARY KEY (account_id, date)
    );
    CREATE TABLE categories (
        id   INTEGER PRIMARY KEY,
        name TEXT NOT NULL UNIQUE,
        kind TEXT NOT NULL
    );
    CREATE TABLE transactions (
        id              TEXT PRIMARY KEY,
        account_id      TEXT NOT NULL,
        date            TEXT NOT NULL,
        name            TEXT NOT NULL,
        merchant_name   TEXT,
        amount_cents    INTEGER NOT NULL,
        pending         INTEGER NOT NULL DEFAULT 0,
        pending_txn_id  TEXT,
        pfc_primary     TEXT,
        pfc_detailed    TEXT,
        category_id     INTEGER REFERENCES categories(id) ON DELETE SET NULL,
        category_source TEXT NOT NULL DEFAULT 'none',
        is_transfer     INTEGER NOT NULL DEFAULT 0,
        notes           TEXT,
        source          TEXT NOT NULL
    );
    CREATE INDEX transactions_date ON transactions(date);
    CREATE INDEX transactions_account_date ON transactions(account_id, date);
    CREATE TABLE rules (
        id          INTEGER PRIMARY KEY,
        field       TEXT NOT NULL DEFAULT 'any',
        match_type  TEXT NOT NULL DEFAULT 'contains',
        pattern     TEXT NOT NULL,
        account_id  TEXT,
        min_cents   INTEGER,
        max_cents   INTEGER,
        category_id INTEGER NOT NULL REFERENCES categories(id) ON DELETE CASCADE,
        priority    INTEGER NOT NULL DEFAULT 0
    );
    """,
]

/// A value bound to a statement parameter.
public enum SQLValue: Sendable {
    case int(Int64)
    case text(String)
    case null
}

public protocol SQLBindable {
    var sqlValue: SQLValue { get }
}

extension Int64: SQLBindable { public var sqlValue: SQLValue { .int(self) } }
extension Int: SQLBindable { public var sqlValue: SQLValue { .int(Int64(self)) } }
extension Bool: SQLBindable { public var sqlValue: SQLValue { .int(self ? 1 : 0) } }
extension String: SQLBindable { public var sqlValue: SQLValue { .text(self) } }
extension Day: SQLBindable { public var sqlValue: SQLValue { .text(iso) } }
extension Optional: SQLBindable where Wrapped: SQLBindable {
    public var sqlValue: SQLValue { self?.sqlValue ?? .null }
}

/// One result row; columns are read by index.
public struct Row {
    let stmt: OpaquePointer

    public func int(_ i: Int32) -> Int64 { sqlite3_column_int64(stmt, i) }
    public func bool(_ i: Int32) -> Bool { int(i) != 0 }
    public func text(_ i: Int32) -> String { optText(i) ?? "" }
    public func optText(_ i: Int32) -> String? {
        sqlite3_column_text(stmt, i).map { String(cString: $0) }
    }
    public func optInt(_ i: Int32) -> Int64? {
        sqlite3_column_type(stmt, i) == SQLITE_NULL ? nil : int(i)
    }
}

private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// One SQLite connection. Not thread-safe: use it from one actor.
public final class Database {
    private var handle: OpaquePointer?
    /// Prepared statements, reused by SQL text.
    private var statements: [String: OpaquePointer] = [:]

    public init(path: String) throws {
        // On a Mac, other accounts could read a new file. The desktop app does the same. Before
        // opening too: SQLite opens a read-only file without an error, then can't save anything.
        func protect() {
            if path == ":memory:" { return }
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
        }
        protect()
        guard sqlite3_open(path, &handle) == SQLITE_OK else {
            let msg = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "unknown error"
            sqlite3_close(handle)
            throw DatabaseError(message: "opening \(path): \(msg)")
        }
        // The desktop app can have the same file open: wait for its write instead of failing.
        sqlite3_busy_timeout(handle, 5000)
        protect()
        try execute("PRAGMA foreign_keys = ON; PRAGMA journal_mode = WAL;")
        try migrate()
    }

    public static func inMemory() throws -> Database { try Database(path: ":memory:") }

    deinit {
        statements.values.forEach { sqlite3_finalize($0) }
        sqlite3_close(handle)
    }

    private var errorMessage: String { String(cString: sqlite3_errmsg(handle)) }

    public func execute(_ sql: String) throws {
        guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else {
            throw DatabaseError(message: errorMessage)
        }
    }

    private func prepare(_ sql: String, _ args: [any SQLBindable]) throws -> OpaquePointer {
        let stmt: OpaquePointer
        if let cached = statements[sql] {
            stmt = cached
        } else {
            var new: OpaquePointer?
            guard sqlite3_prepare_v2(handle, sql, -1, &new, nil) == SQLITE_OK, let new else {
                throw DatabaseError(message: "\(errorMessage) in: \(sql)")
            }
            statements[sql] = new
            stmt = new
        }
        for (i, arg) in args.enumerated() {
            let idx = Int32(i + 1)
            switch arg.sqlValue {
            case .int(let v): sqlite3_bind_int64(stmt, idx, v)
            case .text(let v): sqlite3_bind_text(stmt, idx, v, -1, transient)
            case .null: sqlite3_bind_null(stmt, idx)
            }
        }
        return stmt
    }

    @discardableResult
    public func run(_ sql: String, _ args: any SQLBindable...) throws -> Int {
        let stmt = try prepare(sql, args)
        defer { sqlite3_reset(stmt); sqlite3_clear_bindings(stmt) }
        let rc = sqlite3_step(stmt)
        guard rc == SQLITE_DONE || rc == SQLITE_ROW else {
            throw DatabaseError(message: errorMessage)
        }
        return Int(sqlite3_changes(handle))
    }

    public func query<T>(_ sql: String, _ args: any SQLBindable..., map: (Row) throws -> T) throws -> [T] {
        let stmt = try prepare(sql, args)
        defer { sqlite3_reset(stmt); sqlite3_clear_bindings(stmt) }
        var out: [T] = []
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else { throw DatabaseError(message: errorMessage) }
            out.append(try map(Row(stmt: stmt)))
        }
        return out
    }

    public var lastInsertID: Int64 { sqlite3_last_insert_rowid(handle) }

    /// Runs `body` in a transaction, rolling back if it throws. Immediate: a read
    /// that later writes fails at once if another connection wrote.
    public func transaction<T>(_ body: () throws -> T) throws -> T {
        try execute("BEGIN IMMEDIATE")
        do {
            let result = try body()
            try execute("COMMIT")
            return result
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    private func migrate() throws {
        let version = try query("PRAGMA user_version") { $0.int(0) }.first ?? 0
        for (i, sql) in migrations.enumerated().dropFirst(Int(version)) {
            try transaction {
                try execute(sql)
                try execute("PRAGMA user_version = \(i + 1)")
            }
        }
        let count = try query("SELECT COUNT(*) FROM categories") { $0.int(0) }.first ?? 0
        if count == 0 {
            // All or none: a partial list would never be completed.
            try transaction {
                for (name, kind) in defaultCategories {
                    try run("INSERT OR IGNORE INTO categories (name, kind) VALUES (?, ?)", name, kind.rawValue)
                }
            }
        }
        try releaseClearedChoices()
    }

    /// Older desktop versions kept "Uncategorized" picked by hand, which blocked the rules on
    /// that computer only: the other devices never saw that choice. Such rows go back to
    /// automatic, so every device shows the same. Looks before writing, since every open runs
    /// this and a write would wait for a running sync.
    private func releaseClearedChoices() throws {
        let cleared = "category_id IS NULL AND category_source = 'user'"
        if try query("SELECT 1 FROM transactions WHERE \(cleared) LIMIT 1", map: { _ in true }).isEmpty { return }
        try run("UPDATE transactions SET category_source = 'none' WHERE \(cleared)")
        try Categorizer.applyAll(self)
    }

    /// Deletes every account, transaction, rule, bank connection, and category made here.
    public func eraseAll() throws {
        try transaction {
            try execute("""
                DELETE FROM transactions; DELETE FROM balance_history; DELETE FROM accounts;
                DELETE FROM items; DELETE FROM rules; DELETE FROM meta;
                """)
            // Left behind, they would go out as new ones when sync between devices is set up again.
            for c in try categories() where !c.isBuiltIn {
                try run("DELETE FROM categories WHERE id = ?", c.id)
            }
        }
        wipeDeleted()
    }

    /// Deleted rows stay readable in free pages and in the write-ahead log. Rewrites the file
    /// without them and empties the log. Another connection can be in the way; the rows are
    /// gone all the same, so that is no error, and the app waits only a moment for it.
    private func wipeDeleted() {
        sqlite3_busy_timeout(handle, 1000)
        defer { sqlite3_busy_timeout(handle, 5000) }
        try? execute("VACUUM")
        try? execute("PRAGMA wal_checkpoint(TRUNCATE)")
    }

    // MARK: meta

    public func meta(_ key: String) throws -> String? {
        try query("SELECT value FROM meta WHERE key = ?", key) { $0.text(0) }.first
    }

    public func setMeta(_ key: String, _ value: String) throws {
        try run(
            "INSERT INTO meta (key, value) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value",
            key, value)
    }

    // MARK: categories

    public func categories() throws -> [Category] {
        try query("SELECT id, name, kind FROM categories ORDER BY name") {
            Category(id: $0.int(0), name: $0.text(1), kind: .parse($0.text(2)))
        }
    }

    public func categoryID(_ name: String) throws -> Int64? {
        try query("SELECT id FROM categories WHERE name = ?", name) { $0.int(0) }.first
    }

    @discardableResult
    public func addCategory(_ name: String, kind: CategoryKind) throws -> Int64 {
        try run("INSERT INTO categories (name, kind) VALUES (?, ?)",
                name.trimmingCharacters(in: .whitespacesAndNewlines), kind.rawValue)
        return lastInsertID
    }

    /// The category with this id, unless it is gone or built in.
    private func customCategory(_ id: Int64, change: String) throws -> Category {
        guard let category = try categories().first(where: { $0.id == id }) else {
            throw DatabaseError(message: "This category is already gone.")
        }
        if category.isBuiltIn {
            throw DatabaseError(message: "“\(category.name)” is a built-in category and can't be \(change).")
        }
        return category
    }

    /// Renames a category made here. Its icon follows, since icons go by name.
    public func renameCategory(_ id: Int64, to newName: String) throws {
        let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty { throw DatabaseError(message: "Enter a category name first.") }
        try transaction {
            let old = try customCategory(id, change: "renamed")
            if let taken = try categories().first(where: { $0.id != id && $0.name.lowercased() == name.lowercased() }) {
                throw DatabaseError(message: "There is already a category named “\(taken.name)”.")
            }
            try rememberKind(old.name)
            try run("UPDATE categories SET name = ? WHERE id = ?", name, id)
            var icons = try categoryIcons()
            if let symbol = icons.removeValue(forKey: old.name) {
                icons[name] = symbol
                try setCategoryIcons(icons)
            }
        }
    }

    /// Deletes a category made here with its rules and icon, then categorizes its transactions
    /// again. The other devices follow, since category sync sees each of these go. One keeps
    /// the category if a choice made there still uses it, and it comes back here with that
    /// transaction.
    public func deleteCategory(_ id: Int64) throws {
        try transaction {
            let old = try customCategory(id, change: "deleted")
            try run("DELETE FROM rules WHERE category_id = ?", id)
            try run("""
                UPDATE transactions SET category_id = NULL, category_source = 'none', pending_txn_id = NULL
                WHERE category_id = ?
                """, id)
            var icons = try categoryIcons()
            if icons.removeValue(forKey: old.name) != nil { try setCategoryIcons(icons) }
            try rememberKind(old.name)
            try run("DELETE FROM categories WHERE id = ?", id)
        }
        // The rules that are gone only applied to its own transactions.
        try Categorizer.apply(self) { $0.categoryID == nil }
    }

    /// Name → kind of custom categories that were deleted or renamed. Kept as JSON in `meta`.
    private func deletedKinds() throws -> [String: String] {
        guard let raw = try meta("deleted_kinds") else { return [:] }
        return (try? JSONDecoder().decode([String: String].self, from: Data(raw.utf8))) ?? [:]
    }

    /// Call before deleting or renaming a category. Another device can still pick it, and only
    /// its name comes with that choice; as another kind, the totals here would differ from there.
    func rememberKind(_ name: String) throws {
        guard let category = try categories().first(where: { $0.name == name }) else { return }
        var kinds = try deletedKinds()
        kinds[name] = category.kind.rawValue
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        try setMeta("deleted_kinds", String(decoding: try encoder.encode(kinds), as: UTF8.self))
    }

    /// The kind for a category another device uses that isn't here: a renamed built-in or a
    /// deleted one keeps its own.
    func missingKind(_ name: String) throws -> CategoryKind {
        if let builtIn = defaultCategories.first(where: { $0.0 == name }) { return builtIn.1 }
        return try deletedKinds()[name].map(CategoryKind.parse) ?? .expense
    }

    /// Icons picked for categories, by category name. Kept as JSON in `meta`, so the
    /// categories table stays in the desktop app's format.
    public func categoryIcons() throws -> [String: String] {
        guard let raw = try meta("category_icons") else { return [:] }
        return (try? JSONDecoder().decode([String: String].self, from: Data(raw.utf8))) ?? [:]
    }

    public func setCategoryIcons(_ icons: [String: String]) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        try setMeta("category_icons", String(decoding: try encoder.encode(icons), as: UTF8.self))
    }

    // MARK: items

    public func upsertItem(id: String, institutionID: String?, name: String) throws {
        try run("""
            INSERT INTO items (item_id, institution_id, institution_name) VALUES (?, ?, ?)
            ON CONFLICT(item_id) DO UPDATE SET institution_id = excluded.institution_id,
                                               institution_name = excluded.institution_name
            """, id, institutionID, name)
    }

    public func items() throws -> [Item] {
        try query("SELECT item_id, institution_name, last_sync, status, error FROM items ORDER BY institution_name") {
            Item(id: $0.text(0), institutionName: $0.text(1), lastSync: $0.optText(2),
                 status: $0.text(3), error: $0.optText(4))
        }
    }

    // MARK: accounts

    private static let accountColumns =
        "id, item_id, institution, name, mask, type, balance_cents, available_cents, currency, hidden, updated_at"

    private static func account(_ r: Row) -> Account {
        Account(id: r.text(0), itemID: r.optText(1), institution: r.text(2), name: r.text(3),
                mask: r.optText(4), kind: r.text(5), balanceCents: r.int(6), availableCents: r.optInt(7),
                currency: r.text(8), hidden: r.bool(9), updatedAt: r.optText(10))
    }

    /// Keeps `hidden` on conflict: hiding is the user's choice.
    public func upsertAccount(_ a: Account) throws {
        try run("""
            INSERT INTO accounts (\(Self.accountColumns)) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET item_id = excluded.item_id, institution = excluded.institution,
                name = excluded.name, mask = excluded.mask, type = excluded.type,
                balance_cents = excluded.balance_cents, available_cents = excluded.available_cents,
                currency = excluded.currency, updated_at = excluded.updated_at
            """, a.id, a.itemID, a.institution, a.name, a.mask, a.kind, a.balanceCents,
            a.availableCents, a.currency, a.hidden, a.updatedAt)
    }

    public func accounts() throws -> [Account] {
        try query("SELECT \(Self.accountColumns) FROM accounts ORDER BY institution, name", map: Self.account)
    }

    public func account(_ id: String) throws -> Account? {
        try query("SELECT \(Self.accountColumns) FROM accounts WHERE id = ?", id, map: Self.account).first
    }

    public func setAccountHidden(_ id: String, _ hidden: Bool) throws {
        try run("UPDATE accounts SET hidden = ? WHERE id = ?", hidden, id)
    }

    public func snapshotBalance(account: String, day: Day, cents: Cents) throws {
        try run("""
            INSERT INTO balance_history (account_id, date, balance_cents) VALUES (?, ?, ?)
            ON CONFLICT(account_id, date) DO UPDATE SET balance_cents = excluded.balance_cents
            """, account, day, cents)
    }

    public func balanceHistory() throws -> [BalancePoint] {
        try query("SELECT account_id, date, balance_cents FROM balance_history ORDER BY date") {
            BalancePoint(accountID: $0.text(0), day: Day(iso: $0.text(1)) ?? Day(ordinal: 0), cents: $0.int(2))
        }
    }

    // MARK: transactions

    private static let txnColumns =
        "id, account_id, date, name, merchant_name, amount_cents, pending, category_id, category_source, is_transfer, notes, source"

    private static func txn(_ r: Row) -> Txn {
        Txn(id: r.text(0), accountID: r.text(1), date: Day(iso: r.text(2)) ?? Day(ordinal: 0),
            name: r.text(3), merchantName: r.optText(4), amountCents: r.int(5), pending: r.bool(6),
            categoryID: r.optInt(7), categorySource: .parse(r.text(8)), isTransfer: r.bool(9),
            notes: r.optText(10), source: r.text(11))
    }

    /// Keeps category, transfer flag, and notes on conflict.
    public func upsertTxn(_ t: Txn) throws {
        try run("""
            INSERT INTO transactions (\(Self.txnColumns)) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET account_id = excluded.account_id, date = excluded.date,
                name = excluded.name, merchant_name = excluded.merchant_name,
                amount_cents = excluded.amount_cents, pending = excluded.pending
            """, t.id, t.accountID, t.date, t.name, t.merchantName, t.amountCents, t.pending,
            t.categoryID, t.categorySource.rawValue, t.isTransfer, t.notes, t.source)
    }

    public func allTxns() throws -> [Txn] {
        try query("SELECT \(Self.txnColumns) FROM transactions ORDER BY date DESC, id", map: Self.txn)
    }

    public func txn(_ id: String) throws -> Txn? {
        try query("SELECT \(Self.txnColumns) FROM transactions WHERE id = ?", id, map: Self.txn).first
    }

    /// Transactions in `account` dated on or after `from` and before `to`.
    public func txns(account: String, from: Day, before to: Day) throws -> [Txn] {
        try query("SELECT \(Self.txnColumns) FROM transactions WHERE account_id = ? AND date >= ? AND date < ?",
                  account, from, to, map: Self.txn)
    }

    /// Transactions in `account` dated on or before `day`.
    public func txns(account: String, through day: Day) throws -> [Txn] {
        try query("SELECT \(Self.txnColumns) FROM transactions WHERE account_id = ? AND date <= ?",
                  account, day, map: Self.txn)
    }

    public func deleteTxn(_ id: String) throws {
        try run("DELETE FROM transactions WHERE id = ?", id)
    }

    public func setTxnCategory(_ id: String, _ category: Int64?, source: CategorySource) throws {
        try run("UPDATE transactions SET category_id = ?, category_source = ?, pending_txn_id = NULL WHERE id = ?",
                category, source.rawValue, id)
    }

    /// Gives `newID` the category picked by hand for `old`, the hold it replaces.
    /// `pending_txn_id` remembers that hold until another category is set, so syncing between
    /// devices can tell that the choice wasn't made now.
    func moveTxnCategory(_ old: Txn, to newID: String) throws {
        try setTxnCategory(newID, old.categoryID, source: old.categorySource)
        try run("UPDATE transactions SET pending_txn_id = ? WHERE id = ?", old.id, newID)
    }

    /// The transaction whose category moved to `id`, unless another was set since.
    func movedFrom(_ id: String) throws -> String? {
        try query("SELECT pending_txn_id FROM transactions WHERE id = ?", id) { $0.optText(0) }.first ?? nil
    }

    /// Whether transaction `a` was stored before `b`.
    func addedBefore(_ a: String, _ b: String) throws -> Bool {
        try !query("SELECT 1 FROM transactions a, transactions b WHERE a.id = ? AND b.id = ? AND a.rowid < b.rowid",
                   a, b) { _ in true }.isEmpty
    }

    public func setTxnTransfer(_ id: String, _ isTransfer: Bool) throws {
        try run("UPDATE transactions SET is_transfer = ? WHERE id = ?", isTransfer, id)
    }

    public func setTxnNotes(_ id: String, _ notes: String?) throws {
        let clean = notes?.trimmingCharacters(in: .whitespacesAndNewlines)
        try run("UPDATE transactions SET notes = ? WHERE id = ?", clean?.isEmpty == false ? clean : nil, id)
    }

    // MARK: rules

    public func rules() throws -> [Rule] {
        try query("""
            SELECT id, field, match_type, pattern, account_id, min_cents, max_cents, category_id, priority
            FROM rules ORDER BY priority DESC, id DESC
            """) {
            Rule(id: $0.int(0), field: .parse($0.text(1)), matchType: .parse($0.text(2)), pattern: $0.text(3),
                 accountID: $0.optText(4), minCents: $0.optInt(5), maxCents: $0.optInt(6),
                 categoryID: $0.int(7), priority: $0.int(8))
        }
    }

    @discardableResult
    public func addRule(_ r: Rule) throws -> Int64 {
        try run("""
            INSERT INTO rules (field, match_type, pattern, account_id, min_cents, max_cents, category_id, priority)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?)
            """, r.field.rawValue, r.matchType.rawValue, r.pattern, r.accountID, r.minCents, r.maxCents,
            r.categoryID, r.priority)
        return lastInsertID
    }

    public func deleteRule(_ id: Int64) throws {
        try run("DELETE FROM rules WHERE id = ?", id)
    }
}

public struct BalancePoint: Hashable, Sendable {
    public var accountID: String
    public var day: Day
    public var cents: Cents
}
