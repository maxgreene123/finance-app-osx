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
    /// Where categories sync. Nil when sync is off.
    private(set) var syncPlace: SyncPlace?
    private(set) var lastCloudSync: Date?
    private(set) var cloudError: String?
    private(set) var isCloudSyncing = false
    var notice: Notice?

    struct Notice: Identifiable {
        let id = UUID()
        let title: String
        let message: String
    }

    @ObservationIgnored private let db: Database
    /// Sync settings live next to finance.db, since the merge state describes that database.
    @ObservationIgnored private let cloudConfigURL: URL?
    private var cloud = CloudSyncConfig()
    private var peers: [String: String] = [:]
    @ObservationIgnored private var pendingCloudSync: Task<Void, Never>?
    @ObservationIgnored private var cloudRevision = UUID()
    @ObservationIgnored private var cloudSyncAgain = false
    /// Read from the Keychain once, since macOS may ask before each read.
    @ObservationIgnored private var nextcloudPassword: String?
    @ObservationIgnored private var categoryByID: [Int64: FinanceCore.Category] = [:]
    @ObservationIgnored private var accountByID: [String: Account] = [:]
    @ObservationIgnored private var names: [String: String] = [:]

    /// Data older than this syncs on launch.
    private static let autoSyncAge: TimeInterval = 4 * 3600

    init() {
        do {
            let dir = try Self.dataDir()
            db = try Database(path: dir.appending(path: "finance.db").path)
            cloudConfigURL = dir.appending(path: "cloud-sync.json")
        } catch {
            db = try! Database.inMemory()
            cloudConfigURL = nil
            notice = Notice(title: "Couldn't open your data", message: error.localizedDescription)
        }
        isConnected = Keychain.exists(Keychain.accessURLKey)
        reload()
        loadCloudConfig()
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
            categoryIcons = try db.categoryIcons()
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
        // Category choices from other devices can be for transactions that just arrived.
        await cloudSync()
    }

    func syncIfStale() async {
        if isConnected, lastSync.map({ Date().timeIntervalSince($0) > Self.autoSyncAge }) ?? true {
            await sync()
        } else {
            await cloudSync()
        }
    }

    private func runSync(_ bridge: Bridge) async throws {
        let today = Day.today()
        var start = try Sync.windowStart(db, today: today)
        var set: AccountSet
        do {
            set = try await bridge.accounts(since: start.date())
            // A new account or a bank that came back needs earlier days than the rest.
            if let earlier = try Sync.refetchStart(db, set, start: start, today: today) {
                start = earlier
                set = try await bridge.accounts(since: start.date())
            }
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
        if erase { stopCloudSync() }
    }

    func loadDemo() {
        attempt("Couldn't load demo data") { try DemoData.load(into: db) }
    }

    /// Also stops syncing, so the other devices' categories don't come back.
    func eraseAll() {
        attempt("Couldn't erase data") { try db.eraseAll() }
        stopCloudSync()
    }

    // MARK: Edits

    /// Sets a category by hand. Returns a pattern to offer as a rule.
    @discardableResult
    func setCategory(_ txn: Txn, to categoryID: Int64?) -> String? {
        attempt("Couldn't change the category") {
            try db.setTxnCategory(txn.id, categoryID, source: categoryID == nil ? .none : .user)
            if categoryID == nil { try Categorizer.applyAll(db) }
        }
        scheduleCloudSync()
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
        scheduleCloudSync()
    }

    func deleteRule(_ rule: Rule) {
        attempt("Couldn't delete the rule") {
            try db.deleteRule(rule.id)
            try Categorizer.applyAll(db)
        }
        scheduleCloudSync()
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
        scheduleCloudSync()
        return id
    }

    /// Sets a category's icon; nil goes back to the built-in one.
    func setIcon(_ symbol: String?, for name: String) {
        var icons = categoryIcons
        icons[name] = symbol
        attempt("Couldn't save the icon") { try db.setCategoryIcons(icons) }
        scheduleCloudSync()
    }

    // MARK: Sync between devices

    var isCloudSyncOn: Bool { syncPlace != nil }

    var syncMode: CategorySync.Mode { cloud.mode ?? .twoWay }
    var deviceLabel: String { "\(CategorySync.platformName) · \(cloud.device.prefix(8))" }
    var sourceIDs: [String] {
        var ids = Set(peers.keys)
        if case .downloadFrom(let id) = syncMode { ids.insert(id) }
        return ids.sorted()
    }

    func sourceLabel(_ id: String) -> String { "\(peers[id] ?? "Device") · \(id.prefix(8))" }

    func setSyncMode(_ mode: CategorySync.Mode) {
        guard !isCloudSyncing, mode != syncMode else { return }
        let previous = cloud
        cloud.mode = mode
        cloud.lastSync = nil
        do { try saveCloudConfig() } catch {
            cloud = previous
            notice = Notice(title: "Couldn't save sync mode", message: error.localizedDescription)
            return
        }
        lastCloudSync = nil
        cloudError = nil
        Task { await cloudSync() }
    }

    private func loadCloudConfig() {
        guard let url = cloudConfigURL, let data = try? Data(contentsOf: url),
              let config = try? JSONDecoder().decode(CloudSyncConfig.self, from: data)
        else { return }
        cloud = config
        syncPlace = Self.place(config)
        lastCloudSync = config.lastSync
    }

    private static func place(_ config: CloudSyncConfig) -> SyncPlace? {
        if let account = config.nextcloud { return .nextcloud(account) }
        return config.folderName.map { .folder(name: $0) }
    }

    private func saveCloudConfig() throws {
        guard let url = cloudConfigURL else { return }
        try JSONEncoder().encode(cloud).write(to: url, options: .atomic)
    }

    /// Starts syncing through a folder the person picked.
    func setCloudFolder(_ url: URL) async {
        do {
            cloud.folderBookmark = try CloudFolder.bookmark(url)
            cloud.folderName = url.lastPathComponent
            leaveNextcloud()
            try saveCloudConfig()
            cloudRevision = UUID()
            peers = [:]
            syncPlace = Self.place(cloud)
            cloudError = nil
        } catch {
            notice = Notice(title: "Couldn't use that folder", message: error.localizedDescription)
            return
        }
        await cloudSync()
    }

    /// Starts syncing through a folder on Nextcloud, signed in with an app password for this device.
    func setNextcloud(_ account: NextcloudAccount, password: String) async {
        do {
            try Keychain.set(Keychain.nextcloudKey, password)
            nextcloudPassword = password
            cloud.nextcloud = account
            cloud.folderBookmark = nil
            cloud.folderName = nil
            try saveCloudConfig()
            cloudRevision = UUID()
            peers = [:]
            syncPlace = Self.place(cloud)
            cloudError = nil
        } catch {
            notice = Notice(title: "Couldn't save the Nextcloud sign-in", message: error.localizedDescription)
            return
        }
        await cloudSync()
    }

    /// Moves Nextcloud sync to another folder in the same account, without signing in again.
    /// The merge state stays: it holds values with their times, which merge with whatever the
    /// new folder has the same way they would in the old one.
    func setNextcloudFolder(_ text: String) throws {
        guard var account = cloud.nextcloud else { return }
        let folder = Nextcloud.folderPath(text)
        guard folder != account.folder else { return }
        let old = cloud
        account.folder = folder
        cloud.nextcloud = account
        cloud.lastSync = nil
        do {
            try saveCloudConfig()
        } catch {
            cloud = old
            throw error
        }
        cloudRevision = UUID()
        peers = [:]
        syncPlace = Self.place(cloud)
        lastCloudSync = nil
        cloudError = nil
        Task { await cloudSync() }
    }

    /// Signs this device out of Nextcloud, deleting its app password there and here.
    private func leaveNextcloud() {
        guard let account = cloud.nextcloud else { return }
        if let password = nextcloudPassword ?? (try? Keychain.get(Keychain.nextcloudKey)) {
            let server = Nextcloud(account: account, password: password)
            Task { await server.revoke() }
        }
        try? Keychain.delete(Keychain.nextcloudKey)
        nextcloudPassword = nil
        cloud.nextcloud = nil
    }

    /// Stops syncing. Joining again later starts over, with this device's values as the newest.
    func stopCloudSync() {
        pendingCloudSync?.cancel()
        leaveNextcloud()
        cloud = CloudSyncConfig(device: cloud.device)
        try? saveCloudConfig()
        cloudRevision = UUID()
        cloudSyncAgain = false
        peers = [:]
        syncPlace = nil
        lastCloudSync = nil
        cloudError = nil
    }

    /// Syncs a moment after an edit, so a run of edits syncs once.
    private func scheduleCloudSync() {
        guard isCloudSyncOn else { return }
        pendingCloudSync?.cancel()
        pendingCloudSync = Task {
            try? await Task.sleep(for: .seconds(2))
            if !Task.isCancelled { await cloudSync() }
        }
    }

    /// Shares category edits with the other devices. Quietly does nothing when sync is off.
    func cloudSync() async {
        guard isCloudSyncOn, !isDemo else { return }
        guard !isCloudSyncing else {
            cloudSyncAgain = true
            return
        }
        isCloudSyncing = true
        defer { isCloudSyncing = false }
        repeat {
            cloudSyncAgain = false
            let revision = cloudRevision
            do {
                let target = try syncTarget()
                let device = cloud.device
                let mode = syncMode
                // Before the network: an edit keeps the time it was made if the server can't be reached.
                if mode == .twoWay, try CategorySync.recordEdits(db, state: &cloud.state, device: device) {
                    try saveCloudConfig()
                }
                let remote = try await target.read(except: device, createMissing: mode == .twoWay)
                guard revision == cloudRevision else { continue }
                peers = Dictionary(remote.map { ($0.device, $0.platform ?? "Device") }, uniquingKeysWith: { a, _ in a })
                guard mode != .chooseSource else {
                    cloudError = nil
                    continue
                }
                var state = cloud.state
                let changed = try CategorySync.reconcile(db, state: &state, remote: remote, device: device,
                                                         mode: mode) { applying in
                    self.cloud.state = applying
                    try self.saveCloudConfig()
                }
                cloud.state = state
                try saveCloudConfig()
                if changed { reload() }
                if mode == .twoWay {
                    try await target.write(CategorySync.File(device: device, entries: cloud.state.entries))
                }
                guard revision == cloudRevision else { continue }
                cloud.lastSync = Date()
                try saveCloudConfig()
                lastCloudSync = cloud.lastSync
                cloudError = nil
            } catch {
                if revision == cloudRevision { cloudError = error.localizedDescription }
            }
        } while cloudSyncAgain && isCloudSyncOn && !isDemo
    }

    /// Where the sync files are. Refreshes a folder bookmark that went stale.
    private func syncTarget() throws -> SyncTarget {
        if let account = cloud.nextcloud {
            if nextcloudPassword == nil { nextcloudPassword = try Keychain.get(Keychain.nextcloudKey) }
            guard let password = nextcloudPassword else { throw NextcloudError.signedOut }
            return .nextcloud(Nextcloud(account: account, password: password))
        }
        guard let bookmark = cloud.folderBookmark, let resolved = CloudFolder.resolve(bookmark) else {
            throw CloudFolder.Missing()
        }
        if resolved.isStale { cloud.folderBookmark = try? CloudFolder.bookmark(resolved.url) }
        return .folder(resolved.url)
    }
}
