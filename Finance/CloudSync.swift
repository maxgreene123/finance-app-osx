// Category sync through a folder picked on each device, such as one in iCloud Drive, or a
// folder on a Nextcloud server. Each device writes finance-sync-<device>.json there and
// reads the others'.

import FinanceCore
import Foundation

/// Sync settings for one database: where the files are, this device's id, and the merge state.
struct CloudSyncConfig: Codable {
    var mode: CategorySync.Mode?
    var device = UUID().uuidString
    var folderBookmark: Data?
    var folderName: String?
    /// Set instead of the folder when syncing through Nextcloud. The app password is in the Keychain.
    var nextcloud: NextcloudAccount?
    var lastSync: Date?
    var state = CategorySync.State()
}

/// Where sync is set up, as Settings shows it.
enum SyncPlace: Equatable {
    case folder(name: String)
    case nextcloud(NextcloudAccount)
}

/// Where the sync files are, ready to read and write.
nonisolated enum SyncTarget: Sendable {
    case folder(URL)
    case nextcloud(Nextcloud)

    /// The sync files except the one of `device`, and how many seconds this device's clock is
    /// ahead of the server's. A folder has no server, so there it is 0.
    func read(except device: String, createMissing: Bool) async throws
        -> (files: [CategorySync.File], clockAhead: Int) {
        switch self {
        case .folder(let url): (try await CloudFolder.read(url, except: device), 0)
        case .nextcloud(let server): try await server.read(except: device, createMissing: createMissing)
        }
    }

    func write(_ file: CategorySync.File) async throws {
        switch self {
        case .folder(let url): try await CloudFolder.write(file, to: url)
        case .nextcloud(let server): try await server.write(file)
        }
    }
}

/// Reads and writes the sync files in the picked folder.
nonisolated enum CloudFolder {
    struct Missing: LocalizedError {
        var errorDescription: String? { "The sync folder can't be found. Choose it again." }
    }

    /// A bookmark keeps access to the folder across launches. On iPhone it is security-scoped.
    static func bookmark(_ url: URL) throws -> Data {
        try withAccess(url) { try url.bookmarkData() }
    }

    static func resolve(_ bookmark: Data) -> (url: URL, isStale: Bool)? {
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: bookmark, bookmarkDataIsStale: &stale) else { return nil }
        return (url, stale)
    }

    /// The sync files except the one of `device`; empty reads all. Off the main actor: iCloud may
    /// download a file before it can be read.
    @concurrent
    static func read(_ folder: URL, except device: String) async throws -> [CategorySync.File] {
        try withAccess(folder) {
            var files: [CategorySync.File] = []
            for listed in try FileManager.default.contentsOfDirectory(atPath: folder.path) {
                // A file iCloud hasn't downloaded yet can be listed as ".<name>.icloud".
                let name = listed.hasPrefix(".") && listed.hasSuffix(".icloud")
                    ? String(listed.dropFirst().dropLast(".icloud".count)) : listed
                guard CategorySync.isSyncFile(name, otherThan: device) else { continue }
                let url = folder.appending(path: name)
                try? FileManager.default.startDownloadingUbiquitousItem(at: url)
                let data: Data
                do { data = try coordinatedRead(url) } catch {
                    // The first sync after joining needs them all: old choices get their times from them.
                    if device.isEmpty { throw error }
                    continue
                }
                // A file that doesn't decode may still be arriving; the next sync reads it.
                if let file = try? JSONDecoder().decode(CategorySync.File.self, from: data),
                   file.version == 1, CategorySync.fileName(file.device) == name {
                    files.append(file)
                }
            }
            return files
        }
    }

    @concurrent
    static func write(_ file: CategorySync.File, to folder: URL) async throws {
        let data = try JSONEncoder().encode(file)
        try withAccess(folder) {
            try coordinatedWrite(data, to: folder.appending(path: CategorySync.fileName(file.device)))
        }
    }

    private static func withAccess<T>(_ url: URL, _ body: () throws -> T) throws -> T {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        return try body()
    }

    /// Coordinated, so iCloud downloads the file first and never hands over a half-written one.
    private static func coordinatedRead(_ url: URL) throws -> Data {
        var coordinatorError: NSError?
        var result: Result<Data, Error> = .failure(CocoaError(.fileReadUnknown))
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordinatorError) { url in
            result = Result { try Data(contentsOf: url) }
        }
        if let coordinatorError { throw coordinatorError }
        return try result.get()
    }

    private static func coordinatedWrite(_ data: Data, to url: URL) throws {
        var coordinatorError: NSError?
        var writeError: Error?
        NSFileCoordinator().coordinate(writingItemAt: url, options: .forReplacing, error: &coordinatorError) { url in
            do { try data.write(to: url, options: .atomic) } catch { writeError = error }
        }
        if let error = coordinatorError ?? writeError { throw error }
    }
}
