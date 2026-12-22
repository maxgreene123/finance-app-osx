// Ported from the desktop app's Rust tests, so both apps agree.

import Foundation
import Testing
@testable import FinanceCore

private func day(_ s: String) -> Day { Day(iso: s)! }

private func sampleAccount(_ id: String, _ kind: String, _ balance: Cents) -> Account {
    Account(id: id, institution: "Bank", name: id, kind: kind, balanceCents: balance)
}

private func sampleTxn(_ id: String, _ account: String, _ date: String, _ name: String, _ amount: Cents) -> Txn {
    Txn(id: id, accountID: account, date: day(date), name: name, amountCents: amount, source: "test")
}

private func fixture(_ name: String) throws -> AccountSet {
    let url = Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures")!
    return try JSONDecoder().decode(AccountSet.self, from: Data(contentsOf: url))
}

@Suite struct ModelTests {
    @Test func formatsMoney() {
        #expect(formatMoney(0) == "$0.00")
        #expect(formatMoney(5) == "$0.05")
        #expect(formatMoney(421033) == "$4,210.33")
        #expect(formatMoney(-84210) == "-$842.10")
        #expect(formatMoney(123456789) == "$1,234,567.89")
        #expect(formatMoneyShort(4821049) == "$48,210")
        #expect(formatMoneyShort(-4821050) == "-$48,211")
        #expect(formatMoneyShort(99) == "$1")
    }

    @Test func parsesMoney() {
        #expect(parseMoney("-12.34") == -1234)
        #expect(parseMoney("1,234.5") == 123450)
        #expect(parseMoney("$12") == 1200)
        #expect(parseMoney("(12.34)") == -1234)
        #expect(parseMoney("12.34-") == -1234)
        #expect(parseMoney("+0.995") == 100)
        #expect(parseMoney(".5") == 50)
        #expect(parseMoney("") == nil)
        #expect(parseMoney("abc") == nil)
    }

    @Test func dayMath() {
        #expect(day("1970-01-01").ordinal == 0)
        #expect(day("2026-11-19").iso == "2026-11-19")
        #expect(day("2024-02-29") + 1 == day("2024-03-01"))
        #expect(day("2026-01-31").addingMonths(1) == day("2026-02-28"))
        #expect(day("2026-01-15").addingMonths(-1) == day("2025-12-15"))
        #expect(day("2026-11-19").lastOfMonth == day("2026-11-30"))
        #expect(Day(iso: "2026-02-30") == nil)
    }

    @Test func groupsAccounts() {
        func a(_ name: String, _ kind: String) -> Account {
            Account(id: "", institution: "", name: name, kind: kind, balanceCents: 0)
        }
        #expect(a("Clear Access Banking", "depository").group == .cash)
        #expect(a("360 Performance Savings", "depository").group == .investing)
        #expect(a("ROTH IRA", "investment").group == .investing)
        #expect(a("Discover it Card", "credit").group == .creditCards)
        #expect(a("Auto Loan", "loan").group == .loans)
    }
}

