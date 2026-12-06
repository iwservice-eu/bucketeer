import AppKit
import BucketeerAccounts
import BucketeerCore
import SwiftUI

/// Routes `BrowserSheet` to its view.
struct BrowserSheetView: View {
    let sheet: BrowserSheet
    let browser: BrowserState

    var body: some View {
        switch sheet {
        case .goToPath: GoToPathSheet(browser: browser)
        case .newBucket(let id): NewBucketSheet(browser: browser, accountID: id)
        case .addBucketByName(let id): AddBucketByNameSheet(browser: browser, accountID: id)
        case .addAccount(let startWithImport): AddAccountSheet(startWithImport: startWithImport)
        case .deleteBucket(let ref): DeleteBucketSheet(browser: browser, ref: ref)
        case .operation(let op): OperationSheet(operation: op)
        case .archived(let item): ArchivedSheet(item: item, browser: browser)
        case .errorDetails(let error): ErrorSheet(error: error)
        case .uploadOptions(let urls): UploadOptionsSheet(browser: browser, urls: urls)
        case .trustCertificate(let id, let certificate): TrustCertificateSheet(accountID: id, certificate: certificate, onTrust: {
            browser.refresh()
        })
        case .grantAccess(let purpose): GrantAccessSheet(purpose: purpose) { _ in }
        }
    }
}

// MARK: - Go to Path

private struct GoToPathSheet: View {
    let browser: BrowserState
    @State private var text = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Go to Path").font(.headline)
            TextField("s3://bucket/prefix/", text: $text)
                .font(.system(.body, design: .monospaced))
                .textFieldStyle(.roundedBorder)
                .frame(width: 420)
                .onSubmit(go)
            Text("Accepts s3://bucket/prefix/, bucket/prefix, an object URL or a path relative to the current folder.")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Go", action: go).keyboardShortcut(.defaultAction).disabled(text.isEmpty)
            }
        }
        .padding(20)
        .onAppear { text = browser.location.map { "s3://\($0.bucket)/\($0.prefix)" } ?? "" }
    }

    private func go() {
        guard let accountID = browser.location?.accountID ?? AppModel.shared.accounts.first?.id,
              let parsed = PathParser.parse(text, currentBucket: browser.location?.bucket, currentPrefix: browser.location?.prefix ?? "") else { return }
        browser.navigate(to: Location(accountID: accountID, bucket: parsed.bucket, prefix: parsed.prefix))
        dismiss()
    }
}

// MARK: - Buckets

enum BucketNameRules {
    /// S3 bucket naming rules, checked live (spec 5.4).
    static func problem(_ name: String) -> String? {
        if name.isEmpty { return nil }
        if name.count < 3 || name.count > 63 { return String(localized: "Bucket names must be 3–63 characters long.") }
        let allowed = Set("abcdefghijklmnopqrstuvwxyz0123456789.-")
        if !name.allSatisfy({ allowed.contains($0) }) { return String(localized: "Use only lowercase letters, numbers, dots and hyphens.") }
        if let first = name.first, let last = name.last, !(first.isLetter || first.isNumber) || !(last.isLetter || last.isNumber) {
            return String(localized: "Bucket names must begin and end with a letter or number.")
        }
        if name.contains("..") { return String(localized: "Bucket names can’t contain two adjacent dots.") }
        if name.split(separator: ".").count == 4, name.split(separator: ".").allSatisfy({ Int($0) != nil }) {
            return String(localized: "Bucket names can’t look like an IP address.")
        }
        return nil
    }
}

private struct NewBucketSheet: View {
    let browser: BrowserState
    @State var accountID: UUID?
    @State private var name = ""
    @State private var region = ""
    @State private var versioning = false
    @State private var error: AppError?
    @State private var working = false
    @Environment(\.dismiss) private var dismiss

    init(browser: BrowserState, accountID: UUID?) {
        self.browser = browser
        _accountID = State(initialValue: accountID)
    }

