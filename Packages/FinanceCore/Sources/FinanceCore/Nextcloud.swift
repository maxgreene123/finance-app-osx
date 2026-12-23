// Nextcloud client for category sync. The sync files live in a folder reached over WebDAV.
// Signing in uses Login Flow v2: the person approves access in the browser, and Nextcloud
// hands back an app password for this device.
// https://docs.nextcloud.com/server/latest/developer_manual/client_apis/LoginFlow/

import Foundation

/// A Nextcloud account and the folder in it that holds the sync files.
public struct NextcloudAccount: Codable, Equatable, Sendable {
    /// The address the person typed, which is known to be reachable.
    public var server: URL
    public var loginName: String
    /// The user id in WebDAV paths. It can differ from the login name, such as when signing in by email.
    public var userID: String
    /// Path from the top of the account's files, such as "Finance" or "Apps/Finance".
    public var folder: String

    public init(server: URL, loginName: String, userID: String, folder: String) {
        self.server = server
        self.loginName = loginName
        self.userID = userID
        self.folder = folder
    }
}

public enum NextcloudError: Error, LocalizedError, Equatable {
    case notNextcloud
    /// 401: the app password was revoked or is wrong.
    case signedOut
    case expired
    /// Only when downloading: two-way sync creates the folder.
    case missingFolder
    case http(Int)
    case network(String)

    public var errorDescription: String? {
        switch self {
        case .notNextcloud: "That address doesn't answer like a Nextcloud server."
        case .signedOut: "Nextcloud no longer accepts this device. Stop syncing, then connect again."
        case .expired: "The sign-in took too long. Try again."
        case .missingFolder: "The sync folder doesn't exist on Nextcloud yet."
        case .http(let code): "Nextcloud returned HTTP \(code)."
        case .network(let message): "Network error: \(message)"
        }
    }
}

public struct Nextcloud: Sendable {
    public let account: NextcloudAccount
    let password: String
    let session: URLSession

    public init(account: NextcloudAccount, password: String, session: URLSession = Nextcloud.defaultSession) {
        self.account = account
        self.password = password
        self.session = session
    }

