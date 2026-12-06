import AppKit
import BucketeerCore
import SwiftUI
import UniformTypeIdentifiers

enum BucketSettingsTab: String, Hashable, Codable, Sendable { case general, versioning, lifecycle }

struct BucketSettingsTarget: Hashable {
    var ref: BucketRef
    var tab: BucketSettingsTab
}

/// “<bucket> — Bucket Settings”: General · Versioning · Lifecycle (spec 7.1, 8).
struct BucketSettingsWindow: View {
    let ref: BucketRef
    @State private var tab: BucketSettingsTab = .general
    @State private var lifecycle: LifecycleEditorModel
    @State private var window: NSWindow?
    let model = AppModel.shared

    init(ref: BucketRef) {
        self.ref = ref
        _lifecycle = State(initialValue: LifecycleEditorModel(ref: ref))
    }

    var body: some View {
        Group {
            if model.session(ref.accountID) == nil {
                ContentUnavailableView("Account Not Found", systemImage: "person.crop.circle.badge.questionmark")
            } else {
                // Tabs live in the toolbar (principal) so the window keeps its “<bucket> — Bucket Settings” title (review P1-3).
                Group {
                    switch tab {
                    case .general:
                        BucketGeneralView(ref: ref)
                    case .versioning:
                        VersioningSettingsView(ref: ref, lifecycle: lifecycle, showLifecycle: { tab = .lifecycle })
                    case .lifecycle:
                        LifecycleSettingsView(model: lifecycle, ref: ref, showVersioning: { tab = .versioning })
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .toolbar {
                    // Trailing, so the “<bucket> — Bucket Settings” title keeps the leading space.
                    ToolbarItem(placement: .primaryAction) {
                        Picker("Section", selection: $tab) {
                            Text("General").tag(BucketSettingsTab.general)
                            Text("Versioning").tag(BucketSettingsTab.versioning)
                            Text("Lifecycle").tag(BucketSettingsTab.lifecycle)
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .fixedSize()
                    }
                }
            }
        }
        .frame(minWidth: 640, idealWidth: 720, minHeight: 560, idealHeight: 600)
        .navigationTitle("\(ref.bucket) — Bucket Settings")
        .background(WindowAccessor { window in
            self.window = window
            UnsavedChangesGuard.install(on: window, model: lifecycle) { tab = .lifecycle }
            // Open without a focused edit field (review P3-14).
            DispatchQueue.main.async { window.makeFirstResponder(nil) }
        })
        .onAppear(perform: consumeRequestedTab)
        .onChange(of: model.pendingBucketSettingsTab[ref]) { _, _ in consumeRequestedTab() }
        .onChange(of: lifecycle.isDirty) { _, dirty in window?.isDocumentEdited = dirty }
    }

    private func consumeRequestedTab() {
        if let requested = model.pendingBucketSettingsTab[ref] {
            tab = requested
            model.pendingBucketSettingsTab[ref] = nil
        }
    }
}

// MARK: - General

private struct BucketGeneralView: View {
    let ref: BucketRef
    @State private var encryption: BucketEncryption??
    @State private var encryptionError: AppError?
    @State private var incomplete: (count: Int, bytes: Int64?)?
    @State private var uploadOptions = UploadOptions()

    var body: some View {
        let session = AppModel.shared.session(ref.accountID)
        Form {
            Section {
                LabeledContent("Name") { Text(ref.bucket).textSelection(.enabled) }
                LabeledContent("Account") { Text(session?.account.name ?? "") }
                LabeledContent("Region") { Text(session?.bucketRegions[ref.bucket] ?? session?.account.region ?? "--") }
                LabeledContent("S3 URI") {
                    // Plain selectable value: aligned with the other values (no hidden copy button, review P3-14).
                    Text(verbatim: "s3://\(ref.bucket)/").font(.system(.body, design: .monospaced)).textSelection(.enabled)
                }
                LabeledContent("Default Encryption") {
                    if let encryptionError {
                        Text(encryptionError.kind == .accessDenied ? String(localized: "Not available — access denied")
                             : encryptionError.isNotImplemented ? String(localized: "Not supported by this server") : encryptionError.message)
                            .foregroundStyle(.secondary)
                    } else if let encryption {
                        if let encryption {
                            Text(encryption.algorithm == "AES256" ? "SSE-S3 (AES-256)"
                                 : "SSE-KMS\(encryption.kmsKeyID.map { " · \($0)" } ?? "")\(encryption.bucketKeyEnabled ? " · Bucket Key" : "")")
                        } else {
                            Text("None")
                        }
                    } else {
                        ProgressView().controlSize(.small)
                    }
                }
                LabeledContent("Incomplete Uploads") {
                    if let incomplete {
                        HStack {
                            Text(incomplete.count == 0 ? "None" : "\(incomplete.count)")
                            if incomplete.count > 0 {
                                Button("Clean Up…") {}
                                    .disabled(true)
                                    .help("Cleaning up isn’t available in this version yet. A lifecycle rule “Abort incomplete uploads” also removes them.")
                            }
                        }
                    } else {
                        ProgressView().controlSize(.small)
                    }
                }
            }
            Section {
                UploadOptionsForm(options: $uploadOptions, seenClasses: session?.seenStorageClasses ?? [],
                                  recentKeys: UploadDefaults.recentKMSKeys(accountID: ref.accountID), style: .grouped)
                Text("Used by Bucketeer on this Mac only.").font(.caption).foregroundStyle(.secondary)
            } header: {
                Text("Upload Defaults")
            }
        }
        .formStyle(.grouped)
        .onChange(of: uploadOptions) { _, options in
            UploadDefaults.set(options == UploadOptions() ? nil : options, accountID: ref.accountID, bucket: ref.bucket)
        }
        .task {
            uploadOptions = UploadDefaults.get(accountID: ref.accountID, bucket: ref.bucket) ?? UploadOptions()
            guard let session, let connection = try? session.connection() else { return }
            do {
                encryption = .some(try await connection.client.getBucketEncryption(bucket: ref.bucket))
            } catch {
                encryptionError = connection.appError(error)
            }
            do {
                let page = try await connection.client.listMultipartUploads(bucket: ref.bucket)
                incomplete = (page.uploads.count, nil)
            } catch {
                incomplete = (0, nil)
            }
        }
    }
}

// MARK: - Versioning (spec 7.1)

private struct VersioningSettingsView: View {
    let ref: BucketRef
    let lifecycle: LifecycleEditorModel
    let showLifecycle: () -> Void
    @State private var status: BucketVersioningStatus?
    @State private var error: AppError?
    @State private var loading = true
    @State private var confirming: Bool?
    @State private var addRule = true
    @State private var ruleDays = 30
    @State private var serverRejected: AppError?
    @State private var changeError: AppError?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if loading {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let error, error.isNotImplemented {
                ContentUnavailableView {
                    Label("Versioning Isn’t Available", systemImage: "clock.badge.xmark")
                } description: {
                    Text("“\(AppModel.shared.session(ref.accountID)?.hostLabel ?? "")” doesn’t support versioning (\(error.code ?? "NotImplemented")).")
                } actions: {
                    Button("Check Again") { Task { await load(force: true) } }
                }
            } else if let error {
                NoteBox(style: .warning) {
                    Text(error.kind == .accessDenied ? String(localized: "Versioning status isn’t available — access denied.") : error.message)
                }
                Spacer()
            } else {
                Text("Versioning: \(statusText)").font(.title3.weight(.semibold))
                Text(statusDescription).fixedSize(horizontal: false, vertical: true).foregroundStyle(.secondary)
                HStack {
                    switch status {
                    case .enabled:
                        Button("Suspend Versioning…") { confirming = false }
                    case .suspended:
                        Button("Resume Versioning…") { confirming = true }
                    default:
                        Button("Enable Versioning…") { confirming = true }
                    }
                }
                .disabled(serverRejected != nil)
                if let serverRejected {
                    Text("The server didn’t allow this change. \(serverRejected.message)").font(.caption).foregroundStyle(.secondary)
                }
                if status == .enabled {
                    NoteBox(style: .neutral, systemImage: "lightbulb") {
                        Text("Old versions keep using storage. A lifecycle rule for noncurrent versions works like a trash that empties itself.")
                            .font(.callout)
                        Button("Lifecycle Rules…", action: showLifecycle).buttonStyle(.link)
                    }
                }
                Spacer()
            }
        }
        .padding(20)
        .task { await load(force: false) }
        .sheet(item: Binding(get: { confirming.map { ConfirmBox(enable: $0) } }, set: { confirming = $0?.enable })) { box in
            confirmSheet(enable: box.enable)
        }
        .sheet(item: $changeError) { error in
            VStack(alignment: .leading, spacing: 12) {
                Text("The server didn’t allow this change.").font(.headline)
                Text(error.message)
                ErrorDetailsView(details: error.details)
                HStack { Spacer(); Button("OK") { changeError = nil }.keyboardShortcut(.defaultAction) }
            }
            .padding(20)
            .frame(width: 460)
        }
    }

    private struct ConfirmBox: Identifiable { var enable: Bool; var id: Bool { enable } }

    private func confirmSheet(enable: Bool) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            if enable {
                Text(status == .suspended ? "Resume versioning for “\(ref.bucket)”?" : "Enable versioning for “\(ref.bucket)”?").font(.headline)
                Text("Every overwrite and delete will keep the previous version. Versioning can be suspended later, but not turned off. Storage costs grow unless you add a lifecycle rule for old versions.")
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Toggle("Also add a rule to delete old versions after", isOn: $addRule)
                    TextField("", value: $ruleDays, format: .number).frame(width: 50).disabled(!addRule)
                        .accessibilityLabel("Days until old versions are deleted")
                    Text("days")
                }
            } else {
                Text("Suspend versioning for “\(ref.bucket)”?").font(.headline)
                Text("New overwrites and deletes won’t keep previous versions. Existing versions stay until you delete them.")
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { confirming = nil }.keyboardShortcut(.cancelAction)
                Button(enable ? (status == .suspended ? "Resume" : "Enable") : "Suspend") {
                    confirming = nil
                    Task { await change(enable: enable) }
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 460)
    }

    private var statusText: String {
        switch status {
        case .enabled: String(localized: "Enabled")
        case .suspended: String(localized: "Suspended")
        default: String(localized: "Off (never enabled)")
        }
    }

    private var statusDescription: String {
        switch status {
        case .enabled:
            String(localized: "Every overwrite and delete keeps the previous version. Deleting adds a delete marker that can be undone. Versioning can be suspended, but not turned off.")
        case .suspended:
            String(localized: "Existing versions are kept, but new overwrites and deletes replace the current object. Deletes can’t be undone.")
        default:
            String(localized: "Overwrites and deletes replace objects permanently. Turning versioning on keeps previous versions and makes deletes undoable.")
        }
    }

    private func load(force: Bool) async {
        guard let session = AppModel.shared.session(ref.accountID) else { return }
        loading = true
        defer { loading = false }
        guard let connection = try? session.connection() else { return }
        do {
            let value = try await connection.client.getBucketVersioning(bucket: ref.bucket)
            status = value
            session.versioning[ref.bucket] = value
            error = nil
        } catch {
            self.error = connection.appError(error)
            if self.error?.isNotImplemented == true { session.markUnsupported(.versioning, bucket: ref.bucket, error: self.error!) }
        }
    }

    private func change(enable: Bool) async {
        guard let session = AppModel.shared.session(ref.accountID), let connection = try? session.connection() else { return }
        do {
            try await connection.client.putBucketVersioning(bucket: ref.bucket, enabled: enable)
            if enable && addRule && status != .suspended {
                // A draft only — saving stays explicit in Lifecycle.
                let rule = StandardLifecycleRule(id: lifecycle.uniqueName("delete-old-versions"), isEnabled: true, filter: .all,
                                                 noncurrentVersionExpiration: NoncurrentVersionExpiration(noncurrentDays: max(1, ruleDays)))
                if lifecycle.state == .loading { await lifecycle.load() }
                lifecycle.rules.append(EditableRule(rule: .standard(rule)))
            }
            await load(force: true)
        } catch {
            let appError = connection.appError(error)
            serverRejected = appError
            changeError = appError
        }
    }
}

// MARK: - Lifecycle (spec 8.1, 8.3)

private struct LifecycleSettingsView: View {
    @Bindable var model: LifecycleEditorModel
    let ref: BucketRef
    let showVersioning: () -> Void
    @State private var selection: EditableRule.ID?
    @State private var editing: RuleEditTarget?
    @State private var xmlRule: LifecycleRule?
    @State private var showSaveSummary = false
    @State private var showConflict = false
    @State private var hostWindow: NSWindow?
    @State private var showDetails = false

