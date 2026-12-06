import BucketeerCore
import SwiftUI

/// Trailing inspector: Info · Metadata · Versions (spec 4).
struct InspectorView: View {
    @Bindable var browser: BrowserState
    @State private var model: ObjectInspectorModel?
    @State private var pendingLeave: (model: ObjectInspectorModel, previousSelection: Set<String>)?
    @State private var lastSelection: Set<String> = []

    var body: some View {
        let items = browser.selectedItems
        // Metadata and Versions only mean something for one object; otherwise the inspector shows Info (review P2-6).
        let singleObject = target(items) != nil
        VStack(spacing: 0) {
            Picker("Inspector", selection: Binding(get: { singleObject ? browser.inspectorTab : .info },
                                                   set: { if singleObject { browser.inspectorTab = $0 } })) {
                Text("Info").tag(InspectorTab.info)
                Text("Metadata").tag(InspectorTab.metadata).selectionDisabled(!singleObject)
                Text("Versions").tag(InspectorTab.versions).selectionDisabled(!singleObject)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(10)
            Divider()
            content(items)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        .onChange(of: target(items)) { _, newTarget in
            if let model, model.isDirty || model.tagsDirty, model.target != newTarget {
                pendingLeave = (model, lastSelection)
            }
            self.model = newTarget.map { ObjectInspectorModel(target: $0) }
            lastSelection = browser.selection
        }
        .onAppear {
            model = target(items).map { ObjectInspectorModel(target: $0) }
            lastSelection = browser.selection
        }
        .alert("Apply changes to “\(pendingLeave.map { PathParser.lastSegment($0.model.target.key) } ?? "")”?",
               isPresented: Binding(get: { pendingLeave != nil }, set: { if !$0 { pendingLeave = nil } }),
               presenting: pendingLeave) { pending in
            Button("Apply") {
                Task {
                    do { try await pending.model.apply(browser: browser) } catch { browser.show(error) }
                }
            }
            Button("Discard", role: .destructive) {}
            Button("Cancel", role: .cancel) {
                browser.selection = pending.previousSelection
                model = pending.model
            }
        } message: { _ in
            Text("Your changes to the headers and metadata haven’t been applied yet.")
        }
    }

    private func target(_ items: [BrowserItem]) -> ObjectInspectorModel.Target? {
        guard items.count == 1, let location = browser.location else { return nil }
        let item = items[0]
        switch item.kind {
        case .object, .versionGroup:
            if item.isDeleted { return nil }
            return .init(accountID: location.accountID, bucket: location.bucket, key: item.key, versionID: nil)
        case .version:
            return .init(accountID: location.accountID, bucket: location.bucket, key: item.key, versionID: item.versionID)
        default:
            return nil
        }
    }

    @ViewBuilder
    private func content(_ items: [BrowserItem]) -> some View {
        if browser.location == nil {
            ContentUnavailableView("No Selection", systemImage: "info.circle")
        } else if items.isEmpty {
            FolderSummaryView(browser: browser, item: nil)
        } else if items.count > 1 {
            MultipleSelectionView(items: items)
        } else if items[0].isFolder {
            FolderSummaryView(browser: browser, item: items[0])
        } else if items[0].kind == .deleteMarker || items[0].isDeleted {
            DeleteMarkerInfo(item: items[0], browser: browser)
        } else if let model {
            switch browser.inspectorTab {
            case .info: ObjectInfoView(browser: browser, item: items[0], model: model)
            case .metadata: ObjectMetadataView(browser: browser, item: items[0], model: model)
            case .versions: VersionsTabView(browser: browser, item: items[0])
            }
        }
    }
}

// MARK: - Shared pieces

struct InspectorSection<Content: View>: View {
    var title: String
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Label column of inspector rows: as wide as the longest label in the view, not a fixed width (review P2-5).
private struct InspectorLabelWidthKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

extension EnvironmentValues {
    @Entry var inspectorLabelWidth: CGFloat = 0
}

private struct InspectorLabelColumn: ViewModifier {
    @State private var width: CGFloat = 0

    func body(content: Content) -> some View {
        content
            .environment(\.inspectorLabelWidth, width)
            .onPreferenceChange(InspectorLabelWidthKey.self) { width = $0 }
    }
}

extension View {
    /// Aligns all `InspectorRow` labels inside to the longest one.
    func inspectorLabelColumn() -> some View { modifier(InspectorLabelColumn()) }
}

struct InspectorRow<Value: View>: View {
    var label: String
    @ViewBuilder var value: Value
    @Environment(\.inspectorLabelWidth) private var labelWidth

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label).foregroundStyle(.secondary)
                .fixedSize()
                .background(GeometryReader { proxy in
                    Color.clear.preference(key: InspectorLabelWidthKey.self, value: proxy.size.width)
                })
                .frame(minWidth: labelWidth, alignment: .trailing)
            value.frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(.callout)
    }
}

/// Monospaced value with a copy button that shows on hover and when it has keyboard focus.
/// `wrapLines` > 1 wraps after `/ - . _` (S3 URIs, review P2-7, N3-8) before truncating in the middle.
struct CopyableValue: View {
    var text: String
    var monospaced = true
    var wrapLines = 1
    @State private var hovering = false
    @FocusState private var buttonFocused: Bool

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            Group {
                if wrapLines > 1 {
                    // Zero-width spaces mark the preferred breaks; Copy (button / menu) copies the real value.
                    Text(Self.breakable(text))
                        .lineLimit(wrapLines)
                        .fixedSize(horizontal: false, vertical: true)
                        .contextMenu {
                            Button("Copy") { copy() }
                        }
                } else {
                    Text(text)
                        .lineLimit(1)
                        .textSelection(.enabled)
                }
            }
            .font(monospaced ? .system(.callout, design: .monospaced) : .callout)
            .truncationMode(.middle)
            .help(text)
            .accessibilityLabel(text)
            Button(action: copy) { Image(systemName: "doc.on.doc") }
                .buttonStyle(.borderless)
                .focused($buttonFocused)
                .opacity(hovering || buttonFocused ? 1 : 0)
                .accessibilityLabel("Copy")
        }
        .onHover { hovering = $0 }
    }

    private func copy() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    /// Break opportunities (zero-width spaces) after `/`, `-`, `.` and `_` only, so names break at their natural
    /// joints; a segment longer than the line still wraps by character (review N3-8). Copying uses the real value.
    static func breakable(_ text: String) -> String {
        var result = ""
        for character in text {
            result.append(character)
            if "/-._".contains(character) { result.append("\u{200B}") }
        }
        return result
    }
}

