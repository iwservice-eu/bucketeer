import AppKit
import BucketeerAccounts
import BucketeerCore
import BucketeerSSH
import SwiftUI

/// Editable account fields shared by the Add Account sheet and Settings ▸ Accounts.
struct AccountDraft: Equatable {
    var name = ""
    var kind: AccountKind = .minio
    var endpoint = ""
    var accessKeyID = ""
    var secret = ""
    var region = ""
    var addressingStyle: AddressingStyle = .automatic
    var allowHTTP = false
    var trustedFingerprint: String?
    var defaultBucket = ""
    var profileName: String?
    /// Optional STS session token for temporary keys (new value; empty = keep).
    var sessionToken = ""
    var ssh = SSHTunnelDraft()

    init() {}

    init(kind: AccountKind) {
        self.kind = kind
        region = kind == .otherS3Compatible ? "" : kind.defaultRegion
        addressingStyle = kind == .amazonS3 ? .automatic : .path
        name = switch kind {
        case .amazonS3: String(localized: "Amazon S3")
        case .minio: String(localized: "MinIO")
        case .otherS3Compatible: String(localized: "S3-Compatible")
        }
    }

    init(account: Account) {
        name = account.name
        kind = account.kind
        endpoint = account.endpointURL?.absoluteString ?? ""
        region = account.region
        addressingStyle = account.addressingStyle
        allowHTTP = account.allowsInsecureHTTP
        trustedFingerprint = account.trustedCertificateSHA256
        defaultBucket = account.defaultBucket ?? ""
        ssh = SSHTunnelDraft(configuration: account.sshTunnel)
        switch account.credentials {
        case .keychain(let id): accessKeyID = id
        case .awsProfile(let name): profileName = name
        }
    }

    /// `minio.example.com` → `https://minio.example.com`.
    var endpointURL: URL? {
        let trimmed = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let withScheme = trimmed.contains("://") ? trimmed : "https://" + trimmed
        guard let url = URL(string: withScheme), url.host != nil else { return nil }
        return url
    }

    var security: ConnectionSecurity? { endpointURL.map(ConnectionSecurity.classify) }

    func makeAccount(id: UUID = UUID()) -> Account {
        let credentials: AccountCredentialSource = profileName.map { .awsProfile(name: $0) }
            ?? .keychain(accessKeyID: accessKeyID.trimmingCharacters(in: .whitespaces))
        return Account(id: id, name: name.trimmingCharacters(in: .whitespaces), kind: kind, endpointURL: endpointURL,
                       region: region.trimmingCharacters(in: .whitespaces).isEmpty ? "us-east-1" : region.trimmingCharacters(in: .whitespaces),
                       addressingStyle: addressingStyle, allowsInsecureHTTP: allowHTTP,
                       trustedCertificateSHA256: trustedFingerprint, credentials: credentials,
                       defaultBucket: defaultBucket.isEmpty ? nil : defaultBucket,
                       sshTunnel: ssh.configuration)
    }

    var addressingProblem: String? {
        guard addressingStyle == .virtualHosted, let host = endpointURL?.host else { return nil }
        let isIP = host.contains(":") || host.split(separator: ".").allSatisfy { Int($0) != nil }
        return isIP ? String(localized: "Virtual-hosted style needs a DNS name, not an IP address.") : nil
    }

    var canSave: Bool {
        let account = makeAccount()
        return account.validate().isEmpty && addressingProblem == nil
            && (profileName != nil || (!accessKeyID.isEmpty))
            && (kind == .amazonS3 || endpointURL != nil)
            && ssh.problem == nil
    }

    /// Writes the typed secrets that belong next to the account (session token, SSH passwords / passphrases).
    func saveExtraSecrets(accountID: UUID, to secrets: any SecretStore) throws {
        if profileName == nil, !sessionToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            try secrets.setSecret(sessionToken.trimmingCharacters(in: .whitespacesAndNewlines),
                                  for: SecretKey(accountID: accountID, kind: .sessionToken))
        }
        try ssh.saveSecrets(accountID: accountID, to: secrets)
    }
}