@Suite struct CategorizeTests {
    @Test func normalizesDescriptions() {
        #expect(normalizeMerchant("TRADER JOE'S #552 NEW YORK NY") == "TRADER JOES NEW YORK")
        #expect(normalizeMerchant(
            "PURCHASE AUTHORIZED ON 11/15 TRADER JOE S #552 NEW YORK NY S586319839812345 CARD 1234")
            == "TRADER JOES NEW YORK")
        #expect(normalizeMerchant("SQ *BLUE BOTTLE COFFEE") == "BLUE BOTTLE COFFEE")
        #expect(normalizeMerchant("TST* JOES PIZZA 0042") == "JOES PIZZA")
        #expect(normalizeMerchant("AMZN Mktp US*2K4L71234") == "AMZN MKTP US")
        #expect(normalizeMerchant("Netflix.com") == "NETFLIX.COM")
        #expect(normalizeMerchant("AT&T *PAYMENT 800-331-0500 TX") == "AT&T")
    }

    @Test func wordBoundaries() {
        #expect(containsWord("SHELL OIL 123", "SHELL"))
        #expect(!containsWord("SHELLFISH SHACK", "SHELL"))
        #expect(containsWord("UBER EATS", "UBER EATS"))
        #expect(!containsWord("", "X"))
    }

    @Test func precedenceRuleThenTransferThenDefault() throws {
        let db = try Database.inMemory()
        try db.upsertAccount(sampleAccount("a1", "credit", -1000))
        let id = { (n: String) in try db.categoryID(n)! }

        let t = sampleTxn("t1", "a1", "2026-11-01", "UBER   EATS 8005928996", -2500)
        var c = try Categorizer(db: db)
        #expect(c.categorize(t) == (try id("Dining"), .default))

        var tr = sampleTxn("t3", "a1", "2026-11-01", "TRADER JOE S", -2500)
        tr.isTransfer = true
        #expect(c.categorize(tr) == (try id("Transfers"), .default))

        try db.addRule(Rule(pattern: "Uber Eats", categoryID: try id("Travel")))
        c = try Categorizer(db: db)
        #expect(c.categorize(t) == (try id("Travel"), .rule))

        let none = sampleTxn("t4", "a1", "2026-11-01", "QWERTY", -100)
        #expect(c.categorize(none) == (nil, .none))
    }

    @Test func incomeDefaultsNeedInflow() throws {
        let db = try Database.inMemory()
        let c = try Categorizer(db: db)
        let income = try db.categoryID("Income")
        #expect(c.categorize(sampleTxn("p", "a1", "2026-11-01", "ACME CORP PAYROLL", 250000)).0 == income)
        #expect(c.categorize(sampleTxn("q", "a1", "2026-11-01", "ACME CORP PAYROLL", -250000)).0 != income)
    }

    @Test func applyAllSkipsUserChoices() throws {
        let db = try Database.inMemory()
        var t = sampleTxn("t1", "a1", "2026-11-01", "NETFLIX.COM", -1599)
        try db.upsertTxn(t)
        t.id = "t2"
        try db.upsertTxn(t)
        let travel = try db.categoryID("Travel")
        try db.setTxnCategory("t2", travel, source: .user)
        #expect(try Categorizer.applyAll(db) == 1)
        #expect(try db.txn("t1")?.categoryID == db.categoryID("Subscriptions"))
        #expect(try db.txn("t2")?.categoryID == travel)
        #expect(try Categorizer.applyAll(db) == 0)
    }

    @Test func learnPatternPrefersMerchantName() {
        var t = sampleTxn("t", "a", "2026-11-01", "TRADER JOE S #552 NEW YORK NY", -1)
        #expect(learnPattern(t) == "TRADER JOES NEW YORK")
        t.merchantName = "Trader Joe's"
        #expect(learnPattern(t) == "TRADER JOES")
    }
}

@Suite struct TransferTests {
    @Test func pairsCardPaymentAndIgnoresUnrelated() throws {
        let db = try Database.inMemory()
        try db.upsertAccount(sampleAccount("chk", "depository", 100000))
        try db.upsertAccount(sampleAccount("amex", "credit", -50000))
        try db.upsertAccount(sampleAccount("sav", "depository", 100000))
        let rows: [(String, String, String, String, Cents)] = [
            ("pay-out", "chk", "2026-11-03", "AMEX EPAYMENT ACH PMT", -84210),
            ("pay-in", "amex", "2026-11-05", "ONLINE PAYMENT - THANK YOU", 84210),
            ("grocery", "chk", "2026-11-04", "KROGER", -5000),
            ("refund", "sav", "2026-11-04", "SOME REFUND", 5000),
            ("far", "amex", "2026-11-20", "PAYMENT", 1234),
            ("far-out", "chk", "2026-11-01", "CHECK 101", -1234),
        ]
        for (id, acc, date, name, amt) in rows { try db.upsertTxn(sampleTxn(id, acc, date, name, amt)) }
        #expect(try Transfers.detect(db) == 2)
        let isTransfer = { (id: String) in try db.txn(id)!.isTransfer }
        #expect(try isTransfer("pay-out") && isTransfer("pay-in"))
        #expect(try !isTransfer("grocery") && !isTransfer("refund") && !isTransfer("far") && !isTransfer("far-out"))
    }
}