private struct InspectorHeader: View {
    var item: BrowserItem

    var body: some View {
        HStack(spacing: 10) {
            Image(nsImage: FileKind.icon(forName: item.name, isFolder: item.isFolder))
                .resizable()
                .frame(width: 40, height: 40)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.name).font(.headline).lineLimit(2).truncationMode(.middle).textSelection(.enabled)
                if !item.isFolder {
                    Text("\(Format.size(item.size)) · \(Format.date(item.lastModified))")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
        }
    }
}

// MARK: - Info

private struct ObjectInfoView: View {
    let browser: BrowserState
    let item: BrowserItem
    @Bindable var model: ObjectInspectorModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                InspectorHeader(item: item)
                if let error = model.headError {
                    NoteBox(style: .warning) {
                        Text(error.kind == .accessDenied ? String(localized: "Not available — access denied") : error.message)
                    }
                }
                InspectorSection(title: String(localized: "General")) {
                    InspectorRow(label: String(localized: "Kind")) { Text(FileKind.description(forName: item.name, isFolder: false)) }
                    InspectorRow(label: String(localized: "Size")) { Text(Format.exactBytes(model.head?.size ?? item.size ?? 0)).monospacedDigit() }
                    InspectorRow(label: String(localized: "Modified")) { Text(Format.longDate(model.head?.lastModified ?? item.lastModified)) }
                    if let eTag = model.head?.eTag ?? item.eTag {
                        InspectorRow(label: String(localized: "ETag")) {
                            VStack(alignment: .leading, spacing: 2) {
                                CopyableValue(text: eTag)
                                if let parts = eTag.split(separator: "-").last.flatMap({ Int($0) }), eTag.contains("-") {
                                    Text("multipart, \(parts) parts").font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                    if let location = browser.location {
                        InspectorRow(label: String(localized: "S3 URI")) {
                            CopyableValue(text: "s3://\(location.bucket)/\(item.key)", wrapLines: 3)
                        }
                    }
                }
                InspectorSection(title: String(localized: "Storage")) {
                    InspectorRow(label: String(localized: "Storage Class")) {
                        if item.kind == .version {
                            Text(S3StorageClass.displayName(model.head?.storageClass ?? item.storageClass ?? "STANDARD"))
                                .help(model.head?.storageClass ?? "")
                        } else {
                            ComboBox(text: $model.draft.storageClass,
                                     groups: StorageClassSuggestions.groups(seen: browser.session?.seenStorageClasses ?? []),
                                     monospaced: true)
                                .help(S3StorageClass.displayName(model.draft.storageClass))
                                .disabled(model.head == nil)
                        }
                    }
                    if item.isArchived && model.head?.allHeaders["x-amz-restore"] == nil {
                        InspectorRow(label: String(localized: "Status")) {
                            Label("Archived — must be restored before download", systemImage: "archivebox")
                                .foregroundStyle(.orange)
                        }
                    }
                    if let restore = model.head?.allHeaders["x-amz-restore"] {
                        InspectorRow(label: String(localized: "Restore")) { Text(restore).font(.caption).textSelection(.enabled) }
                    }
                }
                InspectorSection(title: String(localized: "Encryption")) {
                    EncryptionRows(head: model.head)
                }
                InspectorSection(title: String(localized: "Version")) {
                    InspectorRow(label: String(localized: "Version ID")) {
                        if let versionID = model.head?.versionID ?? item.versionID {
                            CopyableValue(text: versionID)
                        } else {
                            Text("Versioning off").foregroundStyle(.secondary)
                        }
                    }
                }
                if let headers = model.head?.allHeaders,
                   headers["x-amz-object-lock-mode"] != nil || headers["x-amz-object-lock-legal-hold"] != nil {
                    InspectorSection(title: String(localized: "Object Lock")) {
                        if let mode = headers["x-amz-object-lock-mode"] {
                            InspectorRow(label: String(localized: "Mode")) { Text(mode) }
                        }
                        if let until = headers["x-amz-object-lock-retain-until-date"] {
                            InspectorRow(label: String(localized: "Retain Until")) { Text(until) }
                        }
                        if let hold = headers["x-amz-object-lock-legal-hold"] {
                            InspectorRow(label: String(localized: "Legal Hold")) { Text(hold) }
                        }
                    }
                }
            }
            .padding(14)
            .inspectorLabelColumn()
        }
        .safeAreaInset(edge: .bottom) { ApplyBar(browser: browser, item: item, model: model) }
        .task(id: model.target) { if model.head == nil && model.headError == nil { await model.load() } }
    }
}

private struct EncryptionRows: View {
    var head: S3ObjectHead?