/// Live preview of the URL actually used (spec 9.3).
struct AddressingPreview: View {
    var draft: AccountDraft

    var body: some View {
        let account = draft.makeAccount()
        let endpoint = account.endpoint
        let style = endpoint.resolvedStyle(for: "bucket")
        let url = endpoint.url(bucket: "bucket", key: "key").absoluteString
        let styleName = style == .virtualHosted ? String(localized: "virtual-hosted style") : String(localized: "path-style")
        if let problem = draft.addressingProblem {
            Label(problem, systemImage: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(.red)
        } else {
            Text(draft.addressingStyle == .automatic
                 ? String(localized: "Automatic uses \(styleName) for this server: \(url)")
                 : String(localized: "Requests go to \(url)"))
                .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
        }
    }
}

/// HTTP warning and consent (spec 9.4).
struct InsecureConsentView: View {
    @Binding var draft: AccountDraft

    var body: some View {
        if case .insecure? = draft.security, draft.ssh.enabled, let last = draft.ssh.hops.last {
            NoteBox(style: .neutral, systemImage: "lock.open") {
                Text("Encrypted by SSH up to “\(last.host.isEmpty ? String(localized: "the SSH host") : last.host)”, unencrypted from there to the endpoint.")
                    .font(.callout).fixedSize(horizontal: false, vertical: true)
            }
        } else if case .insecure(let scope)? = draft.security {
            switch scope {
            case .remote:
                NoteBox(style: .warning) {
                    Text("This connection is not encrypted").fontWeight(.semibold)
                    Text("Data and request details are sent in the clear and can be read or modified by others on the network. Use only on networks you trust. Your secret key itself is not transmitted.")
                        .font(.callout).fixedSize(horizontal: false, vertical: true)
                    Toggle("Allow unencrypted connection (HTTP) for this account", isOn: $draft.allowHTTP)
                }
            case .privateNetwork:
                NoteBox(style: .neutral, systemImage: "lock.open") {
                    Text("Unencrypted connection on your local network.").font(.callout)
                    Toggle("Allow unencrypted connection (HTTP) for this account", isOn: $draft.allowHTTP)
                }
            case .loopback:
                NoteBox(style: .neutral, systemImage: "lock.open") {
                    Text("Unencrypted connection to this Mac.").font(.callout)
                    Toggle("Allow unencrypted connection (HTTP) for this account", isOn: $draft.allowHTTP)
                }
            }
        }
    }
}

/// “Add Account”: type picker → form (or Import from ~/.aws) (spec 9.2).
struct AddAccountSheet: View {
    enum Step { case type, form, importProfiles }

    let startWithImport: Bool
    @State private var step: Step = .type
    @State private var kind: AccountKind = .minio
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Group {
            switch step {
            case .type:
                TypePicker(kind: $kind, onImport: { step = .importProfiles }, onContinue: { step = .form }, onCancel: { dismiss() })
            case .form:
                AccountFormView(kind: kind, onBack: { step = .type }, onDone: { dismiss() })
            case .importProfiles:
                ImportProfilesView(onBack: { step = .type }, onDone: { dismiss() })
            }
        }
        .onAppear {
            if startWithImport { step = .importProfiles }
            #if DEBUG
            if SSHDebugHooks.addAccount != nil { kind = .minio; step = .form }
            #endif
        }
    }
}

/// Chevron + title that expands a group of form rows (keeps the rows in the form's label column).
struct DisclosureToggle: View {
    let title: String
    @Binding var isExpanded: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button {
            if reduceMotion { isExpanded.toggle() } else { withAnimation(.easeInOut(duration: 0.15)) { isExpanded.toggle() } }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .rotationEffect(.degrees(isExpanded ? 90 : 0))
                    .frame(width: 12)
                Text(title)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityValue(isExpanded ? String(localized: "Expanded") : String(localized: "Collapsed"))
    }
}

