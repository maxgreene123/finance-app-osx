import Foundation
import Synchronization
import Testing
@testable import FinanceCore

/// A Nextcloud server in memory: Login Flow v2, the user endpoint, and enough WebDAV for sync.
private final class FakeNextcloud: Sendable {
    static let loginName = "max@example.com"
    static let userID = "max"
    static let appPassword = "app-pass"

    private struct State {
        var polls = 0
        var userRequests = 0
        var folders: Set<String> = ["/remote.php/dav/files/max"]
        var files: [String: Data] = [:]
        var revoked = false
    }

    private let state = Mutex(State())
    private let host: String
    /// Polls answered 404 before the sign-in counts as approved.
    private let pollsBeforeApproval: Int
    /// Requests for the user id that fail before one works.
    private let userFailures: Int
    /// Seconds the server's clock is behind this one.
    let clockBehind: TimeInterval

    init(host: String, pollsBeforeApproval: Int = 2, userFailures: Int = 0, clockBehind: TimeInterval = 0) {
        self.host = host
        self.clockBehind = clockBehind
        self.pollsBeforeApproval = pollsBeforeApproval
        self.userFailures = userFailures
    }

    var files: [String: Data] { state.withLock { $0.files } }
    var revoked: Bool { state.withLock { $0.revoked } }

    func put(_ path: String, _ data: Data) { state.withLock { $0.files[path] = data } }