    var body: some View {
        let sse = head?.serverSideEncryption
        let customer = head?.allHeaders["x-amz-server-side-encryption-customer-algorithm"]
        if customer != nil {
            InspectorRow(label: String(localized: "Method")) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("SSE-C (customer-provided key)")
                    Text("Can’t be downloaded — customer keys aren’t supported yet.").font(.caption).foregroundStyle(.secondary)
                }
            }
        } else if let sse, sse.hasPrefix("aws:kms") {
            InspectorRow(label: String(localized: "Method")) { Text(sse == "aws:kms:dsse" ? "DSSE-KMS" : "SSE-KMS") }
            InspectorRow(label: String(localized: "KMS Key")) {
                if let key = head?.kmsKeyID { CopyableValue(text: key) } else { Text("Default key").foregroundStyle(.secondary) }
            }
            InspectorRow(label: String(localized: "Bucket Key")) {
                Text(head?.allHeaders["x-amz-server-side-encryption-bucket-key-enabled"] == "true" ? "On" : "Off")
            }
        } else if sse == "AES256" {
            InspectorRow(label: String(localized: "Method")) { Text("SSE-S3 (AES-256)") }
        } else {
            InspectorRow(label: String(localized: "Method")) { Text(head == nil ? "--" : "None") }
        }
    }
}

/// Revert / Apply with the context sentence (spec 4.3).
private struct ApplyBar: View {
    let browser: BrowserState
    let item: BrowserItem
    @Bindable var model: ObjectInspectorModel

