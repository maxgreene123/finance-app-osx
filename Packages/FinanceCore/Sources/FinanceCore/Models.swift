// Core types. Money is signed cents: negative = outflow.

import Foundation

public typealias Cents = Int64

public enum CategorySource: String, Sendable {
    case user, rule, `default`, none

    public static func parse(_ s: String) -> CategorySource {
        CategorySource(rawValue: s) ?? .none
    }
}

public enum CategoryKind: String, Sendable, CaseIterable {
    case expense, income, transfer

    public static func parse(_ s: String) -> CategoryKind {
        CategoryKind(rawValue: s) ?? .expense
    }
}

public struct Category: Identifiable, Hashable, Sendable {
    public var id: Int64
    public var name: String
    public var kind: CategoryKind

    public init(id: Int64, name: String, kind: CategoryKind) {
        self.id = id
        self.name = name
        self.kind = kind
    }

    /// The built-in rules find these by name, so they can't be renamed or deleted.
    public var isBuiltIn: Bool { defaultCategories.contains { $0.0 == name } }
}

/// One bank connection on the SimpleFIN Bridge.
public struct Item: Identifiable, Hashable, Sendable {
    public var id: String
    public var institutionName: String
    public var lastSync: String?
    public var status: String
    public var error: String?

    public var needsAttention: Bool { status != "ok" }
}

public struct Account: Identifiable, Hashable, Sendable {
    public var id: String
    public var itemID: String?
    public var institution: String
    public var name: String
    public var mask: String?
    public var kind: String
    /// Signed: assets positive, liabilities (credit, loan) negative.
    public var balanceCents: Cents
    public var availableCents: Cents?
    public var currency: String
    public var hidden: Bool
    public var updatedAt: String?

    public init(
        id: String, itemID: String? = nil, institution: String, name: String, mask: String? = nil,
        kind: String, balanceCents: Cents, availableCents: Cents? = nil, currency: String = "USD",
        hidden: Bool = false, updatedAt: String? = nil
    ) {
        self.id = id
        self.itemID = itemID
        self.institution = institution
        self.name = name
        self.mask = mask
        self.kind = kind
        self.balanceCents = balanceCents
        self.availableCents = availableCents
        self.currency = currency
        self.hidden = hidden
        self.updatedAt = updatedAt
    }

    public var group: AccountGroup { AccountGroup.of(self) }
    public var isLiability: Bool { isLiabilityType(kind) }
}

public func isLiabilityType(_ kind: String) -> Bool {
    kind == "credit" || kind == "loan"
}

/// How accounts are grouped on screen.
public enum AccountGroup: Int, CaseIterable, Comparable, Sendable {
    case cash, creditCards, investing, loans

    public static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }

    public var label: String {
        switch self {
        case .cash: "Cash"
        case .creditCards: "Credit Cards"
        case .investing: "Savings & Investing"
        case .loans: "Loans"
        }
    }

    /// SimpleFIN calls checking and savings both "depository", so savings
    /// is found by name.
    public static func of(_ a: Account) -> AccountGroup {
        switch a.kind {
        case "credit": return .creditCards
        case "loan": return .loans
        case "investment", "brokerage": return .investing
        default:
            let text = a.name.lowercased()
            let saving = ["saving", "money market", "high yield", "certificate", " cd", "hsa"]
            return saving.contains { text.contains($0) } ? .investing : .cash
        }
    }
}

/// Shorter bank names for tight rows.
public func shortInstitution(_ name: String) -> String {
    name == "American Express" ? "Amex" : name
}

public struct Txn: Identifiable, Hashable, Sendable {
    public var id: String
    public var accountID: String
    public var date: Day
    public var name: String
    public var merchantName: String?
    public var amountCents: Cents
    public var pending: Bool
    public var categoryID: Int64?
    public var categorySource: CategorySource
    public var isTransfer: Bool
    public var notes: String?
    public var source: String

    public init(
        id: String, accountID: String, date: Day, name: String, merchantName: String? = nil,
        amountCents: Cents, pending: Bool = false, categoryID: Int64? = nil,
        categorySource: CategorySource = .none, isTransfer: Bool = false, notes: String? = nil,
        source: String
    ) {
        self.id = id
        self.accountID = accountID
        self.date = date
        self.name = name
        self.merchantName = merchantName
        self.amountCents = amountCents
        self.pending = pending
        self.categoryID = categoryID
        self.categorySource = categorySource
        self.isTransfer = isTransfer
        self.notes = notes
        self.source = source
    }

    /// A transfer left out of spending and income. One put in a category by hand or by
    /// rule counts like any other transaction.
    public var isUncountedTransfer: Bool {
        isTransfer && !((categorySource == .user || categorySource == .rule) && categoryID != nil)
    }
}

