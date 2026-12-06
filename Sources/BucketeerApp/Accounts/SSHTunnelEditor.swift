import AppKit
import BucketeerAccounts
import BucketeerCore
import BucketeerSSH
import SwiftUI

/// `SSH Tunnel` section of the account form (spec 9.7, mockup 10): the checkbox reveals the Jump Hosts
/// table, the route, and the selected hop's fields (master–detail in one form).
struct SSHTunnelSection: View {
    @Binding var draft: SSHTunnelDraft
    var endpoint: URL?
    /// Account whose stored secrets / tunnel state to show (nil while adding).
    var accountID: UUID?
    /// Settings: show `Forget` next to a trusted host key.
    var allowsForgettingHostKeys = false
    /// Scrolls the enclosing form to `hopFieldsAnchor` (Add Account sheet, review N1-1).
    var onRevealHop: (() -> Void)? = nil
    @State private var selection: SSHHopDraft.ID?
    @FocusState private var hostFieldFocused: Bool

    /// ID of the last row of the selected host's fields; scroll to it with `anchor: .bottom`.
    static let hopFieldsAnchor = "ssh-hop-fields"

    var body: some View {
        LabeledContent("SSH Tunnel:") {
            Toggle("Connect through SSH tunnel", isOn: $draft.enabled)
        }
        .onChange(of: draft.enabled) { _, on in
            guard on else { return }
            addFirstHopIfNeeded()
            revealHopFields()
        }
        if draft.enabled {
            LabeledContent("Jump Hosts:") {
                VStack(alignment: .leading, spacing: 6) {
                    JumpHostTable(hops: $draft.hops, selection: $selection)
                        .onChange(of: selection) { _, new in if new != nil { revealHopFields() } }
                    Text("Route: \(draft.route(endpoint: endpoint))")
                        .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                    if draft.hops.count > 3 {
                        Text("Each additional host adds time to connecting.").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            if let index = selectedIndex {
                SSHHopFields(hop: $draft.hops[index], index: index, count: draft.hops.count, accountID: accountID,
                             allowsForgettingHostKey: allowsForgettingHostKeys, hostFocus: $hostFieldFocused)
            }
        }
    }

    private var selectedIndex: Int? {
        if let selection, let index = draft.hops.firstIndex(where: { $0.id == selection }) { return index }
        return draft.hops.isEmpty ? nil : 0
    }

    private func addFirstHopIfNeeded() {
        guard draft.hops.isEmpty else { return }
        var hop = SSHHopDraft()
        hop.username = NSUserName()
        draft.hops = [hop]
        selection = hop.id
    }

    /// After ticking the checkbox, `+` or a new selection: bring the host's fields into view and focus
    /// `SSH Host` (review N1-1). Waits a moment so the fields exist and are laid out.
    private func revealHopFields() {
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(80))
            onRevealHop?()
            hostFieldFocused = true
        }
    }
}

/// `#` · `Host` · `User` · `Sign-in`, with `+` / `−` and drag to reorder.
private struct JumpHostTable: View {
    @Binding var hops: [SSHHopDraft]
    @Binding var selection: SSHHopDraft.ID?

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text("#").frame(width: 18, alignment: .trailing)
                Text("Host").frame(maxWidth: .infinity, alignment: .leading)
                Text("User").frame(width: 90, alignment: .leading)
                Text("Sign-in").frame(width: 84, alignment: .leading)
            }
            .font(.caption).foregroundStyle(.secondary)
            .padding(.horizontal, 10).padding(.vertical, 4)
            Divider()
            List(selection: $selection) {
                ForEach(Array(hops.enumerated()), id: \.element.id) { index, hop in
                    HStack(spacing: 8) {
                        Text("\(index + 1)").monospacedDigit().foregroundStyle(.secondary).frame(width: 18, alignment: .trailing)
                        Text(hop.host.isEmpty ? String(localized: "New Host") : hop.displayHost)
                            .foregroundStyle(hop.host.isEmpty ? .secondary : .primary)
                            .lineLimit(1).truncationMode(.middle)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Text(hop.username).lineLimit(1).frame(width: 90, alignment: .leading)
                        Text(hop.signInLabel).lineLimit(1).frame(width: 84, alignment: .leading)
                    }
                    .tag(hop.id)
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("Jump host \(index + 1): \(hop.host), user \(hop.username), \(hop.signInLabel)")
                }
                .onMove { hops.move(fromOffsets: $0, toOffset: $1) }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .frame(height: CGFloat(max(2, min(hops.count, 4))) * 24 + 8)
            Divider()
            HStack(spacing: 0) {
                Button {
                    var hop = SSHHopDraft()
                    hop.username = hops.last?.username ?? NSUserName()
                    hops.append(hop)
                    selection = hop.id
                } label: { Image(systemName: "plus").frame(width: 22, height: 18) }
                    .accessibilityLabel("Add Jump Host")
                Button {
                    guard let selection, let index = hops.firstIndex(where: { $0.id == selection }), hops.count > 1 else { return }
                    hops.remove(at: index)
                    self.selection = hops[min(index, hops.count - 1)].id
                } label: { Image(systemName: "minus").frame(width: 22, height: 18) }
                    .disabled(hops.count <= 1)
                    .accessibilityLabel("Remove Jump Host")
                Spacer()
                if hops.count > 1 {
                    Text("Drag to reorder").font(.caption2).foregroundStyle(.tertiary).padding(.trailing, 6)
                }
            }
            .buttonStyle(.borderless)
            .padding(2)
        }
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color(nsColor: .separatorColor)))
        .frame(maxWidth: 400)
    }
}