    var body: some View {
        if model.isDirty || model.tagsDirty || model.isApplying {
            VStack(alignment: .leading, spacing: 6) {
                Divider()
                if model.isDirty {
                    Text(contextSentence).font(.caption).foregroundStyle(.secondary)
                }
                HStack {
                    if model.isApplying { ProgressView().controlSize(.small) }
                    Spacer()
                    Button("Revert") { model.revert() }
                        .disabled(model.isApplying)
                    Button("Apply") {
                        Task {
                            do { try await model.apply(browser: browser) } catch { browser.show(error) }
                        }
                    }
                    .keyboardShortcut("s", modifiers: .command)
                    .buttonStyle(.borderedProminent)
                    .disabled(model.isApplying || model.metadataKeyProblem != nil)
                }
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 10)
            .background(.background)
        }
    }

    private var contextSentence: String {
        if browser.isVersioned { return String(localized: "Applying creates a new version.") }
        return String(localized: "Applying rewrites the object (\(Format.size(model.head?.size ?? item.size)) ) on the server.")
            .replacingOccurrences(of: " )", with: ")")
    }
}

// MARK: - Metadata

private struct ObjectMetadataView: View {
    let browser: BrowserState
    let item: BrowserItem
    @Bindable var model: ObjectInspectorModel
    @State private var selectedMetadata: ObjectInspectorModel.Pair.ID?
    @State private var selectedTag: ObjectInspectorModel.Pair.ID?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                InspectorHeader(item: item)
                if let error = model.headError {
                    NoteBox(style: .warning) {
                        Text(error.kind == .accessDenied ? String(localized: "Not available — access denied") : error.message)
                    }
                }
                let editable = model.head != nil && item.kind != .version
                // Labels above full-width fields; placeholders show example values (review P2-5).
                InspectorSection(title: String(localized: "HTTP Headers")) {
                    StackedField(label: "Content-Type") {
                        ComboBox(text: $model.draft.contentType,
                                 groups: [ComboSuggestionGroup(title: "", items: FileKind.commonMIMETypes.map { ComboSuggestion(value: $0) })])
                    }
                    headerField("Cache-Control", "public, max-age=3600", $model.draft.cacheControl)
                    headerField("Content-Disposition", "attachment; filename=\"report.pdf\"", $model.draft.contentDisposition)
                    headerField("Content-Encoding", "gzip", $model.draft.contentEncoding)
                    headerField("Content-Language", "en", $model.draft.contentLanguage)
                    headerField("Expires", "Thu, 31 Dec 2026 23:59:59 GMT", $model.draft.expires)
                }
                .disabled(!editable)

                InspectorSection(title: String(localized: "User Metadata")) {
                    KeyValueTable(pairs: $model.draft.metadata, selection: $selectedMetadata)
                        .disabled(!editable)
                    if Double(model.metadataBytes) > 0.75 * 2048 {
                        Text("\(Format.size(Int64(model.metadataBytes))) of 2 KB").font(.caption).foregroundStyle(.secondary)
                    }
                    if let problem = model.metadataKeyProblem {
                        Label(problem, systemImage: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(.orange)
                    }
                }

                InspectorSection(title: String(localized: "Tags")) {
                    if let error = model.tagsError {
                        Text(error.kind == .accessDenied ? String(localized: "Not available — access denied")
                             : error.isNotImplemented ? String(localized: "Not supported by this server") : error.message)
                            .font(.callout).foregroundStyle(.secondary)
                    } else {
                        KeyValueTable(pairs: $model.tagDraft, selection: $selectedTag)
                            .disabled(model.tags == nil || item.kind == .version)
                        Text("Tags are saved without rewriting the object.").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .padding(14)
        }
        .safeAreaInset(edge: .bottom) { ApplyBar(browser: browser, item: item, model: model) }
        .task(id: model.target) { if model.head == nil && model.headError == nil { await model.load() } }
    }

    private func headerField(_ label: String, _ example: String, _ text: Binding<String>) -> some View {
        StackedField(label: label) {
            // Default system style (review N3-9). On macOS 26+ the system draws these filled in the inspector
            // whatever the style (.roundedBorder / .squareBorder look the same); the NSComboBox stays bezeled.
            TextField(label, text: text, prompt: Text(verbatim: example))
                .labelsHidden()
                .accessibilityLabel(label)
        }
    }
}

/// Caption label above a full-width field (Metadata tab).
private struct StackedField<Field: View>: View {
    var label: String
    @ViewBuilder var field: Field

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            field.frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// Key/value table with +/− underneath (macOS pattern).
private struct KeyValueTable: View {
    @Binding var pairs: [ObjectInspectorModel.Pair]
    @Binding var selection: ObjectInspectorModel.Pair.ID?

