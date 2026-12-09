import BucketeerAccounts
import BucketeerCore
import SwiftUI

/// Path bar · banners · table or columns (or a state) · status bar (spec 3.4–3.8).
struct ContentArea: View {
    @Bindable var browser: BrowserState
    let model = AppModel.shared
    @AppStorage(SettingsKey.showPathBar) private var showPathBar = true
    @AppStorage(SettingsKey.showStatusBar) private var showStatusBar = true

    var body: some View {
        VStack(spacing: 0) {
            if showPathBar, browser.location != nil {
                PathBar(browser: browser)
                Divider()
            }
            Banners(browser: browser)
            main
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            if showStatusBar, browser.location != nil {
                Divider()
                StatusBar(browser: browser)
            }
        }
        .overlay(alignment: .bottom) {
            FloatingPills(browser: browser, statusBarVisible: showStatusBar && browser.location != nil)
                .padding(.bottom, showStatusBar ? 34 : 12)
        }
    }

    @ViewBuilder private var main: some View {
        if model.accounts.isEmpty {
            ContentUnavailableView {
                Label("No Accounts", systemImage: "person.crop.circle.badge.plus")
            } description: {
                Text("Add an S3 account to browse your buckets.")
            } actions: {
                Button("Add Account…") { browser.sheet = .addAccount(startWithImport: false) }
                    .buttonStyle(.borderedProminent)
                Button("Import from ~/.aws…") { browser.sheet = .addAccount(startWithImport: true) }
                    .buttonStyle(.link)
            }
        } else if browser.location == nil || browser.session == nil {
            ContentUnavailableView("Select a Bucket", systemImage: "cylinder")
        } else if browser.viewMode == .columns {
            if let listing = browser.listing(prefix: ""), let error = listing.error, !listing.hasLoadedFirstPage {
                ErrorState(browser: browser, error: error, listing: listing)
            } else {
                ColumnBrowserView(browser: browser)
            }
        } else if let listing = browser.currentListing {
            ListContent(browser: browser, listing: listing)
        }
    }
}

private struct ListContent: View {
    let browser: BrowserState
    @Bindable var listing: FolderListing

    var body: some View {
        let rows = browser.rows
        Group {
            if let error = listing.error, !listing.hasLoadedFirstPage {
                ErrorState(browser: browser, error: error, listing: listing)
            } else if !listing.hasLoadedFirstPage {
                DelayedLoading()
            } else if rows.isEmpty && !browser.filterText.isEmpty {
                ContentUnavailableView {
                    Label("No Results for “\(browser.filterText)”", systemImage: "magnifyingglass")
                } description: {
                    if !listing.isComplete {
                        Text("Searched \(Format.count(listing.loadedCount)) loaded items. This folder has more.")
                    }
                } actions: {
                    if !listing.isComplete {
                        Button("Search Entire Folder") { browser.filterScope = .entireFolder }
                    }
                }
            } else if rows.isEmpty && listing.isComplete {
                if browser.startsWithText.isEmpty {
                    ContentUnavailableView("Folder Is Empty", systemImage: "folder",
                                           description: Text("Drag files here from Finder, or choose File ▸ Upload."))
                } else {
                    ContentUnavailableView("No Names Starting with “\(browser.startsWithText)”", systemImage: "magnifyingglass")
                }
            } else {
                ObjectTableView(browser: browser, rows: rows,
                                token: "\(ObjectIdentifier(listing).hashValue)-\(listing.revision)-\(browser.sort.column)-\(browser.sort.ascending)-\(browser.filterText)-\(browser.expandedGroups.count)-\(browser.expandedGroups.hashValue)-\(listing.isLoading)-\(listing.error != nil)",
                                listing: listing, showVersions: browser.showVersions, sort: browser.sort,
                                selection: browser.selection, renameRequest: browser.renameRequest,
                                hiddenColumns: browser.hiddenColumns)
            }
        }
        .onAppear { listing.ensureLoaded() }
        .onChange(of: ObjectIdentifier(listing)) { listing.ensureLoaded() }
    }
}

/// No placeholder for the first 300 ms, then a centred spinner (spec 3.8).
private struct DelayedLoading: View {
    @State private var visible = false

    var body: some View {
        Group {
            if visible {
                ProgressView("Loading…")
            } else {
                Color.clear
            }
        }
        .task {
            try? await Task.sleep(for: .milliseconds(300))
            visible = true
        }
    }
}

