import AppKit
import BucketeerAccounts
import BucketeerCore
import BucketeerSSH
import Foundation

/// Agent choices in the `Agent` popup.
enum SSHAgentChoice: Hashable {
    case system
    case onePassword
    case custom(String)

    init(_ socket: SSHAgentSocket) {
        switch socket {
        case .system: self = .system
        case .onePassword: self = .onePassword
        case .custom(let path): self = .custom(path)
        }
    }

    var socket: SSHAgentSocket {
        switch self {
        case .system: .system
        case .onePassword: .onePassword
        case .custom(let path): .custom(path: path)
        }
    }
}

/// Editable fields of one jump host. Secrets typed here are written to the Keychain on save and never read back.
struct SSHHopDraft: Identifiable, Equatable {
    var id = UUID()
    var host = ""
    var port = "22"
    var username = ""
    var method: SSHAuthenticationMethod.Kind = .privateKey
    /// New password (empty = keep the stored one).
    var password = ""
    var keyPath = ""
    var keyBookmark: Data?
    /// New passphrase (empty = keep / ask on connect).
    var passphrase = ""
    var rememberPassphrase = true
    var agent: SSHAgentChoice = .system
    var agentKeyFingerprint: String?
    var trustedHostKey: SSHTrustedHostKey?

    init() {}

    init(hop: SSHHop) {
        id = hop.id
        host = hop.host
        port = String(hop.port)
        username = hop.username
        method = hop.authentication.kind
        trustedHostKey = hop.trustedHostKey
        switch hop.authentication {
        case .password: break
        case .privateKey(let path, let bookmark):
            keyPath = path
            keyBookmark = bookmark
        case .agent(let socket, let fingerprint):
            agent = SSHAgentChoice(socket)
            agentKeyFingerprint = fingerprint
        }
    }

    var portNumber: Int? { Int(port.trimmingCharacters(in: .whitespaces)) }

    var authentication: SSHAuthenticationMethod {
        switch method {
        case .password: .password
        case .privateKey: .privateKey(path: keyPath.trimmingCharacters(in: .whitespaces), bookmark: keyBookmark)
        case .agent: .agent(agent.socket, keyFingerprint: agentKeyFingerprint)
        }
    }

    var hop: SSHHop {
        SSHHop(id: id, host: host.trimmingCharacters(in: .whitespaces), port: portNumber ?? 22,
               username: username.trimmingCharacters(in: .whitespaces), authentication: authentication,
               trustedHostKey: trustedHostKey)
    }

    /// `Password` / `Private Key` / `SSH Agent` for the Sign-in column.
    var signInLabel: String {
        switch method {
        case .password: String(localized: "Password")
        case .privateKey: String(localized: "Private Key")
        case .agent: String(localized: "SSH Agent")
        }
    }

    var problem: String? {
        if host.trimmingCharacters(in: .whitespaces).isEmpty { return String(localized: "Enter the SSH host.") }
        if username.trimmingCharacters(in: .whitespaces).isEmpty { return String(localized: "Enter the user name.") }
        guard let port = portNumber, (1...65535).contains(port) else { return String(localized: "The port must be 1–65535.") }
        if method == .privateKey && keyPath.trimmingCharacters(in: .whitespaces).isEmpty {
            return String(localized: "Choose a key file.")
        }
        return nil
    }
}

/// The tunnel part of an account draft.
struct SSHTunnelDraft: Equatable {
    var enabled = false
    var hops: [SSHHopDraft] = []

    init() {}

    init(configuration: SSHTunnelConfiguration?) {
        guard let configuration, !configuration.hops.isEmpty else { return }
        enabled = true
        hops = configuration.hops.map(SSHHopDraft.init(hop:))
    }

    var configuration: SSHTunnelConfiguration? {
        guard enabled, !hops.isEmpty else { return nil }
        return SSHTunnelConfiguration(hops: hops.map(\.hop))
    }

    var problem: String? {
        guard enabled else { return nil }
        if hops.isEmpty { return String(localized: "Add at least one SSH host.") }
        for (index, hop) in hops.enumerated() {
            if let problem = hop.problem { return hops.count > 1 ? String(localized: "SSH host \(index + 1): \(problem)") : problem }
        }
        return nil
    }

