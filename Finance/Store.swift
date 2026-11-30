// App state: the database, the SimpleFIN connection, and the rows screens read.

import FinanceCore
import Foundation
import Observation

@MainActor
@Observable
final class Store {
    private(set) var accounts: [Account] = []
    private(set) var txns: [Txn] = []
    private(set) var categories: [FinanceCore.Category] = []
    private(set) var rules: [Rule] = []
    private(set) var items: [Item] = []
    private(set) var history: [BalancePoint] = []
    private(set) var lastSync: Date?
    private(set) var isSyncing = false
    private(set) var isConnected = false
    private(set) var isDemo = false
    private(set) var ledger = Ledger(accounts: [], txns: [], categories: [])
    private(set) var pendingCount = 0
    /// Icons picked for categories, by category name.
    private(set) var categoryIcons: [String: String] = [:]
    var notice: Notice?

    struct Notice: Identifiable {
        let id = UUID()
        let title: String
        let message: String
    }

    @ObservationIgnored private let db: Database
    @ObservationIgnored private var categoryByID: [Int64: FinanceCore.Category] = [:]
    @ObservationIgnored private var accountByID: [String: Account] = [:]
    @ObservationIgnored private var names: [String: String] = [:]

    /// Data older than this syncs on launch.
    private static let autoSyncAge: TimeInterval = 4 * 3600

    init() {
        do {
            db = try Database(path: Self.dataDir().appending(path: "finance.db").path)
        } catch {
            db = try! Database.inMemory()
            notice = Notice(title: "Couldn't open your data", message: error.localizedDescription)
        }
        isConnected = Keychain.exists(Keychain.accessURLKey)
        reload()
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-demo") && !hasData { loadDemo() }
        #endif
    }

    /// Mac: the desktop app's folder (`FINANCE_DATA_DIR` or `~/.config/finance-app`).
    private static func dataDir() throws -> URL {
        #if os(macOS)
        let dir = ProcessInfo.processInfo.environment["FINANCE_DATA_DIR"].map { URL(filePath: $0) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appending(path: ".config/finance-app")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
        #else
        return try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                           appropriateFor: nil, create: true)
        #endif
    }

    var hasData: Bool { !accounts.isEmpty }
    var netWorth: Cents { ledger.netWorth }
    var itemsNeedingAttention: [Item] { items.filter(\.needsAttention) }

    func category(_ id: Int64?) -> FinanceCore.Category? { id.flatMap { categoryByID[$0] } }
    func account(_ id: String) -> Account? { accountByID[id] }
    /// Cached `displayName`, which runs several regexes.
    func name(_ t: Txn) -> String { names[t.id] ?? displayName(t) }

