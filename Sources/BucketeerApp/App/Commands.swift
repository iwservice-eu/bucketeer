import AppKit
import SwiftUI

/// The menu bar is the source of truth for actions and shortcuts (spec 11.1).
struct BucketeerCommands: Commands {
    @FocusedValue(\.browser) private var browser
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings
    @AppStorage(SettingsKey.showPathBar) private var showPathBar = true
    @AppStorage(SettingsKey.showStatusBar) private var showStatusBar = true

    private var hasLocation: Bool { browser?.location != nil }
    private var hasSelection: Bool { !(browser?.selection.isEmpty ?? true) }
    private var selected: [BrowserItem] { browser?.selectedItems ?? [] }

    var body: some Commands {
        CommandGroup(after: .appInfo) {
            Button("Check for Updates…") {}.disabled(true)
        }

        // MARK: File
        CommandGroup(replacing: .newItem) {
            Button("New Window") { openWindow(value: WindowValue(location: browser?.location, viewMode: browser?.viewMode)) }
                .keyboardShortcut("n")
            Button("New Tab") {
                TabbingCoordinator.pendingTabParent = NSApp.keyWindow
                openWindow(value: WindowValue(location: browser?.location, viewMode: browser?.viewMode))
            }
            .keyboardShortcut("t")
            Button("New Folder") { browser?.newFolder() }
                .keyboardShortcut("n", modifiers: [.command, .shift])
                .disabled(!hasLocation)
            Button("New Bucket…") { browser?.sheet = .newBucket(accountID: browser?.location?.accountID ?? AppModel.shared.accounts.first?.id) }
                .keyboardShortcut("n", modifiers: [.command, .option])
                .disabled(browser == nil || AppModel.shared.accounts.isEmpty)
            Button("Add Account…") { browser?.sheet = .addAccount(startWithImport: false) }
                .disabled(browser == nil)
            Divider()
            Button("Open") {
                if isEditingText() { NSApp.sendAction(#selector(NSResponder.moveToEndOfDocument(_:)), to: nil, from: nil) } else { browser?.openSelection() }
            }
            .keyboardShortcut("o")
            .disabled(!hasSelection)
            Button("Open in New Tab") {
                guard let browser, let location = browser.location, let folder = selected.first(where: \.isFolder) else { return }
                browser.openInNewTab(Location(accountID: location.accountID, bucket: location.bucket, prefix: folder.key))
            }
            .keyboardShortcut("o", modifiers: [.command, .control])
            .disabled(!selected.contains(where: \.isFolder))
            Divider()
            Button("Upload…") { browser?.chooseFilesToUpload(withOptions: false) }
                .keyboardShortcut("u")
                .disabled(!hasLocation)
            Button("Upload with Options…") { browser?.chooseFilesToUpload(withOptions: true) }
                .keyboardShortcut("u", modifiers: [.command, .option])
                .disabled(!hasLocation)
            Button(browser?.showVersions == true && selected.contains { $0.kind == .version } ? "Download This Version" : "Download") {
                browser?.download(selected)
            }
            .keyboardShortcut("d", modifiers: [.command, .shift])
            .disabled(!hasSelection)
            Button("Download To…") { browser?.downloadTo(selected) }
                .keyboardShortcut("d", modifiers: [.command, .shift, .option])
                .disabled(!hasSelection)
            Divider()
            Button("Get Info") {
                browser?.showInspector = true
                browser?.inspectorTab = .info
            }
            .keyboardShortcut("i")
            .disabled(!hasLocation)
            Button("Rename") { browser?.beginRename() }
                .disabled(selected.count != 1)
            Button("Duplicate") { browser?.duplicate(selected) }
                .keyboardShortcut("d")
                .disabled(!hasSelection || selected.contains(where: \.isFolder))
            Button("Calculate Size") { browser?.calculateSize(selected.first(where: \.isFolder)) }
                .disabled(!hasLocation)
            Button("Add to Favorites") {
                guard let browser, let location = browser.location else { return }
                if let folder = selected.first(where: \.isFolder) {
                    AppModel.shared.addFavorite(Location(accountID: location.accountID, bucket: location.bucket, prefix: folder.key))
                } else {
                    AppModel.shared.addFavorite(location)
                }
            }
            .keyboardShortcut("t", modifiers: [.command, .control])
            .disabled(!hasLocation)
            Divider()
            Button("Delete") {
                if isEditingText() {
                    NSApp.sendAction(#selector(NSResponder.deleteToBeginningOfLine(_:)), to: nil, from: nil)
                } else {
                    browser?.delete(selected)
                }
            }
            .keyboardShortcut(.delete, modifiers: .command)
            .disabled(!hasSelection)
            Button(browser?.showVersions == true ? "Delete Version Permanently…" : "Delete All Versions…") {
                guard let browser else { return }
                if browser.showVersions { browser.deleteVersionsPermanently(selected) }
                else if let item = selected.first { browser.deleteAllVersions(item) }
            }
            .keyboardShortcut(.delete, modifiers: [.command, .option])
            .disabled(!hasSelection || browser?.versioningStatus == .unversioned)
        }

        // MARK: Edit
        CommandGroup(after: .pasteboard) {
            Button("Move Item Here") { browser?.paste(move: true) }
                .keyboardShortcut("v", modifiers: [.command, .option])
                .disabled(!(browser?.canPaste ?? false))
            Divider()
            Button("Copy S3 URI") { browser?.copyS3URIs(selected) }
                .keyboardShortcut("c", modifiers: [.command, .option])
                .disabled(!hasLocation)
            Button("Copy Object URL") { browser?.copyObjectURLs(selected) }
                .keyboardShortcut("c", modifiers: [.command, .control])
                .disabled(!hasLocation)
            Button("Copy Name") { browser?.copyNames(selected) }
                .disabled(!hasSelection)
        }
        CommandGroup(replacing: .textEditing) {
            Button("Find") { browser?.focusSearch?() }
                .keyboardShortcut("f")
                .disabled(!hasLocation)
        }

        // MARK: View
        CommandGroup(before: .sidebar) {
            Button("as List") { browser?.setViewMode(.list) }
                .keyboardShortcut("1")
                .disabled(!hasLocation)
            Button("as Columns") { browser?.setViewMode(.columns) }
                .keyboardShortcut("2")
                .disabled(!hasLocation)
            Divider()
        }
        CommandGroup(after: .sidebar) {
            Button(browser?.showInspector == true ? "Hide Inspector" : "Show Inspector") { browser?.showInspector.toggle() }
                .keyboardShortcut("i", modifiers: [.command, .option])
            Button(showPathBar ? "Hide Path Bar" : "Show Path Bar") { showPathBar.toggle() }
                .keyboardShortcut("p", modifiers: [.command, .option])
            Button(showStatusBar ? "Hide Status Bar" : "Show Status Bar") { showStatusBar.toggle() }
                .keyboardShortcut("/")
            // Same choices as the table header menu (spec 11.1, review P2-9).
            Menu("Columns") {
                ForEach(columnChoices, id: \.id) { column in
                    Toggle(column.title, isOn: Binding(get: { !(browser?.hiddenColumns.contains(column.id) ?? false) },
                                                       set: { _ in browser?.toggleColumn(column.id) }))
                }
            }
            .disabled(!hasLocation || browser?.viewMode == .columns)
            Divider()
            Button(browser?.showVersions == true ? "Hide Versions" : "Show Versions") { browser?.showVersions.toggle() }
                .keyboardShortcut(".", modifiers: [.command, .shift])
                .disabled(!(browser?.canShowVersions ?? false))
            Divider()
            Menu("Sort By") {
                ForEach(Array([SortColumn.name, .size, .modified, .storageClass].enumerated()), id: \.offset) { index, column in
                    Toggle(column.title, isOn: Binding(get: { browser?.sort.column == column },
                                                       set: { if $0 { browser?.sort.column = column } }))
                        .keyboardShortcut(KeyEquivalent(Character("\(index + 1)")), modifiers: [.command, .option, .control])
                        .disabled(browser?.viewMode == .columns && column != .name)
                }
                Divider()
                Toggle("Ascending", isOn: Binding(get: { browser?.sort.ascending ?? true }, set: { if $0 { browser?.sort.ascending = true } }))
                Toggle("Descending", isOn: Binding(get: { !(browser?.sort.ascending ?? true) }, set: { if $0 { browser?.sort.ascending = false } }))
                if browser?.viewMode == .columns {
                    Divider()
                    Text("Switch to List view to sort by size or date.")
                }
            }
            .disabled(!hasLocation)
            Divider()
            Button("Refresh") { browser?.refresh() }
                .keyboardShortcut("r")
                .disabled(!hasLocation)
            Button("Load All Items") { browser?.currentListing?.loadAll() }
                .keyboardShortcut("r", modifiers: [.command, .option])
                .disabled(!hasLocation || (browser?.currentListing?.isComplete ?? true))
            Button("Stop Loading") {
                browser?.currentListing?.stop()
                for counter in browser?.folderSizes.values.map({ $0 }) ?? [] { counter.cancel() }
            }
            .keyboardShortcut(".")
            .disabled(!(browser?.currentListing?.isLoading ?? false))
            Divider()
        }

        // MARK: Go
        CommandMenu("Go") {
            Button("Back") { browser?.goBack() }
                .keyboardShortcut("[")
                .disabled(!(browser?.canGoBack ?? false))
            Button("Forward") { browser?.goForward() }
                .keyboardShortcut("]")
                .disabled(!(browser?.canGoForward ?? false))
            Button("Enclosing Folder") {
                if isEditingText() { NSApp.sendAction(#selector(NSResponder.moveToBeginningOfDocument(_:)), to: nil, from: nil) } else { browser?.goToEnclosingFolder() }
            }
            .keyboardShortcut(.upArrow, modifiers: .command)
            .disabled(!(browser?.canGoUp ?? false))
            Divider()
            Button("Go to Path…") { browser?.sheet = .goToPath }
                .keyboardShortcut("g", modifiers: [.command, .shift])
                .disabled(browser == nil || AppModel.shared.accounts.isEmpty)
            Button("Reconnect") {
                guard let browser, let session = browser.session else { return }
                session.invalidateConnection()
                Task { await session.refreshBuckets() }
                browser.currentListing?.retry()
            }
            .disabled(browser?.session?.problem == nil && browser?.currentListing?.error == nil)
            Divider()
            Menu("Favorites") {
                ForEach(AppModel.shared.favorites) { favorite in
                    Button(favorite.label) { browser?.navigate(to: favorite.location) }
                }
            }
            Menu("Accounts") {
                ForEach(AppModel.shared.accounts) { account in
                    Menu(account.name) {
                        ForEach(AppModel.shared.session(account.id)?.buckets ?? [], id: \.self) { bucket in
                            Button(bucket) { browser?.openBucket(BucketRef(accountID: account.id, bucket: bucket)) }
                        }
                    }
                }
            }
            Menu("Recent Locations") {
                ForEach(AppModel.shared.recentLocations, id: \.self) { location in
                    Button("\(location.bucket)/\(location.prefix)") { browser?.navigate(to: location) }
                }
            }
        }

        // MARK: Bucket
        CommandMenu("Bucket") {
            Button("Bucket Settings…") { browser?.openBucketSettings() }
                .keyboardShortcut("i", modifiers: [.command, .shift])
                .disabled(!hasLocation)
            Button("Versioning…") { browser?.openBucketSettings(tab: .versioning) }
                .disabled(!hasLocation)
            Button("Lifecycle Rules…") { browser?.openBucketSettings(tab: .lifecycle) }
                .disabled(!hasLocation)
            Divider()
            Button("Add Bucket by Name…") {
                if let id = browser?.location?.accountID ?? AppModel.shared.accounts.first?.id { browser?.sheet = .addBucketByName(accountID: id) }
            }
            .disabled(browser == nil || AppModel.shared.accounts.isEmpty)
            Button("Refresh Buckets") {
                for session in AppModel.shared.sessions.values { Task { await session.refreshBuckets() } }
            }
            .keyboardShortcut("r", modifiers: [.command, .shift])
            Divider()
            Button("Delete Bucket…") {
                guard let location = browser?.location else { return }
                browser?.sheet = .deleteBucket(BucketRef(accountID: location.accountID, bucket: location.bucket))
            }
            .disabled(!hasLocation)
        }

        // MARK: Window
        CommandGroup(before: .windowArrangement) {
            Button("Transfers") { openWindow(id: TransfersWindow.id) }
                .keyboardShortcut("l", modifiers: [.command, .option])
            if AppModel.shared.transfers.hasPausableJobs || !AppModel.shared.transfers.hasResumableJobs {
                Button("Pause All Transfers") { AppModel.shared.transfers.pauseAll() }
                    .disabled(!AppModel.shared.transfers.hasPausableJobs)
            } else {
                Button("Resume All Transfers") { AppModel.shared.transfers.resumeAll() }
            }
            Divider()
        }

        // MARK: Help — only items that work until the help content exists (review P3-7).
        // “Report an Issue…” comes back once the project has an issue page; the Help menu keeps its search field.
        CommandGroup(replacing: .help) {}

        ToolbarCommands()
    }

    private var columnChoices: [(id: String, title: String)] {
        var choices: [(id: String, title: String)] = [
            ("size", String(localized: "Size")), ("modified", String(localized: "Last Modified")),
            ("storageClass", String(localized: "Storage Class")), ("kind", String(localized: "Kind")), ("etag", String(localized: "ETag")),
        ]
        if browser?.showVersions == true { choices.insert(("version", String(localized: "Version ID")), at: 0) }
        return choices
    }
}
