import BucketeerCore
import SwiftUI

/// Edit Rule sheet: rules read like sentences (spec 8.2). Nothing is saved to the server here.
struct RuleEditorSheet: View {
    @State var draft: RuleDraft
    let isNew: Bool
    let otherNames: [String]
    /// Name and prefix of the other rules (for the overlap warning).
    let otherPrefixes: [(name: String, prefix: String)]
    let ref: BucketRef
    let showVersioning: () -> Void
    let onDone: (RuleDraft) -> Void
    @State private var showXML = false
    @State private var sizeUnit: SizeUnit = .megabytes

    /// Unit of the size filter fields (review P3-8); the draft keeps bytes.
    enum SizeUnit: Int64, CaseIterable, Identifiable {
        case kilobytes = 1_000, megabytes = 1_000_000, gigabytes = 1_000_000_000
        var id: Int64 { rawValue }
        var title: String {
            switch self {
            case .kilobytes: "KB"
            case .megabytes: "MB"
            case .gigabytes: "GB"
            }
        }
        static func fitting(_ values: [Int64]) -> SizeUnit {
            let nonzero = values.filter { $0 > 0 }
            guard !nonzero.isEmpty else { return .megabytes }
            return allCases.reversed().first { unit in nonzero.allSatisfy { $0 % unit.rawValue == 0 } } ?? .kilobytes
        }
    }
    @Environment(\.dismiss) private var dismiss

    private var session: AccountSession? { AppModel.shared.session(ref.accountID) }
    private var versioning: BucketVersioningStatus? { session?.versioning[ref.bucket] }
    private var versioned: Bool { versioning == .enabled || versioning == .suspended }
    private var classGroups: [ComboSuggestionGroup] {
        StorageClassSuggestions.groups(seen: session?.seenStorageClasses ?? [], transitionsOnly: true)
    }