    var body: some View {
        let account = accountID.flatMap { AppModel.shared.account($0) }
        VStack(alignment: .leading, spacing: 14) {
            Text("New Bucket").font(.headline)
            Form {
                TextField("Name:", text: $name)
                if let problem = BucketNameRules.problem(name) {
                    Text(problem).font(.caption).foregroundStyle(.red)
                } else if name.contains("."), let account, account.endpoint.isTLS, account.endpoint.resolvedStyle(for: "a") != .path {
                    Text("Names with dots can’t use virtual-hosted HTTPS; path-style will be used.").font(.caption).foregroundStyle(.secondary)
                }
                Picker("Account:", selection: $accountID) {
                    ForEach(AppModel.shared.accounts) { Text($0.name).tag(Optional($0.id)) }
                }
                LabeledContent("Region:") {
                    ComboBox(text: $region, groups: [ComboSuggestionGroup(title: "", items: Self.regions.map { ComboSuggestion(value: $0) })],
                             placeholder: account?.region ?? "Server default")
                        .frame(width: 220)
                }
                Toggle("Enable versioning", isOn: $versioning)
            }
            if let error {
                NoteBox(style: .error) {
                    Text(error.message)
                    if !error.details.isEmpty { Text(error.details).font(.caption).textSelection(.enabled) }
                }
            }
            HStack {
                if working { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Create") { create() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(name.isEmpty || BucketNameRules.problem(name) != nil || accountID == nil || working)
            }
        }
        .padding(20)
        .frame(width: 440)
        .onAppear { region = account?.region ?? "" }
    }

    static let regions = ["us-east-1", "us-east-2", "us-west-1", "us-west-2", "eu-west-1", "eu-west-2", "eu-west-3",
                          "eu-central-1", "eu-central-2", "eu-north-1", "ap-southeast-1", "ap-southeast-2", "ap-northeast-1", "auto"]

    private func create() {
        guard let accountID else { return }
        working = true
        Task {
            do {
                try await browser.createBucket(accountID: accountID, name: name, region: region, enableVersioning: versioning)
                dismiss()
            } catch {
                self.error = AppError.from(error)
            }
            working = false
        }
    }
}

private struct AddBucketByNameSheet: View {
    let browser: BrowserState
    let accountID: UUID
    @State private var name = ""
    @State private var error: AppError?
    @State private var working = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Add Bucket by Name").font(.headline)
            Text("For access keys that can’t list buckets. The bucket is remembered for this account.")
                .font(.callout).foregroundStyle(.secondary)
            TextField("Bucket name", text: $name).textFieldStyle(.roundedBorder).frame(width: 360)
            if let error { NoteBox(style: .error) { Text(error.message) } }
            HStack {
                if working { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Add") { add() }.keyboardShortcut(.defaultAction).disabled(name.isEmpty || working)
            }
        }
        .padding(20)
    }

    private func add() {
        guard let session = AppModel.shared.session(accountID) else { return }
        working = true
        Task {
            do {
                let connection = try session.connection()
                let head = try await connection.client.headBucket(name)
                if let region = head.region { session.bucketRegions[name] = region }
                session.addManualBucket(name)
                browser.openBucket(BucketRef(accountID: accountID, bucket: name))
                dismiss()
            } catch {
                let appError = session.appError(error)
                if appError.kind == .accessDenied {
                    // HeadBucket may be denied while listing works — remember it anyway.
                    session.addManualBucket(name)
                    browser.openBucket(BucketRef(accountID: accountID, bucket: name))
                    dismiss()
                } else {
                    self.error = appError
                }
            }
            working = false
        }
    }
}

/// The only confirmation that requires typing the name (spec 5.4).
private struct DeleteBucketSheet: View {
    let browser: BrowserState
    let ref: BucketRef
    @State private var typed = ""
    @State private var error: AppError?
    @State private var working = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Delete bucket “\(ref.bucket)”?", systemImage: "exclamationmark.triangle.fill")
                .font(.headline).symbolRenderingMode(.multicolor)
            Text("This can’t be undone. Type the bucket name to confirm.").fixedSize(horizontal: false, vertical: true)
            TextField(ref.bucket, text: $typed).textFieldStyle(.roundedBorder)
            if let error {
                NoteBox(style: .error) {
                    Text(error.code == "BucketNotEmpty" ? String(localized: "“\(ref.bucket)” isn’t empty. Delete its objects first, then delete the bucket.") : error.message)
                }
            }
            HStack {
                if working { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Delete Bucket", role: .destructive) {
                    working = true
                    Task {
                        do { try await browser.deleteBucket(ref); dismiss() } catch { self.error = AppError.from(error) }
                        working = false
                    }
                }
                .disabled(typed != ref.bucket || working)
            }
        }
        .padding(20)
        .frame(width: 420)
    }
}