    struct RuleEditTarget: Identifiable {
        let id = UUID()
        var ruleID: UUID?
        var draft: RuleDraft
    }

    var body: some View {
        Group {
            switch model.state {
            case .loading:
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            case .unavailable(let error):
                ContentUnavailableView {
                    Label("Lifecycle Isn’t Available", systemImage: "calendar.badge.exclamationmark")
                } description: {
                    Text("“\(AppModel.shared.session(ref.accountID)?.hostLabel ?? "")” doesn’t support lifecycle rules (\(error.code ?? "NotImplemented")).")
                } actions: {
                    Button("Check Again") { Task { await model.load(force: true) } }
                    Button("Show Details") { showDetails = true }.buttonStyle(.link)
                        .popover(isPresented: $showDetails) { ErrorDetailsView(details: error.details).padding().frame(width: 440) }
                }
            case .failed(let error):
                ContentUnavailableView {
                    Label(error.kind == .accessDenied ? "You Don’t Have Access" : error.title, systemImage: "exclamationmark.triangle")
                } description: {
                    Text(error.kind == .accessDenied ? String(localized: "Your access key isn’t allowed to read lifecycle rules.") : error.message)
                } actions: {
                    Button("Try Again") { Task { await model.load(force: true) } }
                }
            case .loaded:
                Group {
                    if model.rules.isEmpty {
                        ContentUnavailableView {
                            Label("No Lifecycle Rules", systemImage: "calendar.badge.clock")
                        } description: {
                            Text("Rules automatically move or delete objects as they age.")
                        } actions: {
                            addMenu(title: "Add Rule…")
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        VStack(spacing: 0) {
                            ruleTable.frame(maxHeight: .infinity)
                            Divider()
                            listButtons
                        }
                    }
                }
                // The footer stays pinned to the bottom edge, with or without rules (review P2-1).
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    VStack(spacing: 0) {
                        Divider()
                        footer
                    }
                    .background(.background)
                }
            }
        }
        .task {
            if model.state == .loading { await model.load() }
            consumeSaveRequest()
            #if DEBUG
            let env = ProcessInfo.processInfo.environment
            if env["BUCKETEER_DEBUG_EDIT_RULE"] == "1", let first = model.rules.first { edit(first.id) }
            if env["BUCKETEER_DEBUG_DIRTY_CLOSE"] == "1" {
                // Makes the draft dirty and tries to close the window (exercises the unsaved-changes sheet).
                var draft = RuleDraft()
                draft.name = model.uniqueName("debug-unsaved")
                draft.abortEnabled = true
                model.rules.append(EditableRule(rule: .standard(draft.rule)))
                try? await Task.sleep(for: .milliseconds(500))
                NSApp.keyWindow?.performClose(nil)
            }
            if env["BUCKETEER_DEBUG_CONFLICT"] == "1" { showConflict = true }
            #endif
        }
        .onChange(of: model.saveRequested) { _, _ in consumeSaveRequest() }
        .sheet(item: $editing) { target in
            RuleEditorSheet(draft: target.draft, isNew: target.ruleID == nil,
                            otherNames: model.rules.filter { $0.id != target.ruleID }.compactMap(\.rule.id),
                            otherPrefixes: model.rules.filter { $0.id != target.ruleID }.compactMap { rule in
                                prefixOf(rule).map { (name: rule.rule.id ?? "", prefix: $0) }
                            },
                            ref: ref, showVersioning: showVersioning) { draft in
                let rule = LifecycleRule.standard(draft.rule)
                if let id = target.ruleID, let index = model.rules.firstIndex(where: { $0.id == id }) {
                    model.rules[index].rule = rule
                } else {
                    model.rules.append(EditableRule(rule: rule))
                }
            }
        }
        .sheet(item: Binding(get: { xmlRule.map { XMLBox(rule: $0) } }, set: { xmlRule = $0?.rule })) { box in
            XMLViewer(xml: LifecycleSummary.xml(box.rule))
        }
        .sheet(isPresented: $showSaveSummary) { SaveSummarySheet(model: model) }
        .sheet(item: $model.saveError) { error in
            ServerRejectedSheet(error: error, host: AppModel.shared.session(ref.accountID)?.hostLabel ?? "")
        }
        .background(WindowAccessor { hostWindow = $0 })
        .onChange(of: showConflict) { _, show in if show { presentConflict() } }
    }

