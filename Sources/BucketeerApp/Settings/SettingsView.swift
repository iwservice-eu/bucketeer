import AppKit
import BucketeerAccounts
import BucketeerCore
import SwiftUI

/// Settings (⌘,): General · Accounts · Transfers · Advanced (spec 10).
struct SettingsView: View {
    @Bindable var model = AppModel.shared

    var body: some View {
        TabView(selection: $model.settingsTab) {
            Tab("General", systemImage: "gearshape", value: SettingsTab.general) { GeneralSettings() }
            Tab("Accounts", systemImage: "person.crop.circle", value: SettingsTab.accounts) { AccountsSettings() }
            Tab("Transfers", systemImage: "arrow.up.arrow.down", value: SettingsTab.transfers) { TransferSettings() }
            Tab("Advanced", systemImage: "gearshape.2", value: SettingsTab.advanced) { AdvancedSettings() }
        }
        .scenePadding()
    }
}

// MARK: - General

private struct GeneralSettings: View {
    @AppStorage(SettingsKey.newWindowsOpen) private var newWindowsOpen = "lastLocation"
    @AppStorage(SettingsKey.defaultView) private var defaultView = "list"
    @AppStorage(SettingsKey.relativeDates) private var relativeDates = true
    @AppStorage(SettingsKey.binarySizes) private var binarySizes = false
    @AppStorage(SettingsKey.alwaysConfirmDeletes) private var alwaysConfirmDeletes = false
    @AppStorage(SettingsKey.largeOperationObjects) private var largeObjects = 10_000
    @AppStorage(SettingsKey.largeOperationGB) private var largeGB = 100
    @AppStorage(SettingsKey.autoCheckUpdates) private var autoCheck = true

