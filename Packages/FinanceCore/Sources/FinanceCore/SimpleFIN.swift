// SimpleFIN Bridge client (https://www.simplefin.org/protocol.html).
// Claiming a setup token returns an access URL with credentials;
// `GET {access}/accounts` returns every connected bank.

import Foundation

public enum SimpleFIN {
    /// The Bridge hard-caps requests at 90 days and warns above 45. A request starts at
    /// midnight, so 45 whole days back would be over by the time of day.
    public static let maxWindowDays = 44
    public static let bridgeURL = URL(string: "https://bridge.simplefin.org/")!
}

/// Amounts arrive as decimal strings ("-33.29"); numbers are accepted too.
public struct SAmount: Decodable, Sendable {
    public let cents: Cents?

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let s = try? c.decode(String.self) {
            cents = parseMoney(s)
        } else if let d = try? c.decode(Decimal.self) {
            cents = parseMoney("\(d)")
        } else {
            cents = nil
        }
    }

    /// The bank sent no amount.
    static let missing = SAmount(cents: nil)
    private init(cents: Cents?) { self.cents = cents }
}

public struct SOrg: Decodable, Sendable {
    public var id: String?
    public var name: String?
    public var domain: String?

    /// The bank's name, or its domain when the name is missing or blank.
    public var displayName: String {
        [name, domain].compactMap { $0 }
            .first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? "Bank"
    }
    public var key: String { id ?? domain ?? displayName }
}

public struct STxn: Decodable, Sendable {
    /// Empty if the bank sent none.
    public var id: String
    public var posted: Int64
    public var amount: SAmount
    public var description: String
    public var payee: String?
    public var memo: String?
    public var pending: Bool
    public var transactedAt: Int64?

    enum CodingKeys: String, CodingKey {
        case id, posted, amount, description, payee, memo, pending
        case transactedAt = "transacted_at"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? ""
        posted = try c.decodeIfPresent(Int64.self, forKey: .posted) ?? 0
        amount = try c.decodeIfPresent(SAmount.self, forKey: .amount) ?? .missing
        description = try c.decodeIfPresent(String.self, forKey: .description) ?? ""
        payee = try c.decodeIfPresent(String.self, forKey: .payee)
        memo = try c.decodeIfPresent(String.self, forKey: .memo)
        pending = try c.decodeIfPresent(Bool.self, forKey: .pending) ?? false
        transactedAt = try c.decodeIfPresent(Int64.self, forKey: .transactedAt)
    }
}

public struct SAccount: Decodable, Sendable {
    public var id: String
    /// Empty if the bank sent none.
    public var name: String
    public var org: SOrg
    public var currency: String?
    public var balance: SAmount
    public var availableBalance: SAmount?
    /// Nil if the bank sent null: nothing is known, not that there are none.
    public var transactions: [STxn]?

    enum CodingKeys: String, CodingKey {
        case id, name, org, currency, balance, transactions
        case availableBalance = "available-balance"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        org = try c.decodeIfPresent(SOrg.self, forKey: .org) ?? SOrg()
        currency = try c.decodeIfPresent(String.self, forKey: .currency)
        balance = try c.decodeIfPresent(SAmount.self, forKey: .balance) ?? .missing
        availableBalance = try c.decodeIfPresent(SAmount.self, forKey: .availableBalance)
        transactions = c.contains(.transactions)
            ? try c.decodeIfPresent([STxn].self, forKey: .transactions) : []
    }
}

/// A Bridge error entry: a plain string, or an object with "msg"/"message". Any other
/// entry is shown as its JSON, since the bank it is about is found by name in the text.
struct SError: Decodable, Sendable {
    let text: String

    init(from decoder: Decoder) throws {
        let json = try JSON(from: decoder)
        switch json {
        case .string(let s): text = s
        case .object(let o):
            if case .string(let s)? = o["msg"] ?? o["message"] { text = s } else { text = json.text }
        default: text = json.text
        }
    }
}

private enum JSON: Codable {
    case null, bool(Bool), int(Int64), double(Double), string(String), array([JSON]), object([String: JSON])

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() {
            self = .null
        } else if let v = try? c.decode(Bool.self) {
            self = .bool(v)
        } else if let v = try? c.decode(Int64.self) {
            self = .int(v)
        } else if let v = try? c.decode(Double.self) {
            self = .double(v)
        } else if let v = try? c.decode(String.self) {
            self = .string(v)
        } else if let v = try? c.decode([JSON].self) {
            self = .array(v)
        } else {
            self = .object(try c.decode([String: JSON].self))
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let v): try c.encode(v)
        case .int(let v): try c.encode(v)
        case .double(let v): try c.encode(v)
        case .string(let v): try c.encode(v)
        case .array(let v): try c.encode(v)
        case .object(let v): try c.encode(v)
        }
    }

    /// Compact with sorted keys, as the desktop app writes it.
    var text: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(self)).map { String(decoding: $0, as: UTF8.self) } ?? "Unknown SimpleFIN error"
    }
}