    /// Spec 14.2 / review N1-2: neither choice that discards work is the default. `Cancel` answers Return and Esc;
    /// `Reload from Server` and `Overwrite` have no shortcut.
    private func presentConflict() {
        guard let window = hostWindow ?? NSApp.keyWindow else { showConflict = false; return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "The lifecycle rules of “\(ref.bucket)” changed on the server.")
        alert.informativeText = String(localized: "Someone changed them after you opened this window. Reload from Server discards your edits. Overwrite replaces the server’s rules with yours.")
        let cancel = alert.addButton(withTitle: String(localized: "Cancel"))
        alert.addButton(withTitle: String(localized: "Reload from Server")).keyEquivalent = ""
        let overwrite = alert.addButton(withTitle: String(localized: "Overwrite"))
        overwrite.keyEquivalent = ""
        overwrite.hasDestructiveAction = true
        SafeDefaultAlert.beginSheet(alert, cancelButton: cancel, for: window) { response in
            showConflict = false
            switch response {
            case .alertSecondButtonReturn:
                model.afterSave = nil
                Task { await model.load(force: true) }
            case .alertThirdButtonReturn:
                showSaveSummary = true
            default:
                model.afterSave = nil
            }
        }
    }

    /// Runs “Save to Bucket…”: conflict check, then the summary sheet.
    private func startSave() {
        Task {
            if await model.serverUnchanged() { showSaveSummary = true } else { showConflict = true }
        }
    }