private struct TypePicker: View {
    @Binding var kind: AccountKind
    var onImport: () -> Void
    var onContinue: () -> Void
    var onCancel: () -> Void
    @State private var choice = "minio"

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Add Account").font(.headline)
            Text("The type only sets defaults (endpoint, addressing style, region). Every account speaks the same S3 API.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            VStack(spacing: 0) {
                row("amazonS3", "Amazon S3", "Access keys or an AWS profile", "cloud")
                Divider()
                row("minio", "MinIO", "Self-hosted server — path-style, region us-east-1", "server.rack")
                Divider()
                row("otherS3Compatible", "Other S3-Compatible", "Cloudflare R2, Backblaze B2, Wasabi, Ceph, …", "externaldrive.connected.to.line.below")
                Divider()
                row("import", "Import from ~/.aws…", profileCountText, "person.text.rectangle")
            }
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color(nsColor: .separatorColor)))
            HStack {
                Spacer()
                Button("Cancel", role: .cancel, action: onCancel).keyboardShortcut(.cancelAction)
                Button("Continue") {
                    if choice == "import" { onImport() } else {
                        kind = AccountKind(rawValue: choice) ?? .minio
                        onContinue()
                    }
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 480)
    }

    private var profileCountText: String {
        guard let directory = try? AppModel.shared.folderAccess.url(for: .awsProfiles),
              let file = try? AWSConfigFile.load(directory: directory) else {
            return String(localized: "Linked, keys aren’t copied")
        }
        let count = file.profileNames.count
        return String(localized: "\(count) profiles found — linked, keys aren’t copied")
    }

    private func row(_ id: String, _ title: String, _ subtitle: String, _ symbol: String) -> some View {
        Button { choice = id } label: {
            HStack(spacing: 12) {
                Image(systemName: symbol).font(.title2).frame(width: 30)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                    Text(subtitle).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if choice == id { Image(systemName: "checkmark").foregroundStyle(Color.accentColor) }
            }
            .padding(10)
            .contentShape(Rectangle())
            .background(choice == id ? Color.accentColor.opacity(0.12) : .clear)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(choice == id ? .isSelected : [])
    }
}

/// The per-type form with Test Connection (spec 9.2).
private struct AccountFormView: View {
    let kind: AccountKind
    var onBack: () -> Void
    var onDone: () -> Void
    @State private var draft: AccountDraft
    @State private var accountID = UUID()
    @State private var showAdvanced = false
    @State private var showMoreOptions = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var testing = false
    @State private var result: ConnectionTestResult?
    @State private var stages: [ConnectionTestStage] = []
    @State private var showDetails = false
    @State private var confirmAddAnyway = false
    @State private var certificate: UntrustedCertificate?
    @State private var saveError: String?