public enum RuleField: String, Sendable, CaseIterable {
    case any, merchant, name

    public static func parse(_ s: String) -> RuleField { RuleField(rawValue: s) ?? .any }
}

public enum MatchType: String, Sendable, CaseIterable {
    case contains, exact, regex

    public static func parse(_ s: String) -> MatchType { MatchType(rawValue: s) ?? .contains }
}

public struct Rule: Identifiable, Hashable, Sendable {
    public var id: Int64
    public var field: RuleField
    public var matchType: MatchType
    public var pattern: String
    public var accountID: String?
    public var minCents: Cents?
    public var maxCents: Cents?
    public var categoryID: Int64
    public var priority: Int64

    public init(
        id: Int64 = 0, field: RuleField = .any, matchType: MatchType = .contains, pattern: String,
        accountID: String? = nil, minCents: Cents? = nil, maxCents: Cents? = nil,
        categoryID: Int64, priority: Int64 = 0
    ) {
        self.id = id
        self.field = field
        self.matchType = matchType
        self.pattern = pattern
        self.accountID = accountID
        self.minCents = minCents
        self.maxCents = maxCents
        self.categoryID = categoryID
        self.priority = priority
    }
}

// MARK: - Calendar day

private extension Calendar {
    /// Dates are stored in the Gregorian calendar. A device set to another one, such as the
    /// Buddhist calendar, would write years like 2569.
    var gregorian: Calendar {
        if identifier == .gregorian { return self }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return calendar
    }
}

/// A calendar date with no time zone, stored as "YYYY-MM-DD" (sorts as text).
public struct Day: Hashable, Comparable, Sendable, CustomStringConvertible {
    /// Days since 1970-01-01.
    public let ordinal: Int

    public init(ordinal: Int) { self.ordinal = ordinal }

    public init?(year: Int, month: Int, day: Int) {
        guard (1...12).contains(month), (1...Day.daysIn(year: year, month: month)).contains(day)
        else { return nil }
        // Howard Hinnant's days_from_civil.
        let y = month <= 2 ? year - 1 : year
        let era = (y >= 0 ? y : y - 399) / 400
        let yoe = y - era * 400
        let mp = (month + 9) % 12
        let doy = (153 * mp + 2) / 5 + day - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        ordinal = era * 146097 + doe - 719468
    }

    public init?(iso: String) {
        let parts = iso.prefix(10).split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        self.init(year: parts[0], month: parts[1], day: parts[2])
    }

    /// The local calendar day of a moment.
    public init(_ date: Date, calendar: Calendar = .current) {
        let c = calendar.gregorian.dateComponents([.year, .month, .day], from: date)
        self.init(year: c.year!, month: c.month!, day: c.day!)!
    }

    public static func today(calendar: Calendar = .current) -> Day { Day(Date(), calendar: calendar) }

    public var components: (year: Int, month: Int, day: Int) {
        let z = ordinal + 719468
        let era = (z >= 0 ? z : z - 146096) / 146097
        let doe = z - era * 146097
        let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365
        let doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
        let mp = (5 * doy + 2) / 153
        let d = doy - (153 * mp + 2) / 5 + 1
        let m = mp < 10 ? mp + 3 : mp - 9
        return (yoe + era * 400 + (m <= 2 ? 1 : 0), m, d)
    }

    public var iso: String {
        let c = components
        return String(format: "%04d-%02d-%02d", c.year, c.month, c.day)
    }

    public var description: String { iso }

    /// Midnight of this day in the given calendar's time zone.
    public func date(calendar: Calendar = .current) -> Date {
        let c = components
        return calendar.gregorian.date(from: DateComponents(year: c.year, month: c.month, day: c.day))!
    }

    /// This day as text. Months here are Gregorian, so the text is too: in a region that uses
    /// the Islamic calendar, December would be called "Jumada II".
    public func formatted(_ style: Date.FormatStyle) -> String {
        var style = style
        style.calendar = style.calendar.gregorian
        return date().formatted(style)
    }

    public var firstOfMonth: Day {
        let c = components
        return Day(year: c.year, month: c.month, day: 1)!
    }

    public var lastOfMonth: Day {
        let c = components
        return Day(year: c.year, month: c.month, day: Day.daysIn(year: c.year, month: c.month))!
    }

    public var firstOfYear: Day { Day(year: components.year, month: 1, day: 1)! }

    /// The same day `n` months away, clamped to the month's length.
    public func addingMonths(_ n: Int) -> Day {
        let c = components
        let total = c.year * 12 + (c.month - 1) + n
        let y = Int((Double(total) / 12).rounded(.down))
        let m = total - y * 12 + 1
        return Day(year: y, month: m, day: min(c.day, Day.daysIn(year: y, month: m)))!
    }

