// App state: the database, the SimpleFIN connection, and the rows screens read.

import FinanceCore
import Foundation
import Observation
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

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
    /// The current day. Views use it, so they follow when the date changes under an open app.
    private(set) var today = Day.today()
    /// Changes when all data goes. Screens open on old data close with it.
    private(set) var dataGeneration = 0
    var notice: Notice?

    struct Notice: Identifiable {
        let id = UUID()
        let title: String
        let message: String
    }

    /// An empty stand-in until finance.db opens.
    @ObservationIgnored private var db = try! Database.inMemory()
    @ObservationIgnored private var isOpen = false
    /// Sync settings live next to finance.db, since the merge state describes that database.
    @ObservationIgnored private var cloudConfigURL: URL?
    private var cloud = CloudSyncConfig()
    private var peers: [String: String] = [:]
    @ObservationIgnored private var pendingCloudSync: Task<Void, Never>?
    @ObservationIgnored private var cloudRevision = UUID()
    @ObservationIgnored private var cloudSyncAgain = false
    /// Read from the Keychain once, since macOS may ask before each read.
    @ObservationIgnored private var nextcloudPassword: String?
    // Observed: a view that only looks up one account or category must follow its changes. The
    // rows it reads besides can stay equal, and setting an equal value updates no view.
    private var categoryByID: [Int64: FinanceCore.Category] = [:]
    private var accountByID: [String: Account] = [:]
    @ObservationIgnored private var names: [String: String] = [:]
    /// `displayName` by bank text, kept across reloads since most rows don't change.
    @ObservationIgnored private var nameCache: [String: String] = [:]
    /// Note text typed in open screens, by transaction id, until it is saved.
    @ObservationIgnored var noteDrafts: [String: String] = [:]
    @ObservationIgnored private var lastAutoSync: Date?
    /// The bank request under way, to stop it when its connection or its data goes.
    @ObservationIgnored private var bankRequest: Task<Void, Error>?

    /// Data older than this syncs on launch.
    private static let autoSyncAge: TimeInterval = 4 * 3600
    /// Wait after an automatic sync before the next one, so a failing one doesn't show its
    /// alert, or the Mac's Keychain prompt, on every switch back to the app.
    private static let autoRetryAge: TimeInterval = 5 * 60

    init() {
        open()
        watchSystem()
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-demo") && !hasData { loadDemo() }
        #endif
    }

    private func open() {
        isConnected = Keychain.exists(Keychain.accessURLKey)
        do {
            let dir = try Self.dataDir()
            db = try Database(path: dir.appending(path: "finance.db").path)
            cloudConfigURL = dir.appending(path: "cloud-sync.json")
        } catch {
            notice = Notice(title: "Couldn't open your data", message: error.localizedDescription)
            return
        }
        isOpen = true
        notice = nil // From an earlier try.
        reload()
        loadCloudConfig()
    }

    /// Whether finance.db is open, trying again if not. Until then nothing may be changed or
    /// synced: it would go to the stand-in and be lost when the app closes.
    private func checkOpen() -> Bool {
        if !isOpen { open() }
        return isOpen
    }

    private func watchSystem() {
        let center = NotificationCenter.default
        center.addObserver(forName: .NSCalendarDayChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateToday() }
        }
        #if os(macOS)
        // Quitting doesn't tell the views.
        center.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: nil) { [weak self] _ in
            MainActor.assumeIsolated { self?.saveNoteDrafts() }
        }
        #endif
    }

    private func updateToday() {
        let now = Day.today()
        if now != today { today = now }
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

    private func cachedName(_ t: Txn) -> String {
        let key = "\(t.merchantName ?? "")\n\(t.name)"
        if let known = nameCache[key] { return known }
        let name = displayName(t)
        nameCache[key] = name
        return name
    }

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
        names = Dictionary(txns.map { ($0.id, cachedName($0)) }, uniquingKeysWith: { a, _ in a })
        ledger = Ledger(accounts: accounts, txns: txns, categories: categories)
        pendingCount = txns.lazy.filter(\.pending).count
    }

    /// Returns whether `body` worked.
    @discardableResult
    private func attempt(_ title: String, _ body: () throws -> Void) -> Bool {
        guard checkOpen() else { return false }
        var worked = true
        do {
            try body()
        } catch {
            notice = Notice(title: title, message: error.localizedDescription)
            worked = false
        }
        reload()
        return worked
    }

    /// Runs `work` to its end, even if the caller is cancelled: SwiftUI does that to a pull to
    /// refresh whose screen goes away.
    private func uninterrupted(_ work: @escaping @MainActor () async -> Void) async {
        #if os(iOS)
        let time = BackgroundTime()
        defer { time.end() }
        #endif
        await Task { await work() }.value
    }

    // MARK: SimpleFIN

    /// Claims a setup token, saves the access URL, and runs the first sync.
    func connect(setupToken: String) async {
        guard !isSyncing, checkOpen() else { return }
        isSyncing = true
        await uninterrupted {
            if await self.claim(setupToken) {
                await self.syncBanks(first: true)
            } else {
                self.isSyncing = false
            }
        }
    }

    private func claim(_ setupToken: String) async -> Bool {
        do {
            // A token works once, so make sure first that what it returns can be saved.
            try Keychain.checkWritable(Keychain.accessURLKey)
            let access = try await Bridge.claim(setupToken: setupToken)
            try Keychain.set(Keychain.accessURLKey, access)
            isConnected = true
            return true
        } catch {
            notice = Notice(title: "Couldn't connect", message: error.localizedDescription)
            return false
        }
    }

    /// Syncs if connected; quietly does nothing otherwise.
    func sync() async {
        guard !isSyncing, isConnected, checkOpen() else { return }
        isSyncing = true
        await uninterrupted { await self.syncBanks() }
    }

    private func syncBanks(first: Bool = false) async {
        do {
            guard let access = try Keychain.get(Keychain.accessURLKey) else {
                isConnected = false
                isSyncing = false
                return
            }
            let bridge = try Bridge(accessURL: access)
            let request = Task { try await runSync(bridge) }
            bankRequest = request
            try await request.value
        } catch {
            // The token is used up, so this must not read as if connecting could be tried again.
            let connected = first ? "SimpleFIN is connected, but the first sync failed. Sync again later. " : ""
            notice = Notice(title: "Sync failed", message: connected + error.localizedDescription)
        }
        reload()
        isSyncing = false
        // Category choices from other devices can be for transactions that just arrived.
        await cloudSync()
    }

    /// When the app comes to the front.
    func syncIfStale() async {
        updateToday()
        guard checkOpen() else { return }
        let age = { (date: Date?) in date.map { Date().timeIntervalSince($0) } ?? .infinity }
        if isConnected, age(lastSync) > Self.autoSyncAge, age(lastAutoSync) > Self.autoRetryAge {
            lastAutoSync = Date()
            await sync()
        } else {
            await cloudSync()
        }
    }

    private func runSync(_ bridge: Bridge) async throws {
        let generation = dataGeneration
        let today = Day.today()
        var start = try Sync.windowStart(db, today: today)
        var set: AccountSet
        do {
            set = try await bridge.accounts(since: start.date())
            // Erased or disconnected while waiting: saving this would bring the data back.
            guard isConnected, generation == dataGeneration else { return }
            // A new account or a bank that came back needs earlier days than the rest.
            if let earlier = try Sync.refetchStart(db, set, start: start, today: today) {
                start = earlier
                set = try await bridge.accounts(since: start.date())
                guard isConnected, generation == dataGeneration else { return }
            }
        } catch let e as BridgeError {
            guard isConnected, generation == dataGeneration else { return }
            try? Sync.markFailed(db, e)
            throw e
        }
        // A posted transaction takes over the note of the pending one it replaces.
        saveNoteDrafts()
        // Here and not when connecting, so demo data never mixes with a bank's.
        if isDemo {
            try db.eraseAll()
            dataGeneration += 1
        }
        let report = try Sync.finish(db, set, windowStart: start, today: today)
        if !report.errors.isEmpty {
            notice = Notice(title: "SimpleFIN reported a problem", message: report.errors.joined(separator: "\n"))
        }
    }

    /// Forgets the SimpleFIN connection. Data stays unless `erase` is set.
    func disconnect(erase: Bool) {
        let done = attempt("Couldn't disconnect") {
            try Keychain.delete(Keychain.accessURLKey)
            isConnected = false
            // Its answer isn't used any more, and connecting again would wait for it.
            bankRequest?.cancel()
            if erase {
                try db.eraseAll()
                dataGeneration += 1
            }
        }
        if erase && done { stopCloudSync() }
    }

    func loadDemo() {
        attempt("Couldn't load demo data") { try DemoData.load(into: db) }
    }

    /// Also stops syncing, so the other devices' categories don't come back.
    func eraseAll() {
        let done = attempt("Couldn't erase data") {
            try db.eraseAll()
            dataGeneration += 1
            lastAutoSync = nil
            bankRequest?.cancel()
        }
        if done { stopCloudSync() }
    }

    // MARK: Edits

    /// Sets a category by hand. Returns a pattern to offer as a rule.
    @discardableResult
    func setCategory(_ txn: Txn, to categoryID: Int64?) -> String? {
        let done = attempt("Couldn't change the category") {
            try db.setTxnCategory(txn.id, categoryID, source: categoryID == nil ? .none : .user)
            if categoryID == nil { try Categorizer.apply(db) { $0.id == txn.id } }
        }
        guard done else { return nil }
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

    /// Saves the notes typed so far.
    func saveNoteDrafts() {
        let changed = noteDrafts.filter { id, text in
            guard let txn = txns.first(where: { $0.id == id }) else { return false }
            return text.trimmingCharacters(in: .whitespacesAndNewlines) != (txn.notes ?? "")
        }
        guard !changed.isEmpty else {
            noteDrafts = [:]
            return
        }
        attempt("Couldn't save the note") {
            for (id, text) in changed { try db.setTxnNotes(id, text) }
            noteDrafts = [:]
        }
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

    /// Renames a category made here. Throws if another one has the name.
    func renameCategory(_ category: FinanceCore.Category, to name: String) throws {
        guard checkOpen() else { return }
        try db.renameCategory(category.id, to: name)
        reload()
        scheduleCloudSync()
    }

    /// How many transactions and rules go with a category when it is deleted.
    func usage(of category: FinanceCore.Category) -> (txns: Int, rules: Int) {
        (txns.lazy.filter { $0.categoryID == category.id }.count,
         rules.lazy.filter { $0.categoryID == category.id }.count)
    }

    /// Deletes a category made here with its rules, then categorizes its transactions again.
    func deleteCategory(_ category: FinanceCore.Category) {
        attempt("Couldn't delete the category") { try db.deleteCategory(category.id) }
        scheduleCloudSync()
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
        guard !isCloudSyncing, mode != syncMode, checkOpen() else { return }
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
        guard let url = cloudConfigURL else { return }
        guard FileManager.default.fileExists(atPath: url.path) else {
            try? saveCloudConfig() // So the device id made for this launch stays.
            return
        }
        do {
            cloud = try JSONDecoder().decode(CloudSyncConfig.self, from: Data(contentsOf: url))
        } catch {
            notice = Notice(title: "Couldn't read your sync settings",
                            message: "Syncing between devices is off until you set it up again in Settings. \(error.localizedDescription)")
            return
        }
        syncPlace = Self.place(cloud)
        lastCloudSync = cloud.lastSync
    }

    private static func place(_ config: CloudSyncConfig) -> SyncPlace? {
        if let account = config.nextcloud { return .nextcloud(account) }
        return config.folderName.map { .folder(name: $0) }
    }

    private func saveCloudConfig() throws {
        guard let url = cloudConfigURL else { return }
        try JSONEncoder().encode(cloud).write(to: url, options: .atomic)
        // It has names from transactions, which other accounts on a Mac could read.
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    /// Starts syncing through a folder the person picked.
    func setCloudFolder(_ url: URL) async {
        guard checkOpen() else { return }
        let old = cloud
        do {
            cloud.folderBookmark = try CloudFolder.bookmark(url)
            cloud.folderName = url.lastPathComponent
            cloud.nextcloud = nil
            cloud.state.clockAhead = nil // Measured by the server.
            try movedCloudSync()
        } catch {
            cloud = old
            notice = Notice(title: "Couldn't use that folder", message: error.localizedDescription)
            return
        }
        leaveNextcloud(old.nextcloud)
        await cloudSync()
    }

    /// Saves a new place for the sync files and forgets what was read from the old one.
    private func movedCloudSync() throws {
        cloud.lastSync = nil
        try saveCloudConfig()
        cloudRevision = UUID()
        peers = [:]
        syncPlace = Self.place(cloud)
        lastCloudSync = nil
        cloudError = nil
    }

    /// Starts syncing through a folder on Nextcloud, signed in with an app password for this device.
    func setNextcloud(_ account: NextcloudAccount, password: String) {
        guard checkOpen() else {
            revoke(account, password: password)
            return
        }
        let old = cloud
        do {
            try Keychain.set(Keychain.nextcloudKey, password)
            nextcloudPassword = password
            cloud.nextcloud = account
            cloud.folderBookmark = nil
            cloud.folderName = nil
            try movedCloudSync()
        } catch {
            cloud = old
            leaveNextcloud(account, password: password)
            notice = Notice(title: "Couldn't save the Nextcloud sign-in", message: error.localizedDescription)
            return
        }
        Task { await cloudSync() }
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
        do {
            try movedCloudSync()
        } catch {
            cloud = old
            throw error
        }
        Task { await cloudSync() }
    }

    /// Signs this device out of Nextcloud, deleting its app password there and here.
    private func leaveNextcloud(_ account: NextcloudAccount?, password: String? = nil) {
        guard let account else { return }
        if let password = password ?? nextcloudPassword ?? (try? Keychain.get(Keychain.nextcloudKey)) {
            revoke(account, password: password)
        }
        try? Keychain.delete(Keychain.nextcloudKey)
        nextcloudPassword = nil
    }

    /// Deletes an app password on the server.
    private func revoke(_ account: NextcloudAccount, password: String) {
        let server = Nextcloud(account: account, password: password)
        Task { await uninterrupted { await server.revoke() } }
    }

    /// Stops syncing. Joining again later takes the times of this device's choices from the
    /// shared files.
    func stopCloudSync() {
        pendingCloudSync?.cancel()
        pendingCloudSync = nil
        leaveNextcloud(cloud.nextcloud)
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
        guard isCloudSyncOn, !isDemo else { return }
        // Now, so the edit keeps its time if the app closes before the sync.
        do { try recordEdits() } catch { cloudError = error.localizedDescription }
        pendingCloudSync?.cancel()
        pendingCloudSync = Task {
            try? await Task.sleep(for: .seconds(2))
            if !Task.isCancelled { syncPendingEdits() }
        }
    }

    /// Syncs edits that are still waiting, without the wait. For when the app leaves the
    /// screen: iOS may not run it again for days.
    func syncPendingEdits() {
        guard pendingCloudSync != nil else { return }
        pendingCloudSync?.cancel()
        pendingCloudSync = nil
        // In its own task, so the next edit cancels only the wait and never a sync under way.
        Task { await uninterrupted { await self.cloudSync() } }
    }

    /// Gives this device's edits since the last sync their time. Only two-way sync shares them.
    private func recordEdits() throws {
        if syncMode == .twoWay, try CategorySync.recordEdits(db, state: &cloud.state, device: cloud.device) {
            try saveCloudConfig()
        }
    }

    /// Syncs categories because the person asked, so it says why when it can't.
    func syncCategoriesNow() async {
        guard !isDemo else {
            notice = Notice(title: "Demo data doesn't sync",
                            message: "Connect your banks to sync categories with your other devices.")
            return
        }
        await cloudSync()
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
                try recordEdits()
                // The first sync also reads the file this device wrote before it stopped.
                let skip = cloud.state.database == nil ? "" : device
                let (remote, clockAhead) = try await target.read(except: skip, createMissing: mode == .twoWay)
                guard revision == cloudRevision else { continue }
                cloud.state.clockAhead = clockAhead
                peers = Dictionary(remote.filter { $0.device != device }.map { ($0.device, $0.platform ?? "Device") },
                                   uniquingKeysWith: { a, _ in a })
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
                guard revision == cloudRevision else { continue }
                if await fixUserID(after: error) {
                    cloudSyncAgain = true
                } else if revision == cloudRevision {
                    cloudError = error.localizedDescription
                }
            }
        } while cloudSyncAgain && isCloudSyncOn && !isDemo
    }

    /// Whether `error` came from a wrong user id in the Nextcloud paths, now corrected.
    private func fixUserID(after error: Error) async -> Bool {
        switch error as? NextcloudError {
        case .http, .missingFolder: break
        default: return false
        }
        let revision = cloudRevision
        guard case .nextcloud(let server)? = try? syncTarget(), let id = await server.correctedUserID(),
              revision == cloudRevision else { return false }
        cloud.nextcloud?.userID = id
        return (try? movedCloudSync()) != nil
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
        // The stale one still works, so keep it if a new one can't be made.
        if resolved.isStale, let fresh = try? CloudFolder.bookmark(resolved.url) { cloud.folderBookmark = fresh }
        return .folder(resolved.url)
    }
}

#if os(iOS)
/// Time to finish something after the app leaves the screen. Without it iOS cuts requests off,
/// and a setup token that was claimed but not saved is lost.
@MainActor
private final class BackgroundTime {
    private var id = UIBackgroundTaskIdentifier.invalid

    init() {
        // iOS closes an app that doesn't end this when the time is up.
        id = UIApplication.shared.beginBackgroundTask { [weak self] in self?.end() }
    }

    func end() {
        guard id != .invalid else { return }
        UIApplication.shared.endBackgroundTask(id)
        id = .invalid
    }
}
#endif