@Suite struct SyncTests {
    @Test func appliesBridgeDataAndMovesUserCategoryToPosted() throws {
        let db = try Database.inMemory()
        // Fixture timestamps are day-sensitive: use UTC like the Rust tests.
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC")!
        let first = try fixture("simplefin_1")
        let r = try Sync.apply(db, first, windowStart: day("2026-11-01"), today: day("2026-11-17"), calendar: utc)
        #expect((r.accounts, r.updated) == (3, 4))

        let amex = try db.account("sfin:ACT-amex")!
        #expect(amex.kind == "credit" && amex.balanceCents == -84210 && amex.institution == "American Express")
        #expect(try db.account("sfin:ACT-wf")?.kind == "depository")
        let items = try db.items()
        #expect(items.first { $0.institutionName == "Discover" }?.status == "error")
        #expect(items.filter { $0.status == "ok" }.count == 2)

        let pending = try db.txn("sfin:ACT-amex:P-1")!
        #expect(pending.pending && pending.amountCents == -5421)
        let dining = try db.categoryID("Dining")
        try db.setTxnCategory(pending.id, dining, source: .user)

        let second = try fixture("simplefin_2")
        try Sync.apply(db, second, windowStart: day("2026-11-01"), today: day("2026-11-17"), calendar: utc)
        #expect(try db.txn("sfin:ACT-amex:P-1") == nil)
        let posted = try db.txn("sfin:ACT-amex:TRN-9")!
        #expect(!posted.pending && posted.merchantName == "Trader Joe's")
        #expect(posted.categoryID == dining && posted.categorySource == .user)
        #expect(try db.items().allSatisfy { $0.status == "ok" })

        try Sync.postProcess(db)
        #expect(try db.txn("sfin:ACT-wf:TRN-2")!.isTransfer && db.txn("sfin:ACT-amex:TRN-3")!.isTransfer)
        #expect(try db.txn("sfin:ACT-wf:TRN-1")?.categoryID == db.categoryID("Income"))
        #expect(try db.txn(posted.id)?.categoryID == dining)
    }

    @Test func windowIsCapped() throws {
        let db = try Database.inMemory()
        #expect(try Sync.windowStart(db, today: day("2026-11-17")) == day("2026-11-17") - SimpleFIN.maxWindowDays)
        try db.setMeta("last_sync", "2026-11-10T12:00:00Z")
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC")!
        #expect(try Sync.windowStart(db, today: day("2026-11-17"), calendar: utc) == day("2026-11-03"))
    }

    @Test func splitsMaskFromName() {
        #expect(Sync.splitMask("Blue Cash Everyday® (1009)") == ("Blue Cash Everyday®", "1009"))
        #expect(Sync.splitMask("Clear Access Banking ...2213 (2213)") == ("Clear Access Banking", "2213"))
        #expect(Sync.splitMask("ROTH IRA") == ("ROTH IRA", nil))
        #expect(Sync.splitMask("(1234)") == ("(1234)", nil))
    }

    @Test func guessesAccountTypes() {
        #expect(Sync.guessKind(name: "Individual Brokerage", institution: "Bank", balance: 100) == "investment")
        #expect(Sync.guessKind(name: "Individual (1940)", institution: "Fidelity Investments", balance: 100) == "investment")
        #expect(Sync.guessKind(name: "Visa Signature® Card (8327)", institution: "Fidelity Credit Card", balance: 0) == "credit")
        #expect(Sync.guessKind(name: "Quicksilver", institution: "Capital One", balance: -100) == "credit")
        #expect(Sync.guessKind(name: "Everyday Checking", institution: "Wells Fargo", balance: 100) == "depository")
        #expect(Sync.guessKind(name: "Mystery", institution: "Bank", balance: -5) == "credit")
    }

    @Test func parsesAccessURLAndAccountSet() throws {
        let b = try Bridge(accessURL: "https://user123:secret456@bridge.simplefin.org/simplefin")
        #expect(b.user == "user123" && b.pass == "secret456")
        #expect(b.base.absoluteString == "https://bridge.simplefin.org/simplefin")
        #expect(throws: BridgeError.self) { try Bridge(accessURL: "http://u:p@example.com/x") }
        #expect(throws: BridgeError.self) { try Bridge(accessURL: "https://example.com/x") }

        let set = try fixture("simplefin_1")
        #expect(set.accounts.count == 3)
        #expect(set.accounts[0].balance.cents == 421033)
        #expect(set.messages == ["Connection to Discover may need attention"])
    }

    @Test func rejectsGarbageSetupToken() async {
        await #expect(throws: BridgeError.self) { try await Bridge.claim(setupToken: "not base64 !!!") }
        let token = Data("http://example.com/claim".utf8).base64EncodedString()
        await #expect(throws: BridgeError.other("Refusing a non-HTTPS claim URL.")) {
            try await Bridge.claim(setupToken: token)
        }
    }
}

