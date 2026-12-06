import Foundation

/// Supplies secrets and key files for hops. The app implements it on top of the Keychain
/// (`SecretKey.Kind.sshPassword` / `.sshKeyPassphrase`) and may prompt the user (passphrase once per session).
public protocol SSHCredentialSource: Sendable {
    /// Password for a hop using `.password`. `nil` = not available.
    func password(for hop: SSHHop, index: Int) async throws -> String?
    /// Passphrase for an encrypted key file. Only called when the key is encrypted. `nil` = cancel.
    func passphrase(forKeyAt path: String, hop: SSHHop, index: Int) async throws -> String?
    /// Contents of a private key file (the default resolves the security-scoped bookmark, if any, and reads the file).
    func privateKeyData(at path: String, bookmark: Data?, hop: SSHHop, index: Int) async throws -> Data
}

extension SSHCredentialSource {
    public func privateKeyData(at path: String, bookmark: Data?, hop: SSHHop, index: Int) async throws -> Data {
        try SSHKeyFileReader.read(path: path, bookmark: bookmark)
    }
}

public enum SSHKeyFileReader {
    /// Reads a key file, using a security-scoped bookmark when given (App Sandbox).
    public static func read(path: String, bookmark: Data?) throws -> Data {
        if let bookmark {
            var stale = false
            if let url = try? URL(resolvingBookmarkData: bookmark, options: [.withSecurityScope, .withoutUI],
                                  relativeTo: nil, bookmarkDataIsStale: &stale) {
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                return try Data(contentsOf: url)
            }
        }
        return try Data(contentsOf: URL(fileURLWithPath: (path as NSString).expandingTildeInPath))
    }
}

/// Fixed secrets keyed by hop ID (tests, CLI tools).
public struct StaticSSHCredentials: SSHCredentialSource {
    public var passwords: [UUID: String]
    public var passphrases: [UUID: String]

    public init(passwords: [UUID: String] = [:], passphrases: [UUID: String] = [:]) {
        self.passwords = passwords
        self.passphrases = passphrases
    }

    public func password(for hop: SSHHop, index: Int) async throws -> String? { passwords[hop.id] }
    public func passphrase(forKeyAt path: String, hop: SSHHop, index: Int) async throws -> String? { passphrases[hop.id] }
}
