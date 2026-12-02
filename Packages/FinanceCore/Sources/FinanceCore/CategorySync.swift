// Category edits shared between devices through files in a synced folder, such as one in
// iCloud Drive. Each device writes only its own file. Merging keeps the newest value of
// each key, so devices agree whatever order the files arrive in. Bank data isn't shared:
// each device gets it from SimpleFIN.
//
// Keys:
//   category:<name>  custom category → kind
//   icon:<name>      category → SF Symbol
//   rule:<identity>  rule → category name
//   txn:<id>         transaction → category picked by hand
// Categories go by name because their ids differ between databases. Transactions go by
// id, which comes from SimpleFIN.

import Foundation

public enum CategorySync {
    /// One synced value. A nil value means removed: a cleared choice or a deleted rule.
    public struct Entry: Codable, Equatable, Sendable {
        public var value: String?
        /// Seconds since 1970.
        public var time: Double
        public var device: String

        public init(value: String?, time: Double, device: String) {
            self.value = value
            self.time = time
            self.device = device
        }

        /// Ties go to the higher device id, so every device picks the same winner.
        func isNewer(than other: Entry) -> Bool {
            time != other.time ? time > other.time : device > other.device
        }
    }

    public enum Mode: Hashable, Codable, Sendable {
        case twoWay, chooseSource, downloadAll, downloadFrom(String)
    }

    public static var platformName: String {
        #if os(iOS)
        return "iOS"
        #else
        return "Mac"
        #endif
    }

    /// What a device writes to the shared folder.
    public struct File: Codable, Sendable {
        public var platform: String?
        public var version = 1
        public var device: String
        public var entries: [String: Entry]

        public init(device: String, entries: [String: Entry]) {
            self.platform = CategorySync.platformName
            self.device = device
            self.entries = entries
        }
    }

    /// The file a device writes to the shared folder.
    public static func fileName(_ device: String) -> String { "finance-sync-\(device).json" }

    /// Whether a file in the shared folder is another device's.
    public static func isSyncFile(_ name: String, otherThan device: String) -> Bool {
        name.hasPrefix("finance-sync-") && name.hasSuffix(".json") && name != fileName(device)
    }

    /// What a device keeps between syncs.
    public struct State: Codable, Sendable {
        /// The newest known value of every key, from any device.
        public var entries: [String: Entry] = [:]
        /// This device's values after its last sync, to tell which ones changed since.
        public var observed: [String: String] = [:]

        public init() {}
    }