@Suite struct ReportTests {
    @Test func spendingExcludesTransfersIncomeAndHidden() throws {
        let db = try Database.inMemory()
        try db.upsertAccount(sampleAccount("a1", "depository", 1000))
        var hidden = sampleAccount("a2", "depository", 50)
        hidden.hidden = true
        try db.upsertAccount(hidden)
        let groceries = try db.categoryID("Groceries")
        let income = try db.categoryID("Income")
        let transfers = try db.categoryID("Transfers")
        let rows: [(String, String, Cents, Int64?)] = [
            ("t1", "a1", -5000, groceries), ("t2", "a1", 1000, groceries), ("t3", "a1", 300000, income),
            ("t4", "a1", -20000, transfers), ("t5", "a2", -9999, groceries), ("t6", "a1", -700, nil),
        ]
        for (id, acc, amt, cat) in rows {
            var t = sampleTxn(id, acc, "2026-11-05", "X", amt)
            t.categoryID = cat
            try db.upsertTxn(t)
        }
        let ledger = Ledger(accounts: try db.accounts(), txns: try db.allTxns(), categories: try db.categories())
        let spend = ledger.spendingByCategory(from: day("2026-11-01"), to: day("2026-11-30"))
        #expect(spend.map(\.name) == ["Groceries", "Uncategorized"])
        #expect(spend.map(\.spentCents) == [4000, 700])
        let cf = ledger.cashflow(from: day("2026-11-01"), to: day("2026-11-30"))
        #expect(cf.income == 300000 && cf.spending == 4700)
    }

    @Test func demoDataLoadsAndCategorizes() throws {
        let db = try Database.inMemory()
        let today = day("2026-11-19")
        try DemoData.load(into: db, today: today)
        let ledger = Ledger(accounts: try db.accounts(), txns: try db.allTxns(), categories: try db.categories())
        #expect(ledger.accounts.count == 5)
        #expect(ledger.txns.count > 500)
        let spend = ledger.spendingByCategory(from: today.firstOfMonth, to: today)
        #expect(spend.first?.name == "Rent & Mortgage")
        #expect(!spend.contains { $0.name == "Transfers" })
        let series = ledger.netWorthSeries(history: try db.balanceHistory(), from: today - 30, today: today)
        #expect(series.count == 31)
        #expect(series.last?.cents == ledger.netWorth)
        // Cards are paid in full, so they never hold a credit.
        let cards = Set(ledger.accounts.filter(\.isLiability).map(\.id))
        #expect(try db.balanceHistory().allSatisfy { !cards.contains($0.accountID) || $0.cents <= 0 })
    }

    @Test func netWorthWalksBackBeforeFirstSnapshot() {
        let today = day("2026-11-19")
        let ledger = Ledger(accounts: [sampleAccount("a1", "depository", 100000)],
                            txns: [sampleTxn("t1", "a1", "2026-11-18", "Coffee", -2000),
                                   sampleTxn("t2", "a1", "2026-11-17", "Paycheck", 50000)],
                            categories: [])
        let history = [BalancePoint(accountID: "a1", day: today, cents: 100000)]
        let series = ledger.netWorthSeries(history: history, from: today - 30, today: today)
        #expect(series.map(\.cents) == [52000, 102000, 100000, 100000])
        #expect(series.first?.day == day("2026-11-16"))
    }
}

@Suite struct TimestampTests {
    @Test func readsDesktopTimestamps() {
        #expect(parseTimestamp("2026-11-10T12:00:00Z") != nil)
        #expect(parseTimestamp("2026-11-10T12:00:00+00:00") != nil)
        // chrono's to_rfc3339 adds nanoseconds.
        #expect(parseTimestamp("2026-11-10T12:00:00.123456789+00:00") != nil)
        #expect(parseTimestamp(timestamp()) != nil)
        #expect(parseTimestamp("nope") == nil)
    }
}

/// One bank with one account, as the Bridge sends it.
private func accountSet(_ transactions: String, errors: String = "") throws -> AccountSet {
    let json = """
        {"errors": [\(errors)], "accounts": [{"id": "A", "name": "Card",
          "org": {"name": "Bank", "domain": "bank.example"}, "currency": "USD", "balance": "-10.00",
          "transactions": [\(transactions)]}]}
        """
    return try JSONDecoder().decode(AccountSet.self, from: Data(json.utf8))
}

