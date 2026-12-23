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

    /// As `Sync.apply` does when a hold posts under another id.
    func post(_ hold: String, as posted: String) throws {
        let hold = try db.txn(hold)!
        try db.moveTxnCategory(hold, to: posted)
        try db.deleteTxn(hold.id)
    }

    func choose(_ id: String, _ name: String) throws {
        try db.setTxnCategory(id, try category(name), source: .user)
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

    @Test func choiceMovedFromAHoldDoesNotBeatALaterOneForThePostedRow() throws {
        let mac = try Device("A")
        try mac.addTxn("hold", "COFFEE SHOP")
        try mac.db.setTxnCategory("hold", try mac.category("Dining"), source: .user)
        try mac.sync([], at: 1000)

        try mac.addTxn("posted", "COFFEE SHOP")
        try mac.post("hold", as: "posted")
        // The other device got the posted row first, and its choice was changed there.
        let later = CategorySync.Entry(value: "Travel", time: 2000, device: "PEER")
        let file = try mac.sync([CategorySync.File(device: "PEER", entries: ["txn:posted": later])], at: 3000)
        #expect(try mac.txnCategory("posted") == "Travel")
        #expect(file.entries["txn:posted"] == later)
    }

    @Test func choiceMovedFromAHoldIsShared() throws {
        let mac = try Device("A")
        try mac.addTxn("hold", "COFFEE SHOP")
        try mac.db.setTxnCategory("hold", try mac.category("Dining"), source: .user)
        try mac.sync([], at: 1000)
        for id in ["posted", "other"] { try mac.addTxn(id, "COFFEE SHOP") }
        try mac.post("hold", as: "posted")
        try mac.choose("other", "Gas")
        let file = try mac.sync([], at: 3000)
        #expect(file.entries["txn:posted"] == CategorySync.Entry(value: "Dining", time: 1000, device: "A"))
        #expect(file.entries["txn:other"] == CategorySync.Entry(value: "Gas", time: 3000, device: "A"))

        // Changing it afterwards is an edit.
        try mac.db.setTxnCategory("posted", try mac.category("Travel"), source: .user)
        let edited = try mac.sync([], at: 4000)
        #expect(edited.entries["txn:posted"] == CategorySync.Entry(value: "Travel", time: 4000, device: "A"))
    }

    @Test func choiceMadeNowIsNotTakenForOneMovedFromAHold() throws {
        // The same category as the hold's, picked after an older choice was cleared here.
        let mac = try Device("A")
        for id in ["hold", "t1", "posted"] { try mac.addTxn(id, "COFFEE SHOP") }
        try mac.choose("hold", "Dining")
        try mac.sync([], at: 1000)
        try mac.choose("t1", "Gas")
        try mac.sync([], at: 2000)
        try mac.db.setTxnCategory("t1", nil, source: .none)
        try mac.sync([], at: 2500)
        try mac.post("hold", as: "posted")
        try mac.choose("t1", "Dining")
        let file = try mac.sync([], at: 3000)
        #expect(try mac.txnCategory("posted") == "Dining" && mac.txnCategory("t1") == "Dining")
        #expect(file.entries["txn:posted"]?.time == 1000 && file.entries["txn:t1"]?.time == 3000)

        // Picked again for the posted row itself, after another device's choice.
        let phone = try Device("A")
        for id in ["hold", "posted"] { try phone.addTxn(id, "COFFEE SHOP") }
        try phone.choose("hold", "Dining")
        try phone.sync([], at: 1000)
        try phone.post("hold", as: "posted")
        try phone.choose("posted", "Dining")
        try phone.sync([CategorySync.File(device: "PEER", entries: [
            "txn:posted": .init(value: "Travel", time: 2000, device: "PEER"),
        ])], at: 3000)
        #expect(try phone.txnCategory("posted") == "Dining")
    }

    /// Not shared before the hold posts, so the time of the earlier choice isn't its own.
    @Test func choiceChangedOnAHoldBeforeItPostsIsNew() throws {
        let mac = try Device("A")
        for id in ["hold", "posted"] { try mac.addTxn(id, "COFFEE SHOP") }
        try mac.choose("hold", "Dining")
        try mac.sync([], at: 1000)
        try mac.choose("hold", "Gas")
        try mac.post("hold", as: "posted")
        #expect(try mac.sync([], at: 2000).entries["txn:posted"]?.time == 2000)
    }

    @Test func holdsWithOneCategoryEachKeepTheirOwnTime() throws {
        let mac = try Device("A")
        for id in ["hold1", "hold2", "posted1", "posted2"] { try mac.addTxn(id, "COFFEE SHOP") }
        try mac.choose("hold1", "Dining")
        try mac.sync([], at: 1000)
        try mac.choose("hold2", "Dining")
        try mac.sync([], at: 2000)
        try mac.post("hold1", as: "posted1")
        try mac.post("hold2", as: "posted2")
        let entries = try mac.sync([], at: 3000).entries
        #expect(entries["txn:posted1"]?.time == 1000 && entries["txn:posted2"]?.time == 2000)
    }

    @Test func everyWayToSetACategoryForgetsTheHoldItMovedFrom() throws {
        let mac = try Device("A")
        let trip = try mac.db.addCategory("Trip", kind: .expense)
        for id in ["hold", "posted"] { try mac.addTxn(id, "COFFEE SHOP") }
        func move() throws {
            if try mac.db.txn("hold") == nil { try mac.addTxn("hold", "COFFEE SHOP") }
            try mac.choose("hold", "Trip")
            try mac.post("hold", as: "posted")
            #expect(try mac.db.movedFrom("posted") == "hold")
        }
        try move()
        try mac.choose("posted", "Trip")
        #expect(try mac.db.movedFrom("posted") == nil)
        try move()
        try CategorySync.apply(["txn:posted": "Gas"], to: mac.db)
        #expect(try mac.db.movedFrom("posted") == nil)
        try move()
        try mac.db.deleteCategory(trip)
        #expect(try mac.db.movedFrom("posted") == nil)
        #expect(try mac.db.movedFrom("no such row") == nil)
    }

    @Test func deletedCategoryPickedLaterElsewhereKeepsItsKind() throws {
        let (mac, desktop, phone) = (try Device("A"), try Device("B"), try Device("C"))
        for device in [mac, desktop, phone] {
            for id in ["t1", "t2"] { try device.addTxn(id, "ZORB") }
        }
        let side = try mac.db.addCategory("Side job", kind: .income)
        try mac.choose("t1", "Side job")
        let file = try mac.sync([], at: 1000)
        try desktop.sync([file], at: 1000)
        try phone.sync([file], at: 1000)

        try mac.db.deleteCategory(side)
        let fromMac = try mac.sync([], at: 2000)
        try phone.sync([fromMac], at: 2000)
        #expect(try phone.db.categoryID("Side job") == nil)
        // Picked on the desktop before it hears of that.
        try desktop.choose("t2", "Side job")
        let fromDesktop = try desktop.sync([fromMac], at: 3000)
        try mac.sync([fromDesktop], at: 4000)
        try phone.sync([fromDesktop], at: 4000)
        for device in [mac, desktop, phone] {
            #expect(try device.db.categories().filter { $0.name == "Side job" }.map(\.kind) == [.income])
        }
    }

    @Test func renamedCategoryPickedElsewhereByItsOldNameKeepsItsKind() throws {
        let (mac, desktop) = (try Device("A"), try Device("B"))
        for device in [mac, desktop] {
            for id in ["t1", "t2"] { try device.addTxn(id, "ZORB") }
        }
        let side = try mac.db.addCategory("Side job", kind: .income)
        try mac.choose("t1", "Side job")
        try desktop.sync([try mac.sync([], at: 1000)], at: 1000)
        try mac.db.renameCategory(side, to: "Freelance")
        let fromMac = try mac.sync([], at: 2000)
        // Picked on the desktop before it hears of that.
        try desktop.choose("t2", "Side job")
        try mac.sync([try desktop.sync([fromMac], at: 3000)], at: 4000)
        for device in [mac, desktop] {
            #expect(try device.db.categories().filter { $0.name == "Side job" }.map(\.kind) == [.income])
        }
    }

    /// The newest rule wins, so devices must add shared rules in one order.
    @Test func sharedRulesGetTheSameOrderOnEveryDevice() throws {
        let phone = try Device("phone")
        let patterns = ["AMAZON", "AMAZON PRIME", "AMAZON PRIME VIDEO", "APPLE", "B", "C", "D", "E"]
        var entries: [String: CategorySync.Entry] = [:]
        for p in patterns {
            let key = CategorySync.ruleKey(Rule(pattern: p, categoryID: 0))
            entries[key] = .init(value: "Shopping", time: 1, device: "mac")
        }
        try phone.sync([CategorySync.File(device: "mac", entries: entries)], at: 100)
        #expect(try phone.db.rules().map(\.pattern) == patterns.reversed())
    }

    @Test func joiningAgainKeepsWhatTheOthersChangedSince() throws {
        let mac = try Device("A")
        for id in ["changed", "cleared", "edited", "new"] { try mac.addTxn(id, "ZORBLAX DUNN") }
        for id in ["changed", "cleared", "edited"] { try mac.choose(id, "Travel") }
        let own = try mac.sync([], at: 1000)

        // Stopped. Both devices change something, then this one connects again.
        mac.state = CategorySync.State()
        try mac.choose("edited", "Pets")
        try mac.choose("new", "Gas")
        let others = CategorySync.File(device: "B", entries: [
            "txn:changed": .init(value: "Dining", time: 2000, device: "B"),
            "txn:cleared": .init(value: nil, time: 2000, device: "B"),
            "txn:edited": .init(value: "Home", time: 2000, device: "B"),
        ])
        let file = try mac.sync([own, others], at: 3000)
        #expect(try CategorySync.snapshot(mac.db) == ["txn:changed": "Dining", "txn:edited": "Pets", "txn:new": "Gas"])
        #expect(file.entries["txn:changed"]?.time == 2000 && file.entries["txn:new"]?.time == 3000)
    }

    @Test(arguments: [CategorySync.Mode.chooseSource, .downloadFrom("C"), .downloadFrom("no file yet"), .downloadAll])
    func joiningAgainInAnotherModeFirstKeepsWhatTheOthersChangedSince(_ first: CategorySync.Mode) throws {
        let mac = try Device("A")
        try mac.addTxn("t1", "ZORBLAX DUNN")
        try mac.choose("t1", "Travel")
        let own = try mac.sync([], at: 1000)
        let files = [own, CategorySync.File(device: "B", entries: ["txn:t1": .init(value: "Dining", time: 2000, device: "B")]),
                     CategorySync.File(device: "C", entries: [:])]

        mac.state = CategorySync.State()
        _ = try? CategorySync.reconcile(mac.db, state: &mac.state, remote: files, device: "A", mode: first)
        // The app reads its own file only until it has joined.
        try mac.sync(mac.state.database == nil ? files : Array(files.dropFirst()), at: 3000)
        #expect(try mac.txnCategory("t1") == "Dining")
    }

    /// Until the first sync has read the other files, an old choice looks like a new one.
    @Test func nothingIsAnEditBeforeTheFirstSync() throws {
        let mac = try Device("A")
        try mac.addTxn("t1", "ZORBLAX DUNN")
        try mac.choose("t1", "Travel")
        let own = try mac.sync([], at: 1000)
        mac.state = CategorySync.State()
        #expect(try !CategorySync.recordEdits(mac.db, state: &mac.state, device: "A", now: Date(timeIntervalSince1970: 3000)))
        let other = CategorySync.File(device: "B", entries: ["txn:t1": .init(value: "Dining", time: 2000, device: "B")])
        try mac.sync([own, other], at: 4000)
        #expect(try mac.txnCategory("t1") == "Dining")
        // From then on, edits get their time at once.
        try mac.choose("t1", "Pets")
        #expect(try CategorySync.recordEdits(mac.db, state: &mac.state, device: "A", now: Date(timeIntervalSince1970: 5000)))
        #expect(mac.state.entries["txn:t1"]?.time == 5000)
    }

    /// Edits go by the server's clock.
    @Test func choiceMadeWithAFastClockLosesToALaterOne() throws {
        let mac = try Device("A")
        for id in ["t1", "t2"] { try mac.addTxn(id, "ZORBLAX DUNN") }
        try mac.choose("t1", "Travel")
        // As if this clock showed an hour more than the server's.
        mac.state.clockAhead = 3600
        let later = CategorySync.File(device: "B", entries: ["txn:t1": .init(value: "Dining", time: 8200, device: "B")])
        try mac.sync([later], at: 10000)
        #expect(try mac.txnCategory("t1") == "Dining")
        // The same for an edit made while the server can't be reached.
        try mac.choose("t2", "Travel")
        _ = try CategorySync.recordEdits(mac.db, state: &mac.state, device: "A", now: Date(timeIntervalSince1970: 11000))
        #expect(mac.state.entries["txn:t2"]?.time == 7400)
    }

    /// State saved by an older version has no clock, and the shared file never gets one.
    @Test func clockStaysOutOfTheSharedFile() throws {
        let old = Data(#"{"entries": {}, "observed": {"icon:Dining": "mug.fill"}, "database": "X"}"#.utf8)
        var state = try JSONDecoder().decode(CategorySync.State.self, from: old)
        #expect(state.clockAhead == nil && state.observed.count == 1)
        state.clockAhead = 60
        #expect(try JSONDecoder().decode(CategorySync.State.self, from: JSONEncoder().encode(state)).clockAhead == 60)
        let shared = try JSONSerialization.jsonObject(with: JSONEncoder().encode(CategorySync.File(device: "A", entries: [:])))
        #expect(Set(try #require(shared as? [String: Any]).keys) == ["platform", "version", "device", "entries"])
    }

    @Test func downloadOnlyKeepsAnOwnChoiceTheOthersHaveNotRead() throws {
        let mac = try Device("A")
        for id in ["t1", "t2"] {
            try mac.addTxn(id, "ZORBLAX DUNN")
            try mac.choose(id, "Home")
        }
        let files = [CategorySync.File(device: "B", entries: ["txn:t1": .init(value: "Dining", time: 5, device: "B")])]
        try mac.sync(files, at: 1000)
        // Only this device ever shared t2, so its later edit has nothing to give way to.
        try mac.choose("t2", "Gas")
        _ = try CategorySync.reconcile(mac.db, state: &mac.state, remote: files, device: "A", mode: .downloadAll)
        #expect(try CategorySync.snapshot(mac.db) == ["txn:t1": "Home", "txn:t2": "Gas"])
    }

    @Test func ruleKeyKeepsPipesInPatterns() {
        let r = Rule(field: .merchant, matchType: .regex, pattern: "A|B", accountID: "acct", minCents: 100,
                     categoryID: 1)
        let back = CategorySync.parseRuleKey(CategorySync.ruleKey(r))!
        #expect(back.pattern == "A|B" && back.field == .merchant && back.matchType == .regex)
        #expect(back.accountID == "acct" && back.minCents == 100 && back.maxCents == nil)
    }
}