extension SSHHopDraft {
    var displayHost: String { (portNumber ?? 22) == 22 ? host : "\(host):\(port)" }
}

/// Fields of the selected hop: address, user, authentication, host key.
private struct SSHHopFields: View {
    @Binding var hop: SSHHopDraft
    let index: Int
    let count: Int
    let accountID: UUID?
    let allowsForgettingHostKey: Bool
    var hostFocus: FocusState<Bool>.Binding

    var body: some View {
        LabeledContent(count > 1 ? "SSH Host \(index + 1):" : "SSH Host:") {
            HStack(spacing: 8) {
                TextField("SSH Host", text: $hop.host, prompt: Text("bastion.example.com"))
                    .labelsHidden()
                    .focused(hostFocus)
                    .frame(maxWidth: 230)
                Text("Port:")
                TextField("Port", text: $hop.port, prompt: Text("22"))
                    .labelsHidden()
                    .frame(width: 56)
            }
        }
        TextField("User:", text: $hop.username)
        LabeledContent("Authentication:") {
            Picker("Authentication", selection: $hop.method) {
                Text("Password").tag(SSHAuthenticationMethod.Kind.password)
                Text("Private Key").tag(SSHAuthenticationMethod.Kind.privateKey)
                Text("SSH Agent").tag(SSHAuthenticationMethod.Kind.agent)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
        }
        switch hop.method {
        case .password:
            LabeledContent("Password:") {
                VStack(alignment: .leading, spacing: 2) {
                    SecureField("Password", text: $hop.password,
                                prompt: Text(hasStoredPassword ? String(localized: "Saved in Keychain — type to replace") : ""))
                        .labelsHidden()
                        .frame(maxWidth: 260)
                    Text("Stored in your login keychain.").font(.caption).foregroundStyle(.secondary)
                }
            }
        case .privateKey:
            PrivateKeyFields(hop: $hop, hasStoredPassphrase: hasStoredPassphrase)
        case .agent:
            AgentFields(hop: $hop)
        }
        LabeledContent("Host Key:") {
            if let key = hop.trustedHostKey {
                // Fingerprint on the first line, the trust date below it (review N3-3).
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(SSHKeyAlgorithm(wireName: key.algorithm)?.displayName ?? key.algorithm) \(Format.middleTruncated(key.fingerprintSHA256, max: 26))")
                            .font(.system(.callout, design: .monospaced))
                            .lineLimit(1)
                            .help(key.fingerprintSHA256)
                            .textSelection(.enabled)
                        Text("Trusted \(key.trustedAt.formatted(date: .abbreviated, time: .omitted))")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if allowsForgettingHostKey {
                        Button("Forget") { hop.trustedHostKey = nil }
                    }
                }
            } else {
                Text("Not verified yet — you’ll be asked on first connection.").foregroundStyle(.secondary)
            }
        }
        .id(SSHTunnelSection.hopFieldsAnchor)
    }