    public static let defaultSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        // Nextcloud names the app password after the user agent.
        #if os(iOS)
        config.httpAdditionalHeaders = ["User-Agent": "Finance (iOS)"]
        #else
        config.httpAdditionalHeaders = ["User-Agent": "Finance (macOS)"]
        #endif
        // With cookies, Nextcloud treats later requests as a browser session and asks for a CSRF token.
        config.httpCookieAcceptPolicy = .never
        config.httpShouldSetCookies = false
        return URLSession(configuration: config)
    }()

    // MARK: Sync files

    /// The sync files except the one of `device`, and how many seconds this device's clock is
    /// ahead of the server's. A missing folder is created and read as empty.
    public func read(except device: String, createMissing: Bool = true) async throws
        -> (files: [CategorySync.File], clockAhead: Int) {
        var files: [CategorySync.File] = []
        let (names, clockAhead) = try await list(createMissing: createMissing)
        for name in names where CategorySync.isSyncFile(name, otherThan: device) {
            let (data, status) = try await send("GET", folderURL.appending(path: name))
            if status == 404 { continue }  // Deleted since the listing.
            guard (200..<300).contains(status) else { throw NextcloudError.http(status) }
            // A file that doesn't decode may still be uploading; the next sync reads it.
            if let file = try? JSONDecoder().decode(CategorySync.File.self, from: data),
               file.version == 1, CategorySync.fileName(file.device) == name {
                files.append(file)
            }
        }
        return (files, clockAhead)
    }

    /// Replaces this device's sync file.
    public func write(_ file: CategorySync.File) async throws {
        let data = try JSONEncoder().encode(file)
        let url = folderURL.appending(path: CategorySync.fileName(file.device))
        let headers = ["Content-Type": "application/json"]
        var (_, status) = try await send("PUT", url, body: data, headers: headers)
        if status == 404 || status == 409 {  // The folder was deleted.
            try await makeFolder()
            (_, status) = try await send("PUT", url, body: data, headers: headers)
        }
        guard (200..<300).contains(status) else { throw NextcloudError.http(status) }
    }

    /// Deletes this device's app password on the server. Best effort: sync stops either way.
    public func revoke() async {
        _ = try? await send("DELETE", account.server.appending(path: "ocs/v2.php/core/apppassword"))
    }

    /// The account's files: remote.php/dav/files/<user id>/.
    private var filesURL: URL {
        account.server.appending(path: "remote.php/dav/files")
            .appending(path: account.userID, directoryHint: .isDirectory)
    }

    var folderURL: URL {
        account.folder.split(separator: "/").reduce(filesURL) {
            $0.appending(path: String($1), directoryHint: .isDirectory)
        }
    }

    /// Names in the folder, and how far this device's clock is ahead.
    private func list(createMissing: Bool) async throws -> ([String], clockAhead: Int) {
        let body = Data(#"<?xml version="1.0"?><d:propfind xmlns:d="DAV:"><d:prop><d:resourcetype/></d:prop></d:propfind>"#.utf8)
        let (data, reply) = try await fetch("PROPFIND", folderURL, body: body,
                                            headers: ["Depth": "1", "Content-Type": "application/xml; charset=utf-8"])
        let clockAhead = Self.clockAhead(of: reply?.value(forHTTPHeaderField: "Date"))
        let status = reply?.statusCode ?? 0
        switch status {
        case 207:
            return (Self.hrefNames(data), clockAhead)
        case 404 where createMissing:
            try await makeFolder()
            return ([], clockAhead)
        case 404:
            throw NextcloudError.missingFolder
        default:
            throw NextcloudError.http(status)
        }
    }

    /// Seconds from the time in a reply's Date header to `now`; 0 without one.
    static func clockAhead(of header: String?, now: Date = Date()) -> Int {
        guard let header, let date = try? Date(header, strategy: .http) else { return 0 }
        // The header has whole seconds, and the reply takes a moment.
        let ahead = Int(now.timeIntervalSince(date))
        return abs(ahead) < 5 ? 0 : ahead
    }

    /// The last path part of each href in a PROPFIND reply. The folder itself is one of them.
    static func hrefNames(_ xml: Data) -> [String] {
        String(decoding: xml, as: UTF8.self)
            .matches(of: #/<(?:\w+:)?href>([^<]*)</(?:\w+:)?href>/#)
            .compactMap { $0.1.split(separator: "/").last.flatMap { String($0).removingPercentEncoding } }
    }

    /// Creates the folder and any missing parents.
    private func makeFolder() async throws {
        var url = filesURL
        for part in account.folder.split(separator: "/") {
            url = url.appending(path: String(part), directoryHint: .isDirectory)
            let (_, status) = try await send("MKCOL", url)
            // 405: it already exists.
            guard status == 201 || status == 405 else { throw NextcloudError.http(status) }
        }
    }

    /// The user id for WebDAV paths.
    func fetchUserID() async throws -> String {
        var parts = URLComponents(url: account.server.appending(path: "ocs/v1.php/cloud/user"),
                                  resolvingAgainstBaseURL: false)!
        parts.queryItems = [URLQueryItem(name: "format", value: "json")]
        let (data, status) = try await send("GET", parts.url!, headers: ["Accept": "application/json"])
        guard (200..<300).contains(status) else { throw NextcloudError.http(status) }
        struct Reply: Decodable {
            struct OCS: Decodable {
                struct User: Decodable { let id: String }
                let data: User
            }
            let ocs: OCS
        }
        guard let reply = try? JSONDecoder().decode(Reply.self, from: data) else { throw NextcloudError.notNextcloud }
        return reply.ocs.data.id
    }

    /// The user id the server reports, if the account goes by its login name and that is not
    /// the id. Signing in saves the login name when the id can't be read, and then no path works.
    public func correctedUserID() async -> String? {
        guard account.userID == account.loginName, let id = try? await fetchUserID(), id != account.userID
        else { return nil }
        return id
    }

    private func send(_ method: String, _ url: URL, body: Data? = nil,
                      headers: [String: String] = [:]) async throws -> (Data, Int) {
        let (data, reply) = try await fetch(method, url, body: body, headers: headers)
        return (data, reply?.statusCode ?? 0)
    }

    private func fetch(_ method: String, _ url: URL, body: Data?,
                       headers: [String: String]) async throws -> (Data, HTTPURLResponse?) {
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.httpBody = body
        let auth = Data("\(account.loginName):\(password)".utf8).base64EncodedString()
        req.setValue("Basic \(auth)", forHTTPHeaderField: "Authorization")
        req.setValue("true", forHTTPHeaderField: "OCS-APIRequest")
        for (name, value) in headers { req.setValue(value, forHTTPHeaderField: name) }
        let reply = try await Self.load(req, session)
        if reply.1?.statusCode == 401 { throw NextcloudError.signedOut }
        return reply
    }

    private static func load(_ req: URLRequest, _ session: URLSession) async throws -> (Data, HTTPURLResponse?) {
        do {
            let (data, response) = try await session.data(for: req)
            return (data, response as? HTTPURLResponse)
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch {
            throw NextcloudError.network(error.localizedDescription)
        }
    }

    // MARK: Sign-in

    /// A sign-in waiting for approval in the browser.
    public struct LoginFlow: Sendable {
        /// The page to open in the browser.
        public let login: URL
        let server: URL
        let endpoint: URL
        let token: String
    }

    /// Starts a sign-in. Open `login` in the browser, then call `finishLogin`.
    public static func startLogin(server: URL, session: URLSession = defaultSession) async throws -> LoginFlow {
        var req = URLRequest(url: server.appending(path: "index.php/login/v2"))
        req.httpMethod = "POST"
        let (data, response) = try await load(req, session)
        struct Reply: Decodable {
            struct Poll: Decodable {
                let token: String
                let endpoint: URL
            }
            let poll: Poll
            let login: URL
        }
        guard response?.statusCode == 200, let reply = try? JSONDecoder().decode(Reply.self, from: data),
              [reply.login, reply.poll.endpoint].allSatisfy({ $0.scheme?.lowercased() == "https" && $0.host() != nil })
        else { throw NextcloudError.notNextcloud }
        return LoginFlow(login: reply.login, server: server, endpoint: reply.poll.endpoint, token: reply.poll.token)
    }

    /// Waits until the person approves the sign-in, then returns the account and its new app
    /// password. Nextcloud drops a sign-in after 20 minutes.
    public static func finishLogin(_ flow: LoginFlow, folder: String, session: URLSession = defaultSession,
                                   interval: Duration = .seconds(2)) async throws
        -> (account: NextcloudAccount, password: String) {
        var form = URLComponents()
        form.queryItems = [URLQueryItem(name: "token", value: flow.token)]
        var req = URLRequest(url: flow.endpoint)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.httpBody = Data((form.percentEncodedQuery ?? "").replacingOccurrences(of: "+", with: "%2B").utf8)
        struct Reply: Decodable {
            let loginName: String
            let appPassword: String
        }
        let deadline = ContinuousClock.now + .seconds(20 * 60)
        while ContinuousClock.now < deadline {
            try await Task.sleep(for: interval)
            // 404 until approved. Network errors are retried: on iPhone the app may be in the background.
            let reply: (Data, HTTPURLResponse?)
            do {
                reply = try await load(req, session)
            } catch let error as CancellationError {
                throw error
            } catch {
                continue
            }
            guard reply.1?.statusCode == 200, let result = try? JSONDecoder().decode(Reply.self, from: reply.0) else { continue }
            var account = NextcloudAccount(server: flow.server, loginName: result.loginName,
                                           userID: result.loginName, folder: folderPath(folder))
            let client = Nextcloud(account: account, password: result.appPassword, session: session)
            // Every path uses the id, so one failed request shouldn't decide it.
            for _ in 0..<3 {
                if let id = try? await client.fetchUserID() {
                    account.userID = id
                    break
                }
                try? await Task.sleep(for: interval)
            }
            // Cancelled meanwhile: don't leave an unused app password on the server.
            if Task.isCancelled {
                await Task { await client.revoke() }.value
                throw CancellationError()
            }
            return (account, result.appPassword)
        }
        throw NextcloudError.expired
    }

    /// The server address as typed, such as "cloud.example.com" or a pasted page address.
    public static func serverURL(_ text: String) -> URL? {
        var text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.contains("://") { text = "https://" + text }
        guard var parts = URLComponents(string: text), parts.scheme?.lowercased() == "https",
              let host = parts.host, !host.isEmpty, parts.user == nil, parts.password == nil
        else { return nil }
        let path = parts.percentEncodedPath.split(separator: "/").prefix { !["index.php", "apps", "login"].contains($0) }
        parts.percentEncodedPath = path.isEmpty ? "" : "/" + path.joined(separator: "/")
        parts.query = nil
        parts.fragment = nil
        return parts.url
    }

    /// A folder path as typed, without empty parts or outer slashes. Empty means "Finance".
    public static func folderPath(_ text: String) -> String {
        let parts = text.split(separator: "/").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        return parts.isEmpty ? "Finance" : parts.joined(separator: "/")
    }
}