    private func consumeSaveRequest() {
        guard model.saveRequested, model.state == .loaded else { return }
        model.saveRequested = false
        startSave()
    }

    private struct XMLBox: Identifiable {
        let id = UUID()
        var rule: LifecycleRule
    }

    private func prefixOf(_ rule: EditableRule) -> String? {
        guard case .standard(let standard) = rule.rule else { return nil }
        switch standard.filter {
        case .prefix(let p), .legacyPrefix(let p): return p
        case .and(let and): return and.prefix
        case .all: return ""
        default: return nil
        }
    }

    private var ruleTable: some View {
        Table(model.rules, selection: $selection) {
            TableColumn("On") { rule in
                Toggle("", isOn: Binding(get: { rule.rule.isEnabled }, set: { model.setEnabled($0, for: rule.id) }))
                    .labelsHidden()
                    .accessibilityLabel("Enabled")
            }
            .width(30)
            TableColumn("Name") { rule in
                HStack(spacing: 4) {
                    if rule.hasServerWarning {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                            .accessibilityLabel("The server rejected this rule")
                    }
                    Text(rule.rule.id ?? "—")
                    if rule.rule.isCustom { Badge(text: String(localized: "Custom")) }
                }
            }
            .width(min: 120, ideal: 170)
            TableColumn("What it does") { rule in
                Text(LifecycleSummary.short(rule.rule)).lineLimit(2).help(LifecycleSummary.short(rule.rule))
            }
        }
        .contextMenu(forSelectionType: EditableRule.ID.self) { ids in
            if let id = ids.first {
                Button("Edit…") { edit(id) }
                Button("View XML") { xmlRule = model.rules.first { $0.id == id }?.rule }
                Button("Duplicate") { duplicate(id) }
                Divider()
                Button("Delete") { model.rules.removeAll { ids.contains($0.id) } }
            }
        } primaryAction: { ids in
            if let id = ids.first { edit(id) }
        }
        .onKeyPress(.return) {
            if let selection { edit(selection); return .handled }
            return .ignored
        }
    }