    private var hasStoredPassword: Bool {
        guard let accountID else { return false }
        return (try? AppModel.shared.secrets.secret(for: KeychainSSHCredentialSource.passwordKey(accountID: accountID, hopID: hop.id))) != nil
    }

    private var hasStoredPassphrase: Bool {
        guard let accountID else { return false }
        return (try? AppModel.shared.secrets.secret(for: KeychainSSHCredentialSource.passphraseKey(accountID: accountID, hopID: hop.id))) != nil
    }
}

private struct PrivateKeyFields: View {
    @Binding var hop: SSHHopDraft
    let hasStoredPassphrase: Bool
    @State private var readable = true

    var body: some View {
        LabeledContent("Key File:") {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(hop.keyPath.isEmpty ? String(localized: "No key file chosen") : SSHKeyFileBookmark.abbreviate(hop.keyPath))
                        .font(.system(.callout, design: .monospaced))
                        .foregroundStyle(hop.keyPath.isEmpty ? .secondary : .primary)
                        .lineLimit(1).truncationMode(.middle)
                        .textSelection(.enabled)
                    Button("Choose…") { chooseKey() }
                }
                if !hop.keyPath.isEmpty && !readable {
                    HStack(spacing: 6) {
                        Label("Needs access to the key file \((hop.keyPath as NSString).lastPathComponent)", systemImage: "exclamationmark.triangle.fill")
                            .font(.caption).foregroundStyle(.orange)
                        Button("Locate…") { chooseKey() }.controlSize(.small)
                    }
                }
            }
        }
        .task(id: "\(hop.keyPath)|\(hop.keyBookmark?.count ?? 0)") {
            readable = hop.keyPath.isEmpty || SSHKeyFileBookmark.isReadable(path: hop.keyPath, bookmark: hop.keyBookmark)
        }
        LabeledContent("Passphrase:") {
            HStack(spacing: 8) {
                SecureField("Passphrase", text: $hop.passphrase,
                            prompt: Text(hasStoredPassphrase ? String(localized: "Saved in Keychain") : String(localized: "Optional")))
                    .labelsHidden()
                    .frame(maxWidth: 200)
                Toggle("Remember in Keychain", isOn: $hop.rememberPassphrase)
            }
        }
    }

    /// `NSOpenPanel` starting in `~/.ssh` with hidden files; the key isn't copied, a bookmark is kept (spec 9.8).
    private func chooseKey() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        panel.treatsFilePackagesAsDirectories = true
        panel.prompt = String(localized: "Choose")
        panel.message = String(localized: "Choose the private key file (for example id_ed25519). The key isn’t copied.")
        let ssh = URL(fileURLWithPath: SSHAgentSocket.realHomeDirectory()).appending(path: ".ssh", directoryHint: .isDirectory)
        panel.directoryURL = hop.keyPath.isEmpty ? ssh
            : URL(fileURLWithPath: KeychainSSHCredentialSource.expand(hop.keyPath)).deletingLastPathComponent()
        let handle: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let url = panel.url else { return }
            hop.keyPath = SSHKeyFileBookmark.abbreviate(url.path)
            hop.keyBookmark = SSHKeyFileBookmark.make(for: url)
            readable = true
        }
        if let window = NSApp.keyWindow {
            panel.beginSheetModal(for: window, completionHandler: handle)
        } else {
            handle(panel.runModal())
        }
    }
}

private struct AgentFields: View {
    @Binding var hop: SSHHopDraft
    @State private var status: SSHAgentStatus?
    @State private var checking = false
    @State private var showGrant = false
    @State private var customPath = ""
    @State private var revision = 0

