// Spending, cashflow, and net worth. Same rules as the desktop app.

import Foundation

public struct CategoryTotal: Identifiable, Hashable, Sendable {
    public var categoryID: Int64?
    public var name: String
    public var spentCents: Cents
    public var id: String { categoryID.map(String.init) ?? "none" }
}

public struct Cashflow: Hashable, Sendable {
    public var income: Cents = 0
    public var spending: Cents = 0
    public var net: Cents { income - spending }

    public init(income: Cents = 0, spending: Cents = 0) {
        self.income = income
        self.spending = spending
    }
}

public struct NetWorthPoint: Identifiable, Hashable, Sendable {
    public var day: Day
    public var cents: Cents
    public var id: Int { day.ordinal }
}

public struct Ledger: Sendable {
    public let accounts: [Account]
    public let txns: [Txn]
    public let categories: [Category]
    private let visible: Set<String>
    private let categoryByID: [Int64: Category]

    public init(accounts: [Account], txns: [Txn], categories: [Category]) {
        self.accounts = accounts
        self.txns = txns
        self.categories = categories
        visible = Set(accounts.lazy.filter { !$0.hidden }.map(\.id))
        categoryByID = Dictionary(categories.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        netWorth = accounts.lazy.filter { !$0.hidden }.reduce(0) { $0 + $1.balanceCents }
    }

    /// Visible accounts, no transfers, dated in [from, to].
    private func forEachCounted(from: Day, to: Day, _ body: (Txn) -> Void) {
        for t in txns where !t.isTransfer && t.date >= from && t.date <= to && visible.contains(t.accountID) {
            body(t)
        }
    }

    /// Net outflow per expense category; refunds reduce it.
    public func spendingByCategory(from: Day, to: Day) -> [CategoryTotal] {
        var totals: [Int64?: Cents] = [:]
        forEachCounted(from: from, to: to) { t in
            if let id = t.categoryID, let c = categoryByID[id] {
                if c.kind == .expense { totals[id, default: 0] -= t.amountCents }
            } else if t.amountCents < 0 {
                totals[nil, default: 0] -= t.amountCents
            }
        }
        return totals
            .filter { $0.value > 0 }
            .map { CategoryTotal(categoryID: $0.key, name: $0.key.flatMap { categoryByID[$0]?.name } ?? "Uncategorized",
                                 spentCents: $0.value) }
            .sorted { $0.spentCents != $1.spentCents ? $0.spentCents > $1.spentCents : $0.name < $1.name }
    }

    /// Income-category inflows plus uncategorized inflows.
    public func income(from: Day, to: Day) -> Cents {
        var sum: Cents = 0
        forEachCounted(from: from, to: to) { t in
            if let id = t.categoryID, let c = categoryByID[id] {
                if c.kind == .income { sum += t.amountCents }
            } else if t.amountCents > 0 {
                sum += t.amountCents
            }
        }
        return sum
    }

    public func cashflow(from: Day, to: Day) -> Cashflow {
        Cashflow(income: income(from: from, to: to),
                 spending: spendingByCategory(from: from, to: to).reduce(0) { $0 + $1.spentCents })
    }

    /// Sum of visible balances.
    public let netWorth: Cents

    /// Daily net worth from `from` to `today`, carrying each account's last
    /// snapshot forward.
    public func netWorthSeries(history: [BalancePoint], from: Day, today: Day) -> [NetWorthPoint] {
        let points = history.filter { visible.contains($0.accountID) }.sorted { $0.day < $1.day }
        let now = NetWorthPoint(day: today, cents: netWorth)
        guard let first = points.first?.day, max(from, first) < today else { return [now] }
        let start = max(from, first)
        var last: [String: Cents] = [:]
        var total: Cents = 0
        var i = 0
        var out: [NetWorthPoint] = []
        out.reserveCapacity(today - start + 1)
        var d = start
        while d < today {
            while i < points.count && points[i].day <= d {
                let p = points[i]
                total += p.cents - (last[p.accountID] ?? 0)
                last[p.accountID] = p.cents
                i += 1
            }
            out.append(NetWorthPoint(day: d, cents: total))
            d = d + 1
        }
        out.append(now)
        return out
    }
}
