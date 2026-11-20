// A year of made-up, deterministic data for trying the app without SimpleFIN.

import Foundation

public enum DemoData {
    public static let source = "demo"

    private struct Generator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return state >> 33
        }
        mutating func chance(_ p: Double) -> Bool { Double(next() % 10_000) / 10_000 < p }
        mutating func cents(_ lo: Cents, _ hi: Cents) -> Cents { lo + Cents(next() % UInt64(hi - lo + 1)) }
        mutating func pick<T>(_ xs: [T]) -> T { xs[Int(next() % UInt64(xs.count))] }
    }

    private static let accounts: [Account] = [
        Account(id: "demo:checking", institution: "Northwind Bank", name: "Everyday Checking", mask: "2213",
                kind: "depository", balanceCents: 5_673_50),
        Account(id: "demo:savings", institution: "Northwind Bank", name: "High-Yield Savings", mask: "8841",
                kind: "depository", balanceCents: 11_550_00),
        Account(id: "demo:rewards", institution: "Harbor Card Services", name: "Everyday Rewards Card", mask: "1009",
                kind: "credit", balanceCents: 0),
        Account(id: "demo:travel", institution: "Harbor Card Services", name: "Travel Card", mask: "4417",
                kind: "credit", balanceCents: 0),
        Account(id: "demo:ira", institution: "Summit Investments", name: "Roth IRA", mask: "1940",
                kind: "investment", balanceCents: 18_402_11),
    ]

    /// Replaces everything in `db` with demo data.
    public static func load(into db: Database, today: Day = .today()) throws {
        try db.eraseAll()
        var g = Generator(state: 0x5EED)
        var txns: [Txn] = []
        var n = 0
        // What each card owes since its last payment.
        var owed: [String: Cents] = ["demo:rewards": 0, "demo:travel": 0]
        func add(_ account: String, _ day: Day, _ name: String, _ cents: Cents, merchant: String? = nil,
                 pending: Bool = false) {
            n += 1
            if !pending, let o = owed[account] { owed[account] = o - cents }
            txns.append(Txn(id: "\(account):D\(n)", accountID: account, date: day, name: name,
                            merchantName: merchant, amountCents: cents, pending: pending, source: source))
        }

        let start = today - 365
        let groceries = [("TRADER JOE S #552", "Trader Joe's"), ("WHOLE FOODS MKT #10234", "Whole Foods Market"),
                         ("KROGER #0412", "Kroger"), ("INSTACART", "Instacart")]
        let dining = [("STARBUCKS STORE 08812", "Starbucks"), ("CHIPOTLE 2291", "Chipotle"),
                      ("DOORDASH*THAI GARDEN", "DoorDash"), ("SQ *BLUE BOTTLE COFFEE", "Blue Bottle Coffee"),
                      ("SWEETGREEN UNION SQ", "Sweetgreen"), ("TST* JOES PIZZA 0042", "Joe's Pizza")]
        let shopping = [("AMAZON.COM*2K4L71234", "Amazon"), ("TARGET 00012345", "Target"),
                        ("BEST BUY 00011", "Best Buy"), ("ETSY.COM", "Etsy")]
        let fun = [("STEAMGAMES.COM", "Steam"), ("AMC 1234 ONLINE", "AMC Theatres"), ("TICKETMASTER", "Ticketmaster")]

        var d = start
        while d <= today {
            let (_, _, dom) = d.components
            let weekday = (d.ordinal + 4) % 7 // 0 = Sunday
            if dom == 1 || dom == 15 {
                add("demo:checking", d, "ACME CORP PAYROLL", g.cents(1_820_00, 1_880_00))
            }
            if dom == 1 { add("demo:checking", d, "RENT PAYMENT - OAK STREET APTS", -1_450_00) }
            if dom == 3 { add("demo:checking", d, "COMCAST CABLE COMM", -79_99, merchant: "Xfinity") }
            if dom == 5 { add("demo:rewards", d, "NETFLIX.COM", -15_49, merchant: "Netflix") }
            if dom == 9 { add("demo:rewards", d, "SPOTIFY USA", -11_99, merchant: "Spotify") }
            if dom == 12 { add("demo:checking", d, "DUKE ENERGY PAYMENT", -g.cents(68_00, 141_00), merchant: "Duke Energy") }
            if dom == 15 { add("demo:travel", d, "GEICO AUTO", -132_40, merchant: "GEICO") }
            if dom == 28 { add("demo:savings", d, "INTEREST EARNED", g.cents(38_00, 46_00)) }
            // Savings transfer on the 2nd.
            if dom == 2 {
                add("demo:checking", d, "ONLINE TRANSFER TO SAVINGS", -400_00)
                add("demo:savings", d, "ONLINE TRANSFER FROM CHECKING", 400_00)
            }
            // Cards are paid in full on the 20th.
            if dom == 20 {
                for (card, name) in [("demo:rewards", "HARBOR CARD EPAYMENT ACH PMT"), ("demo:travel", "HARBOR TRAVEL ACH PMT")]
                where owed[card]! > 0 {
                    let amt = owed[card]!
                    add("demo:checking", d, name, -amt)
                    add(card, d, "ONLINE PAYMENT - THANK YOU", amt)
                }
            }
            if weekday == 0 || g.chance(0.12) {
                let (raw, m) = g.pick(groceries)
                add(g.chance(0.5) ? "demo:rewards" : "demo:checking", d, raw, -g.cents(18_00, 140_00), merchant: m)
            }
            if g.chance(0.45) {
                let (raw, m) = g.pick(dining)
                add("demo:rewards", d, raw, -g.cents(4_50, 46_00), merchant: m)
            }
            if g.chance(0.14) {
                add("demo:travel", d, "SHELL OIL 57444", -g.cents(32_00, 61_00), merchant: "Shell")
            }
            if g.chance(0.12) {
                let (raw, m) = g.pick(shopping)
                add("demo:rewards", d, raw, -g.cents(9_00, 180_00), merchant: m)
            }
            if g.chance(0.05) {
                let (raw, m) = g.pick(fun)
                add("demo:travel", d, raw, -g.cents(12_00, 90_00), merchant: m)
            }
            if g.chance(0.06) { add("demo:rewards", d, "UBER *TRIP", -g.cents(9_00, 38_00), merchant: "Uber") }
            if g.chance(0.02) { add("demo:travel", d, "DELTA AIR LINES", -g.cents(180_00, 420_00), merchant: "Delta Air Lines") }
            if g.chance(0.02) { add("demo:checking", d, "CVS/PHARMACY #0921", -g.cents(8_00, 60_00), merchant: "CVS Pharmacy") }
            d = d + 1
        }
        add("demo:rewards", today, "TRADER JOE S #552", -46_20, merchant: "Trader Joe's", pending: true)
        add("demo:travel", today, "CHEBA HUT", -14_75, merchant: "Cheba Hut", pending: true)

        let accounts = accounts.map { a in
            var a = a
            if let o = owed[a.id] { a.balanceCents = -o }
            return a
        }
        try db.transaction {
            for a in accounts { try db.upsertAccount(a) }
            for t in txns { try db.upsertTxn(t) }
            // Walk each balance back from today so history matches the transactions.
            for a in accounts {
                var balance = a.balanceCents
                let byDay = Dictionary(grouping: txns.filter { $0.accountID == a.id && !$0.pending }, by: \.date)
                var day = today
                var growth = g
                while day >= start {
                    try db.snapshotBalance(account: a.id, day: day, cents: balance)
                    balance -= byDay[day, default: []].reduce(0) { $0 + $1.amountCents }
                    if a.kind == "investment" {
                        // Markets wobble: about 9% a year with noise.
                        let drift = Double(balance) * (0.09 / 365) + Double(growth.cents(-6_000, 6_000))
                        balance -= Cents(drift)
                    }
                    day = day - 1
                }
                g = growth
            }
            try db.setMeta("demo", "1")
        }
        try Sync.postProcess(db)
    }
}