/// Listing failures as `ContentUnavailableView` (spec 3.8).
struct ErrorState: View {
    let browser: BrowserState
    let error: AppError
    let listing: FolderListing
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        let bucket = browser.location?.bucket ?? ""
        let host = browser.session?.hostLabel ?? ""
        switch error.kind {
        case .accessDenied:
            ContentUnavailableView {
                Label("You Don’t Have Access", systemImage: "hand.raised")
            } description: {
                Text("This account isn’t allowed to list “\(bucket)” (\(error.code ?? "AccessDenied") on s3:ListBucket).")
            } actions: {
                Button("Try Again") { listing.retry() }
                Button("Show Details") { browser.sheet = .errorDetails(error) }.buttonStyle(.link)
            }
        case .unreachable:
            ContentUnavailableView {
                Label("Can’t Reach \(host)", systemImage: "wifi.exclamationmark")
            } description: {
                Text("The server isn’t responding. Bucketeer will reconnect automatically.")
            } actions: {
                Button("Try Again") { browser.session?.invalidateConnection(); listing.retry() }
                Button("Show Details") { browser.sheet = .errorDetails(error) }.buttonStyle(.link)
            }
            .task(id: error.id) {
                // Reconnect automatically with a gentle backoff while the state is visible.
                try? await Task.sleep(for: .seconds(10))
                if !Task.isCancelled { listing.retry() }
            }
        case .localNetworkDenied:
            ContentUnavailableView {
                Label(error.title, systemImage: "network.slash")
            } description: {
                Text(error.message)
            } actions: {
                Button("Open Local Network Settings…") { LocalNetworkSettings.open() }
                Button("Try Again") { browser.session?.invalidateConnection(); listing.retry() }
            }
        case .offline:
            ContentUnavailableView("You’re Offline", systemImage: "wifi.slash",
                                   description: Text("Showing items loaded earlier."))
        case .credentialsRejected, .missingSecret, .unsupportedProfile:
            ContentUnavailableView {
                Label(error.title, systemImage: "key")
            } description: {
                Text(error.message)
            } actions: {
                Button("Open Account Settings…") {
                    AppModel.shared.settingsTab = .accounts
                    AppModel.shared.settingsAccountSelection = browser.location?.accountID
                    openSettings()
                }
                if !error.details.isEmpty { Button("Show Details") { browser.sheet = .errorDetails(error) }.buttonStyle(.link) }
            }
        case .signInRequired:
            ContentUnavailableView {
                Label("Sign-In Required", systemImage: "person.badge.clock")
            } description: {
                Text(error.message)
            } actions: {
                Button("Try Again") { listing.retry() }
            }
        case .bucketNotFound:
            ContentUnavailableView {
                Label("Bucket Not Found", systemImage: "questionmark.folder")
            } actions: {
                Button("Remove from Sidebar") {
                    if let location = browser.location {
                        AppModel.shared.session(location.accountID)?.removeBucketFromSidebar(location.bucket)
                        browser.clearLocation()
                    }
                }
            }
        case .needsAccess(let purpose):
            ContentUnavailableView {
                Label("Needs Access", systemImage: "lock.shield")
            } description: {
                Text(error.message)
            } actions: {
                Button("Grant Access…") { browser.sheet = .grantAccess(purpose) }
            }
        case .untrustedCertificate(let certificate):
            ContentUnavailableView {
                Label("Certificate Not Trusted", systemImage: "exclamationmark.lock")
            } description: {
                Text("Bucketeer can’t verify the identity of “\(certificate.host)”.")
            } actions: {
                Button("Review Certificate…") {
                    if let id = browser.location?.accountID { browser.sheet = .trustCertificate(accountID: id, certificate) }
                }
            }
        default:
            ContentUnavailableView {
                Label(error.title, systemImage: "exclamationmark.triangle")
            } description: {
                Text(error.message)
            } actions: {
                Button("Try Again") { listing.retry() }
                if !error.details.isEmpty { Button("Show Details") { browser.sheet = .errorDetails(error) }.buttonStyle(.link) }
            }
        }
    }
}

// MARK: - Path bar

/// Breadcrumbs under the toolbar (spec 3.4). Long paths collapse the middle into “…”.
struct PathBar: View {
    let browser: BrowserState

    private struct Segment: Hashable {
        var title: String
        var location: Location?
        var isAccount = false
    }

