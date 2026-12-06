import AppKit
import BucketeerAccounts
import BucketeerCore
import SwiftUI

extension FocusedValues {
    @Entry var browser: BrowserState?
}

/// Opens new windows as tabs of an existing window (File ▸ New Tab, Open in New Tab).
@MainActor
enum TabbingCoordinator {
    static var pendingTabParent: NSWindow?

    static func adopt(_ window: NSWindow) {
        window.tabbingMode = .preferred
        window.tabbingIdentifier = "BucketeerBrowser"
        if let parent = pendingTabParent, parent !== window {
            pendingTabParent = nil
            parent.addTabbedWindow(window, ordered: .above)
            window.makeKeyAndOrderFront(nil)
        }
    }
}

/// One browser window: sidebar · content · inspector (spec 3).
struct MainWindow: View {
    @Binding var value: WindowValue?
    @State private var browser: BrowserState
    @State private var searchFocused = false
    @Environment(\.openWindow) private var openWindow
    @Environment(\.undoManager) private var undoManager
    @Environment(\.openSettings) private var openSettings
    let model = AppModel.shared

    init(value: Binding<WindowValue?>) {
        _value = value
        var initial = value.wrappedValue
        if initial?.location == nil, AppModel.shared.accounts.count > 0,
           UserDefaults.standard.string(forKey: SettingsKey.newWindowsOpen) != "favorites" {
            initial = WindowValue(id: initial?.id ?? UUID(), location: AppModel.shared.lastLocation, viewMode: initial?.viewMode)
        }
        if initial?.location == nil, let favorite = AppModel.shared.favorites.first {
            initial = WindowValue(id: initial?.id ?? UUID(), location: favorite.location, viewMode: initial?.viewMode)
        }
        _browser = State(initialValue: BrowserState(value: initial))
    }

    var body: some View {
        NavigationSplitView {
            SidebarView(browser: browser)
        } detail: {
            ContentArea(browser: browser)
                .navigationTitle(browser.title)
                .navigationSubtitle(browser.subtitle)
                .toolbar(id: "browser") { MainToolbar(browser: browser) }

                .searchable(text: $browser.filterText, tokens: $browser.startsWith, isPresented: $searchFocused,
                            placement: .toolbar, prompt: Text(filterPrompt)) { token in
                    Text("Starts with “\(token.text)”")
                }
                .searchSuggestions {
                    let text = browser.filterText.trimmingCharacters(in: .whitespaces)
                    if !text.isEmpty && browser.startsWith.isEmpty {
                        Label("Names starting with “\(text)”", systemImage: "text.magnifyingglass")
                            .searchCompletion(StartsWithToken(text: text))
                    }
                }
                .searchScopes($browser.filterScope, activation: .onSearchPresentation) {
                    Text("Loaded Items").tag(FilterScope.loaded)
                    Text("Entire Folder").tag(FilterScope.entireFolder)
                }
        }
        .inspector(isPresented: $browser.showInspector) {
            InspectorView(browser: browser)
                .inspectorColumnWidth(min: 260, ideal: 272, max: 360)
                .toolbar {
                    // The inspector's toolbar items can outlive a hidden inspector; show this one only while it's open.
                    if browser.showInspector {
                        ToolbarItem(placement: .primaryAction) { InspectorToggleButton(browser: browser) }
                    }
                }
        }
        .frame(minWidth: 720, minHeight: 420)
        .focusedSceneValue(\.browser, browser)
        .background(WindowAccessor { window in
            browser.window = window
            TabbingCoordinator.adopt(window)
        })
        .background(
            GeometryReader { proxy in
                Color.clear.onChange(of: proxy.size.width < 900) { _, narrow in
                    if narrow { browser.showInspector = false }
                }
            }
        )
        .onAppear {
            browser.start()
            TransferWindows.register(browser)
            browser.undoManager = undoManager
            browser.openWindowAction = { value, asTab in
                if asTab { TabbingCoordinator.pendingTabParent = browser.window }
                openWindow(value: value)
            }
            browser.openBucketSettingsAction = { target in
                model.pendingBucketSettingsTab[target.ref] = target.tab
                openWindow(id: "bucket-settings", value: target.ref)
            }
            browser.focusSearch = { searchFocused = true }
            #if DEBUG
            DebugHooks.openSettings = { openSettings() }
            DebugHooks.apply(to: browser)
            TransferDebugHooks.openTransfers = { openWindow(id: TransfersWindow.id) }
            TransferDebugHooks.apply(to: browser)
            #endif
        }
        .onChange(of: undoManager) { _, manager in browser.undoManager = manager }
        .onChange(of: browser.location) { _, location in
            value = WindowValue(id: value?.id ?? UUID(), location: location, viewMode: browser.viewMode)
        }
        .onChange(of: browser.viewMode) { _, mode in
            value = WindowValue(id: value?.id ?? UUID(), location: browser.location, viewMode: mode)
        }
        .onChange(of: browser.startsWith) { _, _ in browser.currentListing?.ensureLoaded() }
        .onChange(of: browser.showVersions) { _, _ in browser.currentListing?.ensureLoaded() }
        .onChange(of: model.pendingCertificate?.accountID) { _, id in
            if let id, let pending = model.pendingCertificate, browser.window?.isKeyWindow ?? false,
               case .untrustedCertificate(let certificate) = pending.error.kind {
                model.pendingCertificate = nil
                browser.sheet = .trustCertificate(accountID: id, certificate)
            }
        }
        .sheet(item: $browser.sheet) { sheet in
            BrowserSheetView(sheet: sheet, browser: browser)
        }
        .alert(browser.alert?.title ?? "", isPresented: Binding(get: { browser.alert != nil }, set: { if !$0 { browser.alert = nil } }),
               presenting: browser.alert) { alert in
            Button(alert.confirmTitle, role: alert.isDestructive ? .destructive : nil) { alert.action() }
            Button("Cancel", role: .cancel) {}
        } message: { alert in
            Text(alert.message)
        }
        .alert(browser.errorAlert?.title ?? "", isPresented: Binding(get: { browser.errorAlert != nil }, set: { if !$0 { browser.errorAlert = nil } }),
               presenting: browser.errorAlert) { error in
            Button("OK", role: .cancel) {}
            if !error.details.isEmpty {
                Button("Show Details") { browser.sheet = .errorDetails(error) }
            }
        } message: { error in
            Text(error.message)
        }
    }