    /// Passwords / passphrases typed in the form, by hop (for Test Connection before saving).
    var typedPasswords: [UUID: String] {
        Dictionary(uniqueKeysWithValues: hops.filter { $0.method == .password && !$0.password.isEmpty }.map { ($0.id, $0.password) })
    }

    var typedPassphrases: [UUID: String] {
        Dictionary(uniqueKeysWithValues: hops.filter { $0.method == .privateKey && !$0.passphrase.isEmpty }.map { ($0.id, $0.passphrase) })
    }

    /// Writes typed secrets to the store (Keychain). Passphrases only with `Remember in Keychain`.
    func saveSecrets(accountID: UUID, to secrets: any SecretStore) throws {
        for hop in hops {
            let passwordKey = KeychainSSHCredentialSource.passwordKey(accountID: accountID, hopID: hop.id)
            let passphraseKey = KeychainSSHCredentialSource.passphraseKey(accountID: accountID, hopID: hop.id)
            if hop.method == .password, !hop.password.isEmpty {
                try secrets.setSecret(hop.password, for: passwordKey)
            }
            if hop.method == .privateKey, !hop.passphrase.isEmpty {
                if hop.rememberPassphrase {
                    try secrets.setSecret(hop.passphrase, for: passphraseKey)
                } else {
                    try? secrets.removeSecret(for: passphraseKey)
                }
            }
            if hop.method != .password { try? secrets.removeSecret(for: passwordKey) }
            if hop.method != .privateKey { try? secrets.removeSecret(for: passphraseKey) }
        }
    }

    /// Removes the secrets of hops that were deleted from the chain.
    static func removeSecrets(ofRemovedHops old: SSHTunnelConfiguration?, new: SSHTunnelConfiguration?, accountID: UUID,
                              from secrets: any SecretStore) {
        let kept = Set(new?.hops.map(\.id) ?? [])
        for hop in old?.hops ?? [] where !kept.contains(hop.id) {
            try? secrets.removeSecret(for: KeychainSSHCredentialSource.passwordKey(accountID: accountID, hopID: hop.id))
            try? secrets.removeSecret(for: KeychainSSHCredentialSource.passphraseKey(accountID: accountID, hopID: hop.id))
        }
    }

    /// `Route: This Mac → bastion.example.com → gw.internal → minio.internal:9000`
    func route(endpoint: URL?) -> String {
        let hopsPart = hops.map { draft -> String in
            let host = draft.host.trimmingCharacters(in: .whitespaces)
            let name = host.isEmpty ? "…" : host
            return (draft.portNumber ?? 22) == 22 ? name : "\(name):\(draft.portNumber ?? 22)"
        }
        var parts = [String(localized: "This Mac")] + hopsPart
        if let host = endpoint?.host {
            let port = endpoint?.port ?? (endpoint?.scheme == "http" ? 80 : 443)
            parts.append("\(host):\(port)")
        }
        return parts.joined(separator: " → ")
    }
}

// MARK: - Security-scoped bookmarks for key files

@MainActor
enum SSHKeyFileBookmark {
    /// A bookmark for a key file the user chose (security-scoped inside the sandbox).
    static func make(for url: URL) -> Data? {
        let sandboxed = ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] != nil
        return try? url.bookmarkData(options: sandboxed ? [.withSecurityScope, .securityScopeAllowOnlyReadAccess] : [],
                                     includingResourceValuesForKeys: nil, relativeTo: nil)
    }

    /// Whether the key file can be read right now (through its bookmark or the ~/.ssh grant).
    static func isReadable(path: String, bookmark: Data?) -> Bool {
        if (try? SSHKeyFileReader.read(path: path, bookmark: bookmark)) != nil { return true }
        let expanded = KeychainSSHCredentialSource.expand(path)
        if let folder = try? AppModel.shared.folderAccess.url(for: .sshKeys), expanded.hasPrefix(folder.path + "/") {
            return FileManager.default.isReadableFile(atPath: expanded)
        }
        return false
    }

    /// `/Users/me/.ssh/id_ed25519` → `~/.ssh/id_ed25519` (real home, not the container).
    static func abbreviate(_ path: String) -> String {
        let home = SSHAgentSocket.realHomeDirectory()
        return path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
    }
}