public struct AccountSet: Decodable, Sendable {
    var errors: [SError]
    /// Newer Bridge versions send structured errors here.
    var errlist: [SError]
    public var accounts: [SAccount]

    enum CodingKeys: String, CodingKey { case errors, errlist, accounts }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        errors = try c.decodeIfPresent([SError].self, forKey: .errors) ?? []
        errlist = try c.decodeIfPresent([SError].self, forKey: .errlist) ?? []
        accounts = try c.decodeIfPresent([SAccount].self, forKey: .accounts) ?? []
    }

    /// All error messages; the Bridge asks apps to show them.
    public var messages: [String] {
        var out = errlist.map(\.text)
        for e in errors.map(\.text) where !out.contains(e) { out.append(e) }
        return out
    }
}

public enum BridgeError: Error, LocalizedError, Equatable {
    /// 403: access revoked or the token was disabled. Needs a new setup token.
    case revoked
    /// 402: SimpleFIN subscription lapsed.
    case paymentRequired
    case other(String)

    public var errorDescription: String? {
        switch self {
        case .revoked:
            "SimpleFIN access was revoked. In Settings, choose Disconnect, Keep Data, then connect with a new setup token."
        case .paymentRequired: "Your SimpleFIN subscription needs payment at bridge.simplefin.org."
        case .other(let m): m
        }
    }
}

public struct Bridge: Sendable {
    public let base: URL
    let user: String
    let pass: String

    public init(accessURL: String) throws {
        guard var parts = URLComponents(string: accessURL.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            throw BridgeError.other("Invalid SimpleFIN access URL.")
        }
        guard parts.scheme == "https" else { throw BridgeError.other("SimpleFIN access URL must use HTTPS.") }
        // Both come decoded; decoding again would change or drop one with a "%" in it.
        guard let u = parts.user, !u.isEmpty else {
            throw BridgeError.other("SimpleFIN access URL has no credentials.")
        }
        user = u
        pass = parts.password ?? ""
        parts.user = nil
        parts.password = nil
        guard let url = parts.url else { throw BridgeError.other("Invalid SimpleFIN access URL.") }
        base = url
    }

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 120
        config.httpAdditionalHeaders = ["User-Agent": "finance-ios"]
        return URLSession(configuration: config)
    }()

    /// Exchanges a one-time setup token for the permanent access URL.
    public static func claim(setupToken: String) async throws -> String {
        let cleaned = setupToken.filter { !$0.isWhitespace }
        var b64 = cleaned.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while b64.count % 4 != 0 { b64 += "=" }
        guard let data = Data(base64Encoded: b64), let text = String(data: data, encoding: .utf8) else {
            throw BridgeError.other("That doesn't look like a SimpleFIN setup token.")
        }
        guard let url = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)), url.host != nil else {
            throw BridgeError.other("The setup token does not contain a URL.")
        }
        guard url.scheme == "https" else { throw BridgeError.other("Refusing a non-HTTPS claim URL.") }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("0", forHTTPHeaderField: "Content-Length")
        let body: Data
        let resp: URLResponse
        do {
            (body, resp) = try await session.data(for: req)
        } catch {
            throw BridgeError.other("Network error: \(error.localizedDescription)")
        }
        switch (resp as? HTTPURLResponse)?.statusCode ?? 0 {
        case 200..<300: break
        case 403: throw BridgeError.other("This setup token was already used or is invalid. Create a new one.")
        case let code: throw BridgeError.other("SimpleFIN Bridge returned HTTP \(code) while claiming the token.")
        }
        let access = String(decoding: body, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        _ = try Bridge(accessURL: access)
        return access
    }

    /// Accounts and transactions posted on or after `start`, including pending ones.
    public func accounts(since start: Date) async throws -> AccountSet {
        var parts = URLComponents(url: base.appending(path: "accounts"), resolvingAgainstBaseURL: false)!
        parts.queryItems = [
            URLQueryItem(name: "start-date", value: String(Int64(start.timeIntervalSince1970))),
            URLQueryItem(name: "pending", value: "1"),
        ]
        var req = URLRequest(url: parts.url!)
        let auth = Data("\(user):\(pass)".utf8).base64EncodedString()
        req.setValue("Basic \(auth)", forHTTPHeaderField: "Authorization")
        let data: Data
        let resp: URLResponse
        do {
            (data, resp) = try await Self.session.data(for: req)
        } catch {
            throw BridgeError.other("Network error: \(error.localizedDescription)")
        }
        switch (resp as? HTTPURLResponse)?.statusCode ?? 0 {
        case 200..<300:
            do {
                return try JSONDecoder().decode(AccountSet.self, from: data)
            } catch {
                throw BridgeError.other("Bad response from SimpleFIN: \(error.localizedDescription)")
            }
        case 403: throw BridgeError.revoked
        case 402: throw BridgeError.paymentRequired
        case let code: throw BridgeError.other("SimpleFIN Bridge returned HTTP \(code).")
        }
    }
}