    private var listButtons: some View {
        HStack(spacing: 0) {
            addMenu(title: nil)
            Button {
                model.rules.removeAll { $0.id == selection }
                selection = nil
            } label: { Image(systemName: "minus").frame(width: 24, height: 20) }
                .disabled(selection == nil)
                .accessibilityLabel("Remove Rule")
            Menu {
                Button("Duplicate") { if let selection { duplicate(selection) } }.disabled(selection == nil)
                Button("Move Up") { move(-1) }.disabled(selection == nil)
                Button("Move Down") { move(1) }.disabled(selection == nil)
                Divider()
                Button("Export XML…") { exportXML() }
                Button("Import XML…") { importXML() }
            } label: { Image(systemName: "ellipsis") }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityLabel("More")
            Spacer()
        }
        .buttonStyle(.borderless)
        .padding(4)
    }

    @ViewBuilder
    private func addMenu(title: String?) -> some View {
        if title == nil {
            addMenuBody(title: nil).menuStyle(.borderlessButton).menuIndicator(.hidden)
        } else {
            addMenuBody(title: title)
        }
    }

    private func addMenuBody(title: String?) -> some View {
        Menu {
            Button("New Rule…") { newRule(RuleDraft()) }
            Divider()
            Button("Delete old versions after 30 days") {
                var draft = RuleDraft()
                draft.name = model.uniqueName("delete-old-versions")
                draft.noncurrentExpireEnabled = true
                draft.noncurrentDays = 30
                newRule(draft)
            }
            Button("Abort incomplete uploads after 7 days") {
                var draft = RuleDraft()
                draft.name = model.uniqueName("abort-incomplete-uploads")
                draft.abortEnabled = true
                draft.abortDays = 7
                newRule(draft)
            }
            Button("Expire objects under a prefix…") {
                var draft = RuleDraft()
                draft.name = model.uniqueName("expire-prefix")
                draft.scope = .matching
                draft.expireEnabled = true
                newRule(draft)
            }
        } label: {
            if let title { Text(title) } else { Image(systemName: "plus").frame(width: 24, height: 20) }
        } primaryAction: {
            newRule(RuleDraft())
        }
        .fixedSize()
        .accessibilityLabel("Add Rule")
    }