    /// This device's synced values, read from the database.
    public static func snapshot(_ db: Database) throws -> [String: String] {
        let categories = try db.categories()
        let names = Dictionary(categories.map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a })
        let builtIn = Set(defaultCategories.map(\.0))
        var out: [String: String] = [:]
        for c in categories where !builtIn.contains(c.name) {
            out["category:" + c.name] = c.kind.rawValue
        }
        for (name, symbol) in try db.categoryIcons() {
            out["icon:" + name] = symbol
        }
        // Newest rule first, so it wins over an older one with the same identity.
        for r in try db.rules() {
            if let name = names[r.categoryID], out[ruleKey(r)] == nil { out[ruleKey(r)] = name }
        }
        let choices = try db.query("""
            SELECT t.id, c.name FROM transactions t JOIN categories c ON c.id = t.category_id
            WHERE t.category_source = 'user'
            """) { ($0.text(0), $0.text(1)) }
        for (id, name) in choices { out["txn:" + id] = name }
        return out
    }

    /// Records this device's changes since the last sync, then takes the newest value of each
    /// key from `remote`. Returns the values this device's database must change to.
    public static func merge(_ state: inout State, local: [String: String], remote: [File],
                             device: String, now: Date = Date()) -> [String: String?] {
        let time = now.timeIntervalSince1970
        for key in Set(local.keys).union(state.observed.keys) where local[key] != state.observed[key] {
            state.entries[key] = Entry(value: local[key], time: time, device: device)
        }
        for file in remote where file.version == 1 && file.device != device {
            mergeEntries(file.entries, into: &state.entries)
        }
        return differences(state.entries, local: local)
    }

    private static func mergeEntries(_ incoming: [String: Entry], into entries: inout [String: Entry]) {
        for (key, entry) in incoming where entries[key].map({ entry.isNewer(than: $0) }) ?? true {
            entries[key] = entry
        }
    }

    private static func differences(_ entries: [String: Entry], local: [String: String]) -> [String: String?] {
        var changes: [String: String?] = [:]
        for (key, entry) in entries where entry.value != local[key] {
            changes[key] = .some(entry.value)
        }
        return changes
    }

    /// Writes merged values into the database and re-runs categorization. A choice for a
    /// transaction this device doesn't have yet waits until it arrives from SimpleFIN.
    public static func apply(_ changes: [String: String?], to db: Database) throws {
        guard !changes.isEmpty else { return }
        try db.transaction {
            var ids = Dictionary(try db.categories().map { ($0.name, $0.id) }, uniquingKeysWith: { a, _ in a })
            func categoryID(_ name: String, kind: CategoryKind = .expense) throws -> Int64 {
                if let id = ids[name] { return id }
                let id = try db.addCategory(name, kind: kind)
                ids[name] = id
                return id
            }
            // Categories first, so rules and choices that use them get the right kind.
            for (key, value) in changes {
                if let name = key.strippingPrefix("category:"), let value = value {
                    let kind = CategoryKind.parse(value)
                    if let id = ids[name] {
                        try db.run("UPDATE categories SET kind = ? WHERE id = ?", kind.rawValue, id)
                    } else {
                        _ = try categoryID(name, kind: kind)
                    }
                }
            }
            var icons = try db.categoryIcons()
            let rulesByKey = Dictionary(grouping: try db.rules(), by: ruleKey)
            for (key, value) in changes {
                if let name = key.strippingPrefix("icon:") {
                    icons[name] = value
                } else if key.hasPrefix("rule:"), let rule = parseRuleKey(key) {
                    for old in rulesByKey[key] ?? [] { try db.deleteRule(old.id) }
                    if let value {
                        var r = rule
                        r.categoryID = try categoryID(value)
                        try db.addRule(r)
                    }
                } else if let id = key.strippingPrefix("txn:"), try db.txn(id) != nil {
                    if let value {
                        try db.setTxnCategory(id, try categoryID(value), source: .user)
                    } else {
                        try db.setTxnCategory(id, nil, source: .none)
                    }
                }
            }
            for (key, value) in changes where value == nil {
                guard let name = key.strippingPrefix("category:"),
                      !defaultCategories.contains(where: { $0.0 == name }) else { continue }
                try db.run("""
                    DELETE FROM categories WHERE name = ?
                    AND NOT EXISTS (SELECT 1 FROM rules WHERE category_id = categories.id)
                    AND NOT EXISTS (SELECT 1 FROM transactions
                                    WHERE category_id = categories.id AND category_source = 'user')
                    """, name)
            }
            try db.setCategoryIcons(icons)
        }
        if changes.keys.contains(where: { !$0.hasPrefix("icon:") }) {
            try Categorizer.applyAll(db)
        }
    }

    public static func reconcile(_ db: Database, state: inout State, remote: [File],
                                 device: String, mode: Mode = .twoWay, now: Date = Date()) throws -> Bool {
        switch mode {
        case .chooseSource: return false
        case .downloadFrom(let id):
            guard let file = remote.first(where: { $0.version == 1 && $0.device == id && id != device })
            else { throw MissingSource() }
            return try download(file.entries, into: db, state: &state)
        case .downloadAll:
            var entries: [String: Entry] = [:]
            for file in remote where file.version == 1 && file.device != device {
                mergeEntries(file.entries, into: &entries)
            }
            return try download(entries, into: db, state: &state)
        case .twoWay: break
        }
        var next = state
        if try db.query("SELECT EXISTS(SELECT 1 FROM transactions)", map: { $0.bool(0) }).first == false {
            next.observed = next.observed.filter { !$0.key.hasPrefix("txn:") }
        }
        let local = try snapshot(db)
        let changes = merge(&next, local: local, remote: remote, device: device, now: now)
        try apply(changes, to: db)
        next.observed = changes.isEmpty ? local : try snapshot(db)
        state = next
        return !changes.isEmpty
    }

    private struct MissingSource: LocalizedError {
        var errorDescription: String? { "Selected device has no sync file in this folder." }
    }

    private static func download(_ entries: [String: Entry], into db: Database, state: inout State) throws -> Bool {
        let local = try snapshot(db)
        let changes = differences(entries, local: local)
        try apply(changes, to: db)
        let observed = changes.isEmpty ? local : try snapshot(db)
        for key in entries.keys { state.observed[key] = observed[key] }
        mergeEntries(entries, into: &state.entries)
        return !changes.isEmpty
    }

    /// A rule's identity, without its category. The pattern goes last because it may contain "|".
    static func ruleKey(_ r: Rule) -> String {
        let parts = [r.field.rawValue, r.matchType.rawValue, r.accountID ?? "",
                     r.minCents.map(String.init) ?? "", r.maxCents.map(String.init) ?? "", r.pattern]
        return "rule:" + parts.joined(separator: "|")
    }

    static func parseRuleKey(_ key: String) -> Rule? {
        guard let body = key.strippingPrefix("rule:") else { return nil }
        let p = body.split(separator: "|", maxSplits: 5, omittingEmptySubsequences: false).map(String.init)
        guard p.count == 6, !p[5].isEmpty else { return nil }
        return Rule(field: .parse(p[0]), matchType: .parse(p[1]), pattern: p[5],
                    accountID: p[2].isEmpty ? nil : p[2], minCents: Int64(p[3]), maxCents: Int64(p[4]),
                    categoryID: 0)
    }
}

private extension String {
    func strippingPrefix(_ prefix: String) -> String? {
        hasPrefix(prefix) ? String(dropFirst(prefix.count)) : nil
    }
}