    public static func + (d: Day, n: Int) -> Day { Day(ordinal: d.ordinal + n) }
    public static func - (d: Day, n: Int) -> Day { Day(ordinal: d.ordinal - n) }
    public static func - (a: Day, b: Day) -> Int { a.ordinal - b.ordinal }
    public static func < (a: Day, b: Day) -> Bool { a.ordinal < b.ordinal }

    static func daysIn(year: Int, month: Int) -> Int {
        switch month {
        case 2: (year % 4 == 0 && year % 100 != 0) || year % 400 == 0 ? 29 : 28
        case 4, 6, 9, 11: 30
        default: 31
        }
    }
}

// MARK: - Timestamps

// The bank and category syncs read times off the main thread, so one use at a time.
private let isoLock = NSLock()
nonisolated(unsafe) private let isoPlain = ISO8601DateFormatter()
nonisolated(unsafe) private let isoFractional: ISO8601DateFormatter = {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return f
}()

/// RFC 3339, as the desktop app writes `last_sync` and `updated_at`.
public func timestamp(_ date: Date = Date()) -> String { isoLock.withLock { isoPlain.string(from: date) } }

/// Accepts RFC 3339 with or without fractional seconds.
public func parseTimestamp(_ s: String) -> Date? {
    isoLock.withLock { isoPlain.date(from: s) ?? isoFractional.date(from: s) }
}

// MARK: - Money

/// "$1,234.56" or "-$842.10".
public func formatMoney(_ c: Cents) -> String {
    let sign = c < 0 ? "-" : ""
    let abs = c.magnitude
    return "\(sign)$\(groupThousands(abs / 100)).\(String(format: "%02d", Int(abs % 100)))"
}

/// Whole dollars, rounded: "$48,210".
public func formatMoneyShort(_ c: Cents) -> String {
    let dollars = (c.magnitude + 50) / 100
    let sign = c < 0 && dollars > 0 ? "-" : ""
    return "\(sign)$\(groupThousands(dollars))"
}

private func groupThousands(_ n: UInt64) -> String {
    let digits = Array(String(n))
    var out = ""
    for (i, ch) in digits.enumerated() {
        if i > 0 && (digits.count - i) % 3 == 0 { out.append(",") }
        out.append(ch)
    }
    return out
}

/// Whether a search is for this amount or a part of it: "42.17", "1234.56", "$1,234". A "$" or
/// "-" counts only where the amount has it, so "$42" doesn't find $142.00.
public func amountMatches(_ c: Cents, _ search: String) -> Bool {
    guard search.contains(where: { $0.isASCII && $0.isNumber }),
          search.allSatisfy({ ($0.isASCII && $0.isNumber) || "$,.-".contains($0) }) else { return false }
    var amount = formatMoney(c)
    for optional in [",", "$"] where !search.contains(optional) {
        amount = amount.replacingOccurrences(of: optional, with: "")
    }
    return amount.contains(search)
}

/// Parses "-12.34", "1,234.5", "$12", "(12.34)" (negative), "12.34-" (negative).
public func parseMoney(_ s: String) -> Cents? {
    var t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        .replacingOccurrences(of: ",", with: "")
        .replacingOccurrences(of: "$", with: "")
        .replacingOccurrences(of: " ", with: "")
    if t.isEmpty { return nil }
    var negative = false
    if t.hasPrefix("(") && t.hasSuffix(")") && t.count >= 2 {
        negative = true
        t = String(t.dropFirst().dropLast())
    }
    if t.hasSuffix("-") {
        negative.toggle()
        t.removeLast()
    }
    if t.hasPrefix("-") {
        negative.toggle()
        t.removeFirst()
    } else if t.hasPrefix("+") {
        t.removeFirst()
    }
    let pieces = t.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
    let whole = String(pieces[0])
    let frac = pieces.count > 1 ? String(pieces[1]) : ""
    if whole.isEmpty && frac.isEmpty { return nil }
    let isDigits = { (s: String) in s.allSatisfy { $0.isASCII && $0.isNumber } }
    guard isDigits(whole), isDigits(frac) else { return nil }
    guard let w = whole.isEmpty ? 0 : Int64(whole) else { return nil }
    var fd = frac.compactMap { $0.wholeNumberValue }
    // Round half away from zero on the third decimal.
    let roundUp = fd.count > 2 && fd[2] >= 5
    while fd.count < 2 { fd.append(0) }
    let (hundreds, tooLarge) = w.multipliedReportingOverflow(by: 100)
    let (cents, overflow) = hundreds.addingReportingOverflow(Int64(fd[0] * 10 + fd[1]) + (roundUp ? 1 : 0))
    guard !tooLarge, !overflow else { return nil }
    return negative ? -cents : cents
}