private var utc: Calendar {
    var c = Calendar(identifier: .gregorian)
    c.timeZone = TimeZone(identifier: "UTC")!
    return c
}

/// Noon UTC on a day, as a Bridge timestamp.
private func noon(_ s: String) -> Int64 { Int64(day(s).ordinal) * 86400 + 43200 }

/// Fixes ported from desktop 0.3.0.
@Suite struct DesktopParityTests {
    @Test func moneyEdges() {
        #expect(formatMoneyShort(-49) == "$0")
        #expect(parseMoney("999999999999999999") == nil)
        #expect(Sync.guessKind(name: "Everyday Checking", institution: "Wells Fargo", balance: -100) == "depository")
    }

    @Test func tradesStarredWordsAndCarRental() throws {
        let db = try Database.inMemory()
        let c = try Categorizer(db: db)
        let id = { (n: String) in try db.categoryID(n)! }
        let category = { (name: String, amount: Cents) in
            c.categorize(sampleTxn("t", "a1", "2026-11-01", name, amount)).0
        }
        #expect(try category("YOU SOLD STARBUCKS CORP", 5000) == id("Transfers"))
        #expect(try category("UBER *EATS", -2500) == id("Dining"))
        #expect(try category("ENTERPRISE RENT-A-CAR", -9000) == id("Travel"))
        // Learned rules still see the name without the starred word.
        #expect(normalizeMerchant("UBER *EATS") == "UBER")
    }

    @Test func ruleWithNumbersMatchesTheRawText() throws {
        let db = try Database.inMemory()
        try db.addRule(Rule(pattern: "Check 1042", categoryID: try db.categoryID("Home")!))
        let c = try Categorizer(db: db)
        #expect(c.categorize(sampleTxn("a", "a1", "2026-11-01", "CHECK  1042", -5000)).1 == .rule)
        #expect(c.categorize(sampleTxn("b", "a1", "2026-11-01", "CHECK 1043", -5000)).1 != .rule)
    }

    @Test func loanPayoutPairsButCardPurchaseDoesNot() throws {
        let db = try Database.inMemory()
        try db.upsertAccount(sampleAccount("chk", "depository", 100000))
        try db.upsertAccount(sampleAccount("loan", "loan", -500000))
        try db.upsertAccount(sampleAccount("card", "credit", -2500))
        let rows: [(String, String, String, String, Cents)] = [
            ("payout", "loan", "2026-11-03", "FUNDING", -500000),
            ("funded", "chk", "2026-11-04", "DEPOSIT", 500000),
            ("buy", "card", "2026-11-03", "HARDWARE STORE", -2500),
            ("gift", "chk", "2026-11-03", "MOBILE DEPOSIT", 2500),
        ]
        for (id, acc, date, name, amt) in rows { try db.upsertTxn(sampleTxn(id, acc, date, name, amt)) }
        #expect(try Transfers.detect(db) == 2)
        #expect(try db.txn("payout")!.isTransfer && db.txn("funded")!.isTransfer)
        #expect(try !db.txn("buy")!.isTransfer && !db.txn("gift")!.isTransfer)
    }

    @Test func namedHoldPostingWeeksLaterKeepsItsCategory() throws {
        let db = try Database.inMemory()
        let hold = """
            {"id": "P1", "posted": 0, "transacted_at": \(noon("2026-11-01")), "amount": "-15.99",
             "description": "NETFLIX.COM", "pending": true}
            """
        try Sync.apply(db, try accountSet(hold), windowStart: day("2026-10-01"), today: day("2026-11-02"),
                       calendar: utc)
        let travel = try db.categoryID("Travel")
        try db.setTxnCategory("sfin:A:P1", travel, source: .user)

        let posted = """
            {"id": "T2", "posted": \(noon("2026-11-20")), "amount": "-15.99", "description": "NETFLIX.COM"}
            """
        try Sync.apply(db, try accountSet(posted), windowStart: day("2026-10-10"), today: day("2026-11-21"),
                       calendar: utc)
        #expect(try db.txn("sfin:A:P1") == nil)
        let t = try db.txn("sfin:A:T2")!
        #expect(t.categoryID == travel && t.categorySource == .user)
    }