    var body: some View {
        let segments = self.segments
        let collapsed = segments.count > 6
        let visible: [Segment] = collapsed ? Array(segments.prefix(2)) + Array(segments.suffix(3)) : segments
        let hidden: [Segment] = collapsed ? Array(segments.dropFirst(2).dropLast(3)) : []
        HStack(spacing: 2) {
            ForEach(Array(visible.enumerated()), id: \.offset) { index, segment in
                if index > 0 {
                    Image(systemName: "chevron.compact.right").foregroundStyle(.tertiary).imageScale(.small)
                }
                if collapsed && index == 2 {
                    Menu("…") {
                        ForEach(hidden, id: \.self) { item in
                            Button(item.title) { if let location = item.location { browser.navigate(to: location) } }
                        }
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    Image(systemName: "chevron.compact.right").foregroundStyle(.tertiary).imageScale(.small)
                }
                segmentButton(segment, level: index + 1, of: visible.count, isLast: index == visible.count - 1)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .frame(minHeight: 26)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Path")
    }

    @ViewBuilder
    private func segmentButton(_ segment: Segment, level: Int, of total: Int, isLast: Bool) -> some View {
        if segment.isAccount, let session = browser.session {
            AccountSegment(browser: browser, session: session, title: segment.title, level: level, total: total)
        } else {
            locationSegmentButton(segment, level: level, of: total, isLast: isLast)
        }
    }

    @ViewBuilder
    private func locationSegmentButton(_ segment: Segment, level: Int, of total: Int, isLast: Bool) -> some View {
        Button {
            if let location = segment.location { browser.navigate(to: location) }
        } label: {
            HStack(spacing: 3) {
                if segment.isAccount, let session = browser.session, case .insecure(let scope) = session.security {
                    Image(systemName: "lock.open.fill")
                        .foregroundStyle(scope == .remote ? Color.orange : Color.secondary)
                        .imageScale(.small)
                        .accessibilityLabel("Connection not encrypted")
                }
                Text(segment.title)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .fontWeight(isLast ? .semibold : .regular)
            }
            .padding(.horizontal, 4)
            .padding(.vertical, 2)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(isLast ? .primary : .secondary)
        .disabled(segment.location == nil)
        .accessibilityLabel("\(segment.title), \(segment.isAccount ? "account" : "folder"), level \(level) of \(total)")
        .contextMenu {
            if let location = segment.location {
                Button("Copy S3 URI") { browser.writePasteboard(location.s3URI) }
                Button("Copy Path") { browser.writePasteboard(location.prefix) }
                Button("Open in New Tab") { browser.openInNewTab(location) }
            }
        }
        // Drop files or items on a segment to upload / move them to that level (spec 12.1).
        .locationDropTarget(browser: browser, target: segment.location,
                            springLoad: segment.location.map { location in { browser.navigate(to: location) } })
    }

    private var segments: [Segment] {
        guard let location = browser.location, let account = browser.account else { return [] }
        var result = [Segment(title: account.name, location: nil, isAccount: true),
                      Segment(title: location.bucket, location: Location(accountID: location.accountID, bucket: location.bucket))]
        var current = ""
        for part in location.prefix.split(separator: "/") {
            current += part + "/"
            result.append(Segment(title: String(part), location: Location(accountID: location.accountID, bucket: location.bucket, prefix: current)))
        }
        return result
    }
}

// MARK: - Banners

private struct Banners: View {
    @Bindable var browser: BrowserState

    var body: some View {
        if browser.location != nil {
            VStack(spacing: 0) {
                if let tunnel = browser.session?.tunnel, case .reconnecting = tunnel.state,
                   let text = tunnel.state.subtitle(via: tunnel.viaLabel) {
                    // Spec 9.7: the list stays; transfers wait for the tunnel and continue by themselves.
                    banner(icon: "arrow.triangle.2.circlepath", text: text) {
                        Button("Reconnect") { tunnel.reconnect() }
                    }
                }
                if browser.showVersions {
                    banner(icon: "clock.arrow.circlepath", text: String(localized: "Showing all versions and delete markers")) {
                        Button("Done") { browser.showVersions = false }
                    }
                }
                if let listing = browser.currentListing {
                    if browser.viewMode == .list, !browser.sort.isServerOrder, !listing.isComplete, listing.hasLoadedFirstPage {
                        banner(icon: "info.circle",
                               text: String(localized: "Sorted \(Format.count(listing.loadedCount)) loaded items. Load all items to sort the entire folder.")) {
                            Button("Load All") { listing.loadAll() }.disabled(listing.isLoadingAll)
                        }
                    }
                    if browser.filterScope == .entireFolder, !browser.filterText.isEmpty, listing.isLoadingAll {
                        banner(icon: "magnifyingglass",
                               text: String(localized: "Searching… \(Format.count(listing.loadedCount)) items checked")) {
                            Button("Stop") { listing.stop() }
                        }
                    }
                    if listing.loadedCount > 500_000, let key = browser.listingKey(prefix: browser.actionPrefix),
                       !browser.veryLargeBannerDismissed.contains(key) {
                        banner(icon: "info.circle",
                               text: String(localized: "This folder has a very large number of items. Filtering by prefix is faster.")) {
                            Button("Filter…") {
                                browser.veryLargeBannerDismissed.insert(key)
                                browser.focusSearch?()
                            }
                        }
                    }
                }
            }
        }
    }

    private func banner<Actions: View>(icon: String, text: String, @ViewBuilder actions: () -> Actions) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: icon).foregroundStyle(.secondary)
                Text(text).font(.callout)
                Spacer()
                actions().controlSize(.small)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(Color.accentColor.opacity(0.08))
            Divider()
        }
    }
}

// MARK: - Status bar and pills

private struct StatusBar: View {
    let browser: BrowserState

