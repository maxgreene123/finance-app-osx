import Foundation
import Testing
@testable import FinanceCore

/// One device: its database and saved sync state.
private final class Device {
    let id: String
    let db: Database
    var state = CategorySync.State()

    init(_ id: String) throws {
        self.id = id
        db = try Database.inMemory()
        try db.upsertAccount(Account(id: "a1", institution: "Bank", name: "Checking", kind: "depository", balanceCents: 0))
    }

    func addTxn(_ id: String, _ name: String) throws {
        try db.upsertTxn(Txn(id: id, accountID: "a1", date: Day(iso: "2026-11-01")!, name: name,
                             amountCents: -1200, source: "simplefin"))
    }

    func category(_ name: String) throws -> Int64 { try db.categoryID(name)! }

    func txnCategory(_ id: String) throws -> String? {
        let t = try db.txn(id)!
        return try db.categories().first { $0.id == t.categoryID }?.name
    }

    /// Reads the other devices' files, merges, applies, and returns the file this device writes.
    @discardableResult
    func sync(_ others: [CategorySync.File], at time: Double) throws -> CategorySync.File {
        _ = try CategorySync.reconcile(db, state: &state, remote: others, device: id,
                                       now: Date(timeIntervalSince1970: time))
        return CategorySync.File(device: id, entries: state.entries)
    }
}

@Suite struct CategorySyncTests {
    @Test func copiesCategoriesIconsRulesAndChoices() throws {
        let mac = try Device("mac"), phone = try Device("phone")
        try mac.addTxn("t1", "COFFEE SHOP")
        try phone.addTxn("t1", "COFFEE SHOP")

        let coffee = try mac.db.addCategory("Coffee", kind: .expense)
        try mac.db.setCategoryIcons(["Coffee": "cup.and.saucer.fill"])
        try mac.db.addRule(Rule(pattern: "STARBUCKS", categoryID: coffee))
        try mac.db.setTxnCategory("t1", try mac.category("Dining"), source: .user)

        let file = try mac.sync([], at: 100)
        try phone.sync([file], at: 200)

        #expect(try phone.db.categories().contains { $0.name == "Coffee" && $0.kind == .expense })
        #expect(try phone.db.categoryIcons() == ["Coffee": "cup.and.saucer.fill"])
        let rules = try phone.db.rules()
        let phoneCoffee = try phone.category("Coffee")
        #expect(rules.count == 1 && rules[0].pattern == "STARBUCKS" && rules[0].categoryID == phoneCoffee)
        #expect(try phone.txnCategory("t1") == "Dining")
        #expect(try phone.db.txn("t1")!.categorySource == .user)
    }

    @Test func newestChangeWins() throws {
        let mac = try Device("mac"), phone = try Device("phone")
        try mac.addTxn("t1", "COFFEE SHOP")
        try phone.addTxn("t1", "COFFEE SHOP")

        try mac.db.setTxnCategory("t1", try mac.category("Dining"), source: .user)
        let macFile = try mac.sync([], at: 100)
        try phone.db.setTxnCategory("t1", try phone.category("Groceries"), source: .user)
        let phoneFile = try phone.sync([macFile], at: 200)
        try mac.sync([phoneFile], at: 300)

        #expect(try phone.txnCategory("t1") == "Groceries")
        #expect(try mac.txnCategory("t1") == "Groceries")
    }

    @Test func removalsSync() throws {
        let mac = try Device("mac"), phone = try Device("phone")
        try mac.addTxn("t1", "COFFEE SHOP")
        try phone.addTxn("t1", "COFFEE SHOP")
        try mac.db.addRule(Rule(pattern: "STARBUCKS", categoryID: try mac.category("Dining")))
        try mac.db.setTxnCategory("t1", try mac.category("Groceries"), source: .user)
        try phone.sync([try mac.sync([], at: 100)], at: 200)
        #expect(try phone.db.rules().count == 1)

        try mac.db.deleteRule(try mac.db.rules()[0].id)
        try mac.db.setTxnCategory("t1", nil, source: .none)
        try phone.sync([try mac.sync([], at: 300)], at: 400)

        #expect(try phone.db.rules().isEmpty)
        #expect(try phone.db.txn("t1")!.categorySource != .user)
    }

    @Test func choiceWaitsForTheTransaction() throws {
        let mac = try Device("mac"), phone = try Device("phone")
        try mac.addTxn("t1", "COFFEE SHOP")
        try mac.db.setTxnCategory("t1", try mac.category("Dining"), source: .user)
        let file = try mac.sync([], at: 100)

        // The phone hasn't fetched t1 yet. A later sync must not turn that into a removal.
        try phone.sync([file], at: 200)
        try phone.sync([file], at: 300)
        try phone.addTxn("t1", "COFFEE SHOP")
        let phoneFile = try phone.sync([file], at: 400)

        #expect(try phone.txnCategory("t1") == "Dining")
        #expect(phoneFile.entries["txn:t1"]?.value == "Dining")
    }