    var body: some View {
        let problems = draft.problems(otherNames: otherNames)
        VStack(alignment: .leading, spacing: 12) {
            Text(isNew ? "New Rule" : "Edit Rule").font(.headline)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Text("Name").foregroundStyle(.secondary)
                        TextField("Name", text: $draft.name).labelsHidden().frame(width: 260)
                        Spacer()
                        Toggle("Enabled", isOn: $draft.enabled)
                    }
                    appliesTo
                    currentVersions
                    noncurrentVersions
                    cleanup
                }
                .padding(.trailing, 4)
            }
            .frame(minHeight: 220, idealHeight: 640, maxHeight: 640)
            // The “what will happen” sentence is always visible above the buttons (review P1-4).
            summary
            if let overlap = overlapWarning {
                Label(overlap, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
            }
            if let problem = problems.first {
                Text(problem).font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Button("View XML") { showXML = true }
                    .buttonStyle(.link)
                    .popover(isPresented: $showXML) {
                        let xml = LifecycleSummary.xml(.standard(draft.rule))
                        VStack(alignment: .trailing) {
                            ScrollView { Text(xml).font(.system(.caption, design: .monospaced)).textSelection(.enabled).padding(6) }
                                .frame(width: 460, height: 260)
                            Button("Copy") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(xml, forType: .string)
                            }
                        }
                        .padding()
                    }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(isNew ? "Add Rule" : "Done") {
                    onDone(draft)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!problems.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 620)
        .onAppear { sizeUnit = .fitting([draft.sizeMin, draft.sizeMax]) }
    }

    private func sizeBinding(_ keyPath: WritableKeyPath<RuleDraft, Int64>) -> Binding<Int64> {
        Binding(get: { draft[keyPath: keyPath] / sizeUnit.rawValue },
                set: { draft[keyPath: keyPath] = $0 * sizeUnit.rawValue })
    }

    private var overlapWarning: String? {
        guard draft.scope == .matching || draft.prefix.isEmpty else { return nil }
        let prefix = draft.scope == .all ? "" : draft.prefix
        guard let other = otherPrefixes.first(where: { $0.prefix == prefix }) else { return nil }
        return String(localized: "Overlaps with rule “\(other.name)” (same prefix).")
    }

    // MARK: Sections

    private var appliesTo: some View {
        GroupBox("Applies to") {
            VStack(alignment: .leading, spacing: 8) {
                Picker("", selection: $draft.scope) {
                    Text("All objects in the bucket").tag(RuleDraft.Scope.all)
                    Text("Objects matching:").tag(RuleDraft.Scope.matching)
                }
                .pickerStyle(.radioGroup)
                .labelsHidden()
                if draft.scope == .matching {
                    Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 6) {
                        GridRow {
                            Text("Prefix").foregroundStyle(.secondary)
                            TextField("app/", text: $draft.prefix)
                                .font(.system(.body, design: .monospaced))
                                .frame(width: 260)
                        }
                        GridRow(alignment: .top) {
                            Text("Tags").foregroundStyle(.secondary)
                            VStack(alignment: .leading, spacing: 4) {
                                ForEach(draft.tags.indices, id: \.self) { index in
                                    HStack {
                                        TextField("key", text: $draft.tags[index].key).frame(width: 110)
                                        Text("=")
                                        TextField("value", text: $draft.tags[index].value).frame(width: 110)
                                        Button { draft.tags.remove(at: index) } label: { Image(systemName: "xmark.circle.fill") }
                                            .buttonStyle(.borderless)
                                            .accessibilityLabel("Remove Tag")
                                    }
                                }
                                Button("Add Tag") { draft.tags.append(S3Tag(key: "", value: "")) }.buttonStyle(.link)
                            }
                        }
                        GridRow {
                            Text("Size").foregroundStyle(.secondary)
                            HStack {
                                Picker("", selection: $draft.sizeMode) {
                                    Text("Any size").tag(RuleDraft.SizeMode.any)
                                    Text("Larger than…").tag(RuleDraft.SizeMode.larger)
                                    Text("Smaller than…").tag(RuleDraft.SizeMode.smaller)
                                    Text("Between…").tag(RuleDraft.SizeMode.between)
                                }
                                .labelsHidden()
                                .fixedSize()
                                if draft.sizeMode == .larger || draft.sizeMode == .between {
                                    TextField("", value: sizeBinding(\.sizeMin), format: .number).frame(width: 80)
                                        .accessibilityLabel("Minimum size")
                                }
                                if draft.sizeMode == .between { Text("and") }
                                if draft.sizeMode == .smaller || draft.sizeMode == .between {
                                    TextField("", value: sizeBinding(\.sizeMax), format: .number).frame(width: 80)
                                        .accessibilityLabel("Maximum size")
                                }
                                if draft.sizeMode != .any {
                                    Picker("Unit", selection: Binding(get: { sizeUnit }, set: { unit in
                                        // Keep the numbers the user typed, in the new unit.
                                        let min = draft.sizeMin / sizeUnit.rawValue, max = draft.sizeMax / sizeUnit.rawValue
                                        sizeUnit = unit
                                        draft.sizeMin = min * unit.rawValue
                                        draft.sizeMax = max * unit.rawValue
                                    })) {
                                        ForEach(SizeUnit.allCases) { Text($0.title).tag($0) }
                                    }
                                    .labelsHidden()
                                    .fixedSize()
                                    .accessibilityLabel("Size unit")
                                }
                            }
                        }
                    }
                    .padding(.leading, 20)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(6)
        }
    }

    private var currentVersions: some View {
        GroupBox("Current versions") {
            VStack(alignment: .leading, spacing: 8) {
                ForEach($draft.transitions) { $transition in
                    HStack {
                        if transition.id == draft.transitions.first?.id {
                            Toggle("Move to", isOn: $draft.transitionsEnabled)
                        } else {
                            Text("then to").padding(.leading, 20)
                        }
                        ComboBox(text: $transition.storageClass, groups: classGroups, placeholder: "GLACIER_IR", monospaced: true)
                            .frame(width: 190)
                        Text("after")
                        TextField("", value: $transition.days, format: .number).frame(width: 50)
                            .accessibilityLabel("Days until transition")
                        Text("days")
                        if transition.id == draft.transitions.last?.id {
                            Button { draft.transitions.append(.init(days: transition.days + 30)) } label: { Image(systemName: "plus") }
                                .accessibilityLabel("Add Transition")
                        }
                        if draft.transitions.count > 1 {
                            Button { draft.transitions.removeAll { $0.id == transition.id } } label: { Image(systemName: "minus") }
                                .accessibilityLabel("Remove Transition")
                        }
                    }
                    .disabled(!draft.transitionsEnabled && transition.id != draft.transitions.first?.id)
                }
                if draft.transitionsEnabled {
                    Text("Type any storage class or tier name your server accepts. The server validates it when you save.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                HStack {
                    Toggle(versioned ? "Expire (add delete marker) after" : "Delete after", isOn: $draft.expireEnabled)
                        .disabled(draft.removeExpiredMarkers)
                    if draft.expireMode == .days {
                        TextField("", value: $draft.expireDays, format: .number).frame(width: 60)
                            .accessibilityLabel("Days until expiration")
                    } else {
                        DatePicker("", selection: $draft.expireDate, displayedComponents: .date).labelsHidden()
                    }
                    Picker("", selection: $draft.expireMode) {
                        Text("days since creation").tag(RuleDraft.ExpireMode.days)
                        Text("on date…").tag(RuleDraft.ExpireMode.date)
                    }
                    .labelsHidden()
                    .fixedSize()
                }
                .disabled(draft.removeExpiredMarkers)
                if draft.removeExpiredMarkers {
                    Text("Not available together with “Remove expired delete markers” (same XML element).")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(6)
        }
    }

    private var noncurrentVersions: some View {
        GroupBox("Noncurrent versions") {
            VStack(alignment: .leading, spacing: 8) {
                if versioning == .unversioned {
                    HStack {
                        Text("Versioning has never been enabled on “\(ref.bucket)”, so there are no noncurrent versions.")
                            .font(.callout).foregroundStyle(.secondary)
                        Button("Versioning Settings…") {
                            dismiss()
                            showVersioning()
                        }
                        .buttonStyle(.link)
                    }
                }
                Group {
                    HStack {
                        Toggle("Move to", isOn: $draft.noncurrentTransitionEnabled)
                        ComboBox(text: $draft.noncurrentTransition.storageClass, groups: classGroups, placeholder: "GLACIER", monospaced: true)
                            .frame(width: 190)
                        Text("after")
                        TextField("", value: $draft.noncurrentTransition.days, format: .number).frame(width: 50)
                            .accessibilityLabel("Days until noncurrent versions move")
                        Text("days")
                    }
                    HStack {
                        Toggle("Permanently delete after", isOn: $draft.noncurrentExpireEnabled)
                        TextField("", value: $draft.noncurrentDays, format: .number).frame(width: 50)
                            .accessibilityLabel("Days until noncurrent versions are deleted")
                        Text("days,")
                        Toggle("keeping the newest", isOn: $draft.keepNewerEnabled)
                        TextField("", value: $draft.keepNewer, format: .number).frame(width: 40).disabled(!draft.keepNewerEnabled)
                            .accessibilityLabel("Number of newest versions to keep")
                        Text("versions")
                    }
                    Toggle("Remove expired delete markers", isOn: $draft.removeExpiredMarkers)
                        .disabled(draft.expireEnabled)
                }
                .disabled(versioning == .unversioned)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(6)
        }
    }

    private var cleanup: some View {
        GroupBox("Cleanup") {
            HStack {
                Toggle("Abort incomplete multipart uploads after", isOn: $draft.abortEnabled)
                TextField("", value: $draft.abortDays, format: .number).frame(width: 50)
                    .accessibilityLabel("Days until incomplete uploads are aborted")
                Text("days")
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(6)
        }
    }

    private var summary: some View {
        let sentence = LifecycleSummary.sentence(draft, versioned: versioned)
        return HStack(alignment: .top, spacing: 8) {
            Image(systemName: "info.circle").foregroundStyle(.secondary)
            Text(sentence).fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
        .accessibilityElement(children: .combine)
        .accessibilityLabel(String(sentence.characters))
        .onChange(of: String(sentence.characters)) { _, text in
            // Read the new sentence after a field changes, without interrupting (spec 14.1, review P2-17).
            var announcement = AttributedString(text)
            announcement.accessibilitySpeechAnnouncementPriority = .low
            AccessibilityNotification.Announcement(announcement).post()
        }
    }
}