// MARK: - Operation confirmation / large operation (spec 5.1, 5.2, 5.7)

private struct OperationSheet: View {
    @Bindable var operation: OperationConfirmation
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        let counter = operation.counter
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 12) {
                // Non-destructive confirmations use a neutral folder symbol, not a question mark (review N2-5).
                Group {
                    if operation.isIrreversible {
                        Image(systemName: "exclamationmark.triangle.fill").symbolRenderingMode(.multicolor)
                    } else {
                        Image(systemName: "folder").foregroundStyle(.secondary)
                    }
                }
                .font(.largeTitle)
                .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 6) {
                    Text(operation.title).font(.headline).fixedSize(horizontal: false, vertical: true)
                    Text(operation.explanation).fixedSize(horizontal: false, vertical: true)
                }
            }
            if operation.isLarge {
                Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 6) {
                    GridRow {
                        Text("Objects").foregroundStyle(.secondary)
                        Text(counter.isComplete ? Format.count(counter.objects) : String(localized: "at least \(Format.count(counter.objects))…"))
                            .monospacedDigit()
                    }
                    GridRow {
                        Text("Total size").foregroundStyle(.secondary)
                        Text(counter.isComplete ? Format.size(counter.bytes) : String(localized: "at least \(Format.size(counter.bytes))…"))
                            .monospacedDigit()
                    }
                    GridRow {
                        Text("Estimated requests").foregroundStyle(.secondary)
                        Text("≈ \(Format.count(operation.estimatedRequests.count)) (\(operation.estimatedRequests.breakdown))")
                            .monospacedDigit()
                    }
                }
                .padding(10)
                .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                HStack(spacing: 4) {
                    Text("Your storage provider may charge for requests. You can pause or stop it in Transfers.")
                    Button("Change…") {
                        AppModel.shared.settingsTab = .general
                        openSettings()
                    }
                    .buttonStyle(.link)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            } else if !counter.isComplete {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("Counting items… \(Format.count(counter.objects))").monospacedDigit().foregroundStyle(.secondary)
                }
            }
            if let error = counter.error {
                Text(error.message).font(.caption).foregroundStyle(.red)
            }
            HStack {
                if operation.isLarge && !counter.isComplete { ProgressView().controlSize(.small) }
                Spacer()
                if operation.isIrreversible {
                    // Spec 5.1 (review P1-7): Cancel is the default (Return and Esc), Delete is visibly destructive.
                    Button("Cancel", role: .cancel) {
                        counter.cancel()
                        dismiss()
                    }
                    .keyboardShortcut(.defaultAction)
                    Button(role: .destructive) {
                        operation.perform(operation)
                        dismiss()
                    } label: {
                        Text(operation.verb).foregroundStyle(.red)
                    }
                    .disabled(counter.error != nil)
                } else {
                    Button("Cancel", role: .cancel) {
                        counter.cancel()
                        dismiss()
                    }
                    .keyboardShortcut(.cancelAction)
                    Button(operation.verb) {
                        operation.perform(operation)
                        dismiss()
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(counter.error != nil || (!counter.isComplete && !operation.isLarge))
                }
            }
        }
        .padding(20)
        .frame(width: 460)
        .onExitCommand {
            counter.cancel()
            dismiss()
        }
    }
}

// MARK: - Archived

private struct ArchivedSheet: View {
    let item: BrowserItem
    let browser: BrowserState
    @State private var showDetails = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("“\(item.name)” is archived and can’t be downloaded yet", systemImage: "archivebox")
                .font(.headline)
            Text("It’s stored in \(S3StorageClass.displayName(item.storageClass ?? "GLACIER")) and has to be restored first. Bucketeer can’t restore archived objects yet — use your provider’s console or CLI.")
                .fixedSize(horizontal: false, vertical: true)
            DisclosureGroup("Show Details", isExpanded: $showDetails) {
                Text("InvalidObjectState — storage class \(item.storageClass ?? "")").font(.system(.caption, design: .monospaced)).textSelection(.enabled)
            }
            HStack {
                Button("Copy S3 URI") { browser.copyS3URIs([item]) }
                Spacer()
                Button("OK") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 440)
    }
}

