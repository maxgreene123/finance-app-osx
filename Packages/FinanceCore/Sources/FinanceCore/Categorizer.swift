// Automatic categorization. Order, first match wins:
// 1. user-set category (never changed)
// 2. user rules, by priority
// 3. detected transfers → Transfers
// 4. built-in merchant rules (DefaultRules.swift)
// 5. uncategorized

import Foundation

private func regex(_ pattern: String, caseInsensitive: Bool = false) -> NSRegularExpression {
    try! NSRegularExpression(pattern: pattern, options: caseInsensitive ? [.caseInsensitive] : [])
}

private func replaceFirst(_ re: NSRegularExpression, in s: String, with template: String) -> String {
    let ns = s as NSString
    guard let m = re.firstMatch(in: s, range: NSRange(location: 0, length: ns.length)) else { return s }
    let replacement = re.replacementString(for: m, in: s, offset: 0, template: template)
    return ns.replacingCharacters(in: m.range, with: replacement)
}

private func replaceAll(_ re: NSRegularExpression, in s: String, with template: String) -> String {
    re.stringByReplacingMatches(in: s, range: NSRange(location: 0, length: (s as NSString).length),
                                withTemplate: template)
}

private enum Patterns {
    static let authPrefix = regex(
        #"^(?:PURCHASE|RECURRING PAYMENT|PURCHASE RETURN)(?: AUTHORIZED)? ON \d{1,2}/\d{1,2} "#)
    static let cardSuffix = regex(#"(?: [SP]\d{6,})?(?: CARD \d{4})$"#)
    static let processor = regex(
        #"^(?:SQ ?\*|TST ?\*|PAYPAL ?\*|PP ?\*|SP ?\*|DD ?\*|CKE ?\*|POS |DEBIT CARD PURCHASE )"#)
    static let starRef = regex(#"\*[A-Z0-9]+"#)
    // "TRADER JOE S" (apostrophe stripped by the bank) → "TRADER JOES".
    static let possessive = regex(#"([A-Z]) S\b"#)
    static let state = regex(
        #" (?:AL|AK|AZ|AR|CA|CO|CT|DE|DC|FL|GA|HI|ID|IL|IN|IA|KS|KY|LA|ME|MD|MA|MI|MN|MS|MO|MT|NE|NV|NH|NJ|NM|NY|NC|ND|OH|OK|OR|PA|RI|SC|SD|TN|TX|UT|VT|VA|WA|WV|WI|WY)$"#)
}

/// Uppercases and strips bank noise: processor prefixes, store numbers,
/// card suffixes, state codes.
public func normalizeMerchant(_ raw: String) -> String {
    var s = raw.uppercased().replacingOccurrences(of: "'", with: "").replacingOccurrences(of: "’", with: "")
    s = replaceFirst(Patterns.authPrefix, in: s, with: "")
    s = replaceFirst(Patterns.cardSuffix, in: s, with: "")
    s = replaceFirst(Patterns.processor, in: s, with: "")
    s = replaceAll(Patterns.starRef, in: s, with: " ")
    // Keep letters, digits, and a few joiners; everything else is a separator.
    s = String(s.map { c in
        (c.isASCII && (c.isLetter || c.isNumber)) || "&.+/-".contains(c) ? c : " "
    })
    // Drop tokens that are mostly digits (store numbers, reference ids, phone numbers).
    s = s.split(whereSeparator: { $0.isWhitespace })
        .filter { tok in tok.filter { $0.isASCII && $0.isNumber }.count < 3 }
        .joined(separator: " ")
    s = replaceAll(Patterns.possessive, in: s, with: "$1S")
    s = replaceFirst(Patterns.state, in: s, with: "")
    return s.trimmingCharacters(in: CharacterSet(charactersIn: "-./").union(.whitespaces))
}

private func isWordChar(_ c: Character) -> Bool { c.isASCII && (c.isLetter || c.isNumber) }

/// True if `needle` appears in `hay` on word boundaries.
public func containsWord(_ hay: String, _ needle: String) -> Bool {
    if needle.isEmpty { return false }
    var searchStart = hay.startIndex
    while let r = hay.range(of: needle, range: searchStart..<hay.endIndex) {
        let beforeOK = r.lowerBound == hay.startIndex || !isWordChar(hay[hay.index(before: r.lowerBound)])
        let afterOK = r.upperBound == hay.endIndex || !isWordChar(hay[r.upperBound])
        if beforeOK && afterOK { return true }
        searchStart = hay.index(after: r.lowerBound)
    }
    return false
}

/// Name shown in lists: the bank's payee name, else the cleaned description.
public func displayName(_ t: Txn) -> String {
    if let m = t.merchantName, !m.trimmingCharacters(in: .whitespaces).isEmpty { return m }
    let n = normalizeMerchant(t.name)
    return n.isEmpty ? t.name : n.capitalized
}

/// Rule pattern for a transaction: the payee if present, else the description.
public func learnPattern(_ t: Txn) -> String {
    if let m = t.merchantName, !normalizeMerchant(m).isEmpty { return normalizeMerchant(m) }
    return normalizeMerchant(t.name)
}

public enum Sign: Sendable {
    case any, inflow, outflow

    func allows(_ amount: Cents) -> Bool {
        switch self {
        case .any: true
        case .inflow: amount > 0
        case .outflow: amount < 0
        }
    }
}

private struct CompiledRule {
    let rule: Rule
    let pattern: String
    let regex: NSRegularExpression?

    func matches(_ t: Txn, merchant: String, name: String) -> Bool {
        if let acc = rule.accountID, acc != t.accountID { return false }
        let abs = t.amountCents.magnitude
        if let m = rule.minCents, abs < m.magnitude { return false }
        if let m = rule.maxCents, abs > m.magnitude { return false }
        func test(_ hay: String) -> Bool {
            if hay.isEmpty { return false }
            switch rule.matchType {
            case .contains: return containsWord(hay, pattern)
            case .exact: return hay == pattern
            case .regex:
                guard let regex else { return false }
                return regex.firstMatch(in: hay, range: NSRange(location: 0, length: (hay as NSString).length)) != nil
            }
        }
        switch rule.field {
        case .merchant: return test(merchant)
        case .name: return test(name)
        case .any: return test(merchant) || test(name)
        }
    }
}

public struct Categorizer {
    private let rules: [CompiledRule]
    /// (normalized pattern, sign, category id), longest pattern first.
    private let defaults: [(String, Sign, Int64)]
    private let transfers: Int64?

    public init(rules: [Rule], categories: [Category]) {
        let byName = Dictionary(categories.map { ($0.name, $0.id) }, uniquingKeysWith: { a, _ in a })
        self.rules = rules.map { rule in
            CompiledRule(
                rule: rule,
                pattern: normalizeMerchant(rule.pattern),
                regex: rule.matchType == .regex
                    ? try? NSRegularExpression(pattern: rule.pattern, options: .caseInsensitive) : nil)
        }
        defaults = defaultRules
            .compactMap { pat, sign, cat in byName[cat].map { (normalizeMerchant(pat), sign, $0) } }
            .enumerated()
            .sorted { a, b in
                a.element.0.count != b.element.0.count ? a.element.0.count > b.element.0.count : a.offset < b.offset
            }
            .map(\.element)
        transfers = byName["Transfers"]
    }

    public init(db: Database) throws {
        self.init(rules: try db.rules(), categories: try db.categories())
    }

    /// Category for a transaction, ignoring any existing user choice.
    public func categorize(_ t: Txn) -> (Int64?, CategorySource) {
        let merchant = t.merchantName.map(normalizeMerchant) ?? ""
        let name = normalizeMerchant(t.name)
        if let r = rules.first(where: { $0.matches(t, merchant: merchant, name: name) }) {
            return (r.rule.categoryID, .rule)
        }
        if t.isTransfer, let transfers { return (transfers, .default) }
        for (pat, sign, cat) in defaults
        where sign.allows(t.amountCents) && (containsWord(merchant, pat) || containsWord(name, pat)) {
            return (cat, .default)
        }
        return (nil, .none)
    }

    /// Re-categorizes everything not set by hand. Returns how many changed.
    @discardableResult
    public static func applyAll(_ db: Database) throws -> Int {
        let cat = try Categorizer(db: db)
        return try db.transaction {
            var changed = 0
            for t in try db.allTxns() where t.categorySource != .user {
                let (id, source) = cat.categorize(t)
                if id != t.categoryID || source != t.categorySource {
                    try db.setTxnCategory(t.id, id, source: source)
                    changed += 1
                }
            }
            return changed
        }
    }

    /// Adds a "description contains `pattern`" rule and re-applies all rules.
    @discardableResult
    public static func addContainsRule(_ db: Database, pattern: String, categoryID: Int64) throws -> Int {
        try db.addRule(Rule(pattern: pattern, categoryID: categoryID))
        return try applyAll(db)
    }
}