    @Test func failedBankKeepsItsLastSync() throws {
        let db = try Database.inMemory()
        try Sync.apply(db, try accountSet(""), windowStart: day("2026-10-01"), today: day("2026-11-02"),
                       calendar: utc)
        #expect(try db.items()[0].lastSync != nil)
        try db.run("UPDATE items SET last_sync = '2026-11-01T00:00:00Z'")
        try Sync.apply(db, try accountSet("", errors: #""Bank: connection needs attention""#),
                       windowStart: day("2026-10-01"), today: day("2026-11-03"), calendar: utc)
        let item = try db.items()[0]
        #expect(item.status == "error" && item.lastSync == "2026-11-01T00:00:00Z")
    }

    @Test func removedBankDoesNotHoldTheWindowOpen() throws {
        let db = try Database.inMemory()
        try db.upsertItem(id: "a", institutionID: nil, name: "Here")
        try db.upsertItem(id: "b", institutionID: nil, name: "Gone")
        try db.run("UPDATE items SET last_sync = '2026-12-01T12:00:00Z' WHERE item_id = 'a'")
        try db.run("UPDATE items SET last_sync = '2026-11-01T12:00:00Z' WHERE item_id = 'b'")
        let today = day("2026-12-02")
        #expect(try Sync.windowStart(db, today: today, calendar: utc) == day("2026-11-24"))
        try db.run("UPDATE items SET status = 'error' WHERE item_id = 'b'")
        #expect(try Sync.windowStart(db, today: today, calendar: utc) == day("2026-10-25"))
    }

    /// The Bridge warns when a request covers more than 45 days, counted to the moment it
    /// arrives, which can be any time on `today`.
    @Test func firstRequestStaysInsideFortyFiveDays() throws {
        let db = try Database.inMemory()
        let today = day("2026-12-22")
        let start = try Sync.windowStart(db, today: today, calendar: utc)
        let endOfToday = (today + 1).date(calendar: utc)
        #expect(endOfToday.timeIntervalSince(start.date(calendar: utc)) <= 45 * 86400)
    }

    @Test func firstSyncRemovesFileCopiesOfSyncedRows() throws {
        let db = try Database.inMemory()
        let groceries = try db.categoryID("Groceries")
        var copy = Txn(id: "csv1", accountID: "sfin:A", date: day("2026-11-05"), name: "TRADER JOES",
                       amountCents: -1200, source: "csv")
        copy.categoryID = groceries
        copy.categorySource = .user
        try db.upsertTxn(copy)
        var other = copy
        other.id = "csv2"
        other.name = "PARKING GARAGE"
        try db.upsertTxn(other)

        let posted = """
            {"id": "T1", "posted": \(noon("2026-11-05")), "amount": "-12.00", "description": "TRADER JOE S #552"}
            """
        try Sync.apply(db, try accountSet(posted), windowStart: day("2026-10-10"), today: day("2026-11-06"),
                       calendar: utc)
        #expect(try db.txn("csv1") == nil)
        #expect(try db.txn("csv2") != nil)
        let t = try db.txn("sfin:A:T1")!
        #expect(t.categoryID == groceries && t.categorySource == .user)
        #expect(try db.meta(Sync.importCleanupKey) == "1")
    }

    @Test func transferPutInACategoryCountsAsSpending() throws {
        let db = try Database.inMemory()
        try db.upsertAccount(sampleAccount("a1", "depository", 1000))
        let groceries = try db.categoryID("Groceries")
        for (id, source) in [("t1", CategorySource.rule), ("t2", CategorySource.default)] {
            var t = sampleTxn(id, "a1", "2026-11-05", "X", -1000)
            t.categoryID = groceries
            t.categorySource = source
            t.isTransfer = true
            try db.upsertTxn(t)
        }
        var refund = sampleTxn("t3", "a1", "2026-11-05", "X", 1500)
        refund.categoryID = try db.categoryID("Shopping")
        try db.upsertTxn(refund)
        let ledger = Ledger(accounts: try db.accounts(), txns: try db.allTxns(), categories: try db.categories())
        let spend = ledger.spendingByCategory(from: day("2026-11-01"), to: day("2026-11-30"))
        #expect(spend.map(\.spentCents) == [1000])
        // A category with more refunds than purchases still lowers the total.
        #expect(ledger.cashflow(from: day("2026-11-01"), to: day("2026-11-30")).spending == -500)
    }
}