    var body: some View {
        HStack(spacing: 6) {
            InterruptedTransfersNote()
                .padding(.leading, 10)
            Spacer()
            Text(browser.statusText)
                .font(.callout)
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .lineLimit(1)
            if let listing = browser.currentListing, browser.viewMode == .list {
                if listing.isLoadingAll {
                    Button { listing.stop() } label: { Image(systemName: "stop.circle") }
                        .buttonStyle(.borderless)
                        .help("Stop Loading (⌘.)")
                } else if !listing.isComplete && listing.hasLoadedFirstPage {
                    Button("Load All") { listing.loadAll() }
                        .buttonStyle(.link)
                        .font(.callout)
                }
            }
            Spacer()
        }
        .frame(minHeight: 24)
        .accessibilityElement(children: .combine)
    }
}

private struct FloatingPills: View {
    let browser: BrowserState
    /// Loading progress lives in the status bar when it's visible; the pill is only for a hidden status bar (review P2-2).
    let statusBarVisible: Bool
    @Environment(\.undoManager) private var undoManager
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 8) {
            if !statusBarVisible, let listing = browser.currentListing, listing.isLoadingAll, browser.viewMode == .list {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Loading… \(Format.count(listing.loadedCount)) items").monospacedDigit()
                    Button { listing.stop() } label: { Image(systemName: "stop.fill") }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Stop Loading")
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .floatingPill()
            }
            if let toast = browser.toast {
                // “Deleted “README.md” — Undo”, Undo in the accent colour (review P3-12).
                HStack(spacing: 6) {
                    Text(toast.canUndo ? "\(toast.text) —" : toast.text)
                    if toast.canUndo {
                        Button("Undo") {
                            undoManager?.undo()
                            browser.toast = nil
                        }
                        .buttonStyle(.borderless)
                        .foregroundStyle(Color.accentColor)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .floatingPill(interactive: true)
                // Reduce Motion: fade only (review P2-16).
                .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.easeOut(duration: 0.2), value: browser.toast)
    }
}

/// Account segment of the path bar (review P3-6): the lock opens the same popover as in the sidebar,
/// the name opens a menu with the account's buckets.
private struct AccountSegment: View {
    let browser: BrowserState
    let session: AccountSession
    let title: String
    let level: Int
    let total: Int
    @State private var showSecurity = false
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        HStack(spacing: 2) {
            if case .insecure(let scope) = session.security {
                Button { showSecurity = true } label: {
                    Image(systemName: "lock.open.fill")
                        .foregroundStyle(scope == .remote ? Color.orange : Color.secondary)
                        .imageScale(.small)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Connection not encrypted")
                .help("Connection not encrypted")
                .popover(isPresented: $showSecurity, arrowEdge: .bottom) {
                    InsecurePopover(session: session) {
                        AppModel.shared.settingsTab = .accounts
                        AppModel.shared.settingsAccountSelection = session.account.id
                        openSettings()
                    }
                }
            }
            Menu {
                ForEach(session.buckets, id: \.self) { bucket in
                    Button(bucket) { browser.openBucket(BucketRef(accountID: session.account.id, bucket: bucket)) }
                }
            } label: {
                Text(title).lineLimit(1).truncationMode(.middle)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .foregroundStyle(.secondary)
            .accessibilityLabel("\(title), account, level \(level) of \(total)")
        }
        .padding(.horizontal, 4)
    }
}