    private var footer: some View {
        HStack {
            if model.isDirty {
                Text(model.unsavedDescription).foregroundStyle(.secondary).font(.callout)
            }
            Spacer()
            if model.isSaving { ProgressView().controlSize(.small) }
            Button("Revert") { model.revert() }.disabled(!model.isDirty || model.isSaving)
            // Prominent only with changes: a disabled prominent button read as enabled in Dark Mode (review N3-12).
            if model.isDirty {
                Button("Save to Bucket…") { startSave() }
                    .keyboardShortcut("s", modifiers: .command)
                    .buttonStyle(.borderedProminent)
                    .disabled(model.isSaving)
            } else {
                Button("Save to Bucket…") { startSave() }
                    .keyboardShortcut("s", modifiers: .command)
                    .buttonStyle(.bordered)
                    .disabled(true)
            }
        }
        .padding(12)
    }

    private func newRule(_ draft: RuleDraft) {
        var draft = draft
        if draft.name.isEmpty { draft.name = model.uniqueName("rule-\(model.rules.count + 1)") }
        editing = RuleEditTarget(ruleID: nil, draft: draft)
    }

    private func edit(_ id: UUID) {
        guard let rule = model.rules.first(where: { $0.id == id }) else { return }
        switch rule.rule {
        case .standard(let standard): editing = RuleEditTarget(ruleID: id, draft: RuleDraft(rule: standard))
        case .custom: xmlRule = rule.rule
        }
    }

    private func duplicate(_ id: UUID) {
        guard let index = model.rules.firstIndex(where: { $0.id == id }) else { return }
        var rule = model.rules[index].rule
        if case .standard(var standard) = rule {
            standard.id = model.uniqueName((standard.id ?? "rule") + "-copy")
            rule = .standard(standard)
        }
        model.rules.insert(EditableRule(rule: rule), at: index + 1)
    }

