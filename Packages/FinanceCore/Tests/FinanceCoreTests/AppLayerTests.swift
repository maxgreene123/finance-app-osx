// What the app's store relies on: renaming and deleting categories, erasing, search, and dates.

import Foundation
import Testing
@testable import FinanceCore

/// One device: its database and saved sync state.
private final class Device {
    let id: String
    let db: Database
    var state = CategorySync.State()

    init(_ id: String, _ txns: [(id: String, name: String)] = []) throws {
        self.id = id
        db = try Database.inMemory()
        try db.upsertAccount(Account(id: "a1", institution: "Bank", name: "Checking", kind: "depository", balanceCents: 0))
        for t in txns {
            try db.upsertTxn(Txn(id: t.id, accountID: "a1", date: Day(iso: "2026-11-01")!, name: t.name,
                                 amountCents: -900, source: "simplefin"))
        }
        try Categorizer.applyAll(db)
    }

    func category(_ txn: String) throws -> String? {
        let t = try db.txn(txn)!
        return try db.categories().first { $0.id == t.categoryID }?.name
    }

    func choose(_ txn: String, _ category: Int64) throws {
        try db.setTxnCategory(txn, category, source: .user)
    }

    @discardableResult
    func sync(_ others: [CategorySync.File], at time: Double) throws -> CategorySync.File {
        _ = try CategorySync.reconcile(db, state: &state, remote: others, device: id,
                                       now: Date(timeIntervalSince1970: time))
        return CategorySync.File(device: id, entries: state.entries)
    }
}

@Suite struct CategoryEditTests {
    private static let rows = [(id: "by hand", name: "NETFLIX"), (id: "by rule", name: "ZORBLAX DUNN"),
                               (id: "plain", name: "SHELL OIL")]

    /// Two devices that share a Coffee category with an icon, a rule, and a choice.
    private func pair() throws -> (mac: Device, phone: Device, coffee: Int64, phoneFile: CategorySync.File) {
        let mac = try Device("mac", Self.rows), phone = try Device("phone", Self.rows)
        let coffee = try mac.db.addCategory("Coffee", kind: .expense)
        try mac.choose("by hand", coffee)
        try Categorizer.addContainsRule(mac.db, pattern: "ZORBLAX DUNN", categoryID: coffee)
        try mac.db.setCategoryIcons(["Coffee": "mug.fill"])
        let phoneFile = try phone.sync([try mac.sync([], at: 100)], at: 200)
        #expect(try phone.category("by rule") == "Coffee")
        return (mac, phone, coffee, phoneFile)
    }

    @Test func deletedCategoryGoesEverywhereAndStaysGone() throws {
        let (mac, phone, coffee, phoneFile) = try pair()
        try mac.db.deleteCategory(coffee)
        // The phone's file still has the category from before.
        let macFile = try mac.sync([phoneFile], at: 300)
        try mac.sync([try phone.sync([macFile], at: 400)], at: 500)

        for device in [mac, phone] {
            #expect(try device.db.categoryID("Coffee") == nil)
            #expect(try device.db.rules().isEmpty)
            #expect(try device.db.categoryIcons().isEmpty)
            #expect(try device.category("by hand") == "Subscriptions")
            #expect(try device.db.txn("by hand")!.categorySource == .default)
            #expect(try device.category("by rule") == nil)
            #expect(try device.category("plain") == "Gas")
            #expect(try CategorySync.snapshot(device.db).isEmpty)
        }

        // The name can be used again.
        try mac.db.addCategory("Coffee", kind: .expense)
        try phone.sync([try mac.sync([], at: 600)], at: 700)
        #expect(try phone.db.categoryID("Coffee") != nil)
    }

    @Test func renamedCategoryKeepsItsIconRulesAndChoicesEverywhere() throws {
        let (mac, phone, coffee, phoneFile) = try pair()
        try mac.db.renameCategory(coffee, to: " Cafe ")
        #expect(try mac.db.categoryID("Cafe") == coffee)
        let macFile = try mac.sync([phoneFile], at: 300)
        try mac.sync([try phone.sync([macFile], at: 400)], at: 500)

        for device in [mac, phone] {
            #expect(try device.db.categoryID("Coffee") == nil)
            #expect(try device.db.categoryIcons() == ["Cafe": "mug.fill"])
            #expect(try device.category("by hand") == "Cafe")
            #expect(try device.category("by rule") == "Cafe")
        }
        #expect(try CategorySync.snapshot(mac.db) == CategorySync.snapshot(phone.db))
    }

    @Test func builtInAndMissingCategoriesAreRefused() throws {
        let db = try Database.inMemory()
        let dining = try db.categoryID("Dining")!
        #expect(throws: DatabaseError.self) { try db.deleteCategory(dining) }
        #expect(throws: DatabaseError.self) { try db.renameCategory(dining, to: "Food") }
        #expect(throws: DatabaseError.self) { try db.deleteCategory(9999) }
        #expect(try db.categoryID("Dining") == dining)
    }

    @Test func renamingIgnoresCaseWhenLookingForTheName() throws {
        let db = try Database.inMemory()
        let coffee = try db.addCategory("Coffee", kind: .expense)
        let tea = try db.addCategory("Tea", kind: .expense)
        func message(_ name: String) -> String? {
            do {
                try db.renameCategory(tea, to: name)
                return nil
            } catch { return error.localizedDescription }
        }
        #expect(message("coffee") == "There is already a category named “Coffee”.")
        #expect(message(" DINING ") == "There is already a category named “Dining”.")
        #expect(message("  ") == "Enter a category name first.")
        #expect(try db.categoryID("Tea") == tea)
        // Only its own case changes.
        try db.renameCategory(coffee, to: "COFFEE")
        #expect(try db.categoryID("COFFEE") == coffee)
    }

