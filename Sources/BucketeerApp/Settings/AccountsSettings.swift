import AppKit
import BucketeerAccounts
import BucketeerCore
import BucketeerSSH
import SwiftUI

/// Settings ▸ Accounts: list + detail with Account · Connection · SSH Tunnel · Uploads (spec 9.2, Mail pattern).
struct AccountsSettings: View {
    @Bindable var model = AppModel.shared
    @State private var showAdd = false
    @State private var confirmRemove: Account?

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                List(selection: $model.settingsAccountSelection) {
                    ForEach(model.accounts) { account in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(account.name)
                            Text(subtitle(account)).font(.caption).foregroundStyle(.secondary)
                        }
                        .tag(Optional(account.id))
                    }
                    .onMove { model.moveAccounts(from: $0, to: $1) }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                Divider()
                HStack(spacing: 0) {
                    Button { showAdd = true } label: { Image(systemName: "plus").frame(width: 24, height: 20) }
                        .accessibilityLabel("Add Account")
                    Button {
                        confirmRemove = model.settingsAccountSelection.flatMap { model.account($0) }
                    } label: { Image(systemName: "minus").frame(width: 24, height: 20) }
                        .disabled(model.settingsAccountSelection == nil)
                        .accessibilityLabel("Remove Account")
                    Spacer()
                }
                .buttonStyle(.borderless)
                .padding(4)
            }
            // Rounded frame with the +/− bar attached to its bottom edge (review P3-9).
            .background(Color(nsColor: .controlBackgroundColor))
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color(nsColor: .separatorColor)))
            .frame(width: 220)
            .padding([.leading, .vertical], 12)
            Group {
                if let id = model.settingsAccountSelection, let account = model.account(id) {
                    AccountDetail(account: account).id(account.id)
                } else {
                    ContentUnavailableView("No Account Selected", systemImage: "person.crop.circle",
                                           description: Text("Select an account or add one with +."))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(width: 780, height: 520)
        .sheet(isPresented: $showAdd) { AddAccountSheet(startWithImport: false) }
        .alert("Remove “\(confirmRemove?.name ?? "")”?", isPresented: Binding(get: { confirmRemove != nil }, set: { if !$0 { confirmRemove = nil } }),
               presenting: confirmRemove) { account in
            Button("Remove", role: .destructive) {
                model.remove(account.id)
                model.settingsAccountSelection = model.accounts.first?.id
            }
            Button("Cancel", role: .cancel) {}
        } message: { account in
            if case .awsProfile = account.credentials {
                Text("The profile in ~/.aws isn’t changed. Buckets and objects aren’t affected.")
            } else {
                Text("The access keys will be deleted from your keychain. Buckets and objects aren’t affected.")
            }
        }
        .onAppear {
            if model.settingsAccountSelection == nil { model.settingsAccountSelection = model.accounts.first?.id }
        }
    }

    private func subtitle(_ account: Account) -> String {
        let kind: String = switch account.kind {
        case .amazonS3: String(localized: "Amazon S3")
        case .minio: "MinIO"
        case .otherS3Compatible: String(localized: "S3-Compatible")
        }
        if case .awsProfile(let name) = account.credentials { return String(localized: "AWS profile “\(name)”") }
        if account.activeSSHTunnel != nil { return String(localized: "\(kind) · via SSH tunnel") }
        switch account.connectionSecurity {
        case .insecure(.loopback): return "\(kind) · localhost"
        case .insecure: return String(localized: "\(kind) · Not Encrypted")
        case .encrypted: return kind
        }
    }
}

private enum AccountTab: Hashable { case account, connection, ssh, uploads }

private struct AccountDetail: View {
    let account: Account
    @State private var tab: AccountTab = .account
    @State private var draft: AccountDraft
    @State private var newSecret = ""
    @State private var changingSecret = false
    @State private var testing = false
    @State private var result: ConnectionTestResult?
    @State private var stages: [ConnectionTestStage] = []
    @State private var saveError: String?
    @State private var uploadOptions: UploadOptions
    @State private var showGrant = false
    @State private var certificate: UntrustedCertificate?