// MARK: - Upload options (spec 6.7)

struct UploadOptionsForm: View {
    /// `.columns`: label column of a sheet (“Storage Class:”). `.grouped`: rows of a grouped form, labels
    /// without colons, controls right-aligned (Bucket Settings ▸ General, review N2-6).
    enum Style { case columns, grouped }

    @Binding var options: UploadOptions
    var seenClasses: Set<String>
    var recentKeys: [String]
    var style: Style = .columns

    private func label(_ text: String) -> String { style == .columns ? text + ":" : text }

    var body: some View {
        LabeledContent(label(String(localized: "Storage Class"))) {
            ComboBox(text: Binding(get: { options.storageClass ?? "" },
                                   set: { options.storageClass = $0.isEmpty ? nil : $0 }),
                     groups: StorageClassSuggestions.groups(seen: seenClasses), placeholder: String(localized: "Bucket Default"),
                     monospaced: true)
                .frame(width: 240)
        }
        if style == .columns {
            Picker("Encryption:", selection: $options.encryption) { encryptionChoices }
                .fixedSize()
        } else {
            LabeledContent("Encryption") {
                Picker("Encryption", selection: $options.encryption) { encryptionChoices }
                    .labelsHidden()
                    .fixedSize()
            }
        }
        if options.encryption == .sseKMS {
            LabeledContent(label(String(localized: "KMS Key"))) {
                VStack(alignment: style == .columns ? .leading : .trailing, spacing: 4) {
                    ComboBox(text: $options.kmsKeyID,
                             groups: [ComboSuggestionGroup(title: String(localized: "Recently used with this account"),
                                                           items: recentKeys.map { ComboSuggestion(value: $0) })],
                             placeholder: "alias/…", monospaced: true)
                        .frame(width: 300)
                    Text("Key ARN, key ID or alias. Leave empty to use the server’s default KMS key.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Toggle("Use S3 Bucket Key", isOn: $options.useBucketKey)
        }
    }

    @ViewBuilder private var encryptionChoices: some View {
        Text("Bucket Default").tag(UploadOptions.EncryptionChoice.bucketDefault)
        Text("SSE-S3 (AES-256)").tag(UploadOptions.EncryptionChoice.sseS3)
        Text("SSE-KMS").tag(UploadOptions.EncryptionChoice.sseKMS)
    }
}

private struct UploadOptionsSheet: View {
    let browser: BrowserState
    let urls: [URL]
    @State private var options = UploadOptions()
    @State private var remember = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let target = browser.uploadTarget ?? browser.actionLocation
        let folder = target.map { $0.prefix.isEmpty ? $0.bucket : PathParser.lastSegment($0.prefix) } ?? ""
        VStack(alignment: .leading, spacing: 12) {
            Text(urls.count == 1 ? "Upload “\(urls[0].lastPathComponent)” to “\(folder)”" : "Upload \(urls.count) items to “\(folder)”")
                .font(.headline)
            if let target {
                Text(([target.bucket] + target.prefix.split(separator: "/").map(String.init)).joined(separator: " / "))
                    .font(.callout).foregroundStyle(.secondary)
            }
            Form {
                UploadOptionsForm(options: $options, seenClasses: browser.session?.seenStorageClasses ?? [],
                                  recentKeys: target.map { UploadDefaults.recentKMSKeys(accountID: $0.accountID) } ?? [])
                Toggle("Remember as default for “\(target?.bucket ?? "")”", isOn: $remember)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) {
                    browser.uploadTarget = nil
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                Button("Upload") {
                    if let target {
                        if remember { UploadDefaults.set(options, accountID: target.accountID, bucket: target.bucket) }
                        if options.encryption == .sseKMS { UploadDefaults.noteKMSKey(options.kmsKeyID, accountID: target.accountID) }
                    }
                    browser.upload(urls, options: options, to: target)
                    browser.uploadTarget = nil
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 500)
        .onAppear {
            if let target, let defaults = UploadDefaults.effective(accountID: target.accountID, bucket: target.bucket) { options = defaults }
        }
    }
}