    func reload() {
        do {
            accounts = try db.accounts()
            txns = try db.allTxns()
            categories = try db.categories()
            rules = try db.rules()
            items = try db.items()
            history = try db.balanceHistory()
            lastSync = try db.meta("last_sync").flatMap(parseTimestamp)
            isDemo = try db.meta("demo") == "1"
            categoryIcons = try db.meta(Self.iconsKey)
                .flatMap { try? JSONDecoder().decode([String: String].self, from: Data($0.utf8)) } ?? [:]
        } catch {
            notice = Notice(title: "Couldn't read your data", message: error.localizedDescription)
        }
        categoryByID = Dictionary(categories.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        accountByID = Dictionary(accounts.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        names = Dictionary(txns.map { ($0.id, displayName($0)) }, uniquingKeysWith: { a, _ in a })
        ledger = Ledger(accounts: accounts, txns: txns, categories: categories)
        pendingCount = txns.lazy.filter(\.pending).count
    }

    private func attempt(_ title: String, _ body: () throws -> Void) {
        do {
            try body()
        } catch {
            notice = Notice(title: title, message: error.localizedDescription)
        }
        reload()
    }

    // MARK: SimpleFIN

    /// Claims a setup token, saves the access URL, and runs the first sync.
    func connect(setupToken: String) async {
        guard !isSyncing else { return }
        isSyncing = true
        defer { isSyncing = false }
        do {
            let access = try await Bridge.claim(setupToken: setupToken)
            try Keychain.set(Keychain.accessURLKey, access)
            isConnected = true
            if isDemo { try db.eraseAll() }
            try await runSync(Bridge(accessURL: access))
        } catch {
            notice = Notice(title: "Couldn't connect", message: error.localizedDescription)
        }
        reload()
    }

    /// Syncs if connected; quietly does nothing otherwise.
    func sync() async {
        guard !isSyncing, isConnected else { return }
        isSyncing = true
        defer { isSyncing = false }
        do {
            guard let access = try Keychain.get(Keychain.accessURLKey) else {
                isConnected = false
                return
            }
            try await runSync(Bridge(accessURL: access))
        } catch {
            notice = Notice(title: "Sync failed", message: error.localizedDescription)
        }
        reload()
    }

    func syncIfStale() async {
        if lastSync.map({ Date().timeIntervalSince($0) > Self.autoSyncAge }) ?? true { await sync() }
    }

    private func runSync(_ bridge: Bridge) async throws {
        let today = Day.today()
        let start = try Sync.windowStart(db, today: today)
        let set: AccountSet
        do {
            set = try await bridge.accounts(since: start.date())
        } catch let e as BridgeError {
            try? Sync.markFailed(db, e)
            throw e
        }
        let report = try Sync.finish(db, set, windowStart: start, today: today)
        if !report.errors.isEmpty {
            notice = Notice(title: "SimpleFIN reported a problem", message: report.errors.joined(separator: "\n"))
        }
    }

    /// Forgets the SimpleFIN connection. Data stays unless `erase` is set.
    func disconnect(erase: Bool) {
        attempt("Couldn't disconnect") {
            try Keychain.delete(Keychain.accessURLKey)
            isConnected = false
            if erase { try db.eraseAll() }
        }
    }

    func loadDemo() {
        attempt("Couldn't load demo data") { try DemoData.load(into: db) }
    }

    func eraseAll() {
        attempt("Couldn't erase data") { try db.eraseAll() }
    }

    // MARK: Edits

    /// Sets a category by hand. Returns a pattern to offer as a rule.
    @discardableResult
    func setCategory(_ txn: Txn, to categoryID: Int64?) -> String? {
        attempt("Couldn't change the category") {
            try db.setTxnCategory(txn.id, categoryID, source: categoryID == nil ? .none : .user)
            if categoryID == nil { try Categorizer.applyAll(db) }
        }
        let pattern = learnPattern(txn)
        guard categoryID != nil, !pattern.isEmpty else { return nil }
        let alreadyRule = rules.contains { normalizeMerchant($0.pattern) == pattern && $0.categoryID == categoryID }
        return alreadyRule ? nil : pattern
    }

    /// How many other transactions a "contains `pattern`" rule would change.
    func matches(pattern: String, categoryID: Int64, excluding id: String) -> Int {
        txns.lazy.filter { t in
            t.id != id && t.categorySource != .user && t.categoryID != categoryID
                && (t.merchantName.map { containsWord(normalizeMerchant($0), pattern) } ?? false
                    || containsWord(normalizeMerchant(t.name), pattern))
        }.count
    }

    func addRule(pattern: String, categoryID: Int64) {
        attempt("Couldn't add the rule") { try Categorizer.addContainsRule(db, pattern: pattern, categoryID: categoryID) }
    }

    func deleteRule(_ rule: Rule) {
        attempt("Couldn't delete the rule") {
            try db.deleteRule(rule.id)
            try Categorizer.applyAll(db)
        }
    }

    func setNotes(_ txn: Txn, _ notes: String) {
        attempt("Couldn't save the note") { try db.setTxnNotes(txn.id, notes) }
    }

    func setHidden(_ account: Account, _ hidden: Bool) {
        attempt("Couldn't update the account") { try db.setAccountHidden(account.id, hidden) }
    }

    /// Adds a category, or returns the existing one with that name.
    func addCategory(_ name: String, kind: CategoryKind) -> Int64? {
        if let c = categories.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) { return c.id }
        var id: Int64?
        attempt("Couldn't add the category") { id = try db.addCategory(name, kind: kind) }
        return id
    }

    /// Kept as JSON in `meta`, so the categories table stays in the desktop app's format.
    private static let iconsKey = "category_icons"

    /// Sets a category's icon; nil goes back to the built-in one.
    func setIcon(_ symbol: String?, for name: String) {
        var icons = categoryIcons
        icons[name] = symbol
        attempt("Couldn't save the icon") {
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            try db.setMeta(Self.iconsKey, String(decoding: try encoder.encode(icons), as: UTF8.self))
        }
    }
}