    var body: some View {
        Form {
            Picker("New windows open:", selection: $newWindowsOpen) {
                Text("Last location").tag("lastLocation")
                Text("Favorites").tag("favorites")
            }
            .fixedSize()
            Picker("Default view:", selection: $defaultView) {
                Text("List").tag("list")
                Text("Columns").tag("columns")
            }
            .fixedSize()
            Picker("Dates:", selection: $relativeDates) {
                Text("Relative").tag(true)
                Text("Absolute").tag(false)
            }
            .fixedSize()
            Picker("Sizes:", selection: $binarySizes) {
                Text("Decimal (like Finder)").tag(false)
                Text("Binary (GiB)").tag(true)
            }
            .fixedSize()
            LabeledContent("Deleting:") {
                VStack(alignment: .leading, spacing: 4) {
                    Toggle("Always confirm deletes", isOn: $alwaysConfirmDeletes)
                    Text("When off, deleting in a versioned bucket doesn’t ask — it only adds a delete marker and can be undone with ⌘Z. Deletes that can’t be undone always ask.")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            // The threshold can be raised but not turned off (spec 5.7, review P1-8).
            LabeledContent("Large operations:") {
                LargeOperationFields(objects: $largeObjects, gigabytes: $largeGB)
            }
            LabeledContent {
                Text("Shows object count, size and estimated requests before starting.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 380, alignment: .leading)
            } label: {
                EmptyView()
            }
            LabeledContent("Updates:") {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        // Off until updates ship, so the checkbox doesn't promise anything (review N3-10).
                        Toggle("Automatically check for updates", isOn: .constant(false)).disabled(true)
                        Button("Check Now") {}.disabled(true)
                    }
                    Text("Automatic updates aren’t available in this version yet.").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .frame(width: 560)
        .fixedSize(horizontal: false, vertical: true)
    }
}

// MARK: - Transfers

private struct TransferSettings: View {
    @AppStorage(SettingsKey.saveDownloadsTo) private var saveTo = "downloads"
    @AppStorage(SettingsKey.simultaneousTransfers) private var simultaneous = 4
    @AppStorage(SettingsKey.partsPerFile) private var parts = 4
    @AppStorage(SettingsKey.multipartThresholdMB) private var multipartMB = 16
    @AppStorage(SettingsKey.partSizeMB) private var partSize = 0
    @AppStorage(SettingsKey.limitUpload) private var limitUpload = false
    @AppStorage(SettingsKey.uploadLimitMBps) private var uploadLimit = 10
    @AppStorage(SettingsKey.limitDownload) private var limitDownload = false
    @AppStorage(SettingsKey.downloadLimitMBps) private var downloadLimit = 10
    @AppStorage(SettingsKey.retryCount) private var retry = 3
    @AppStorage(SettingsKey.conflictPolicy) private var conflict = "ask"
    @AppStorage(SettingsKey.verifyChecksums) private var verify = true
    @AppStorage(SettingsKey.removeFinished) private var removeFinished = "day"
    @AppStorage(SettingsKey.resumeOnLaunch) private var resumeOnLaunch = false
    @AppStorage(SettingsKey.notifyInBackground) private var notify = true

    var body: some View {
        Form {
            Picker("Save downloads to:", selection: $saveTo) {
                Text("Downloads").tag("downloads")
                Text("Ask for each download").tag("ask")
                ForEach(AppModel.shared.folderGrants.filter { $0.purpose == .downloads }) { grant in
                    Text(grant.displayPath).tag(grant.id.uuidString)
                }
                Divider()
                Text("Other…").tag("other")
            }
            .fixedSize()
            .onChange(of: saveTo) { old, new in
                guard new == "other" else { return }
                Task {
                    if await FolderAccessPanel.run(.downloads),
                       let grant = AppModel.shared.folderGrants.last(where: { $0.purpose == .downloads }) {
                        saveTo = grant.id.uuidString
                    } else {
                        saveTo = old
                    }
                }
            }
            LabeledContent("Simultaneous transfers:") {
                NumberStepper(value: $simultaneous, range: 1...16, unit: String(localized: "files"),
                              accessibilityLabel: String(localized: "Simultaneous transfers"))
            }
            LabeledContent("Parts per large file:") {
                NumberStepper(value: $parts, range: 1...16, unit: String(localized: "parts"),
                              accessibilityLabel: String(localized: "Parts per large file"))
            }
            Picker("Use multipart above:", selection: $multipartMB) {
                ForEach([8, 16, 32, 64, 128], id: \.self) { Text("\($0) MB").tag($0) }
            }
            .fixedSize()
            Picker("Part size:", selection: $partSize) {
                Text("Automatic").tag(0)
                ForEach([8, 16, 32, 64, 128], id: \.self) { Text("\($0) MB").tag($0) }
            }
            .fixedSize()
            // “☐ Limit upload speed to [10] MB/s” — the checkbox carries the title (review P2-12).
            Toggle(isOn: $limitUpload) {
                HStack(spacing: 6) {
                    Text("Limit upload speed to")
                    TextField("", value: $uploadLimit, format: .number).frame(width: 50).disabled(!limitUpload)
                        .accessibilityLabel("Upload limit in megabytes per second")
                    Text("MB/s")
                }
            }
            Toggle(isOn: $limitDownload) {
                HStack(spacing: 6) {
                    Text("Limit download speed to")
                    TextField("", value: $downloadLimit, format: .number).frame(width: 50).disabled(!limitDownload)
                        .accessibilityLabel("Download limit in megabytes per second")
                    Text("MB/s")
                }
            }
            Picker("When a transfer fails:", selection: $retry) {
                Text("Retry 3 times").tag(3)
                Text("Retry 10 times").tag(10)
                Text("Don’t retry").tag(0)
            }
            .fixedSize()
            Picker("If an item already exists:", selection: $conflict) {
                Text("Ask").tag("ask")
                Text("Replace").tag("replace")
                Text("Skip").tag("skip")
                Text("Keep Both").tag("keepBoth")
            }
            .fixedSize()
            Toggle("Check checksums after transfer", isOn: $verify)
            Picker("Remove finished items:", selection: $removeFinished) {
                Text("Manually").tag("manual")
                Text("After one day").tag("day")
                Text("After one week").tag("week")
            }
            .fixedSize()
            Toggle("Resume transfers on launch", isOn: $resumeOnLaunch)
            Toggle("Notify when transfers finish in the background", isOn: $notify)
        }
        .frame(width: 520)
        .fixedSize(horizontal: false, vertical: true)
    }
}

// MARK: - Advanced

private struct AdvancedSettings: View {
    @AppStorage(SettingsKey.createFolderMarkers) private var markers = true
    @AppStorage(SettingsKey.guessContentType) private var guessType = true
    @AppStorage(SettingsKey.cacheLimitGB) private var cacheGB = 2
    @AppStorage(SettingsKey.listingPageSize) private var pageSize = 1000
    @AppStorage(SettingsKey.requestTimeout) private var timeout = 60
    @AppStorage(SettingsKey.useSystemProxy) private var systemProxy = true
    @AppStorage(SettingsKey.logRequests) private var logRequests = false
    @State private var selectedGrant: FolderGrant.ID?
    @State private var resetDone = false
    let model = AppModel.shared

    var body: some View {
        // Same column layout and checkboxes as General and Transfers; height follows the content (review P2-11).
        Form {
            LabeledContent("Folder Access:") {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Folders on this Mac that you’ve allowed Bucketeer to use.")
                        .font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Table(model.folderGrants, selection: $selectedGrant) {
                        TableColumn("Folder") { grant in Text(grant.displayPath).lineLimit(1).truncationMode(.middle) }
                        TableColumn("Used for") { grant in Text(usedFor(grant)) }
                        TableColumn("Status") { grant in
                            let ok = (try? model.folderAccess.url(forGrant: grant.id)) != nil
                            Label(ok ? "Granted" : "Needs access", systemImage: ok ? "checkmark.circle" : "exclamationmark.triangle")
                                .foregroundStyle(ok ? Color.secondary : Color.orange)
                        }
                        .width(110)
                    }
                    .frame(height: 120)
                    // Empty: no alternating stripes under the “No folders yet” text (review N3-11).
                    .alternatingRowBackgrounds(model.folderGrants.isEmpty ? .disabled : .enabled)
                    .overlay {
                        if model.folderGrants.isEmpty {
                            Text("No folders yet").foregroundStyle(.secondary)
                        }
                    }
                    HStack {
                        Menu("Grant Access…") {
                            Button("AWS Profiles (~/.aws)…") { Task { _ = await FolderAccessPanel.run(.awsProfiles) } }
                            Button("SSH Keys (~/.ssh)…") { Task { _ = await FolderAccessPanel.run(.sshKeys) } }
                            Button("Download Folder…") { Task { _ = await FolderAccessPanel.run(.downloads) } }
                        }
                        .menuStyle(.button)
                        .fixedSize()
                        Button("Remove") {
                            if let selectedGrant { model.revokeGrant(selectedGrant) }
                            selectedGrant = nil
                        }
                        .disabled(selectedGrant == nil)
                        Button("Show in Finder") {
                            if let id = selectedGrant, let url = try? model.folderAccess.url(forGrant: id) {
                                NSWorkspace.shared.activateFileViewerSelecting([url])
                            }
                        }
                        .disabled(selectedGrant == nil)
                    }
                    Text("Removing a folder doesn’t delete anything. Accounts or transfers that use it will ask again.")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.bottom, 8)
            LabeledContent("Uploads:") {
                VStack(alignment: .leading, spacing: 6) {
                    Toggle("Create folder marker objects", isOn: $markers)
                    Toggle("Guess Content-Type from file extension", isOn: $guessType)
                }
            }
            LabeledContent("Cache for opened files:") {
                HStack {
                    Picker("Cache for opened files", selection: $cacheGB) {
                        ForEach([1, 2, 5, 10, 20], id: \.self) { Text("\($0) GB").tag($0) }
                    }
                    .labelsHidden()
                    .fixedSize()
                    Button("Clear Now") { clearCache() }
                }
            }
            Picker("Page size for listings:", selection: $pageSize) {
                ForEach([100, 250, 500, 1000], id: \.self) { Text("\($0)").tag($0) }
            }
            .fixedSize()
            Picker("Request timeout:", selection: $timeout) {
                ForEach([15, 30, 60, 120, 300], id: \.self) { Text("\($0) seconds").tag($0) }
            }
            .fixedSize()
            LabeledContent("Network:") {
                Toggle("Use system proxy", isOn: $systemProxy)
            }
            LabeledContent("Diagnostics:") {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Toggle("Log requests", isOn: $logRequests)
                        Button("Show Log in Finder") {
                            if let logs = try? FileManager.default.url(for: .libraryDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
                                .appending(path: "Logs") {
                                try? FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
                                NSWorkspace.shared.activateFileViewerSelecting([logs])
                            }
                        }
                    }
                    Text("Bucketeer doesn’t send usage data or crash reports.").font(.caption).foregroundStyle(.secondary)
                }
            }
            LabeledContent("Reset:") {
                VStack(alignment: .leading, spacing: 6) {
                    Button("Forget Discovered Server Limitations") { model.forgetDiscoveredLimitations() }
                    HStack {
                        Button("Reset All Warnings") {
                            for key in UserDefaults.standard.dictionaryRepresentation().keys where key.hasPrefix("warningShown.") {
                                UserDefaults.standard.removeObject(forKey: key)
                            }
                            resetDone = true
                        }
                        if resetDone { Image(systemName: "checkmark").foregroundStyle(.secondary) }
                    }
                }
            }
        }
        .frame(width: 640)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func usedFor(_ grant: FolderGrant) -> String {
        let name = FolderAccessCopy.purposeName(grant.purpose)
        if grant.purpose == .awsProfiles {
            let count = model.profileAccountCount
            return count == 1 ? "\(name) · 1 account" : "\(name) · \(count) accounts"
        }
        return name
    }

    private func clearCache() {
        if let cache = try? FileManager.default.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: false)
            .appending(path: "Opened") {
            // Cached copies are read-only; make them writable so they can be removed.
            if let enumerator = FileManager.default.enumerator(at: cache, includingPropertiesForKeys: nil) {
                for case let url as URL in enumerator {
                    try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
                }
            }
            try? FileManager.default.removeItem(at: cache)
        }
    }
}

/// Number field + stepper + unit (“[4] ⇅ files”) — the value sits next to the stepper (review P2-12).
private struct NumberStepper: View {
    @Binding var value: Int
    let range: ClosedRange<Int>
    let unit: String
    let accessibilityLabel: String

    var body: some View {
        HStack(spacing: 4) {
            TextField("", value: Binding(get: { value }, set: { value = min(max($0, range.lowerBound), range.upperBound) }),
                      format: .number)
                .frame(width: 40)
                .multilineTextAlignment(.trailing)
                .accessibilityLabel(accessibilityLabel)
            Stepper(accessibilityLabel, value: $value, in: range).labelsHidden()
            Text(unit)
        }
    }
}

/// “Warn above [10,000] objects or [100] GB”. A `Form` aligns the first text field it finds in a row with its control
/// column, which pushed this row out of line (review P2-11); drawn in an overlay, the fields don't take part in that.
private struct LargeOperationFields: View {
    @Binding var objects: Int
    @Binding var gigabytes: Int

    var body: some View {
        // The hidden text gives the row its first text baseline (so the label lines up); the overlay holds the fields.
        Text("Warn above")
            .hidden()
            .frame(width: 300, height: 24, alignment: .leading)
            .overlay(alignment: .leading) {
                HStack(spacing: 6) {
                    Text("Warn above")
                    TextField("", value: $objects, format: .number).frame(width: 70)
                        .accessibilityLabel("Warn above this number of objects")
                    Text("objects or")
                    TextField("", value: $gigabytes, format: .number).frame(width: 50)
                        .accessibilityLabel("Warn above this size in gigabytes")
                    Text("GB")
                }
                .fixedSize()
            }
            .accessibilityElement(children: .contain)
    }
}