    func handle(_ req: URLRequest, body: Data) -> (Int, Data) {
        let url = req.url!
        var path = url.path(percentEncoded: false)
        if path.count > 1, path.hasSuffix("/") { path.removeLast() }
        let parent = path.split(separator: "/").dropLast().reduce("") { "\($0)/\($1)" }
        let method = req.httpMethod ?? "GET"

        switch (method, path) {
        case ("POST", "/index.php/login/v2"):
            return (200, json(["poll": ["token": "tok+en", "endpoint": "https://\(host)/login/v2/poll"],
                               "login": "https://\(host)/login/v2/flow/abc"]))
        case ("POST", "/login/v2/poll"):
            guard String(decoding: body, as: UTF8.self) == "token=tok%2Ben" else { return (404, Data()) }
            let polls = state.withLock { $0.polls += 1; return $0.polls }
            guard polls > pollsBeforeApproval else { return (404, Data()) }
            return (200, json(["server": "http://internal-name", "loginName": Self.loginName,
                               "appPassword": Self.appPassword]))
        default:
            break
        }

        let auth = Data("\(Self.loginName):\(Self.appPassword)".utf8).base64EncodedString()
        guard req.value(forHTTPHeaderField: "Authorization") == "Basic \(auth)" else { return (401, Data()) }

        return state.withLock { s in
            switch (method, path) {
            case ("GET", "/ocs/v1.php/cloud/user"):
                s.userRequests += 1
                guard s.userRequests > userFailures else { return (503, Data()) }
                return (200, json(["ocs": ["data": ["id": Self.userID]]]))
            case ("DELETE", "/ocs/v2.php/core/apppassword"):
                s.revoked = true
                return (200, Data())
            case ("PROPFIND", _):
                guard s.folders.contains(path) else { return (404, Data()) }
                let children = s.files.keys.filter { $0.hasPrefix(path + "/") }
                let hrefs = ([path + "/"] + children).map {
                    "<d:response><d:href>\($0.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed)!)</d:href></d:response>"
                }
                return (207, Data(#"<?xml version="1.0"?><d:multistatus xmlns:d="DAV:">\#(hrefs.joined())</d:multistatus>"#.utf8))
            case ("MKCOL", _):
                if s.folders.contains(path) { return (405, Data()) }
                guard s.folders.contains(parent) else { return (409, Data()) }
                s.folders.insert(path)
                return (201, Data())
            case ("PUT", _):
                guard s.folders.contains(parent) else { return (409, Data()) }
                s.files[path] = body
                return (201, Data())
            case ("GET", _):
                return s.files[path].map { (200, $0) } ?? (404, Data())
            default:
                return (405, Data())
            }
        }
    }

    private func json(_ value: Any) -> Data { try! JSONSerialization.data(withJSONObject: value) }
}

/// Sends each request to the fake server for its host.
private final class StubProtocol: URLProtocol {
    static let servers = Mutex<[String: FakeNextcloud]>([:])

    static func session(for server: FakeNextcloud, host: String) -> URLSession {
        servers.withLock { $0[host] = server }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubProtocol.self]
        return URLSession(configuration: config)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let url = request.url!
        guard let server = Self.servers.withLock({ $0[url.host()!] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }
        let (status, data) = server.handle(request, body: request.httpBody ?? request.httpBodyStream.map(readAll) ?? Data())
        let headers = ["Date": (Date() - server.clockBehind).formatted(.http)]
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    private func readAll(_ stream: InputStream) -> Data {
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let n = stream.read(&buffer, maxLength: buffer.count)
            guard n > 0 else { break }
            data.append(buffer, count: n)
        }
        return data
    }
}

@Suite struct NextcloudTests {
    private func account(_ host: String, folder: String = "Apps/Finance") -> NextcloudAccount {
        NextcloudAccount(server: URL(string: "https://\(host)")!, loginName: FakeNextcloud.loginName,
                         userID: FakeNextcloud.userID, folder: folder)
    }

    @Test func signInReturnsAccountAndAppPassword() async throws {
        let host = "signin.test"
        let session = StubProtocol.session(for: FakeNextcloud(host: host), host: host)
        let server = Nextcloud.serverURL("\(host)/index.php/apps/files/")!
        #expect(server.absoluteString == "https://\(host)")

        let flow = try await Nextcloud.startLogin(server: server, session: session)
        #expect(flow.login.absoluteString == "https://\(host)/login/v2/flow/abc")
        let result = try await Nextcloud.finishLogin(flow, folder: " /Apps//Finance/ ", session: session,
                                                     interval: .milliseconds(1))

        // The typed address is kept, even when the server reports another one.
        #expect(result.account == account(host))
        #expect(result.password == FakeNextcloud.appPassword)
    }

    @Test func signInRetriesTheUserID() async throws {
        let host = "retry.test"
        let session = StubProtocol.session(for: FakeNextcloud(host: host, userFailures: 2), host: host)
        let flow = try await Nextcloud.startLogin(server: URL(string: "https://\(host)")!, session: session)
        let result = try await Nextcloud.finishLogin(flow, folder: "Apps/Finance", session: session,
                                                     interval: .milliseconds(1))
        #expect(result.account == account(host))
    }

    @Test func userIDIsCorrectedAfterSignInCouldNotReadIt() async throws {
        let host = "fallback.test"
        let session = StubProtocol.session(for: FakeNextcloud(host: host, userFailures: 3), host: host)
        let flow = try await Nextcloud.startLogin(server: URL(string: "https://\(host)")!, session: session)
        let result = try await Nextcloud.finishLogin(flow, folder: "Apps/Finance", session: session,
                                                     interval: .milliseconds(1))
        #expect(result.account.userID == FakeNextcloud.loginName)

        // With the login name in the path, the folder can't be made.
        let client = Nextcloud(account: result.account, password: result.password, session: session)
        await #expect(throws: NextcloudError.http(409)) { try await client.read(except: "mac") }
        #expect(await client.correctedUserID() == FakeNextcloud.userID)

        // An account with the right id is left alone.
        let right = Nextcloud(account: account(host), password: result.password, session: session)
        #expect(await right.correctedUserID() == nil)
    }

    @Test func downloadingFromAMissingFolderSaysSo() async throws {
        let host = "missing.test"
        let session = StubProtocol.session(for: FakeNextcloud(host: host), host: host)
        let client = Nextcloud(account: account(host), password: FakeNextcloud.appPassword, session: session)
        await #expect(throws: NextcloudError.missingFolder) {
            try await client.read(except: "mac", createMissing: false)
        }
    }

    @Test func devicesShareFilesThroughTheFolder() async throws {
        let host = "dav.test"
        let fake = FakeNextcloud(host: host)
        let session = StubProtocol.session(for: fake, host: host)
        let mac = Nextcloud(account: account(host), password: FakeNextcloud.appPassword, session: session)
        let phone = Nextcloud(account: account(host), password: FakeNextcloud.appPassword, session: session)

        // The first read creates the folder and its parent.
        #expect(try await mac.read(except: "mac").files.isEmpty)
        let entry = CategorySync.Entry(value: "Dining", time: 100, device: "mac")
        try await mac.write(CategorySync.File(device: "mac", entries: ["txn:t1": entry]))
        #expect(fake.files.keys.sorted() == ["/remote.php/dav/files/max/Apps/Finance/finance-sync-mac.json"])

        // Other files in the folder are ignored, and a device skips its own file.
        fake.put("/remote.php/dav/files/max/Apps/Finance/notes.txt", Data("hi".utf8))
        let seen = try await phone.read(except: "phone").files
        #expect(seen.count == 1 && seen[0].device == "mac" && seen[0].entries["txn:t1"] == entry)
        #expect(try await mac.read(except: "mac").files.isEmpty)
        // Except on its first sync after joining, which reads all files.
        #expect(try await mac.read(except: "").files.map(\.device) == ["mac"])

        await mac.revoke()
        #expect(fake.revoked)
    }

    @Test func folderNamesWithSpacesWork() async throws {
        let host = "spaces.test"
        let fake = FakeNextcloud(host: host)
        let session = StubProtocol.session(for: fake, host: host)
        let mac = Nextcloud(account: account(host, folder: "My Money"), password: FakeNextcloud.appPassword,
                            session: session)
        let phone = Nextcloud(account: account(host, folder: "My Money"), password: FakeNextcloud.appPassword,
                              session: session)
        try await mac.write(CategorySync.File(device: "mac", entries: [:]))
        #expect(try await phone.read(except: "phone").files.map(\.device) == ["mac"])
    }

    @Test func readingTellsHowFarThisClockIsAheadOfTheServers() async throws {
        for (behind, ahead) in [(3600.0, 3600...3605), (-3600, -3600 ... -3595), (2, 0...0)] {
            let host = "clock\(Int(behind)).test"
            let session = StubProtocol.session(for: FakeNextcloud(host: host, clockBehind: behind), host: host)
            let client = Nextcloud(account: account(host), password: FakeNextcloud.appPassword, session: session)
            // The first reply says that the folder is missing.
            for _ in 0..<2 { #expect(try await ahead.contains(client.read(except: "mac").clockAhead)) }
        }
    }

    /// The header has whole seconds, and the reply takes a moment.
    @Test func fewSecondsAreNotAWrongClock() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        for (off, ahead) in [(0.0, 0), (4.9, 0), (-4.9, 0), (5, 5), (-5, -5), (86400, 86400)] {
            #expect(Nextcloud.clockAhead(of: "Fri, 15 Jan 2027 08:00:00 GMT", now: now + off) == ahead)
        }
        #expect(Nextcloud.clockAhead(of: nil) == 0 && Nextcloud.clockAhead(of: "soon") == 0)
    }

    @Test func wrongPasswordMeansSignedOut() async throws {
        let host = "revoked.test"
        let session = StubProtocol.session(for: FakeNextcloud(host: host), host: host)
        let client = Nextcloud(account: account(host), password: "old", session: session)
        await #expect(throws: NextcloudError.signedOut) { try await client.read(except: "mac") }
    }

    @Test func notNextcloud() async throws {
        let host = "other.test"
        let session = StubProtocol.session(for: FakeNextcloud(host: host), host: host)
        await #expect(throws: NextcloudError.notNextcloud) {
            try await Nextcloud.startLogin(server: URL(string: "https://\(host)/elsewhere")!, session: session)
        }
    }

    @Test func typedAddressesAndFolders() {
        #expect(Nextcloud.serverURL("cloud.example.com/")?.absoluteString == "https://cloud.example.com")
        #expect(Nextcloud.serverURL("https://example.com/nextcloud/apps/files/")?.absoluteString
            == "https://example.com/nextcloud")
        #expect(Nextcloud.serverURL("https://login.example.com/my%20cloud/login?next=/apps/files#main")?.absoluteString
            == "https://login.example.com/my%20cloud")
        #expect(Nextcloud.serverURL("http://cloud.example.com") == nil)
        #expect(Nextcloud.serverURL("") == nil)
        #expect(Nextcloud.serverURL("ftp://example.com") == nil)
        #expect(Nextcloud.folderPath("") == "Finance")
        #expect(Nextcloud.folderPath("/Apps/ Finance /") == "Apps/Finance")
    }
}