    private var filterPrompt: String {
        guard let location = browser.location else { return String(localized: "Filter") }
        let prefix = browser.actionPrefix
        return String(localized: "Filter “\(prefix.isEmpty ? location.bucket : PathParser.lastSegment(prefix))”")
    }
}

// MARK: - Toolbar

/// Toolbar groups (spec 3.3): navigation · view switch · object actions · Transfers · search · inspector.
/// Customizable (`View ▸ Customize Toolbar…`, review P2-9): every item has a stable identifier.
struct MainToolbar: CustomizableToolbarContent {
    @Bindable var browser: BrowserState

    var body: some CustomizableToolbarContent {
        ToolbarItem(id: "back", placement: .navigation) {
            Button { browser.goBack() } label: { Label("Back", systemImage: "chevron.left") }
                .disabled(!browser.canGoBack)
                .help("Back")
        }
        ToolbarItem(id: "forward", placement: .navigation) {
            Button { browser.goForward() } label: { Label("Forward", systemImage: "chevron.right") }
                .disabled(!browser.canGoForward)
                .help("Forward")
        }

        ToolbarItem(id: "viewMode", placement: .primaryAction) {
            Picker("View", selection: Binding(get: { browser.viewMode }, set: { browser.setViewMode($0) })) {
                Label("as List", systemImage: "list.bullet").tag(BrowserViewMode.list)
                Label("as Columns", systemImage: "rectangle.split.3x1").tag(BrowserViewMode.columns)
            }
            .pickerStyle(.segmented)
            .labelStyle(.iconOnly)
            .help("Show items as a list or in columns")
            .disabled(browser.location == nil)
        }

        if #available(macOS 26.0, *) {
            ToolbarSpacer(.fixed, placement: .primaryAction)
        }

        // A fixed toggle with the system “pressed” state, so the mode is visible and nothing shifts (review P2-8).
        ToolbarItem(id: "versions", placement: .primaryAction) {
            Toggle(isOn: $browser.showVersions) {
                Label("Show Versions", systemImage: "clock.arrow.circlepath")
            }
            .toggleStyle(.button)
            .disabled(!browser.canShowVersions)
            .help(browser.showVersions ? "Hide Versions (⇧⌘.)" : "Show Versions (⇧⌘.)")
        }
        ToolbarItem(id: "upload", placement: .primaryAction) {
            Button { browser.chooseFilesToUpload(withOptions: false) } label: { Label("Upload", systemImage: "arrow.up.to.line") }
                .disabled(browser.location == nil)
                .help("Upload…")
        }
        ToolbarItem(id: "download", placement: .primaryAction) {
            Button { browser.download(browser.selectedItems) } label: { Label("Download", systemImage: "arrow.down.to.line") }
                .disabled(browser.selection.isEmpty)
                .help("Download")
        }
        ToolbarItem(id: "newFolder", placement: .primaryAction) {
            Button { browser.newFolder() } label: { Label("New Folder", systemImage: "folder.badge.plus") }
                .disabled(browser.location == nil)
                .help("New Folder")
        }
        ToolbarItem(id: "delete", placement: .primaryAction) {
            Button { browser.delete(browser.selectedItems) } label: { Label("Delete", systemImage: "trash") }
                .disabled(browser.selection.isEmpty)
                .help("Delete")
        }
        ToolbarItem(id: "more", placement: .primaryAction) {
            Menu {
                Button("Copy S3 URI") { browser.copyS3URIs(browser.selectedItems) }
                Button(browser.showVersions ? "Hide Versions" : "Show Versions") { browser.showVersions.toggle() }
                    .disabled(!browser.canShowVersions)
                Button("Bucket Settings…") { browser.openBucketSettings() }
                Divider()
                Button("Refresh") { browser.refresh() }
            } label: {
                Label("More", systemImage: "ellipsis.circle")
            }
            .disabled(browser.location == nil)
            .help("More")
        }

        if #available(macOS 26.0, *) {
            ToolbarSpacer(.fixed, placement: .primaryAction)
        }

        ToolbarItem(id: "transfers", placement: .primaryAction) {
            TransfersToolbarButton(browser: browser)
        }

        // While the inspector is hidden its toggle sits at the end of the content toolbar.
        if !browser.showInspector {
            ToolbarItem(id: "inspector", placement: .primaryAction) {
                InspectorToggleButton(browser: browser)
            }
        }
    }
}

/// Inspector toggle: in the inspector column's own toolbar while it's shown (right edge of the window, after Search —
/// spec 3.3, review P3-4), and at the end of the content toolbar while it's hidden.
struct InspectorToggleButton: View {
    @Bindable var browser: BrowserState

    var body: some View {
        Button { browser.showInspector.toggle() } label: { Label("Inspector", systemImage: "sidebar.trailing") }
            .help(browser.showInspector ? "Hide Inspector (⌥⌘I)" : "Show Inspector (⌥⌘I)")
    }
}