    var body: some View {
        VStack(spacing: 0) {
            Table($pairs, selection: $selection) {
                TableColumn("Key") { $pair in TextField("Key", text: $pair.key).labelsHidden() }
                TableColumn("Value") { $pair in TextField("Value", text: $pair.value).labelsHidden() }
            }
            .frame(height: max(70, min(200, CGFloat(pairs.count) * 24 + 32)))
            Divider()
            HStack(spacing: 0) {
                Button { pairs.append(.init(key: "", value: "")) } label: { Image(systemName: "plus").frame(width: 22, height: 18) }
                    .accessibilityLabel("Add")
                Divider().frame(height: 14)
                Button {
                    pairs.removeAll { $0.id == selection }
                    selection = nil
                } label: { Image(systemName: "minus").frame(width: 22, height: 18) }
                    .disabled(selection == nil)
                    .accessibilityLabel("Remove")
                Spacer()
            }
            .buttonStyle(.borderless)
            .padding(2)
        }
        .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(Color(nsColor: .separatorColor)))
    }
}

// MARK: - Versions tab

private struct VersionsTabView: View {
    let browser: BrowserState
    let item: BrowserItem
    @State private var history: VersionHistoryModel?

    var body: some View {
        Group {
            if browser.versioningStatus == .unversioned {
                ContentUnavailableView {
                    Label("Versioning Is Off", systemImage: "clock.arrow.circlepath")
                } description: {
                    Text("Versioning is off for this bucket.")
                } actions: {
                    Button("Versioning Settings…") { browser.openBucketSettings(tab: .versioning) }.buttonStyle(.link)
                }
            } else if let history {
                if let error = history.error {
                    ContentUnavailableView(error.title, systemImage: "exclamationmark.triangle", description: Text(error.message))
                } else if history.isLoading && history.versions.isEmpty {
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List(history.versions, id: \.versionID) { version in
                        let row = BrowserItem.version(version, depth: 0)
                        VStack(alignment: .leading, spacing: 2) {
                            HStack {
                                Image(systemName: version.isDeleteMarker ? "circle.dashed" : "doc").foregroundStyle(.secondary)
                                Text(version.isDeleteMarker ? String(localized: "Delete Marker") : Format.date(version.lastModified))
                                Spacer()
                                if version.isLatest { Badge(text: String(localized: "Current"), tint: .accentColor) }
                            }
                            Text(version.isDeleteMarker ? version.versionID : "\(Format.size(version.size)) · \(version.versionID)")
                                .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                        }
                        .contextMenu {
                            if version.isDeleteMarker {
                                Button("Remove Delete Marker") { browser.removeDeleteMarker(row); reload() }.disabled(!version.isLatest)
                            } else {
                                Button("Restore This Version") { browser.restoreVersion(row); reload() }.disabled(version.isLatest)
                                Button("Download This Version") {
                                    let wasVersions = browser.showVersions
                                    browser.download([row])
                                    _ = wasVersions
                                }
                            }
                            Divider()
                            Button("Copy Version ID") { browser.copyVersionID(row) }
                            Divider()
                            Button("Delete Version Permanently…") { browser.deleteVersionsPermanently([row]) }
                        }
                    }
                    .listStyle(.inset)
                }
            }
        }
        .task(id: item.key) {
            guard let location = browser.location else { return }
            let model = VersionHistoryModel(target: .init(accountID: location.accountID, bucket: location.bucket, key: item.key))
            history = model
            await model.load()
        }
    }

