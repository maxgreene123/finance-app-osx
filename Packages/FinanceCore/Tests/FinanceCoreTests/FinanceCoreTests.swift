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

    @Test func normalizesLikeTheDesktopApp() {
        // An accent sent as its own character leaves the letter under it.
        #expect(normalizeMerchant("CAFE\u{301} NERO") == "CAFE NERO")
        #expect(normalizeMerchant("CAF\u{C9} NERO") == "CAF NERO")
        #expect(normalizeMerchant("KROGER CARD 1234\n") == "KROGER CARD")
    }

    @Test func amountLimitsOfARuleAreTakenAsWritten() throws {
        let db = try Database.inMemory()
        let home = try db.categoryID("Home")!
        func source(min: Cents? = nil, max: Cents? = nil) -> CategorySource {
            let rule = Rule(pattern: "QWERTY", minCents: min, maxCents: max, categoryID: home)
            return Categorizer(rules: [rule], categories: [])
                .categorize(sampleTxn("t", "a1", "2026-11-01", "QWERTY", -300)).1
        }
        #expect(source(min: 300, max: 300) == .rule)
        #expect(source(min: 301) == .none && source(max: 299) == .none)
        #expect(source(min: -500) == .rule && source(max: -500) == .none)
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

    /// Equally good pairs go to the oldest row, then to the one stored first.
    @Test func equallyGoodPairsPickTheSameRowsAsTheDesktopApp() throws {
        let db = try Database.inMemory()
        try db.upsertAccount(sampleAccount("chk", "depository", 100000))
        try db.upsertAccount(sampleAccount("amex", "credit", -50000))
        try db.upsertAccount(sampleAccount("sav", "depository", 100000))
        let rows: [(String, String, String, String, Cents)] = [
            ("after", "amex", "2026-11-07", "THANK YOU", 5000),
            ("out", "chk", "2026-11-05", "AMEX EPAYMENT", -5000),
            ("before", "amex", "2026-11-03", "THANK YOU", 5000),
            ("z", "sav", "2026-11-20", "TRANSFER", 700),
            ("a", "amex", "2026-11-20", "TRANSFER", 700),
            ("move", "chk", "2026-11-20", "TRANSFER", -700),
        ]
        for (id, acc, date, name, amt) in rows { try db.upsertTxn(sampleTxn(id, acc, date, name, amt)) }
        try Transfers.detect(db)
        #expect(try Set(db.allTxns().filter(\.isTransfer).map(\.id)) == ["out", "before", "move", "z"])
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

    @Test func accountNicknamesDoNotMakeACheckingAccountACard() {
        for (name, bank) in [("Chase Sapphire Checking", "Chase"), ("PLATINUM SAVINGS", "Wells Fargo"),
                             ("Auto-Save Savings", "Bank")] {
            #expect(Sync.guessKind(name: name, institution: bank, balance: 100) == "depository", "\(name)")
        }
        #expect(Sync.guessKind(name: "Sapphire Preferred", institution: "Chase", balance: 0) == "credit")
        #expect(Sync.guessKind(name: "Savings Secured Card", institution: "Bank", balance: 0) == "credit")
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

    @Test func accessURLCredentialsAreDecodedOnce() throws {
        let b = try Bridge(accessURL: "https://me%40home:a%2Fb+c==@example.com/x")
        #expect(b.user == "me@home" && b.pass == "a/b+c==")
        #expect(try Bridge(accessURL: "https://u:100%25x@example.com/x").pass == "100%x")
        #expect(try Bridge(accessURL: "https://u:100%2541@example.com/x").pass == "100%41")
    }

    @Test func nullFieldsReadAsMissing() throws {
        let set = try JSONDecoder().decode(AccountSet.self, from: Data("""
            {"errors": null, "accounts": [
              {"id": "A", "name": "Checking", "org": null, "balance": "1.00", "transactions": null},
              {"id": "B", "name": "Card", "balance": null, "transactions": [
                {"id": "T", "posted": null, "amount": "-1.00", "description": null, "pending": null}]}]}
            """.utf8))
        #expect(set.messages.isEmpty && set.accounts[0].transactions?.count == nil)
        #expect(set.accounts[1].balance.cents == nil)
        let t = try #require(set.accounts[1].transactions?.first)
        #expect(t.posted == 0 && t.description.isEmpty && !t.pending)
    }

    /// The bank an error is about is found by its name, so none of the text may be lost.
    @Test func errorsInOtherFormsKeepTheirText() throws {
        let set = try JSONDecoder().decode(AccountSet.self, from: Data(#"""
            {"errlist": [{"code": 403, "msg": "Bank A failed"}, {"message": "Bank B failed"},
                         {"org": "Bank C", "code": "con.auth", "tries": [1, true, null]},
                         {"msg": null, "message": "a/b"}],
             "errors": ["Bank A failed", 7], "accounts": []}
            """#.utf8))
        #expect(set.messages == ["Bank A failed", "Bank B failed",
                                 #"{"code":"con.auth","org":"Bank C","tries":[1,true,null]}"#,
                                 #"{"message":"a/b","msg":null}"#, "7"])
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

    @Test func holdPostingUnderItsOwnIDReplacesTheImportedCopy() throws {
        let db = try Database.inMemory()
        try Sync.apply(db, try accountSet(""), windowStart: day("2026-11-01"), today: day("2026-11-14"),
                       calendar: utc)
        let dining = try db.categoryID("Dining")
        try db.upsertTxn(Txn(id: "copy", accountID: "sfin:A", date: day("2026-11-15"), name: "TRADER JOES",
                             amountCents: -5421, categoryID: dining, categorySource: .user, source: "csv"))
        for (date, pending) in [("2026-11-15", true), ("2026-11-16", false)] {
            let row = """
                {"id": "T", "posted": \(noon(date)), "amount": "-54.21", "description": "TRADER JOES",
                 "pending": \(pending)}
                """
            try Sync.apply(db, try accountSet(row), windowStart: day("2026-11-01"), today: day(date), calendar: utc)
        }
        #expect(try db.allTxns().map(\.id) == ["sfin:A:T"])
        let t = try db.txn("sfin:A:T")!
        #expect(t.categoryID == dining && t.categorySource == .user)
    }

    @Test func holdWithAnImportedCopyOfItsPostedRowPassesOnTheCategory() throws {
        let db = try Database.inMemory()
        let hold = """
            {"id": "P", "posted": \(noon("2026-11-10")), "amount": "-80.00", "description": "HOTEL", "pending": true}
            """
        try Sync.apply(db, try accountSet(hold), windowStart: day("2026-11-01"), today: day("2026-11-10"),
                       calendar: utc)
        let travel = try db.categoryID("Travel")
        try db.setTxnCategory("sfin:A:P", travel, source: .user)
        // Dated too far from the hold for the desktop app to skip it when importing.
        try db.upsertTxn(Txn(id: "copy", accountID: "sfin:A", date: day("2026-11-14"), name: "HOTEL",
                             amountCents: -8000, source: "csv"))
        let posted = """
            {"id": "T", "posted": \(noon("2026-11-14")), "amount": "-80.00", "description": "HOTEL"}
            """
        try Sync.apply(db, try accountSet(posted), windowStart: day("2026-11-01"), today: day("2026-11-14"),
                       calendar: utc)
        #expect(try db.allTxns().map(\.id) == ["sfin:A:T"])
        let t = try db.txn("sfin:A:T")!
        #expect(t.categoryID == travel && t.categorySource == .user)
    }

    @Test func errorOfABankWithoutAccountsFollowsTheBridge() throws {
        let db = try Database.inMemory()
        func sync(errors: String = "") throws -> Item {
            try Sync.apply(db, try accountSet("", errors: errors), windowStart: day("2026-11-01"),
                           today: day("2026-11-17"), calendar: utc)
            return try db.items().first { $0.id == "gone" }!
        }
        try db.upsertItem(id: "gone", institutionID: nil, name: "Gone Credit Union")
        try db.run("UPDATE items SET last_sync = '2026-11-10T12:00:00Z', status = 'relink', error = 'revoked'")

        // An error that names no bank can be about this one.
        #expect(try sync(errors: #""Something went wrong""#).status == "relink")
        let named = try sync(errors: #""Connection to Gone Credit Union may need attention""#)
        #expect(named.status == "error" && named.error == "Connection to Gone Credit Union may need attention")

        // Removed on the Bridge: no accounts, and no error about it.
        let removed = try sync()
        #expect(removed.status == "ok" && removed.error == nil)
        #expect(removed.lastSync == "2026-11-10T12:00:00Z")
        try db.run("UPDATE items SET last_sync = '2026-11-16T12:00:00Z' WHERE item_id != 'gone'")
        #expect(try Sync.windowStart(db, today: day("2026-11-17"), calendar: utc) == day("2026-11-09"))
    }

    @Test func holdWithoutADateKeepsTheDayItWasFirstSeen() throws {
        let db = try Database.inMemory()
        let hold = #"{"id": "P", "posted": 0, "amount": "-5.00", "description": "CAFE", "pending": true}"#
        for today in ["2026-11-15", "2026-11-17"] {
            try Sync.apply(db, try accountSet(hold), windowStart: day("2026-11-01"), today: day(today), calendar: utc)
            #expect(try db.txn("sfin:A:P")?.date == day("2026-11-15"))
        }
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

private func november(_ d: Int) -> Day { Day(year: 2026, month: 11, day: d)! }

/// A transaction as the Bridge sends it, dated in November 2026.
private func bankRow(_ id: String, _ d: Int, _ amount: String, _ name: String, held: Bool = false) -> String {
    """
    {"id": "\(id)", "posted": \(noon(november(d).iso)), "amount": "\(amount)", "description": "\(name)",
     "pending": \(held)}
    """
}

/// One sync of account `sfin:A` on a day in November 2026.
private func sync(_ db: Database, on d: Int, _ rows: [String], errors: String = "") throws {
    try Sync.apply(db, try accountSet(rows.joined(separator: ","), errors: errors), windowStart: november(1),
                   today: november(d), calendar: utc)
}

/// Holds that post with another amount, and what must not be taken for one.
@Suite struct ChangedHoldTests {
    private func ids(_ db: Database) throws -> [String] { try db.allTxns().map(\.id).sorted() }

    /// A database with the hold `sfin:A:P`, put in Dining by hand.
    private func editedHold(_ amount: String, _ name: String, others: [String] = []) throws -> Database {
        let db = try Database.inMemory()
        try sync(db, on: 10, others + [bankRow("P", 10, amount, name, held: true)])
        try db.setTxnCategory("sfin:A:P", try db.categoryID("Dining"), source: .user)
        return db
    }

    @Test func holdPostingWithAnotherAmountPassesOnItsEdits() throws {
        for (name, held, posted) in [
            ("TST* JOES PIZZA", "-50.00", "-60.00"),
            // Paid abroad: the exchange rate moved.
            ("BISTRO PARIS", "-54.21", "-53.90"),
            // What a gas pump holds before it knows the price.
            ("SHELL OIL 57444", "-175.00", "-45.12"),
            ("SHELL OIL 57444", "-1.00", "-45.12"),
        ] {
            let db = try editedHold(held, name)
            try db.setTxnNotes("sfin:A:P", "team lunch")
            try sync(db, on: 12, [bankRow("T", 12, posted, name)])
            #expect(try ids(db) == ["sfin:A:T"], "\(name) \(held)")
            let t = try #require(try db.txn("sfin:A:T"))
            #expect(try t.categoryID == db.categoryID("Dining") && t.categorySource == .user)
            #expect(t.notes == "team lunch" && t.amountCents == parseMoney(posted))
        }
    }

    @Test func holdIsNotMergedWithAnotherVisit() throws {
        typealias Rows = [(name: String, day: Int, amount: String)]
        let cafe = "CAFE"
        // Other holds of the same sync, those still held in the next one, and what posted by then.
        let cases: [(String, others: Rows, still: Rows, posted: Rows)] = [
            ("two posted rows fit", [], [], [(cafe, 11, "-60.00"), (cafe, 11, "-58.00")]),
            ("the other hold fits too", [(cafe, 10, "-48.00")], [], [(cafe, 11, "-57.60")]),
            ("the other hold is still held", [(cafe, 10, "-48.00")], [(cafe, 10, "-48.00")],
             [(cafe, 11, "-57.60")]),
            ("the other hold has the amount", [(cafe, 10, "-60.00")], [], [(cafe, 11, "-60.00")]),
            ("too much for a tip", [], [], [(cafe, 11, "-70.00")]),
            ("much less", [], [], [(cafe, 11, "-20.00")]),
            ("another shop", [], [], [("BAR", 11, "-60.00")]),
            ("posted before the hold", [], [], [(cafe, 7, "-60.00")]),
            ("too long after", [], [], [(cafe, 18, "-60.00")]),
            ("a refund", [], [], [(cafe, 11, "60.00")]),
        ]
        #expect(cases.count == 10)
        func rows(_ rows: Rows, _ id: String, held: Bool) -> [String] {
            rows.enumerated().map { bankRow("\(id)\($0)", $1.day, $1.amount, $1.name, held: held) }
        }
        for (name, others, still, posted) in cases {
            let db = try editedHold("-50.00", cafe, others: rows(others, "H", held: true))
            try sync(db, on: 11, rows(still, "H", held: true) + rows(posted, "T", held: false))
            #expect(try ids(db).contains("sfin:A:P"), "\(name)")
            for t in try db.allTxns() {
                #expect((t.categorySource == .user) == (t.id == "sfin:A:P"), "\(name)")
            }
        }
    }

    @Test func onlyAGasPumpsHoldPostsWithAnyAmount() throws {
        for (name, held) in [("VENMO PAYMENT", "-100.00"), ("SHELL OIL", "-5.40")] {
            let db = try editedHold(held, name)
            try sync(db, on: 11, [bankRow("T", 11, "-20.00", name)])
            #expect(try ids(db) == ["sfin:A:P", "sfin:A:T"], "\(name)")
        }
    }

    /// Money in has no tips, and an amount near the limit of what fits in a number must not
    /// stop the sync.
    @Test func holdsOfAnySizeAndSignAreCompared() throws {
        for held in ["50.00", "-90000000000000000.00", "90000000000000000.00"] {
            let db = try editedHold(held, "CAFE")
            try sync(db, on: 11, [bankRow("T", 11, "-60.00", "CAFE"), bankRow("U", 11, "60.00", "CAFE")])
            #expect(try ids(db) == ["sfin:A:P", "sfin:A:T", "sfin:A:U"], "\(held)")
        }
    }

    @Test func errorNamingNoBankKeepsEditedHolds() throws {
        let db = try editedHold("-50.00", "CAFE")
        // The hold can be missing because of the error, and the new row be another visit.
        let posted = [bankRow("T", 12, "-60.00", "CAFE")]
        try sync(db, on: 20, posted, errors: #""Something went wrong""#)
        #expect(try ids(db) == ["sfin:A:P", "sfin:A:T"])
        try sync(db, on: 20, posted)
        #expect(try ids(db) == ["sfin:A:T"])
        #expect(try db.txn("sfin:A:T")?.categorySource != .user)
    }

    @Test func bankWithAnEmptyNameIsNotBlamedForEveryError() throws {
        let db = try Database.inMemory()
        // Stored by an older version.
        try db.upsertItem(id: "old", institutionID: nil, name: "")
        try db.upsertItem(id: "older", institutionID: nil, name: " ")
        let set = try JSONDecoder().decode(AccountSet.self, from: Data("""
            {"errors": ["Connection to Other Bank may need attention"], "accounts": [
              {"id": "A", "name": "Checking", "org": {"name": " ", "domain": "bank.example"}, "balance": "1.00"}]}
            """.utf8))
        try Sync.apply(db, set, windowStart: november(1), today: november(10), calendar: utc)
        let items = try db.items()
        #expect(items.count == 3 && items.allSatisfy { $0.status == "ok" })
        #expect(items.contains { $0.institutionName == "bank.example" })
        // The error names none of them, so nothing counts as synced.
        #expect(items.allSatisfy { $0.lastSync == nil })
    }

    @Test func blankBankNamesFallBackToTheDomain() {
        #expect(SOrg(name: "Chase", domain: "chase.com").displayName == "Chase")
        #expect(SOrg(name: "", domain: "chase.com").displayName == "chase.com")
        #expect(SOrg(name: " ", domain: "").displayName == "Bank")
        #expect(SOrg().displayName == "Bank")
    }
}

/// Fixes from the review of the desktop app's sync, with its tests.
@Suite struct ReviewedSyncTests {
    private func ids(_ db: Database) throws -> [String] { try db.allTxns().map(\.id).sorted() }
    private func total(_ db: Database) throws -> Cents { try db.allTxns().map(\.amountCents).reduce(0, +) }

    /// A row imported from a file by the desktop app.
    private func fileCopy(_ db: Database, _ id: String, _ d: Int, _ name: String, _ amount: Cents) throws {
        try db.upsertTxn(Txn(id: id, accountID: "sfin:A", date: november(d), name: name, amountCents: amount,
                             source: "csv"))
    }

    private func choose(_ db: Database, _ id: String) throws {
        try db.setTxnCategory(id, try db.categoryID("Dining"), source: .user)
    }

    /// The import skips one row per hold it finds, so a second one is another purchase.
    @Test func postingHoldKeepsASecondPurchaseTheImportAdded() throws {
        for day in [14, 15, 16] {
            let db = try Database.inMemory()
            try sync(db, on: 15, [bankRow("H", 15, "-4.50", "BLUE BOTTLE", held: true)])
            try fileCopy(db, "csv1", day, "BLUE BOTTLE", -450)
            try sync(db, on: 16, [bankRow("H", 16, "-4.50", "BLUE BOTTLE")])
            #expect(try total(db) == -900, "second purchase on the \(day)th")
        }
    }

    @Test func postingHoldKeepsTheSamePurchaseOfAnotherDay() throws {
        // The copy's day; the hold is from the 15th and posts on the 16th.
        for (day, left) in [(13, -580), (14, -580), (15, -290), (16, -290), (17, -580)] {
            let db = try Database.inMemory()
            try sync(db, on: 14, [])
            try fileCopy(db, "csv1", day, "MTA FARE", -290)
            try sync(db, on: 15, [bankRow("H", 15, "-2.90", "MTA FARE", held: true)])
            try sync(db, on: 16, [bankRow("H", 16, "-2.90", "MTA FARE")])
            #expect(try total(db) == Cents(left), "copy of the \(day)th")
        }
    }

    @Test func undatedHoldListedForLongPassesOnItsCategory() throws {
        func listedUntilThe11th(_ name: String) throws -> Database {
            let db = try Database.inMemory()
            for d in [1, 6, 11] {
                try sync(db, on: d, [#"{"id": "P", "posted": 0, "amount": "-80.00", "description": "\#(name)", "pending": true}"#])
                try choose(db, "sfin:A:P")
            }
            return db
        }
        // Under another name, on the day it was made or the day after it was last listed.
        for d in [1, 12] {
            let db = try listedUntilThe11th("HTL AUTH 991")
            try sync(db, on: 12, [bankRow("T", d, "-80.00", "MARRIOTT")])
            #expect(try ids(db) == ["sfin:A:T"])
            #expect(try db.txn("sfin:A:T")?.categorySource == .user)
        }
        // With a day between the hold going and its row arriving.
        var db = try listedUntilThe11th("MARRIOTT")
        try sync(db, on: 12, [])
        try sync(db, on: 13, [bankRow("T", 13, "-80.00", "MARRIOTT")])
        #expect(try db.txn("sfin:A:T")?.categorySource == .user)
        // Never posted: it goes a week after it was last listed.
        db = try listedUntilThe11th("MARRIOTT")
        try sync(db, on: 18, [])
        #expect(try ids(db) == ["sfin:A:P"])
        // The desktop app reads the same value.
        #expect(try db.meta(Sync.holdsListedKey) == #"{"sfin:A:P":"2026-11-11"}"#)
        try sync(db, on: 19, [])
        #expect(try ids(db).isEmpty)
        #expect(try db.meta(Sync.holdsListedKey) == "{}")
    }

    @Test func datedHoldListedForLongWaitsForItsPostedRow() throws {
        let db = try Database.inMemory()
        for d in [5, 10, 16] { try sync(db, on: d, [bankRow("P", 5, "-300.00", "HOTEL", held: true)]) }
        try choose(db, "sfin:A:P")
        // Gone a day before its row comes.
        try sync(db, on: 17, [])
        try sync(db, on: 18, [bankRow("T", 18, "-300.00", "HOTEL")])
        #expect(try ids(db) == ["sfin:A:T"])
        let kept = try #require(try db.txn("sfin:A:T"))
        #expect(try kept.categoryID == db.categoryID("Dining") && kept.categorySource == .user)
    }

    @Test func noteOfTheCopyDoesNotCostTheHoldsCategory() throws {
        let (held, row) = (bankRow("P", 10, "-80.00", "HOTEL", held: true), bankRow("T", 14, "-80.00", "HOTEL"))
        var db = try Database.inMemory()
        try sync(db, on: 9, [])
        try sync(db, on: 10, [held])
        try choose(db, "sfin:A:P")
        try fileCopy(db, "copy", 14, "HOTEL", -8000)
        try db.setTxnNotes("copy", "split")
        try sync(db, on: 14, [row])
        #expect(try ids(db) == ["sfin:A:T"])
        let kept = try #require(try db.txn("sfin:A:T"))
        #expect(try kept.categoryID == db.categoryID("Dining") && kept.categorySource == .user)
        #expect(kept.notes == "split")

        // With a category on both, the hold keeps its own until its row comes.
        db = try Database.inMemory()
        try sync(db, on: 10, [held])
        try fileCopy(db, "copy", 14, "HOTEL", -8000)
        for id in ["sfin:A:P", "copy"] { try choose(db, id) }
        try sync(db, on: 14, [row])
        #expect(try ids(db) == ["sfin:A:P", "sfin:A:T"])
    }

    /// As when a tip is added: the same check for a changed amount.
    @Test func copyAndHoldOfAChangedAmountKeepTheirCategories() throws {
        for (note, left) in [(true, ["sfin:A:T"]), (false, ["sfin:A:P", "sfin:A:T"])] {
            let db = try Database.inMemory()
            try sync(db, on: 10, [bankRow("P", 10, "-50.00", "BISTRO", held: true)])
            try choose(db, "sfin:A:P")
            try fileCopy(db, "copy", 12, "BISTRO", -6000)
            if note { try db.setTxnNotes("copy", "split") } else { try choose(db, "copy") }
            try sync(db, on: 12, [bankRow("T", 12, "-60.00", "BISTRO")])
            #expect(try ids(db) == left)
            #expect(try db.txn("sfin:A:T")?.categorySource == .user)
        }
    }

    /// The import skips a row like a hold only when it is within two days of it.
    @Test func statementImportedWhileAnUndatedHoldWasListedIsNotKeptTwice() throws {
        let db = try Database.inMemory()
        for d in 10...14 {
            try sync(db, on: d, [#"{"id": "H", "posted": 0, "amount": "-33.74", "description": "KROGER", "pending": true}"#])
        }
        try fileCopy(db, "csv1", 14, "KROGER", -3374)
        try sync(db, on: 15, [bankRow("H", 14, "-33.74", "KROGER")])
        #expect(try ids(db) == ["sfin:A:H"])
    }

    @Test func statementWithThePostedDayOrAmountOfAHoldIsNotKeptTwice() throws {
        // Amount and name of the hold of the 10th, then day, amount and name it posts with.
        for (held, auth, day, amount, name, cents) in [
            ("-33.74", "KROGER", 13, "-33.74", "KROGER", -3374),
            ("-40.00", "LUIGIS", 11, "-48.00", "LUIGIS", -4800),
            ("-33.74", "POS AUTH 0099", 11, "-33.74", "KROGER", -3374),
        ] {
            let db = try Database.inMemory()
            try sync(db, on: 10, [bankRow("H", 10, held, auth, held: true)])
            try fileCopy(db, "csv1", day, name, Cents(cents))
            try sync(db, on: day, [bankRow("H", day, amount, name)])
            #expect(try ids(db) == ["sfin:A:H"], "\(auth) \(held), then \(name) \(amount)")
        }
    }

    @Test func listThatIsMissingDoesNotCloseTheWindow() throws {
        func account(_ id: String, _ list: String) -> String {
            #"{"id": "\#(id)", "name": "Card", "org": {"name": "Bank", "domain": "bank.example"}, "balance": "-10.00", "transactions": \#(list)}"#
        }
        let db = try Database.inMemory()
        func sync20(_ accounts: String...) throws -> Day {
            let set = try JSONDecoder().decode(
                AccountSet.self, from: Data(#"{"accounts": [\#(accounts.joined(separator: ", "))]}"#.utf8))
            try Sync.apply(db, set, windowStart: november(1), today: november(20), calendar: utc)
            return try Sync.windowStart(db, today: november(20), calendar: utc)
        }
        try sync(db, on: 1, [])
        try db.run("UPDATE items SET last_sync = '2026-11-01T12:00:00Z'")
        // Days 1 to 20 were never sent.
        #expect(try sync20(account("A", "null")) <= november(1))
        // Nor does another account of the bank close it, in either order.
        #expect(try sync20(account("A", "null"), account("B", "[]")) <= november(1))
        #expect(try sync20(account("B", "[]"), account("A", "null")) <= november(1))
        #expect(try sync20(account("A", "[]"), account("B", "[]")) > november(1))
    }

    @Test func choiceOnAnUndatedHoldGoesToTheRowThatReplacedIt() throws {
        let db = try Database.inMemory()
        let undated = #"{"id": "H", "posted": 0, "amount": "-4.50", "description": "BLUE BOTTLE", "pending": true}"#
        let other = bankRow("T0", 18, "-4.50", "BLUE BOTTLE")
        try sync(db, on: 17, [undated])
        try choose(db, "sfin:A:H")
        for d in 18...20 { try sync(db, on: d, [undated, other]) }
        try sync(db, on: 21, [other, bankRow("T", 21, "-4.50", "BLUE BOTTLE")])
        let kept = try #require(try db.txn("sfin:A:T"))
        #expect(try kept.categoryID == db.categoryID("Dining") && kept.categorySource == .user)
        #expect(try db.txn("sfin:A:T0")?.categorySource != .user)
    }

    @Test func rowWithAFileCopyDoesNotTakeAnotherShopsCategory() throws {
        let db = try Database.inMemory()
        try sync(db, on: 10, [bankRow("P", 10, "-40.00", "SHELL OIL", held: true)])
        try choose(db, "sfin:A:P")
        try fileCopy(db, "copy", 14, "KROGER", -4000)
        try sync(db, on: 14, [bankRow("T", 14, "-40.00", "KROGER")])
        #expect(try ids(db) == ["sfin:A:P", "sfin:A:T"])
        #expect(try db.txn("sfin:A:T")?.categorySource != .user)
    }

    @Test func categoryOfTheCopyAndNoteOfTheHoldAreBothKept() throws {
        let db = try Database.inMemory()
        try sync(db, on: 14, [])
        try fileCopy(db, "copy", 15, "TRADER JOES", -5421)
        try choose(db, "copy")
        try sync(db, on: 15, [bankRow("T", 15, "-54.21", "TRADER JOES", held: true)])
        try db.setTxnNotes("sfin:A:T", "split")
        try sync(db, on: 16, [bankRow("T", 16, "-54.21", "TRADER JOES")])
        #expect(try ids(db) == ["sfin:A:T"])
        let kept = try #require(try db.txn("sfin:A:T"))
        #expect(try kept.categoryID == db.categoryID("Dining") && kept.categorySource == .user)
        #expect(kept.notes == "split")
    }

    @Test func accountWithoutATransactionListKeepsItsHolds() throws {
        let db = try Database.inMemory()
        try sync(db, on: 10, [bankRow("P", 1, "-300.00", "HOTEL", held: true)])
        let unknown = try JSONDecoder().decode(AccountSet.self, from: Data("""
            {"accounts": [{"id": "A", "name": "Card", "org": {"name": "Bank", "domain": "bank.example"},
              "balance": "-10.00", "transactions": null}]}
            """.utf8))
        try Sync.apply(db, unknown, windowStart: november(1), today: november(11), calendar: utc)
        #expect(try ids(db) == ["sfin:A:P"])
        try sync(db, on: 11, [])
        #expect(try ids(db).isEmpty)
    }

    @Test func categoryMovedFromAHoldKeepsTheTimeItWasPicked() throws {
        let db = try Database.inMemory()
        var state = CategorySync.State()
        func share(at time: Double) throws -> [String: CategorySync.Entry] {
            _ = try CategorySync.reconcile(db, state: &state, remote: [], device: "A",
                                           now: Date(timeIntervalSince1970: time))
            return state.entries
        }
        try sync(db, on: 10, [bankRow("P", 10, "-80.00", "HOTEL", held: true)])
        try choose(db, "sfin:A:P")
        #expect(try share(at: 1000)["txn:sfin:A:P"]?.time == 1000)
        try sync(db, on: 12, [bankRow("T", 12, "-80.00", "HOTEL")])
        #expect(try share(at: 2000)["txn:sfin:A:T"]?.time == 1000)
    }
}

/// Fixes from the review of the desktop app's window, for what both apps show.
@Suite struct ReviewedWindowTests {
    /// The number of rows offered is the number the rule changes.
    @Test func learnedPatternIsTheOneTheRuleGoesBy() throws {
        for (picked, other, pattern) in [
            ("BLUE HERON CAFE LA CA", "BLUE HERON CAFE SEATTLE WA", "BLUE HERON CAFE"),
            ("ZORB OIL 5744 MO KS", "ZORB OIL 1111 DENVER CO", "ZORB OIL"),
        ] {
            let db = try Database.inMemory()
            try db.upsertAccount(Account(id: "a", institution: "Bank", name: "Card", kind: "checking", balanceCents: 0))
            for (id, name) in [("picked", picked), ("same", picked), ("other", other)] {
                try db.upsertTxn(Txn(id: id, accountID: "a", date: november(10), name: name, amountCents: -500,
                                     source: "simplefin"))
            }
            let pets = try #require(try db.categoryID("Pets"))
            try db.setTxnCategory("picked", pets, source: .user)
            let learned = learnPattern(try #require(try db.txn("picked")))
            #expect(learned == pattern)
            #expect(try Categorizer.addContainsRule(db, pattern: learned, categoryID: pets) == 2)
        }
    }

    @Test func transferInATransferCategoryDoesNotCount() throws {
        let db = try Database.inMemory()
        let transfers = try #require(try db.categoryID("Transfers"))
        let dining = try #require(try db.categoryID("Dining"))
        func ledger(_ category: Int64?, _ source: CategorySource, matched: Bool, _ cents: Cents) throws -> (Bool, Cashflow) {
            let t = Txn(id: "t", accountID: "a", date: november(10), name: "ZORB", amountCents: cents,
                        categoryID: category, categorySource: source, isTransfer: matched, source: "simplefin")
            let ledger = Ledger(accounts: [Account(id: "a", institution: "Bank", name: "Card", kind: "checking", balanceCents: 0)], txns: [t], categories: try db.categories())
            return (ledger.counts(t), ledger.cashflow(from: november(1), to: november(30)))
        }
        for cents: Cents in [-500, 500] {
            for source in [CategorySource.user, .rule, .default] {
                for matched in [true, false] {
                    let (counts, sum) = try ledger(transfers, source, matched: matched, cents)
                    #expect(!counts && sum == Cashflow())
                }
            }
            for (category, source) in [(dining, CategorySource.user), (dining, .rule)] {
                #expect(try ledger(category, source, matched: true, cents) == (true, Cashflow(spending: -cents)))
            }
            #expect(try ledger(nil, .none, matched: true, cents) == (false, Cashflow()))
            #expect(try ledger(nil, .none, matched: false, cents).0)
        }
    }

    /// The Mac app opens the desktop app's own file.
    @Test func uncategorizedPickedInAnOlderDesktopVersionGoesBackToAutomatic() throws {
        let path = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).db").path
        defer { for end in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: path + end) } }
        do {
            let db = try Database(path: path)
            try db.upsertAccount(Account(id: "a", institution: "Bank", name: "Card", kind: "checking", balanceCents: 0))
            for id in ["cleared", "picked"] {
                try db.upsertTxn(Txn(id: id, accountID: "a", date: november(10), name: "TRADER JOES", amountCents: -500,
                                     source: "simplefin"))
            }
            try db.setTxnCategory("cleared", nil, source: .user)
            try db.setTxnCategory("picked", try db.categoryID("Dining"), source: .user)
        }
        let db = try Database(path: path)
        let cleared = try #require(try db.txn("cleared"))
        #expect(try cleared.categorySource == .default && cleared.categoryID == db.categoryID("Groceries"))
        let picked = try #require(try db.txn("picked"))
        #expect(try picked.categorySource == .user && picked.categoryID == db.categoryID("Dining"))
    }

    @Test func erasedDataIsNotReadableInTheFiles() throws {
        let path = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).db").path
        let files = ["", "-wal", "-shm"].map { path + $0 }
        defer { files.forEach { try? FileManager.default.removeItem(atPath: $0) } }
        func readable() throws -> Bool {
            try files.contains { file in
                guard FileManager.default.fileExists(atPath: file) else { return false }
                return try Data(contentsOf: URL(filePath: file)).range(of: Data("ZORBMART".utf8)) != nil
            }
        }
        func fill(_ db: Database) throws {
            try db.upsertAccount(Account(id: "a", institution: "ZORBMART Bank", name: "Card", kind: "checking", balanceCents: 0))
            for i in 0..<500 {
                try db.upsertTxn(Txn(id: "t\(i)", accountID: "a", date: november(10), name: "ZORBMART \(i)", amountCents: -500,
                                     source: "simplefin"))
            }
        }
        let db = try Database(path: path)
        // On in some builds of SQLite, which then clear deleted rows themselves.
        try db.execute("PRAGMA secure_delete = OFF")
        try fill(db)
        #expect(try readable())
        try db.eraseAll()
        #expect(try !readable())

        // The desktop app can have the file open too.
        let other = try Database(path: path)
        try fill(db)
        #expect(try other.allTxns().count == 500)
        try db.eraseAll()
        #expect(try !readable())

        // While it reads or writes, only the rows go.
        for begin in ["BEGIN; SELECT * FROM transactions", "BEGIN"] {
            try fill(db)
            try other.execute(begin)
            #expect(try other.allTxns().count == 500)
            try db.eraseAll()
            #expect(try db.allTxns().isEmpty)
            try other.execute("COMMIT")
        }
        try fill(db)
        #expect(try db.allTxns().count == 500 && db.categoryID("Dining") != nil)
        try db.eraseAll()
        #expect(try !readable())
    }

    /// One transaction or one deleted category doesn't need all the others looked at.
    @Test func recategorizingAFewLeavesTheOthers() throws {
        let db = try Database.inMemory()
        try db.upsertAccount(Account(id: "a", institution: "Bank", name: "Card", kind: "checking", balanceCents: 0))
        for id in ["one", "two"] {
            try db.upsertTxn(Txn(id: id, accountID: "a", date: november(10), name: "TRADER JOES", amountCents: -500,
                                 source: "simplefin"))
        }
        #expect(try Categorizer.apply(db) { $0.id == "one" } == 1)
        #expect(try db.txn("one")?.categoryID == db.categoryID("Groceries"))
        #expect(try db.txn("two")?.categoryID == nil)
    }

    @Test func changeThatRoundsToNothingIsLeftOut() {
        #expect(changeLabel(from: 500, to: 500) == nil)
        #expect(changeLabel(from: 100000, to: 99951) == nil)
        #expect(changeLabel(from: 100000, to: 100049) == nil)
        #expect(changeLabel(from: -100000, to: -99951) == nil)
        #expect(changeLabel(from: 100000, to: 99950)?.contains("0.1") == true)
        #expect(changeLabel(from: 10000000, to: 9999500) == "-$5")
        #expect(changeLabel(from: 10000000, to: 10000500) == "+$5")
        #expect(changeLabel(from: 100000, to: 103200)?.contains("3.2") == true)
        #expect(changeLabel(from: -100000, to: -96800) == "+$32")
        #expect(changeLabel(from: 0, to: 3200) == "+$32")
    }
}

/// Accounts the bank sent without a name or without a balance.
@Suite struct IncompleteAccountTests {
    private func apply(_ db: Database, on d: Int, _ accounts: String...) throws -> SyncReport {
        let set = try JSONDecoder().decode(
            AccountSet.self, from: Data(#"{"accounts": [\#(accounts.joined(separator: ", "))]}"#.utf8))
        return try Sync.apply(db, set, windowStart: november(1), today: november(d), calendar: utc)
    }

    private func account(_ id: String, _ fields: String, _ rows: String = "") -> String {
        #"{"id": "\#(id)", \#(fields) "org": {"name": "Bank", "domain": "bank.example"}, "transactions": [\#(rows)]}"#
    }

    @Test(arguments: ["", #""name": null,"#, #""name": " ","#])
    func accountWithoutANameKeepsItsOwnAndTheOthersSync(_ noName: String) throws {
        let db = try Database.inMemory()
        _ = try apply(db, on: 9, account("A", #""name": "Gold Card (1234)", "balance": "0.00","#))
        let report = try apply(db, on: 10,
                               account("A", noName + #""balance": "25.00","#, bankRow("T", 10, "-5.00", "KROGER")),
                               account("B", #""name": "Checking", "balance": "7.00","#),
                               account("C", noName + #""balance": "3.00","#))
        #expect(report.errors.isEmpty && report.accounts == 3)
        let kept = try #require(try db.account("sfin:A"))
        // Still a card, though the balance alone reads like a bank account.
        #expect(kept.name == "Gold Card" && kept.mask == "1234" && kept.kind == "credit" && kept.balanceCents == 2500)
        #expect(try db.account("sfin:B")?.balanceCents == 700)
        #expect(try db.account("sfin:C")?.name == "Account")
        #expect(try db.allTxns().map(\.id) == ["sfin:A:T"])
    }

    @Test(arguments: ["", #""balance": null,"#])
    func accountWithoutABalanceKeepsItsOwnAndTheOthersSync(_ noBalance: String) throws {
        let db = try Database.inMemory()
        _ = try apply(db, on: 9, account("A", #""name": "Checking", "balance": "40.00","#))
        let report = try apply(db, on: 10,
                               account("A", #""name": "Checking","# + noBalance, bankRow("T", 10, "-5.00", "KROGER")),
                               account("B", #""name": "Savings", "balance": "7.00","#))
        #expect(report.errors == ["Bank Checking: balance not updated, could not read it"])
        #expect(try db.account("sfin:A")?.balanceCents == 4000 && db.account("sfin:B")?.balanceCents == 700)
        // No balance is written down for a day the bank sent none.
        #expect(try db.balanceHistory().filter { $0.accountID == "sfin:A" }.map(\.day) == [november(9)])
        #expect(try db.allTxns().map(\.id) == ["sfin:A:T"])
    }

    @Test(arguments: [#""posted": 1, "amount": "-1.00""#, #""id": null, "posted": 1, "amount": "-1.00""#,
                      #""id": "X", "posted": 1"#, #""id": "X", "posted": 1, "amount": null"#])
    func transactionWithoutAnIDOrAmountCostsOnlyItself(_ fields: String) throws {
        let db = try Database.inMemory()
        let report = try apply(db, on: 10, account("A", #""name": "Checking", "balance": "40.00","#,
                                                   "{\(fields)}, " + bankRow("T", 10, "-5.00", "KROGER")))
        #expect(report.errors == ["Bank Checking: skipped 1 transactions with unreadable amounts"])
        #expect(try db.allTxns().map(\.id) == ["sfin:A:T"])
    }
}