    @Test func erasingAlsoDropsCategoriesMadeHere() throws {
        let db = try Database.inMemory()
        try db.addCategory("Coffee", kind: .expense)
        try DemoData.load(into: db, today: Day(iso: "2026-11-19")!)
        #expect(try db.categoryID("Coffee") == nil)
        try db.addCategory("Made in the demo", kind: .expense)
        try db.eraseAll()
        #expect(try db.categories().count == defaultCategories.count)
        #expect(try db.accounts().isEmpty && db.meta("demo") == nil)
    }
}

@Suite struct DatabaseFileTests {
    private func inFolder(_ body: (String) throws -> Void) throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try body(folder.appending(path: "finance.db").path)
    }

    @Test func onlyTheOwnerCanReadTheFile() throws {
        try inFolder { path in
            _ = try Database(path: path)
            let mode = try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? NSNumber
            #expect(mode?.intValue == 0o600)
        }
    }

    @Test func anEditWaitsForAnotherAppsWrite() throws {
        try inFolder { path in
            let mine = try Database(path: path)
            let locked = DispatchSemaphore(value: 0)
            let thread = Thread {
                let other = try! Database(path: path)
                try! other.transaction {
                    try other.setMeta("from", "the desktop app")
                    locked.signal()
                    Thread.sleep(forTimeInterval: 0.3)
                }
            }
            thread.start()
            locked.wait()
            try mine.setMeta("mine", "1")
            #expect(try mine.meta("from") == "the desktop app" && mine.meta("mine") == "1")
        }
    }
}

@Suite struct SearchAndDateTests {
    @Test func searchesAmounts() {
        #expect(amountMatches(-4217, "42.17") && amountMatches(-4217, "$42.17"))
        #expect(amountMatches(-4217, "-42.17") && amountMatches(-4217, "-$42"))
        for whole in ["$1,234.56", "1,234.56", "1234.56", "$1234.56", "1,234"] {
            #expect(amountMatches(123456, whole), "\(whole)")
        }
        #expect(amountMatches(-14200, "42") && !amountMatches(-14200, "$42"))
        // Punctuation alone, or an amount within text, is not an amount.
        #expect(!amountMatches(-4217, "-") && !amountMatches(-4217, "$") && !amountMatches(-4217, "42 Main"))
    }

    /// Shown text is Gregorian too, also in a region that uses another calendar.
    @Test(arguments: [Calendar.Identifier.gregorian, .islamicUmmAlQura, .persian, .buddhist])
    func daysAreWrittenInTheGregorianCalendar(_ id: Calendar.Identifier) {
        var calendar = Calendar(identifier: id)
        calendar.timeZone = .current
        let style = Date.FormatStyle(locale: Locale(identifier: "en_US"), calendar: calendar)
        let day = Day(year: 2026, month: 12, day: 23)!
        #expect(day.formatted(style.month(.wide)) == "December")
        #expect(day.formatted(style.month(.abbreviated).day().year()) == "Dec 23, 2026")
    }

    /// The database holds Gregorian dates whatever calendar the device uses.
    @Test func daysAreGregorian() {
        let moment = Date(timeIntervalSince1970: 1_795_089_600) // 2026-11-19 12:00 UTC
        for identifier in [Calendar.Identifier.gregorian, .buddhist, .japanese, .hebrew] {
            var calendar = Calendar(identifier: identifier)
            calendar.timeZone = TimeZone(identifier: "UTC")!
            let day = Day(moment, calendar: calendar)
            #expect(day.iso == "2026-11-19", "\(identifier)")
            #expect(day.date(calendar: calendar) == moment.addingTimeInterval(-12 * 3600))
        }
    }
}

@Suite struct SecondRoundTests {
    @Test func aReadOnlyFileCanBeChangedAfterOpening() throws {
        let path = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).db").path
        defer { for end in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: path + end) } }
        do { try Database(path: path).setMeta("a", "1") }
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: path)
        let db = try Database(path: path)
        try db.setMeta("a", "2")
        #expect(try db.meta("a") == "2")
    }

    /// Names repeat, and the built-in category of one is remembered: not across signs or names.
    @Test func repeatedNamesGetTheirOwnCategory() throws {
        let db = try Database.inMemory()
        let cat = try Categorizer(db: db)
        func category(_ name: String, _ cents: Cents) throws -> String? {
            let (id, source) = cat.categorize(Txn(id: "t", accountID: "a", date: Day(iso: "2026-11-01")!, name: name,
                                                  amountCents: cents, source: "simplefin"))
            #expect((id == nil) == (source == .none))
            return try db.categories().first { $0.id == id }?.name
        }
        for _ in 1...2 {
            #expect(try category("NETFLIX.COM", -900) == "Subscriptions")
            #expect(try category("ZORBLAX DUNN", -900) == nil)
            #expect(try category("SHELL OIL 5521", -900) == "Gas")
            #expect(try category("ACME PAYROLL", 90_000) == "Income")
            #expect(try category("ACME PAYROLL", -90_000) != "Income")
        }
    }
}