    private func move(_ offset: Int) {
        guard let selection, let index = model.rules.firstIndex(where: { $0.id == selection }) else { return }
        let target = index + offset
        guard model.rules.indices.contains(target) else { return }
        model.rules.swapAt(index, target)
    }

    private func exportXML() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(ref.bucket)-lifecycle.xml"
        panel.allowedContentTypes = [.xml]
        if panel.runModal() == .OK, let url = panel.url {
            try? LifecycleConfiguration(rules: model.rules.map(\.rule)).xmlData.write(to: url)
        }
    }

    private func importXML() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.xml]
        if panel.runModal() == .OK, let url = panel.url, let data = try? Data(contentsOf: url),
           let configuration = try? LifecycleConfiguration(xml: data) {
            model.rules += configuration.rules.map { EditableRule(rule: $0) }
        }
    }
}

private struct XMLViewer: View {
    let xml: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Rule XML").font(.headline)
            ScrollView([.vertical, .horizontal]) {
                Text(xml).font(.system(.callout, design: .monospaced)).textSelection(.enabled).padding(8)
            }
            .frame(width: 520, height: 300)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
            HStack {
                Button("Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(xml, forType: .string)
                }
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
    }
}

/// Summary before PutBucketLifecycleConfiguration (spec 8.1).
private struct SaveSummarySheet: View {
    let model: LifecycleEditorModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let summary = model.changeSummary
        let deletes = model.rules.contains { LifecycleSummary.deletesData($0.rule) }
        VStack(alignment: .leading, spacing: 12) {
            Text("Save lifecycle rules to “\(model.ref.bucket)”?").font(.headline)
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(summary.added.enumerated()), id: \.offset) { _, rule in
                    Label("Added: \(rule.id ?? "") — \(LifecycleSummary.short(rule))", systemImage: "plus.circle")
                }
                ForEach(Array(summary.changed.enumerated()), id: \.offset) { _, rule in
                    Label("Changed: \(rule.id ?? "") — \(LifecycleSummary.short(rule))", systemImage: "pencil.circle")
                }
                ForEach(Array(summary.removed.enumerated()), id: \.offset) { _, rule in
                    Label("Removed: \(rule.id ?? "")", systemImage: "minus.circle")
                }
                if summary.added.isEmpty && summary.changed.isEmpty && summary.removed.isEmpty {
                    Text("The order of the rules changed.")
                }
            }
            .font(.callout)
            if deletes {
                NoteBox(style: .warning) {
                    Text("These rules will permanently delete objects. Deletion happens automatically on the server and can’t be undone.")
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            HStack {
                Spacer()
                // When the rules delete data, Return means Cancel (review P2-14).
                if deletes {
                    Button("Cancel", role: .cancel) { cancel() }
                        .keyboardShortcut(.defaultAction)
                    Button("Save") { save() }
                } else {
                    Button("Cancel", role: .cancel) { cancel() }.keyboardShortcut(.cancelAction)
                    Button("Save") { save() }.keyboardShortcut(.defaultAction)
                }
            }
            .onExitCommand { cancel() }
        }
        .padding(20)
        .frame(width: 520)
    }

    private func cancel() {
        model.afterSave = nil
        dismiss()
    }

    private func save() {
        dismiss()
        Task {
            let saved = await model.save()
            let after = model.afterSave
            model.afterSave = nil
            if saved { after?() }
        }
    }
}

/// “The server didn’t accept these rules” with raw details (spec 8.3).
private struct ServerRejectedSheet: View {
    let error: AppError
    let host: String
    @State private var expanded = true
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("The server didn’t accept these rules", systemImage: "exclamationmark.triangle.fill")
                .font(.headline).symbolRenderingMode(.multicolor)
            Text("“\(host)” rejected the lifecycle configuration. Nothing was changed on the bucket.")
                .fixedSize(horizontal: false, vertical: true)
            DisclosureGroup("Details", isExpanded: $expanded) {
                ErrorDetailsView(details: error.details)
            }
            HStack {
                Spacer()
                Button("Edit Rules") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 500)
    }
}
