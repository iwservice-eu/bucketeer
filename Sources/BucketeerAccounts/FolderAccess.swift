import Foundation

/// What a granted folder is used for (shown in Settings ▸ Advanced ▸ Folder Access).
public enum FolderPurpose: String, Codable, Sendable, CaseIterable {
    case awsProfiles
    case sshKeys
    case sshAgentSocket
    case downloads
}

/// A folder outside the sandbox that the user granted through an open panel.
public struct FolderGrant: Codable, Sendable, Equatable, Identifiable {
    public var id: UUID
    public var purpose: FolderPurpose
    /// Path at grant time, for display only.
    public var displayPath: String
    public var bookmark: Data

    public init(id: UUID = UUID(), purpose: FolderPurpose, displayPath: String, bookmark: Data) {
        self.id = id
        self.purpose = purpose
        self.displayPath = displayPath
        self.bookmark = bookmark
    }
}

public enum FolderAccessError: Error, Sendable, Equatable {
    /// Folder moved/deleted or permission reset — show “Needs Access”.
    case needsAccess(FolderPurpose)
}

/// Persists security-scoped bookmarks and resolves them back to URLs.
///
/// Outside the sandbox (unit tests, `swift run`) plain bookmarks are used and work the same way.
public final class FolderAccessStore: @unchecked Sendable {
    public let fileURL: URL
    private let lock = NSLock()
    private var grants: [FolderGrant]
    private var active: [UUID: URL] = [:]

    public init(fileURL: URL) {
        self.fileURL = fileURL
        self.grants = (try? JSONDecoder().decode([FolderGrant].self, from: Data(contentsOf: fileURL))) ?? []
    }

    public static func standard() throws -> FolderAccessStore {
        let support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                  appropriateFor: nil, create: true)
        return FolderAccessStore(fileURL: support.appending(path: "Bucketeer/folder-access.json"))
    }

    public var allGrants: [FolderGrant] { lock.withLock { grants } }

    /// The suggested folder to pre-select in the open panel (the real home, not the container).
    public static func suggestedURL(for purpose: FolderPurpose) -> URL? {
        guard let pw = getpwuid(getuid()), let dir = pw.pointee.pw_dir else { return nil }
        let home = URL(fileURLWithPath: String(cString: dir), isDirectory: true)
        switch purpose {
        case .awsProfiles: return home.appending(path: ".aws", directoryHint: .isDirectory)
        case .sshKeys: return home.appending(path: ".ssh", directoryHint: .isDirectory)
        case .sshAgentSocket:
            // The folder holding `SSH_AUTH_SOCK` (launchd's per-session folder in /private/tmp).
            guard let socket = ProcessInfo.processInfo.environment["SSH_AUTH_SOCK"], !socket.isEmpty else { return nil }
            return URL(fileURLWithPath: socket).deletingLastPathComponent()
        case .downloads: return nil
        }
    }

    /// Creates a bookmark the same way grants do (security-scoped inside the sandbox).
    public static func makeBookmark(for url: URL, readOnly: Bool = false) throws -> Data {
        var options = creationOptions
        if readOnly && isSandboxed { options.insert(.securityScopeAllowOnlyReadAccess) }
        return try url.bookmarkData(options: options, includingResourceValuesForKeys: nil, relativeTo: nil)
    }

    /// Whether a grant for the purpose exists (it may still turn out stale when resolved).
    public func hasGrant(for purpose: FolderPurpose) -> Bool {
        lock.withLock { grants.contains { $0.purpose == purpose } }
    }

    /// Records a URL the user picked in an open panel. Replaces an earlier grant for the same purpose
    /// unless the purpose allows several folders (downloads).
    @discardableResult
    public func grant(_ url: URL, purpose: FolderPurpose) throws -> FolderGrant {
        let bookmark = try url.bookmarkData(options: Self.creationOptions, includingResourceValuesForKeys: nil, relativeTo: nil)
        let grant = FolderGrant(purpose: purpose, displayPath: Self.abbreviate(url.path), bookmark: bookmark)
        try lock.withLock {
            if purpose != .downloads { grants.removeAll { $0.purpose == purpose } }
            grants.removeAll { $0.displayPath == grant.displayPath && $0.purpose == purpose }
            grants.append(grant)
            try persist()
        }
        return grant
    }

    public func revoke(_ id: UUID) throws {
        try lock.withLock {
            if let url = active.removeValue(forKey: id) { url.stopAccessingSecurityScopedResource() }
            grants.removeAll { $0.id == id }
            try persist()
        }
    }

    /// Resolves and starts accessing the folder for a purpose. Stale bookmarks are refreshed.
    public func url(for purpose: FolderPurpose) throws -> URL {
        try lock.withLock {
            guard let index = grants.lastIndex(where: { $0.purpose == purpose }) else {
                throw FolderAccessError.needsAccess(purpose)
            }
            return try resolve(index: index)
        }
    }

    /// Resolves a specific grant (e.g. one download destination).
    public func url(forGrant id: UUID) throws -> URL {
        try lock.withLock {
            guard let index = grants.firstIndex(where: { $0.id == id }) else { throw FolderAccessError.needsAccess(.downloads) }
            return try resolve(index: index)
        }
    }

    // Caller holds the lock.
    private func resolve(index: Int) throws -> URL {
        let grant = grants[index]
        if let url = active[grant.id] { return url }
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: grant.bookmark, options: Self.resolutionOptions,
                                 relativeTo: nil, bookmarkDataIsStale: &stale),
              FileManager.default.fileExists(atPath: url.path) else {
            throw FolderAccessError.needsAccess(grant.purpose)
        }
        _ = url.startAccessingSecurityScopedResource()
        if stale, let fresh = try? url.bookmarkData(options: Self.creationOptions, includingResourceValuesForKeys: nil, relativeTo: nil) {
            grants[index].bookmark = fresh
            try? persist()
        }
        active[grant.id] = url
        return url
    }

    private func persist() throws {
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(grants).write(to: fileURL, options: .atomic)
    }

    static var isSandboxed: Bool { ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] != nil }
    static var creationOptions: URL.BookmarkCreationOptions { isSandboxed ? [.withSecurityScope] : [] }
    static var resolutionOptions: URL.BookmarkResolutionOptions { isSandboxed ? [.withSecurityScope] : [] }

    static func abbreviate(_ path: String) -> String {
        guard let pw = getpwuid(getuid()), let dir = pw.pointee.pw_dir else { return path }
        let home = String(cString: dir)
        return path.hasPrefix(home) ? "~" + path.dropFirst(home.count) : path
    }
}
