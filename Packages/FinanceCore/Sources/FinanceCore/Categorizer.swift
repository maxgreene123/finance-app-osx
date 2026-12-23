// Categorization, first match wins: manual choice, user rules by priority,
// transfers, built-in rules (DefaultRules.swift), else uncategorized.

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
    // `\z`, because `$` also matches before a final line break, which the desktop app's doesn't.
    static let cardSuffix = regex(#"(?: [SP]\d{6,})?(?: CARD \d{4})\z"#)
    static let processor = regex(
        #"^(?:SQ ?\*|TST ?\*|PAYPAL ?\*|PP ?\*|SP ?\*|DD ?\*|CKE ?\*|POS |DEBIT CARD PURCHASE )"#)
    static let starAny = regex(#"\*[A-Z0-9]+"#)
    // A reference such as "*2K4L71234", not a word such as "*EATS".
    static let starRef = regex(#"\*[A-Z0-9]*\d[A-Z0-9]*"#)
    // "TRADER JOE S" (apostrophe stripped by the bank) → "TRADER JOES".
    static let possessive = regex(#"([A-Z]) S\b"#)
    static let state = regex(
        #" (?:AL|AK|AZ|AR|CA|CO|CT|DE|DC|FL|GA|HI|ID|IL|IN|IA|KS|KY|LA|ME|MD|MA|MI|MN|MS|MO|MT|NE|NV|NH|NJ|NM|NY|NC|ND|OH|OK|OR|PA|RI|SC|SD|TN|TX|UT|VT|VA|WA|WV|WI|WY)$"#)
}

/// Uppercases and strips bank noise: processor prefixes, store numbers,
/// card suffixes, state codes.
public func normalizeMerchant(_ raw: String) -> String {
    normalize(raw, starredWords: false)
}

/// `normalizeMerchant`, but a starred word such as "*EATS" stays. Only for the
/// built-in rules: saved rules, on every device, hold patterns made without it.
func normalizeWithStarredWords(_ raw: String) -> String {
    normalize(raw, starredWords: true)
}

/// True if the cleaned names have a word of four or more letters in common, as
/// "CHECKCARD 1115 TRADER JOES" and "TRADER JOE S #552" do.
func sharesWord(_ a: String, _ b: String) -> Bool {
    func words(_ s: String) -> Set<Substring> {
        Set(normalizeMerchant(s).split(whereSeparator: { $0.isWhitespace }).filter { $0.count >= 4 })
    }
    return !words(a).isDisjoint(with: words(b))
}

private let gasPatterns = defaultRules.filter { $0.2 == "Gas" }.map { normalizeMerchant($0.0) }

/// True if the built-in rules know the merchant as a gas station.
func isGasStation(_ t: Txn) -> Bool {
    let names = normalizeMerchant("\(t.name) \(t.merchantName ?? "")")
    return gasPatterns.contains { containsWord(names, $0) }
}

/// True for a token with three or more digits, which `normalizeMerchant` drops.
private func isReference(_ token: some StringProtocol) -> Bool {
    token.filter { $0.isASCII && $0.isNumber }.count >= 3
}

/// Uppercased with single spaces, digits and punctuation kept.
private func uppercaseRaw(_ s: String) -> String {
    s.uppercased().split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
}

private func normalize(_ raw: String, starredWords: Bool) -> String {
    var s = raw.uppercased().replacingOccurrences(of: "'", with: "").replacingOccurrences(of: "’", with: "")
    s = replaceFirst(Patterns.authPrefix, in: s, with: "")
    s = replaceFirst(Patterns.cardSuffix, in: s, with: "")
    s = replaceFirst(Patterns.processor, in: s, with: "")
    s = replaceAll(starredWords ? Patterns.starRef : Patterns.starAny, in: s, with: " ")
    // Keep letters, digits, and a few joiners; everything else is a separator. By scalar,
    // as in the desktop app: an accent sent as its own character leaves its letter.
    s = String(String.UnicodeScalarView(s.unicodeScalars.map { c in
        ("A"..."Z").contains(c) || ("0"..."9").contains(c) || "&.+/-".unicodeScalars.contains(c) ? c : " "
    }))
    // Drop tokens that are mostly digits (store numbers, reference ids, phone numbers).
    s = s.split(whereSeparator: { $0.isWhitespace })
        .filter { !isReference($0) }
        .joined(separator: " ")
    s = replaceAll(Patterns.possessive, in: s, with: "$1S")
    s = replaceFirst(Patterns.state, in: s, with: "")
    return s.trimmingCharacters(in: CharacterSet(charactersIn: "-./").union(.whitespaces))
}

private func isWordChar(_ c: Character) -> Bool { c.isASCII && (c.isLetter || c.isNumber) }

/// `containsWord` for ASCII text, by bytes. Nil if either has other characters.
private func containsASCIIWord(_ hay: String, _ needle: String) -> Bool? {
    func isWordByte(_ b: UInt8) -> Bool { (48...57).contains(b) || (65...90).contains(b) || (97...122).contains(b) }
    let found: Bool?? = hay.utf8.withContiguousStorageIfAvailable { h in
        needle.utf8.withContiguousStorageIfAvailable { n -> Bool? in
            guard h.allSatisfy({ $0 < 128 }), n.allSatisfy({ $0 < 128 }) else { return nil }
            var start = 0
            while start + n.count <= h.count {
                let end = start + n.count
                if h[start] == n[0], start == 0 || !isWordByte(h[start - 1]), end == h.count || !isWordByte(h[end]),
                   h[start..<end].elementsEqual(n) { return true }
                start += 1
            }
            return false
        } ?? nil
    }
    return found ?? nil
}

/// True if `needle` appears in `hay` on word boundaries.
public func containsWord(_ hay: String, _ needle: String) -> Bool {
    if needle.isEmpty { return false }
    // Every transaction is compared with hundreds of patterns on the main thread. Cleaned
    // names are ASCII, and comparing characters takes seconds for years of transactions.
    if let found = containsASCIIWord(hay, needle) { return found }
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
    let merchant = t.merchantName.map(normalizeMerchant) ?? ""
    var pattern = merchant.isEmpty ? normalizeMerchant(t.name) : merchant
    // A rule normalizes its pattern again, which can drop another word: "CAFE LA CA" is
    // "CAFE LA", then "CAFE". Shows the text the rule goes by.
    while true {
        let shorter = normalizeMerchant(pattern)
        if shorter.isEmpty || shorter == pattern { return pattern }
        pattern = shorter
    }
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
    /// `pattern` is matched against the raw description, because normalizing
    /// would drop its numbers or leave nothing.
    let raw: Bool
    let regex: NSRegularExpression?

    init(_ rule: Rule) {
        self.rule = rule
        let normalized = normalizeMerchant(rule.pattern)
        raw = rule.matchType != .regex
            && (normalized.isEmpty || rule.pattern.split(whereSeparator: { $0.isWhitespace }).contains(where: isReference))
        pattern = raw ? uppercaseRaw(rule.pattern) : normalized
        regex = rule.matchType == .regex
            ? try? NSRegularExpression(pattern: rule.pattern, options: .caseInsensitive) : nil
    }

    func matches(_ t: Txn, merchant: String, name: String) -> Bool {
        if let acc = rule.accountID, acc != t.accountID { return false }
        let abs = Cents(clamping: t.amountCents.magnitude)
        if let m = rule.minCents, abs < m { return false }
        if let m = rule.maxCents, abs > m { return false }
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
        if raw {
            let rawName = uppercaseRaw(t.name)
            let rawMerchant = t.merchantName.map(uppercaseRaw) ?? ""
            switch rule.field {
            case .merchant: return test(rawMerchant)
            case .name: return test(rawName)
            case .any: return test(rawMerchant) || test(rawName)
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
    /// (normalized pattern, sign, category id), trades, then longest pattern first.
    private let defaults: [(String, Sign, Int64)]
    private let transfers: Int64?
    /// The built-in category of names already looked up. Banks repeat names, and comparing one
    /// with every built-in rule takes half a millisecond.
    private final class Known { var categories: [String: Int64?] = [:] }
    private let known = Known()

    public init(rules: [Rule], categories: [Category]) {
        let byName = Dictionary(categories.map { ($0.name, $0.id) }, uniquingKeysWith: { a, _ in a })
        self.rules = rules.map(CompiledRule.init)
        defaults = defaultRules
            .compactMap { pat, sign, cat in byName[cat].map { (normalizeMerchant(pat), sign, $0) } }
            .enumerated()
            .sorted { a, b in
                let (tradeA, tradeB) = (tradeRules.contains(a.element.0), tradeRules.contains(b.element.0))
                if tradeA != tradeB { return tradeA }
                return a.element.0.count != b.element.0.count
                    ? a.element.0.count > b.element.0.count : a.offset < b.offset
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
        let starred = normalizeWithStarredWords(t.name)
        let key = "\(t.amountCents.signum())\n\(merchant)\n\(name)\n\(starred)"
        let category = known.categories[key] ?? defaults.first { pat, sign, _ in
            sign.allows(t.amountCents)
                && (containsWord(merchant, pat) || containsWord(name, pat) || containsWord(starred, pat))
        }?.2
        known.categories[key] = .some(category)
        return (category, category == nil ? .none : .default)
    }

    /// Re-categorizes everything not set by hand. Returns how many changed.
    @discardableResult
    public static func applyAll(_ db: Database) throws -> Int { try apply(db) { _ in true } }

    /// `applyAll` for the transactions `pick` is true for. Comparing each name with every rule
    /// takes seconds for years of transactions, so a few are much faster than all.
    @discardableResult
    public static func apply(_ db: Database, where pick: (Txn) -> Bool) throws -> Int {
        return try db.transaction {
            let cat = try Categorizer(db: db)
            var changed = 0
            for t in try db.allTxns() where t.categorySource != .user && pick(t) {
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