    @Test func iconRemovalSyncsBeforeBankSetup() throws {
        let mac = try Device("mac")
        try mac.db.setCategoryIcons(["Dining": "fork.knife"])
        try mac.sync([], at: 100)
        try mac.db.setCategoryIcons([:])
        let file = try mac.sync([], at: 200)
        #expect(file.entries["icon:Dining"]?.time == 200)
        #expect(file.entries["icon:Dining"]?.value == nil)
        #expect(try mac.db.categoryIcons().isEmpty)
    }

    @Test func downloadFollowsSelectedDeviceWithoutPublishingLocalEdits() throws {
        let mac = try Device("MAC")
        try mac.db.addCategory("Private", kind: .expense)
        func file(_ id: String, _ icon: String, _ time: Double) -> CategorySync.File {
            CategorySync.File(device: id, entries: ["icon:Dining": .init(value: icon, time: time, device: id)])
        }
        let files = [file("LINUX", "fork.knife", 1), file("WIN", "mug.fill", 2)]
        func receive(_ mode: CategorySync.Mode, _ sources: [CategorySync.File]) throws {
            _ = try CategorySync.reconcile(mac.db, state: &mac.state, remote: sources, device: mac.id, mode: mode)
        }
        try receive(.chooseSource, files)
        #expect(try mac.db.categoryIcons().isEmpty)
        try receive(.downloadFrom("LINUX"), files)
        #expect(try mac.db.categoryIcons()["Dining"] == "fork.knife")
        #expect(throws: (any Error).self) { try receive(.downloadFrom("LINUX"), [files[1]]) }
        try receive(.downloadAll, files)
        #expect(try mac.db.categoryIcons()["Dining"] == "mug.fill")
        #expect(mac.state.entries["category:Private"] == nil)
        let upload = try mac.sync(files, at: 100)
        #expect(upload.entries["icon:Dining"]?.time == 2)
        #expect(upload.entries["category:Private"]?.device == "MAC")
    }

    @Test func newerCategoryKindPreservesLocalID() throws {
        let mac = try Device("mac"), phone = try Device("phone")
        let id = try mac.db.addCategory("Shared", kind: .expense)
        try phone.db.addCategory("Shared", kind: .income)
        try mac.sync([], at: 100)
        try mac.sync([try phone.sync([], at: 200)], at: 300)
        #expect(try mac.db.categories().first { $0.id == id }?.kind == .income)
    }

    @Test func removedCategoryKeepsLocalReferences() throws {
        let mac = try Device("mac")
        let cafe = try mac.db.addCategory("Cafe", kind: .expense)
        let old = try mac.db.addCategory("Coffee", kind: .expense)
        try mac.db.addRule(Rule(pattern: "LATTE", categoryID: cafe))
        try CategorySync.apply(["category:Cafe": nil, "category:Coffee": nil], to: mac.db)
        let categories = try mac.db.categories()
        #expect(categories.contains { $0.id == cafe })
        #expect(!categories.contains { $0.id == old })
        #expect(try mac.db.rules().count == 1)
    }

    @Test func replacedDatabaseDoesNotDeleteOnOtherDevices() throws {
        let mac = try Device("mac")
        try mac.db.addCategory("Coffee", kind: .expense)
        try mac.sync([], at: 100)
        // The database is swapped for one without the category.
        try mac.db.run("DELETE FROM categories WHERE name = 'Coffee'")
        try mac.db.setMeta(CategorySync.databaseKey, "another")
        let file = try mac.sync([], at: 200)
        #expect(file.entries["category:Coffee"] == CategorySync.Entry(value: "expense", time: 100, device: "mac"))
        #expect(try mac.db.categoryID("Coffee") != nil)
    }

    @Test func editBeatsAnEntryFromAFastClock() throws {
        let mac = try Device("mac")
        try mac.db.addCategory("Coffee", kind: .expense)
        let ahead = CategorySync.File(device: "phone", entries: [
            "category:Coffee": .init(value: "expense", time: 5000, device: "phone"),
        ])
        try mac.sync([ahead], at: 100)
        try mac.db.run("UPDATE categories SET kind = 'income' WHERE name = 'Coffee'")
        let file = try mac.sync([ahead], at: 200)
        #expect(file.entries["category:Coffee"]?.value == "income")
        #expect(file.entries["category:Coffee"]?.device == "mac")
        #expect(try mac.db.categories().first { $0.name == "Coffee" }?.kind == .income)
    }

    @Test func goneTransactionIsNotARemovedChoice() throws {
        let mac = try Device("mac")
        try mac.addTxn("hold", "COFFEE SHOP")
        try mac.db.setTxnCategory("hold", try mac.category("Dining"), source: .user)
        try mac.sync([], at: 100)
        try mac.db.deleteTxn("hold")
        let file = try mac.sync([], at: 200)
        #expect(file.entries["txn:hold"] == CategorySync.Entry(value: "Dining", time: 100, device: "mac"))
    }

    @Test func ruleKeyKeepsPipesInPatterns() {
        let r = Rule(field: .merchant, matchType: .regex, pattern: "A|B", accountID: "acct", minCents: 100,
                     categoryID: 1)
        let back = CategorySync.parseRuleKey(CategorySync.ruleKey(r))!
        #expect(back.pattern == "A|B" && back.field == .merchant && back.matchType == .regex)
        #expect(back.accountID == "acct" && back.minCents == 100 && back.maxCents == nil)
    }
}