    var body: some View {
        LabeledContent("Agent:") {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Picker("Agent", selection: agentSelection) {
                        Text("System Agent").tag("system")
                        Text("1Password").tag("1password")
                        Divider()
                        Text("Other Socket…").tag("custom")
                    }
                    .labelsHidden()
                    .fixedSize()
                    statusView
                }
                if case .custom = hop.agent {
                    HStack(spacing: 6) {
                        TextField("Socket", text: $customPath, prompt: Text("~/.ssh/agent.sock"))
                            .labelsHidden()
                            .font(.system(.callout, design: .monospaced))
                            .frame(maxWidth: 260)
                            .onSubmit { hop.agent = .custom(KeychainSSHCredentialSource.expand(customPath)) }
                        Button("Choose…") { chooseSocket() }
                    }
                }
                if needsAccess {
                    HStack(spacing: 6) {
                        Label("Needs access to the SSH agent", systemImage: "exclamationmark.triangle.fill")
                            .font(.caption).foregroundStyle(.orange)
                        Button("Grant Access…") { showGrant = true }.controlSize(.small)
                    }
                }
            }
        }
        .task(id: "\(hop.agent)|\(revision)") { await check() }
        .onAppear { if case .custom(let path) = hop.agent { customPath = path } }
        .onChange(of: customPath) { _, value in
            if case .custom = hop.agent { hop.agent = .custom(KeychainSSHCredentialSource.expand(value)) }
        }
        .sheet(isPresented: $showGrant) {
            GrantAccessSheet(purpose: .sshAgentSocket, directory: socketFolder) { _ in revision += 1 }
        }
        if case .keys(let keys)? = status, !keys.isEmpty {
            LabeledContent("Use Key:") {
                Picker("Use Key", selection: $hop.agentKeyFingerprint) {
                    Text("Any").tag(String?.none)
                    Divider()
                    ForEach(keys, id: \.fingerprintSHA256) { key in
                        Text(key.comment.isEmpty ? key.fingerprintSHA256 : "\(key.comment) — \(Format.middleTruncated(key.fingerprintSHA256, max: 20))")
                            .tag(Optional(key.fingerprintSHA256))
                    }
                }
                .labelsHidden()
                .fixedSize()
                .help("Offer only this key, so the server's limit on sign-in attempts isn't used up.")
            }
        }
    }

    private var agentSelection: Binding<String> {
        Binding(get: {
            switch hop.agent {
            case .system: "system"
            case .onePassword: "1password"
            case .custom: "custom"
            }
        }, set: { value in
            switch value {
            case "system": hop.agent = .system
            case "1password": hop.agent = .onePassword
            default:
                hop.agent = .custom(customPath)
                if customPath.isEmpty { chooseSocket() }
            }
            hop.agentKeyFingerprint = nil
        })
    }

    @ViewBuilder private var statusView: some View {
        if checking {
            ProgressView().controlSize(.small)
        } else if let status {
            switch status {
            case .keys:
                Label(status.summary, systemImage: "checkmark.circle.fill").foregroundStyle(.green).font(.callout)
            case .noKeys:
                Text(hop.agent == .onePassword ? String(localized: "Locked — unlock 1Password") : status.summary)
                    .foregroundStyle(.orange).font(.callout)
            case .notConfigured, .notRunning:
                Text(status.summary).foregroundStyle(.secondary).font(.callout)
                    .help(statusDetails)
            }
        }
    }

    private var statusDetails: String {
        if case .notRunning(let details)? = status { return details }
        return ""
    }

    /// In the sandbox the socket's folder must be granted (1Password's is covered by an entitlement).
    private var needsAccess: Bool {
        guard case .notRunning? = status, ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] != nil else { return false }
        return hop.agent.socket.resolvedPath() != nil
    }

    private var socketFolder: URL? {
        hop.agent.socket.resolvedPath().map { URL(fileURLWithPath: $0).deletingLastPathComponent() }
    }

    private func check() async {
        checking = true
        _ = try? AppModel.shared.folderAccess.url(for: .sshAgentSocket)
        status = await SSHAgentStatus.check(hop.agent.socket)
        checking = false
    }

    private func chooseSocket() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.showsHiddenFiles = true
        panel.treatsFilePackagesAsDirectories = true
        panel.message = String(localized: "Choose the SSH agent's socket file.")
        panel.directoryURL = URL(fileURLWithPath: SSHAgentSocket.realHomeDirectory())
        let handle: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let url = panel.url else { return }
            customPath = url.path
            hop.agent = .custom(url.path)
        }
        if let window = NSApp.keyWindow { panel.beginSheetModal(for: window, completionHandler: handle) } else { handle(panel.runModal()) }
    }
}
