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
        /// The id of the database this state describes, also in its `meta` table.
        public var database: String?
        /// Seconds this device's clock is ahead of the server's. Nil or 0 in a synced folder.
        public var clockAhead: Int?

        public init() {}

        /// `now` by the server's clock, which all devices share. By a clock that runs fast, a
        /// choice would beat later ones made on the other devices.
        fileprivate func shared(_ now: Date) -> Date { now - TimeInterval(clockAhead ?? 0) }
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
        stampEdits(&state, local: local, device: device, now: now.timeIntervalSince1970)
        for file in remote where file.version == 1 && file.device != device {
            mergeEntries(file.entries, into: &state.entries)
        }
        return differences(state.entries, local: local)
    }

    /// Records this device's changes since the last sync as edits made at `now`.
    private static func stampEdits(_ state: inout State, local: [String: String], device: String, now: Double) {
        for key in Set(local.keys).union(state.observed.keys) {
            let value = local[key]
            let known = state.entries[key]
            if value == state.observed[key] { continue }
            // A value that matches its entry was applied by a sync that didn't finish, not edited.
            if let known, known.value == value { continue }
            // Later than the entry it replaces, even when that device's clock runs fast.
            let time = known.map { max(now, $0.time + 0.001) } ?? now
            state.entries[key] = Entry(value: value, time: time, device: device)
        }
    }

    /// The `txn:` keys whose transaction isn't in the database.
    private static func missingTxns(_ db: Database, _ keys: some Sequence<String>) throws -> Set<String> {
        var missing = Set<String>()
        for key in keys {
            guard let id = key.strippingPrefix("txn:") else { continue }
            if try db.query("SELECT 1 FROM transactions WHERE id = ?", id, map: { _ in true }).isEmpty {
                missing.insert(key)
            }
        }
        return missing
    }

    /// Categories that no rule or manual choice uses.
    private static let unusedCategory = """
        name = ?
        AND NOT EXISTS (SELECT 1 FROM rules WHERE category_id = categories.id)
        AND NOT EXISTS (SELECT 1 FROM transactions
                        WHERE category_id = categories.id AND category_source = 'user')
        """

    /// Drops changes that `apply` would leave undone, so they don't count as changes on
    /// every sync. Their entries stay, to apply once they can.
    private static func dropBlocked(_ db: Database, local: [String: String],
                                    _ changes: inout [String: String?]) throws {
        let missing = try missingTxns(db, changes.keys)
        changes = changes.filter { change in
            if missing.contains(change.key) { return false }
            // Names are trimmed here but may not be on the device that sent them.
            guard let value = change.value else { return true }
            return local[change.key] != value.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        // Applying these can free a category that is still in use now.
        let freesCategories = changes.keys.contains { $0.hasPrefix("rule:") || $0.hasPrefix("txn:") }
        var blocked: [String] = []
        for (key, value) in changes {
            guard let name = key.strippingPrefix("category:") else { continue }
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            let applies: Bool
            if value != nil {
                applies = try name == trimmed || db.categoryID(trimmed) == nil
            } else if freesCategories {
                applies = true
            } else {
                applies = try !db.query("SELECT 1 FROM categories WHERE \(unusedCategory)", name,
                                        map: { _ in true }).isEmpty
            }
            if !applies { blocked.append(key) }
        }
        for key in blocked { changes.removeValue(forKey: key) }
    }

    static let databaseKey = "cloud_sync_db"

    /// Takes the database's shared values as already seen, so the next sync brings them up
    /// to date with the other devices instead of sending older values out as new edits.
    /// Values that were never shared still go out. The id is always new.
    private static func adopt(_ db: Database, _ state: inout State) throws {
        let entries = state.entries
        let id = UUID().uuidString
        state.observed = try snapshot(db).filter { entries[$0.key] != nil }
        try db.setMeta(databaseKey, id)
        state.database = id
    }

    /// Adopts the database if it isn't the one the state describes, such as after
    /// `finance.db` was erased or replaced. Otherwise everything missing from it would be
    /// deleted on the other devices.
    private static func checkDatabase(_ db: Database, _ state: inout State) throws {
        let found = try db.meta(databaseKey)
        switch (found, state.database) {
        case (nil, nil):
            let id = UUID().uuidString
            try db.setMeta(databaseKey, id)
            state.database = id
        // The state was not saved after the id was made.
        case (let id?, nil):
            state.database = id
        case let (found, known) where found == known:
            break
        default:
            try adopt(db, &state)
        }
    }

    /// Returns this device's values, with its edits since the last sync stamped `now`. A
    /// choice whose transaction is gone isn't an edit: banks replace pending transactions,
    /// and other devices may still have it.
    private static func record(_ db: Database, _ state: inout State, device: String,
                               now: Double) throws -> [String: String] {
        try checkDatabase(db, &state)
        let missing = try missingTxns(db, state.observed.keys)
        state.observed = state.observed.filter { !missing.contains($0.key) }
        let local = try snapshot(db)
        try keepMovedChoices(db, &state, local: local, gone: missing)
        stampEdits(&state, local: local, device: device, now: now)
        state.observed = local
        return local
    }

    /// A choice that a bank sync moved here from a transaction now gone wasn't made now. It
    /// keeps the time it was made, or it would beat a later choice made for the new
    /// transaction on another device.
    private static func keepMovedChoices(_ db: Database, _ state: inout State, local: [String: String],
                                         gone: Set<String>) throws {
        if gone.isEmpty { return }
        var moved: [String: Entry] = [:]
        for (key, value) in local where state.observed[key] == nil {
            guard let id = key.strippingPrefix("txn:"), let from = try db.movedFrom(id).map({ "txn:" + $0 }),
                  gone.contains(from), let entry = state.entries[from], entry.value == value else { continue }
            moved[key] = entry
            state.observed[key] = value
        }
        mergeEntries(moved, into: &state.entries)
    }

    /// Records local edits now, so they carry the time they were made even when the other
    /// devices can't be reached until later. Returns whether the state changed.
    public static func recordEdits(_ db: Database, state: inout State, device: String,
                                   now: Date = Date()) throws -> Bool {
        // Until the first sync has read the other files, an old choice looks like a new one.
        if state.database == nil { return false }
        let before = (state.database, state.observed)
        _ = try record(db, &state, device: device, now: state.shared(now).timeIntervalSince1970)
        return before != (state.database, state.observed)
    }

    /// The first sync after joining finds values here without their times. One that a device
    /// has published, such as this one before it stopped syncing, was made back then: as an
    /// edit made now, it would undo what the others changed since.
    private static func takeKnownTimes(_ state: inout State, local: [String: String], _ files: [File]) {
        for file in files where file.version == 1 {
            mergeEntries(file.entries.filter { $0.value.value == local[$0.key] }, into: &state.entries)
        }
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
        // By key, as in the desktop app: the newest rule wins, so every device must add
        // shared rules in the same order.
        let ordered = changes.sorted { $0.key < $1.key }
        try db.transaction {
            var ids = Dictionary(try db.categories().map { ($0.name, $0.id) }, uniquingKeysWith: { a, _ in a })
            func categoryID(_ raw: String, kind: CategoryKind? = nil) throws -> Int64 {
                let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                if let id = ids[name] { return id }
                let id = try db.addCategory(name, kind: kind ?? db.missingKind(name))
                ids[name] = id
                return id
            }
            // Categories first, so rules and choices that use them get the right kind.
            for (key, value) in ordered {
                if let raw = key.strippingPrefix("category:"), let value = value {
                    let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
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
            for (key, value) in ordered {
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
                try db.rememberKind(name)
                try db.run("DELETE FROM categories WHERE \(unusedCategory)", name)
            }
            try db.setCategoryIcons(icons)
        }
        if changes.keys.contains(where: { !$0.hasPrefix("icon:") }) {
            try Categorizer.applyAll(db)
        }
    }

    /// One merge against the other devices' files. Calls `save` with the new state before
    /// changing the database, so after a crash the applied values aren't taken for local edits.
    /// On the first sync after joining, `remote` has this device's own older file too.
    public static func reconcile(_ db: Database, state: inout State, remote: [File],
                                 device: String, mode: Mode = .twoWay, now: Date = Date(),
                                 save: (State) throws -> Void = { _ in }) throws -> Bool {
        if mode == .chooseSource { return false }
        // Also before a download: two-way sync can be turned on later.
        if state.database == nil { takeKnownTimes(&state, local: try snapshot(db), remote) }
        switch mode {
        case .downloadFrom(let id):
            guard let file = remote.first(where: { $0.version == 1 && $0.device == id && id != device })
            else { throw MissingSource() }
            return try download(file.entries, into: db, state: &state, save: save)
        case .downloadAll:
            var entries: [String: Entry] = [:]
            for file in remote where file.version == 1 && file.device != device {
                mergeEntries(file.entries, into: &entries)
            }
            // This device may have shared a newer choice that the others haven't read yet.
            let known = state.entries.filter { entries[$0.key] != nil }
            mergeEntries(known, into: &entries)
            return try download(entries, into: db, state: &state, save: save)
        case .twoWay, .chooseSource: break
        }
        var next = state
        let now = next.shared(now)
        let local = try record(db, &next, device: device, now: now.timeIntervalSince1970)
        var changes = merge(&next, local: local, remote: remote, device: device, now: now)
        try dropBlocked(db, local: local, &changes)
        if !changes.isEmpty {
            try save(next)
            try apply(changes, to: db)
            next.observed = try snapshot(db)
        }
        state = next
        return !changes.isEmpty
    }

    private struct MissingSource: LocalizedError {
        var errorDescription: String? { "Selected device has no sync file in this folder." }
    }

    private static func download(_ entries: [String: Entry], into db: Database, state: inout State,
                                 save: (State) throws -> Void) throws -> Bool {
        try checkDatabase(db, &state)
        let local = try snapshot(db)
        var changes = differences(entries, local: local)
        try dropBlocked(db, local: local, &changes)
        mergeEntries(entries, into: &state.entries)
        var observed = local
        if !changes.isEmpty {
            try save(state)
            try apply(changes, to: db)
            observed = try snapshot(db)
        }
        // Only downloaded keys become observed. Local-only edits can still be shared when
        // two-way sync resumes.
        for key in entries.keys { state.observed[key] = observed[key] }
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