    private func reload() {
        Task {
            try? await Task.sleep(for: .milliseconds(600))
            await history?.load()
        }
    }
}

// MARK: - Other selections

private struct MultipleSelectionView: View {
    let items: [BrowserItem]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: "doc.on.doc").font(.largeTitle).foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                VStack(alignment: .leading) {
                    Text(Format.items(items.count)).font(.headline)
                    Text(Format.size(items.compactMap(\.size).reduce(0, +))).foregroundStyle(.secondary)
                }
            }
            let classes = Set(items.filter { !$0.isFolder }.compactMap(\.storageClass))
            InspectorRow(label: String(localized: "Storage Class")) {
                Text(classes.count == 1 ? S3StorageClass.displayName(classes.first!) : String(localized: "Multiple Values"))
                    .foregroundStyle(classes.count == 1 ? .primary : .secondary)
            }
            Spacer()
        }
        .padding(14)
    }
}

private struct DeleteMarkerInfo: View {
    let item: BrowserItem
    let browser: BrowserState

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(item.name, systemImage: "circle.dashed").font(.headline)
            Text(item.kind == .deleteMarker ? "Delete marker from \(Format.date(item.lastModified))."
                 : "This object was deleted. Its previous versions are kept.")
                .foregroundStyle(.secondary)
            if let versionID = item.versionID {
                InspectorRow(label: String(localized: "Version ID")) { CopyableValue(text: versionID) }
            }
            if item.kind == .deleteMarker && item.isLatest {
                Button("Remove Delete Marker") { browser.removeDeleteMarker(item) }
            }
            Spacer()
        }
        .padding(14)
    }
}

/// Folder or nothing selected: name, S3 URI, Calculate Size / bucket summary (spec 4.4).
private struct FolderSummaryView: View {
    let browser: BrowserState
    let item: BrowserItem?

    var body: some View {
        let prefix = item?.key ?? browser.actionPrefix
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if let item {
                    InspectorHeader(item: item)
                } else if let location = browser.location {
                    // The system folder icon for folders, `cylinder` only for the bucket root (review P3-13).
                    HStack(spacing: 10) {
                        if prefix.isEmpty {
                            Image(systemName: "cylinder").font(.largeTitle).foregroundStyle(.secondary)
                                .frame(width: 40, height: 40)
                        } else {
                            Image(nsImage: FileKind.icon(forName: PathParser.lastSegment(prefix), isFolder: true))
                                .resizable()
                                .frame(width: 40, height: 40)
                        }
                        Text(prefix.isEmpty ? location.bucket : PathParser.lastSegment(prefix)).font(.headline)
                    }
                }
                if let location = browser.location {
                    InspectorSection(title: String(localized: "General")) {
                        InspectorRow(label: String(localized: "S3 URI")) {
                            CopyableValue(text: "s3://\(location.bucket)/\(prefix)", wrapLines: 3)
                        }
                        if item == nil {
                            InspectorRow(label: String(localized: "Region")) {
                                Text(browser.session?.bucketRegions[location.bucket] ?? browser.account?.region ?? "--")
                            }
                            InspectorRow(label: String(localized: "Versioning")) { Text(versioningText) }
                            if let listing = browser.currentListing {
                                InspectorRow(label: String(localized: "Loaded")) {
                                    Text(Format.items(listing.loadedCount, more: !listing.isComplete))
                                        .monospacedDigit()
                                }
                            }
                        }
                    }
                    InspectorSection(title: String(localized: "Size")) {
                        if let counter = browser.folderSizes[prefix] {
                            CounterRow(counter: counter)
                        } else {
                            Button("Calculate Size") { browser.calculateSize(item) }
                        }
                    }
                    if item == nil {
                        Button("Bucket Settings…") { browser.openBucketSettings() }
                    }
                }
            }
            .padding(14)
            .inspectorLabelColumn()
        }
    }

    private var versioningText: String {
        switch browser.versioningStatus {
        case .enabled: String(localized: "Enabled")
        case .suspended: String(localized: "Suspended")
        case .unversioned: String(localized: "Off")
        case nil: "--"
        }
    }
}

private struct CounterRow: View {
    @Bindable var counter: ItemCounter

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("\(Format.count(counter.objects)) objects · \(Format.size(counter.bytes))").monospacedDigit()
                if !counter.isComplete && counter.error == nil {
                    ProgressView().controlSize(.small)
                    Button("Stop") { counter.cancel() }.controlSize(.small)
                }
            }
            if let error = counter.error { Text(error.message).font(.caption).foregroundStyle(.secondary) }
        }
        .font(.callout)
    }
}