    init(account: Account) {
        self.account = account
        _draft = State(initialValue: AccountDraft(account: account))
        _uploadOptions = State(initialValue: UploadDefaults.get(accountID: account.id) ?? UploadOptions())
        #if DEBUG
        switch SSHDebugHooks.accountTab {
        case "ssh": _tab = State(initialValue: .ssh)
        case "connection": _tab = State(initialValue: .connection)
        case "uploads": _tab = State(initialValue: .uploads)
        default: break
        }
        #endif
    }

    var body: some View {
        VStack(spacing: 0) {
            Picker("", selection: $tab) {
                Text("Account").tag(AccountTab.account)
                Text("Connection").tag(AccountTab.connection)
                Text("SSH Tunnel").tag(AccountTab.ssh)
                Text("Uploads").tag(AccountTab.uploads)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .padding(.vertical, 12)
            ScrollView {
                Form {
                    switch tab {
                    case .account: accountTab
                    case .connection: connectionTab
                    case .ssh: sshTab
                    case .uploads: uploadsTab
                    }
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 12)
            }
            if draft != AccountDraft(account: account) || changingSecret {
                Divider()
                HStack {
                    if let saveError { Text(saveError).font(.caption).foregroundStyle(.red) }
                    Spacer()
                    Button("Revert") {
                        draft = AccountDraft(account: account)
                        changingSecret = false
                        newSecret = ""
                    }
                    Button("Save") { save() }
                        .keyboardShortcut(.defaultAction)
                        .disabled(!draft.canSave || (changingSecret && newSecret.isEmpty))
                }
                .padding(12)
            }
        }
        .sheet(isPresented: $showGrant) { GrantAccessSheet(purpose: .awsProfiles) { _ in } }
        .sheet(item: $certificate) { cert in
            TrustCertificateSheet(accountID: account.id, certificate: cert, changed: account.trustedCertificateSHA256 != nil, onTrust: {
                draft.trustedFingerprint = cert.sha256
            })
        }
    }

    @ViewBuilder private var accountTab: some View {
        TextField("Name:", text: $draft.name)
        if account.kind != .amazonS3 || !draft.endpoint.isEmpty {
            LabeledContent("Endpoint:") { Text(draft.endpoint.isEmpty ? "AWS" : draft.endpoint).textSelection(.enabled) }
        }
        if case .insecure = account.connectionSecurity {
            LabeledContent("") {
                Label("Unencrypted connection allowed.", systemImage: "lock.open").font(.caption).foregroundStyle(.secondary)
            }
        }
        if let profile = draft.profileName {
            LabeledContent("Credentials:") {
                VStack(alignment: .leading, spacing: 4) {
                    Text("AWS profile “\(profile)” (~/.aws)")
                    Button("Reveal in Finder") {
                        if let url = try? AppModel.shared.folderAccess.url(for: .awsProfiles) {
                            NSWorkspace.shared.activateFileViewerSelecting([url.appending(path: "config")])
                        }
                    }
                    .buttonStyle(.link)
                }
            }
            if !AppModel.shared.isGranted(.awsProfiles) {
                NoteBox(style: .warning) {
                    Text("Needs access to ~/.aws").fontWeight(.semibold)
                    Text("Bucketeer can no longer read the profile “\(profile)” — the folder was moved or the permission was reset. Your buckets and the profile itself are unchanged.")
                        .font(.callout).fixedSize(horizontal: false, vertical: true)
                    Button("Grant Access…") { showGrant = true }
                }
            }
        } else {
            TextField("Access Key ID:", text: $draft.accessKeyID)
            LabeledContent("Secret Key:") {
                if changingSecret {
                    SecureField("New secret access key", text: $newSecret).labelsHidden()
                } else {
                    HStack {
                        Text(AppModel.shared.hasSecret(for: account.id) ? "••••••••••••••••" : String(localized: "Missing"))
                            .foregroundStyle(.secondary)
                        Button("Change…") { changingSecret = true }
                    }
                }
            }
            SecureField("Session Token:", text: $draft.sessionToken,
                        prompt: Text(hasSessionToken ? "Saved in Keychain — type to replace" : "Optional — for temporary keys"))
        }
        TextField("Default Bucket:", text: $draft.defaultBucket, prompt: Text("Optional — for keys that can’t list buckets"))
        LabeledContent("Status:") {
            HStack {
                statusView
                Button("Test Connection") { test() }.disabled(testing)
            }
        }
    }

    private var hasSessionToken: Bool {
        (try? AppModel.shared.secrets.secret(for: SecretKey(accountID: account.id, kind: .sessionToken))) != nil
    }

    @ViewBuilder private var statusView: some View {
        if testing {
            ProgressView().controlSize(.small)
        } else if let result {
            switch result {
            case .success(let text): Label(text, systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            case .failure(let error): Label(error.message, systemImage: "xmark.octagon.fill").foregroundStyle(.red).help(error.details)
            }
        } else if let session = AppModel.shared.session(account.id) {
            switch session.bucketsPhase {
            case .loaded: Text(session.cantListBuckets ? "Connected — can’t list buckets" : "Connected — \(session.listedBuckets.count) buckets")
            case .failed(let error): Text(error.message).foregroundStyle(.red)
            case .loading: ProgressView().controlSize(.small)
            case .idle: Text("Not connected yet").foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder private var connectionTab: some View {
        if account.kind == .amazonS3 {
            TextField("Endpoint:", text: $draft.endpoint, prompt: Text("Standard AWS endpoint"))
        } else {
            TextField("Endpoint:", text: $draft.endpoint)
        }
        InsecureConsentView(draft: $draft)
        LabeledContent("Region:") {
            ComboBox(text: $draft.region,
                     groups: [ComboSuggestionGroup(title: "", items: (["us-east-1", "auto"] + NewBucketRegions.all).map { ComboSuggestion(value: $0) })])
                .frame(width: 200)
        }
        LabeledContent("Addressing Style:") {
            VStack(alignment: .leading, spacing: 4) {
                Picker("", selection: $draft.addressingStyle) {
                    Text("Automatic").tag(AddressingStyle.automatic)
                    Text("Path-style").tag(AddressingStyle.path)
                    Text("Virtual-hosted-style").tag(AddressingStyle.virtualHosted)
                }
                .labelsHidden()
                .fixedSize()
                AddressingPreview(draft: draft)
            }
        }
        LabeledContent("Certificate:") {
            VStack(alignment: .leading, spacing: 4) {
                if case .insecure? = draft.security {
                    Toggle("Trust this server’s self-signed certificate", isOn: .constant(false)).disabled(true)
                    Text("Not applicable to HTTP connections.").font(.caption).foregroundStyle(.secondary)
                } else if let fingerprint = draft.trustedFingerprint {
                    Toggle("Trust this server’s self-signed certificate", isOn: .constant(true)).disabled(true)
                    Text("Trusted: SHA-256 \(Format.middleTruncated(fingerprint.uppercased(), max: 24))")
                        .font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary)
                        .help(fingerprint)
                    Button("Stop Trusting") { draft.trustedFingerprint = nil }
                } else {
                    Text("The system’s certificate trust is used.").foregroundStyle(.secondary)
                }
            }
        }
    }

    @ViewBuilder private var sshTab: some View {
        if let tunnel = AppModel.shared.session(account.id)?.tunnel, account.activeSSHTunnel != nil {
            LabeledContent("Status:") { TunnelStatusRow(tunnel: tunnel) }
        }
        SSHTunnelSection(draft: $draft.ssh, endpoint: draft.endpointURL, accountID: account.id, allowsForgettingHostKeys: true)
        if draft.ssh.enabled {
            LabeledContent("") {
                Text("The endpoint is resolved from the last SSH host, so internal names like minio.internal work.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if let problem = draft.ssh.problem {
                LabeledContent("") { Text(problem).font(.caption).foregroundStyle(.secondary) }
            }
        }
        LabeledContent("") {  // no “Test:” label, like the Account tab (review N3-4)
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Button("Test Connection") { test() }.disabled(testing || !draft.canSave)
                    if testing { ProgressView().controlSize(.small) }
                }
                if !stages.isEmpty { StageList(stages: stages) }
            }
        }
    }

    @ViewBuilder private var uploadsTab: some View {
        Text("Used when uploading to this account, unless a bucket has its own defaults.")
            .font(.callout).foregroundStyle(.secondary)
        UploadOptionsForm(options: $uploadOptions,
                          seenClasses: AppModel.shared.session(account.id)?.seenStorageClasses ?? [],
                          recentKeys: UploadDefaults.recentKMSKeys(accountID: account.id))
            .onChange(of: uploadOptions) { _, options in
                UploadDefaults.set(options == UploadOptions() ? nil : options, accountID: account.id)
            }
    }

    private func test() {
        testing = true
        stages = []
        let updated = draft.makeAccount(id: account.id)
        Task {
            let report = await ConnectionTester.run(account: updated, secret: changingSecret ? newSecret : nil,
                                                    sessionToken: draft.sessionToken.isEmpty ? nil : draft.sessionToken,
                                                    ssh: draft.ssh) { hopID, key in
                if let index = draft.ssh.hops.firstIndex(where: { $0.id == hopID }) { draft.ssh.hops[index].trustedHostKey = key }
            }
            let outcome = report.result
            testing = false
            stages = report.stages
            result = outcome
            if case .failure(let error) = outcome, case .untrustedCertificate(let cert) = error.kind { certificate = cert }
        }
    }

    private func save() {
        do {
            let updated = draft.makeAccount(id: account.id)
            try draft.saveExtraSecrets(accountID: account.id, to: AppModel.shared.secrets)
            SSHTunnelDraft.removeSecrets(ofRemovedHops: account.sshTunnel, new: updated.sshTunnel, accountID: account.id,
                                         from: AppModel.shared.secrets)
            try AppModel.shared.update(updated, newSecret: changingSecret ? newSecret : nil)
            draft.sessionToken = ""
            for index in draft.ssh.hops.indices {
                draft.ssh.hops[index].password = ""
                draft.ssh.hops[index].passphrase = ""
            }
            changingSecret = false
            newSecret = ""
            saveError = nil
            if let session = AppModel.shared.session(account.id) {
                AppModel.shared.listings.invalidate(accountID: account.id)
                session.invalidateConnection()
                Task {
                    // New SSH secrets after a failed sign-in: start the tunnel afresh.
                    if let tunnel = session.tunnel, tunnel.failure != nil { await tunnel.stop() }
                    await session.refreshBuckets()
                }
            }
        } catch {
            saveError = error.localizedDescription
        }
    }
}

/// Live tunnel state in Settings ▸ Accounts ▸ SSH Tunnel, with `Reconnect`.
struct TunnelStatusRow: View {
    let tunnel: AccountTunnel

    var body: some View {
        HStack(spacing: 6) {
            switch tunnel.state {
            case .disconnected:
                Text("Not connected — opens when the account is used").foregroundStyle(.secondary)
            case .connecting(let hop, let count):
                ProgressView().controlSize(.small)
                Text(count > 1 ? "Connecting via \(tunnel.firstHost)… (\(hop) of \(count))" : "Connecting via \(tunnel.firstHost)…")
            case .connected:
                Image(systemName: "network.badge.shield.half.filled").foregroundStyle(.secondary)
                Text("Connected via \(tunnel.viaLabel)")
            case .reconnecting(let attempt, _):
                ProgressView().controlSize(.small)
                Text("Reconnecting SSH tunnel… (attempt \(attempt))")
            case .failed(let failure):
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
                Text(AppError.fromTunnel(failure.error).message).lineLimit(2).help(failure.error.technicalDetails)
                Button("Reconnect") { tunnel.reconnect() }
            }
        }
    }
}