    init(kind: AccountKind, onBack: @escaping () -> Void, onDone: @escaping () -> Void) {
        self.kind = kind
        self.onBack = onBack
        self.onDone = onDone
        var initial = AccountDraft(kind: kind)
        #if DEBUG
        if let debug = SSHDebugHooks.addAccount { debug.apply(to: &initial) }
        #endif
        _draft = State(initialValue: initial)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.headline)
                Text(draft.ssh.enabled ? "Access keys, SSH passwords and passphrases are stored in your login keychain."
                                       : "Access keys are stored in your login keychain.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            ScrollViewReader { proxy in
            ScrollView {
            Form {
                TextField("Name:", text: $draft.name)
                if kind != .amazonS3 {
                    TextField("Endpoint:", text: $draft.endpoint, prompt: Text(kind == .minio ? "http://localhost:9000" : "https://s3.example.com"))
                        .onChange(of: draft.endpoint) { _, _ in endpointChanged() }
                    if draft.ssh.enabled {
                        LabeledContent("") {
                            Text("Resolved from the SSH host, so internal names like minio.internal work.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    InsecureConsentView(draft: $draft)
                }
                TextField("Access Key ID:", text: $draft.accessKeyID)
                    .onChange(of: draft.accessKeyID) { _, value in detectCSVPaste(value) }
                SecureField("Secret Access Key:", text: $draft.secret)
                if kind == .amazonS3 {
                    DisclosureGroup("Advanced — endpoint, region, addressing style", isExpanded: $showAdvanced) {
                        advancedFields
                    }
                } else {
                    advancedFields
                }
                // Rarely needed fields stay collapsed so the SSH host fields fit without scrolling (review N1-1).
                // A disclosure row in the control column, with the rows as plain form rows below it: inside a
                // `DisclosureGroup` the form lost its label column.
                LabeledContent("") {
                    DisclosureToggle(title: String(localized: "More Options"), isExpanded: $showMoreOptions)
                }
                if showMoreOptions { moreOptionsFields }
                SSHTunnelSection(draft: $draft.ssh, endpoint: draft.endpointURL, accountID: nil) {
                    // Ticking the checkbox, `+` or picking a host scrolls the selected host's fields into view (review N1-1).
                    if reduceMotion {
                        proxy.scrollTo(SSHTunnelSection.hopFieldsAnchor, anchor: .bottom)
                    } else {
                        withAnimation(.easeInOut(duration: 0.2)) { proxy.scrollTo(SSHTunnelSection.hopFieldsAnchor, anchor: .bottom) }
                    }
                }
            }
            .padding(.trailing, draft.ssh.enabled ? 16 : 0)  // clear of the permanent (legacy, 15 pt) scroller
            .background { if draft.ssh.enabled { PersistentScroller() } }
            }
            // Long forms (SSH tunnel with jump hosts) scroll instead of outgrowing the window; the indicator
            // stays visible so the continuation below is obvious (review N1-1).
            .scrollIndicators(draft.ssh.enabled ? .visible : .automatic)
            // With the stage list shown the form gives up room, so the sheet stays within the 680 pt default window.
            .frame(height: draft.ssh.enabled ? (stages.isEmpty ? 520 : 450) : nil)
            .fixedSize(horizontal: false, vertical: !draft.ssh.enabled)
            }
            .onChange(of: draft.ssh.enabled) { _, _ in endpointChanged() }
            if let problem = draft.ssh.problem, draft.ssh.hops.contains(where: { !$0.host.isEmpty }) {
                Text(problem).font(.caption).foregroundStyle(.secondary)
            }
            if !stages.isEmpty { StageList(stages: stages) }
            if let saveError { Text(saveError).font(.caption).foregroundStyle(.red) }
            footer
        }
        .padding(20)
        .frame(width: draft.ssh.enabled ? 600 : 540)
        .sheet(item: $certificate) { cert in
            TrustCertificateSheet(accountID: nil, certificate: cert, onTrustFingerprint: { fingerprint in
                draft.trustedFingerprint = fingerprint
                test()
            })
        }
        .alert("Couldn’t connect to the server", isPresented: $confirmAddAnyway) {
            Button("Add Anyway") { save() }
            Button("Go Back", role: .cancel) {}
        } message: {
            if case .failure(let error)? = result { Text(error.message) }
        }
        .onAppear {
            endpointChanged()
            #if DEBUG
            if let debug = SSHDebugHooks.addAccount {
                showMoreOptions = debug.moreOptions
                if let delay = debug.tickTunnelAfter {
                    Task {
                        try? await Task.sleep(for: .seconds(delay))
                        draft.ssh.enabled = true
                    }
                }
            }
            if let debug = SSHDebugHooks.addAccount, debug.test || debug.add {
                Task {
                    try? await Task.sleep(for: .seconds(2))
                    if debug.add { addAccount() } else { test() }
                }
            }
            #endif
        }
    }

    private var title: String {
        switch kind {
        case .amazonS3: String(localized: "Add Amazon S3 Account")
        case .minio: String(localized: "Add MinIO Account")
        case .otherS3Compatible: String(localized: "Add S3-Compatible Account")
        }
    }

    @ViewBuilder private var advancedFields: some View {
        if kind == .amazonS3 {
            TextField("Endpoint:", text: $draft.endpoint, prompt: Text("Standard AWS endpoint"))
                .onChange(of: draft.endpoint) { _, _ in endpointChanged() }
            InsecureConsentView(draft: $draft)
        }
        LabeledContent("Region:") {
            VStack(alignment: .leading, spacing: 2) {
                ComboBox(text: $draft.region,
                         groups: [ComboSuggestionGroup(title: "", items: (["us-east-1", "auto"] + NewBucketRegions.all).map { ComboSuggestion(value: $0) })],
                         placeholder: "us-east-1")
                    .frame(width: 200)
                if kind == .minio {
                    Text("MinIO default — change only if the server sets one.").font(.caption).foregroundStyle(.secondary)
                } else if kind == .otherS3Compatible {
                    Text("Empty uses us-east-1. Cloudflare R2 uses “auto”.").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        LabeledContent("Addressing Style:") {
            VStack(alignment: .leading, spacing: 4) {
                Picker("Addressing Style", selection: $draft.addressingStyle) {
                    Text("Automatic").tag(AddressingStyle.automatic)
                    Text("Path-style").tag(AddressingStyle.path)
                    Text("Virtual-hosted-style").tag(AddressingStyle.virtualHosted)
                }
                .labelsHidden()
                .fixedSize()
                AddressingPreview(draft: draft)
            }
        }
        if !isHTTP { certificateRow }
    }

    private var isHTTP: Bool {
        if case .insecure? = draft.security { return true }
        return false
    }

    /// `More Options`: session token, default bucket, and the certificate row when the endpoint is HTTP
    /// (the control is disabled then anyway).
    @ViewBuilder private var moreOptionsFields: some View {
        if isHTTP { certificateRow }
        SecureField("Session Token:", text: $draft.sessionToken, prompt: Text("Optional — for temporary keys"))
        TextField("Default Bucket:", text: $draft.defaultBucket, prompt: Text("Optional — for keys that can’t list buckets"))
    }

    private var certificateRow: some View {
        LabeledContent("Certificate:") {
            VStack(alignment: .leading, spacing: 2) {
                Toggle("Trust this server’s self-signed certificate",
                       isOn: Binding(get: { draft.trustedFingerprint != nil }, set: { if !$0 { draft.trustedFingerprint = nil } }))
                    .disabled(draft.trustedFingerprint == nil)
                if isHTTP {
                    Text("Not applicable to HTTP connections.").font(.caption).foregroundStyle(.secondary)
                } else if draft.trustedFingerprint == nil {
                    Text("You’ll be asked when the server presents a certificate this Mac doesn’t trust.").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    private var footer: some View {
        HStack(spacing: 8) {
            Button(action: { NSHelpManager.shared.openHelpAnchor("accounts", inBook: nil) }) { Image(systemName: "questionmark") }
                .buttonStyle(.bordered)
                .clipShape(Circle())
                .accessibilityLabel("Help")
            resultView
            Spacer()
            Button("Test Connection") { test() }.disabled(testing || !draft.canSave)
            Button("Back", action: onBack)
            Button("Add Account") { addAccount() }
                .keyboardShortcut(.defaultAction)
                .disabled(!draft.canSave || testing)
        }
    }

    @ViewBuilder private var resultView: some View {
        if testing {
            ProgressView().controlSize(.small)
            Text("Connecting…").font(.callout).foregroundStyle(.secondary)
        } else if let result, !stages.isEmpty {
            // The stage list above already carries the full message and Show Details (review N2-2).
            switch result {
            case .success:
                Label("Connected", systemImage: "checkmark.circle.fill").foregroundStyle(.green).font(.callout).lineLimit(1)
            case .failure:
                Label("Connection failed", systemImage: "xmark.octagon.fill").foregroundStyle(.red).font(.callout).lineLimit(1)
            }
        } else if let result {
            switch result {
            case .success(let text):
                Label(text, systemImage: "checkmark.circle.fill").foregroundStyle(.green).font(.callout).lineLimit(1)
            case .failure(let error):
                Label(error.message, systemImage: "xmark.octagon.fill")
                    .foregroundStyle(.red).font(.callout).lineLimit(2)
                    .help(error.details)
                Button("Show Details") { showDetails = true }
                    .buttonStyle(.link).font(.callout)
                    .popover(isPresented: $showDetails) { ErrorDetailsView(details: error.details.isEmpty ? error.message : error.details).padding().frame(width: 420) }
            }
        }
    }

    private func endpointChanged() {
        if draft.ssh.enabled, case .insecure? = draft.security {
            // Through a tunnel the note is neutral and no consent checkbox is shown (spec 9.4).
            draft.allowHTTP = true
        } else if let security = draft.security, case .insecure = security {
            if security.consentPreTicked && !draft.allowHTTP { draft.allowHTTP = true }
        } else {
            draft.allowHTTP = false
        }
    }

    /// Pasting “AccessKeyId,SecretAccessKey” from a console CSV fills both fields.
    private func detectCSVPaste(_ value: String) {
        let lines = value.split(whereSeparator: \.isNewline)
        guard let last = lines.last else { return }
        let parts = last.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        if parts.count >= 2, parts[0].count >= 16, !parts[0].contains(" ") {
            draft.accessKeyID = parts[parts.count - 2]
            draft.secret = parts[parts.count - 1]
        }
    }

    private func test(then: (@MainActor (ConnectionTestResult) -> Void)? = nil) {
        testing = true
        stages = []
        let account = draft.makeAccount(id: accountID)
        let secret = draft.secret
        Task {
            let report = await ConnectionTester.run(account: account, secret: secret, sessionToken: draft.sessionToken,
                                                    ssh: draft.ssh) { hopID, key in
                if let index = draft.ssh.hops.firstIndex(where: { $0.id == hopID }) { draft.ssh.hops[index].trustedHostKey = key }
            }
            let outcome = report.result
            testing = false
            stages = report.stages
            result = outcome
            if case .failure(let error) = outcome, case .untrustedCertificate(let cert) = error.kind {
                certificate = cert
                return
            }
            then?(outcome)
        }
    }

    private func addAccount() {
        test { outcome in
            switch outcome {
            case .success: save()
            case .failure: confirmAddAnyway = true
            }
        }
    }

    private func save() {
        do {
            try draft.saveExtraSecrets(accountID: accountID, to: AppModel.shared.secrets)
            try AppModel.shared.add(draft.makeAccount(id: accountID), secret: draft.secret)
            onDone()
        } catch {
            saveError = String(localized: "The access key couldn’t be saved to your keychain (\(error.localizedDescription)).")
        }
    }
}

enum NewBucketRegions {
    static let all = ["us-east-2", "us-west-1", "us-west-2", "eu-west-1", "eu-west-2", "eu-west-3", "eu-central-1",
                      "eu-central-2", "eu-north-1", "ap-southeast-1", "ap-southeast-2", "ap-northeast-1"]
}

extension UntrustedCertificate: Identifiable {
    public var id: String { sha256 }
}

// MARK: - Import from ~/.aws

private struct ImportProfilesView: View {
    var onBack: () -> Void
    var onDone: () -> Void
    @State private var rows: [ProfileRow] = []
    @State private var granted = AppModel.shared.isGranted(.awsProfiles)
    @State private var showExplain = false
    @State private var loadError: String?

    struct ProfileRow: Identifiable {
        var id: String { name }
        var name: String
        var type: String
        var region: String
        var unsupported: String?
        var endpoint: URL?
        var addressing: AddressingStyle?
        var selected: Bool
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Import from ~/.aws").font(.headline)
            if !granted {
                ContentUnavailableView {
                    Label("Needs Access", systemImage: "lock.shield")
                } description: {
                    Text("Bucketeer needs access to ~/.aws to list your profiles.")
                } actions: {
                    Button("Grant Access…") { showExplain = true }.accessibilityLabel("Grant access to the .aws folder")
                }
                .frame(height: 220)
            } else {
                Table($rows) {
                    TableColumn("") { $row in
                        Toggle("", isOn: $row.selected).labelsHidden().disabled(row.unsupported != nil)
                    }
                    .width(24)
                    TableColumn("Profile") { $row in
                        Text(row.name).foregroundStyle(row.unsupported == nil ? .primary : .secondary)
                    }
                    TableColumn("Type") { $row in
                        Text(row.unsupported ?? row.type).foregroundStyle(row.unsupported == nil ? .primary : .secondary)
                            .help(row.unsupported ?? row.type)
                    }
                    .width(min: 160, ideal: 220)
                    TableColumn("Region") { $row in Text(row.region) }.width(90)
                }
                .frame(height: 220)
                if let loadError { Text(loadError).font(.caption).foregroundStyle(.red) }
                Text("Profiles stay linked to ~/.aws. Bucketeer reads them when needed and never copies the keys.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("Back", action: onBack)
                Button("Import") { importSelected() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!rows.contains { $0.selected })
            }
        }
        .padding(20)
        .frame(width: 600)
        .sheet(isPresented: $showExplain) {
            GrantAccessSheet(purpose: .awsProfiles) { ok in
                granted = ok || AppModel.shared.isGranted(.awsProfiles)
                if granted { load() }
            }
        }
        .onAppear { if granted { load() } }
    }

    private func load() {
        do {
            let directory = try AppModel.shared.folderAccess.url(for: .awsProfiles)
            let file = try AWSConfigFile.load(directory: directory)
            let resolver = ProfileResolver(file: file)
            let existing = Set(AppModel.shared.accounts.compactMap { account -> String? in
                if case .awsProfile(let name) = account.credentials { return name }
                return nil
            })
            rows = file.profileNames.map { name in
                let profile = file.profiles[name]
                let source = resolver.resolve(name)
                var type = ""
                var unsupported: String?
                switch source {
                case .staticKeys: type = String(localized: "Access keys")
                case .sso: type = String(localized: "IAM Identity Center (SSO)")
                case .assumeRole:
                    type = String(localized: "Assume role via “\(profile?["source_profile"] ?? "")”")
                case .unsupported(let reason):
                    switch reason {
                    case .mfa: unsupported = String(localized: "Requires MFA — not supported yet")
                    case .credentialProcess: unsupported = String(localized: "Uses credential_process — not supported yet")
                    case .webIdentity: unsupported = String(localized: "Uses web identity — not supported")
                    default: unsupported = reason.description
                    }
                }
                return ProfileRow(name: name, type: type, region: profile?.region ?? "us-east-1", unsupported: unsupported,
                                  endpoint: profile?.endpointURL, addressing: profile?.addressingStyle,
                                  selected: unsupported == nil && !existing.contains(name))
            }
        } catch {
            loadError = AppError.from(error).message
        }
    }

    private func importSelected() {
        for row in rows where row.selected {
            let security = row.endpoint.map(ConnectionSecurity.classify)
            let account = Account(name: row.name, kind: .amazonS3, endpointURL: row.endpoint, region: row.region,
                                  addressingStyle: row.addressing ?? .automatic,
                                  allowsInsecureHTTP: security?.consentPreTicked ?? false,
                                  credentials: .awsProfile(name: row.name))
            try? AppModel.shared.add(account, secret: nil)
        }
        onDone()
    }
}

/// Test Connection stages (`SSH 1: …`, `SSH 2: …`, `S3: …`), each failure with `Show Details`.
struct StageList: View {
    let stages: [ConnectionTestStage]
    @State private var detailsFor: ConnectionTestStage.ID?

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            ForEach(stages) { stage in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: symbol(stage.status))
                        .foregroundStyle(color(stage.status))
                        .imageScale(.small)
                        .accessibilityHidden(true)
                    Text(stage.text)
                        .foregroundStyle(stage.status == .notTested ? .secondary : .primary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                    if stage.status == .failed, !stage.details.isEmpty {
                        Button("Show Details") { detailsFor = stage.id }
                            .buttonStyle(.link)
                            .popover(isPresented: Binding(get: { detailsFor == stage.id }, set: { if !$0 { detailsFor = nil } })) {
                                ErrorDetailsView(details: stage.details).padding().frame(width: 420)
                            }
                    }
                }
                .font(.callout)
                .accessibilityElement(children: .combine)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.secondary.opacity(0.07), in: RoundedRectangle(cornerRadius: 8))
    }

    private func symbol(_ status: ConnectionTestStage.Status) -> String {
        switch status {
        case .succeeded: "checkmark.circle.fill"
        case .failed: "xmark.octagon.fill"
        case .notTested: "minus.circle"
        }
    }

    private func color(_ status: ConnectionTestStage.Status) -> Color {
        switch status {
        case .succeeded: .green
        case .failed: .red
        case .notTested: .secondary
        }
    }
}
