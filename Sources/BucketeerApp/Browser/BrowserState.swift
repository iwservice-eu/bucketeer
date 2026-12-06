import AppKit
import BucketeerAccounts
import BucketeerCore
import SwiftUI

enum BrowserViewMode: String, Codable, Sendable { case list, columns }
enum FilterScope: String, Hashable, Sendable { case loaded, entireFolder }
enum InspectorTab: String, Hashable, Sendable { case info, metadata, versions }

/// What a window shows; the value of the main `WindowGroup` (unique per window, restorable).
struct WindowValue: Codable, Hashable, Sendable {
    var id = UUID()
    var location: Location?
    var viewMode: BrowserViewMode?
}

enum SidebarSelection: Hashable {
    case bucket(BucketRef)
    case favorite(UUID)
}

/// A yes/no confirmation shown as a standard alert (destructive button never default).
struct ConfirmationAlert: Identifiable {
    let id = UUID()
    var title: String
    var message: String
    var confirmTitle: String
    var isDestructive: Bool
    var action: @MainActor () -> Void
}

/// Temporary pill above the status bar (“Deleted 3 items — Undo”).
struct Toast: Identifiable, Equatable {
    let id = UUID()
    var text: String
    var canUndo: Bool
}

enum BrowserSheet: Identifiable {
    case goToPath
    case newBucket(accountID: UUID?)
    case addBucketByName(accountID: UUID)
    case addAccount(startWithImport: Bool)
    case deleteBucket(BucketRef)
    case operation(OperationConfirmation)
    case archived(BrowserItem)
    case errorDetails(AppError)
    case uploadOptions([URL])
    case trustCertificate(accountID: UUID, UntrustedCertificate)
    case grantAccess(FolderPurpose)

    var id: String {
        switch self {
        case .goToPath: "goToPath"
        case .newBucket: "newBucket"
        case .addBucketByName: "addBucketByName"
        case .addAccount: "addAccount"
        case .deleteBucket: "deleteBucket"
        case .operation(let op): "op-\(op.id)"
        case .archived: "archived"
        case .errorDetails(let error): "error-\(error.id)"
        case .uploadOptions: "uploadOptions"
        case .trustCertificate: "trust"
        case .grantAccess: "grantAccess"
        }
    }
}

/// Per-window state: location, history, view mode, selection, sorting, filter, sheets.
@MainActor @Observable
final class BrowserState {
    let model = AppModel.shared

    private(set) var location: Location?
    private(set) var backStack: [Location] = []
    private(set) var forwardStack: [Location] = []
    var sidebarSelection: SidebarSelection?

    var viewMode: BrowserViewMode
    var showVersions = false {
        didSet {
            guard showVersions != oldValue else { return }
            selection = []
            expandedGroups = []
            AccessibilityNotification.Announcement(showVersions ? String(localized: "Showing all versions")
                                                   : String(localized: "Showing current versions only")).post()
        }
    }
    var selection: Set<String> = []
    /// Column view: the column (prefix) that owns the selection when it differs from `location.prefix`.
    var activeColumnPrefix: String?
    var sort = SortOrder()
    var filterText = ""
    var filterScope: FilterScope = .loaded {
        didSet { if filterScope == .entireFolder { currentListing?.loadAll() } }
    }
    /// Server-side “starts with” token (prefix query).
    var startsWith: [StartsWithToken] = []
    var expandedGroups: Set<String> = []
    /// Optional list columns the user hid (View ▸ Columns and the table header menu, review P2-9). Remembered app-wide.
    var hiddenColumns: Set<String> = BrowserState.storedHiddenColumns {
        didSet { UserDefaults.standard.set(Array(hiddenColumns).sorted(), forKey: Self.hiddenColumnsKey) }
    }
    static let defaultHiddenColumns: Set<String> = ["kind", "etag"]
    private static let hiddenColumnsKey = "hiddenListColumns"
    private static var storedHiddenColumns: Set<String> {
        (UserDefaults.standard.stringArray(forKey: hiddenColumnsKey)).map(Set.init) ?? defaultHiddenColumns
    }

    func toggleColumn(_ id: String) {
        if hiddenColumns.contains(id) { hiddenColumns.remove(id) } else { hiddenColumns.insert(id) }
    }

    var showInspector = true
    var inspectorTab: InspectorTab = .info
    var sheet: BrowserSheet?
    var alert: ConfirmationAlert?
    var errorAlert: AppError?
    var toast: Toast?
    /// Item to put into rename mode (consumed by the table).
    var renameRequest: String?
    var veryLargeBannerDismissed: Set<ListingKey> = []
    /// Results of File ▸ Calculate Size, per folder prefix.
    var folderSizes: [String: ItemCounter] = [:]
    /// Destination of the pending “Upload with Options…” sheet (a dropped-on folder); nil = `actionLocation`.
    var uploadTarget: Location?

    /// Set by the window: opens a new window (or tab) at a location.
    @ObservationIgnored var openWindowAction: ((WindowValue, _ asTab: Bool) -> Void)?
    /// Set by the window: opens the Bucket Settings window on a tab.
    @ObservationIgnored var openBucketSettingsAction: ((BucketSettingsTarget) -> Void)?
    /// Set by the window: focuses the filter field (⌘F).
    @ObservationIgnored var focusSearch: (() -> Void)?
    @ObservationIgnored weak var undoManager: UndoManager?
    @ObservationIgnored weak var window: NSWindow?
    @ObservationIgnored private var selectionMemory: [Location: Set<String>] = [:]
    @ObservationIgnored private var rowCache: (input: RowBuilder.Input, listing: ObjectIdentifier, rows: [BrowserItem], index: [String: Int])?
    @ObservationIgnored private var toastTask: Task<Void, Never>?

    @ObservationIgnored private var pendingLocation: Location?
    @ObservationIgnored private var started = false

    /// Side-effect free: SwiftUI may create (and drop) this many times while evaluating scene bodies.
    init(value: WindowValue?) {
        viewMode = value?.viewMode ?? AppSettings.defaultView
        pendingLocation = value?.location
    }

    /// Called once when the window appears.
    func start() {
        guard !started else { return }
        started = true
        if let location = pendingLocation, model.account(location.accountID) != nil {
            navigate(to: location, recordHistory: false)
        }
        pendingLocation = nil
    }

    // MARK: Derived state

    var session: AccountSession? { model.session(location?.accountID) }
    var account: Account? { session?.account }

    /// Prefix that actions (new folder, paste, upload, filter) apply to.
    var actionPrefix: String { activeColumnPrefix ?? location?.prefix ?? "" }

    var actionLocation: Location? {
        guard let location else { return nil }
        return Location(accountID: location.accountID, bucket: location.bucket, prefix: actionPrefix)
    }

    var startsWithText: String { startsWith.first?.text ?? "" }

    func listingKey(prefix: String) -> ListingKey? {
        guard let location else { return nil }
        return ListingKey(accountID: location.accountID, bucket: location.bucket, folderPrefix: prefix,
                          startsWith: prefix == actionPrefix ? startsWithText : "", versions: showVersions)
    }

    func listing(prefix: String) -> FolderListing? {
        guard let key = listingKey(prefix: prefix), let session else { return nil }
        return model.listings.listing(key, session: session)
    }

    /// The listing of the folder actions apply to (list view: the shown folder; columns: the active column).
    var currentListing: FolderListing? { listing(prefix: actionPrefix) }

    var versioningStatus: BucketVersioningStatus? {
        guard let location else { return nil }
        return session?.versioning[location.bucket]
    }

    var isVersioned: Bool { versioningStatus == .enabled }
    /// Show Versions is disabled only when we know versioning was never enabled.
    var canShowVersions: Bool { location != nil && versioningStatus != .unversioned }

    /// Visible rows of the current listing (list view / active column), cached per input.
    var rows: [BrowserItem] { cachedRows().rows }

    func row(id: String) -> BrowserItem? {
        let cache = cachedRows()
        return cache.index[id].map { cache.rows[$0] }
    }

    var selectedItems: [BrowserItem] {
        let cache = cachedRows()
        let found = selection.compactMap { cache.index[$0] }.sorted().map { cache.rows[$0] }.filter { $0.kind != .footer }
        if found.count == selection.count { return found }
        // A version picked in the column view's versions column isn't a row of the folder (review P2-15).
        let versions = selection.filter { $0.hasPrefix("v:") && cache.index[$0] == nil }
        guard !versions.isEmpty, let all = currentListing?.versions else { return found }
        return found + all.map { BrowserItem.version($0, depth: 1) }.filter { versions.contains($0.id) }
    }

    // MARK: Column view widths (review P2-15)

    /// Width per column prefix; `columnDefaultWidth` for the rest (⌥-drag sets it for all columns).
    var columnWidths: [String: CGFloat] = [:]
    var columnDefaultWidth: CGFloat = 240
    static let minimumColumnWidth: CGFloat = 160

    func columnWidth(_ prefix: String) -> CGFloat { columnWidths[prefix] ?? columnDefaultWidth }

    private func cachedRows() -> (rows: [BrowserItem], index: [String: Int]) {
        guard let listing = currentListing else { return ([], [:]) }
        let input = RowBuilder.Input(listingRevision: listing.revision,
                                     sort: viewMode == .columns ? SortOrder() : sort,
                                     filter: filterText, expanded: expandedGroups, versions: showVersions,
                                     includeFooter: viewMode == .list)
        let identity = ObjectIdentifier(listing)
        if let cache = rowCache, cache.input == input, cache.listing == identity {
            return (cache.rows, cache.index)
        }
        let rows = RowBuilder.rows(for: listing, sort: input.sort, filter: input.filter,
                                   expanded: input.expanded, includeFooter: input.includeFooter)
        var index: [String: Int] = [:]
        index.reserveCapacity(rows.count)
        for (offset, row) in rows.enumerated() { index[row.id] = offset }
        rowCache = (input, identity, rows, index)
        return (rows, index)
    }

    // MARK: Titles

    var title: String {
        guard let location else { return "Bucketeer" }
        return location.prefix.isEmpty ? location.bucket : PathParser.lastSegment(location.prefix)
    }

    var subtitle: String {
        guard let location, let session else { return "" }
        if let tunnel = session.tunnel {
            // `Connecting via bastion…`, `bucket — via bastion.example.com` (spec 9.7).
            if let status = tunnel.state.subtitle(via: tunnel.viaLabel) { return status }
            return String(localized: "\(location.bucket) — via \(tunnel.viaLabel)")
        }
        if case .insecure = session.security { return String(localized: "Not Encrypted — \(session.hostLabel)") }
        let region = session.bucketRegions[location.bucket] ?? session.account.region
        return "\(location.bucket) — \(region)"
    }

    // MARK: Navigation

    func navigate(to newLocation: Location, recordHistory: Bool = true) {
        guard newLocation != location else { return }
        if let location {
            selectionMemory[location] = selection
            if recordHistory {
                backStack.append(location)
                forwardStack.removeAll()
            }
        }
        if location?.bucket != newLocation.bucket || location?.accountID != newLocation.accountID {
            showVersions = false
            Task { await self.model.session(newLocation.accountID)?.loadVersioning(bucket: newLocation.bucket) }
        }
        location = newLocation
        activeColumnPrefix = nil
        startsWith = []
        filterScope = .loaded
        expandedGroups = []
        selection = selectionMemory[newLocation] ?? []
        sidebarSelection = .bucket(BucketRef(accountID: newLocation.accountID, bucket: newLocation.bucket))
        if let favorite = model.favorites.first(where: { $0.location == newLocation }) {
            sidebarSelection = .favorite(favorite.id)
        }
        model.noteVisited(newLocation)
        currentListing?.ensureLoaded()
    }

    func openInNewTab(_ location: Location) {
        openWindowAction?(WindowValue(location: location, viewMode: viewMode), true)
    }

    func openInNewWindow(_ location: Location) {
        openWindowAction?(WindowValue(location: location, viewMode: viewMode), false)
    }

    func openBucketSettings(_ ref: BucketRef? = nil, tab: BucketSettingsTab = .general) {
        guard let ref = ref ?? location.map({ BucketRef(accountID: $0.accountID, bucket: $0.bucket) }) else { return }
        openBucketSettingsAction?(BucketSettingsTarget(ref: ref, tab: tab))
    }

    func clearLocation() {
        location = nil
        sidebarSelection = nil
        selection = []
        activeColumnPrefix = nil
    }

    /// Column view: selection changed in the column showing `prefix`.
    func columnSelectionChanged(prefix: String, ids: Set<String>) {
        guard let location else { return }
        let items = ids.compactMap { id -> BrowserItem? in
            if id.hasPrefix("d:") { return .folder(String(id.dropFirst(2))) }
            return nil
        }
        if ids.count == 1, let folder = items.first {
            self.location = Location(accountID: location.accountID, bucket: location.bucket, prefix: folder.key)
            activeColumnPrefix = prefix
        } else {
            self.location = Location(accountID: location.accountID, bucket: location.bucket, prefix: prefix)
            activeColumnPrefix = nil
        }
        selection = ids
        if let current = self.location { model.noteVisited(current) }
    }

    func setViewMode(_ mode: BrowserViewMode) {
        guard mode != viewMode else { return }
        if mode == .list, let active = activeColumnPrefix, let location {
            // Show the folder that owns the selection, with the selection kept.
            let kept = selection
            self.location = Location(accountID: location.accountID, bucket: location.bucket, prefix: active)
            activeColumnPrefix = nil
            selection = kept
        }
        viewMode = mode
    }

    var canGoBack: Bool { !backStack.isEmpty }
    var canGoForward: Bool { !forwardStack.isEmpty }

    func goBack() {
        guard let previous = backStack.popLast() else { return }
        if let location { forwardStack.append(location) }
        navigate(to: previous, recordHistory: false)
    }

    func goForward() {
        guard let next = forwardStack.popLast() else { return }
        if let location { backStack.append(location) }
        navigate(to: next, recordHistory: false)
    }

    var canGoUp: Bool { !(location?.prefix.isEmpty ?? true) }

    func goToEnclosingFolder() {
        guard let location, let parent = location.parent else { return }
        let child = location.prefix
        navigate(to: parent)
        selection = ["d:" + child]
    }

    func openBucket(_ ref: BucketRef) {
        navigate(to: Location(accountID: ref.accountID, bucket: ref.bucket))
    }

    /// Double-click / ⌘↓ / ⌘O.
    func open(_ item: BrowserItem) {
        guard let location else { return }
        switch item.kind {
        case .folder:
            navigate(to: Location(accountID: location.accountID, bucket: location.bucket, prefix: item.key))
        case .object, .version, .versionGroup:
            if item.kind == .versionGroup && item.isDeleted { return }
            if item.isArchived {
                sheet = .archived(item)
                return
            }
            let request = DownloadRequest(accountID: location.accountID, bucket: location.bucket, key: item.key,
                                          versionID: item.kind == .version ? item.versionID : nil, size: item.size)
            let size = item.size ?? 0
            let start: @MainActor @Sendable () -> Void = { [weak self] in
                guard let self else { return }
                Task {
                    do {
                        try await self.model.transfers.downloadAndOpen(request)
                    } catch let error as S3ServiceError where error.code == "InvalidObjectState" {
                        self.sheet = .archived(item)
                    } catch {
                        self.show(error)
                    }
                }
            }
            if size > 100_000_000 {
                alert = ConfirmationAlert(title: String(localized: "Download and Open “\(item.name)” (\(Format.size(size)))?"),
                                          message: String(localized: "The file is downloaded to Bucketeer’s cache and opened as a read-only copy."),
                                          confirmTitle: String(localized: "Download and Open"), isDestructive: false,
                                          action: start)
            } else {
                start()
            }
        case .deleteMarker, .footer:
            break
        }
    }

    func openSelection() {
        let items = selectedItems
        if items.count == 1 { open(items[0]) } else { items.filter { !$0.isFolder }.forEach(open) }
    }

    func refresh() {
        guard let location else { return }
        model.listings.invalidate(accountID: location.accountID, bucket: location.bucket)
        currentListing?.ensureLoaded()
        if viewMode == .columns {
            for prefix in columnPrefixes { listing(prefix: prefix)?.ensureLoaded() }
        }
        Task { await session?.loadVersioning(bucket: location.bucket, force: true) }
    }

    /// Columns shown in column view: bucket root down to the deepest opened folder.
    var columnPrefixes: [String] {
        guard let location else { return [] }
        var prefixes = [""]
        var current = ""
        for part in location.prefix.split(separator: "/", omittingEmptySubsequences: true) {
            current += part + "/"
            prefixes.append(current)
        }
        return prefixes
    }

    // MARK: Messages

    func show(_ error: any Error) {
        let appError = session?.appError(error) ?? AppError.from(error)
        if appError.kind == .cancelled { return }
        if case .untrustedCertificate(let certificate) = appError.kind, let id = location?.accountID {
            sheet = .trustCertificate(accountID: id, certificate)
            return
        }
        errorAlert = appError
    }

    func showToast(_ text: String, canUndo: Bool) {
        toast = Toast(text: text, canUndo: canUndo)
        toastTask?.cancel()
        toastTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(6))
            guard !Task.isCancelled else { return }
            self?.toast = nil
        }
    }

    // MARK: Status bar

    var statusText: String {
        guard let listing = currentListing else { return "" }
        let loaded = listing.loadedCount
        let items = selectedItems
        let countText: String
        if listing.isLoadingAll {
            countText = String(localized: "Loading… \(Format.count(loaded)) items")
        } else if listing.isComplete {
            countText = loaded == 1 ? String(localized: "1 item") : String(localized: "\(Format.count(loaded)) items")
        } else {
            countText = String(localized: "\(Format.count(loaded)) items loaded")
        }
        let folderLabel = viewMode == .columns ? "\(actionPrefix.isEmpty ? (location?.bucket ?? "") : PathParser.lastSegment(actionPrefix)): " : ""
        if items.isEmpty { return folderLabel + countText }
        // Spec 3.7 / 3.9 (review P2-4): the size only when the selection has one, the item count only in columns.
        let sized = items.filter { !$0.isFolder && $0.kind != .deleteMarker && !$0.isDeleted && $0.size != nil }
        let total = sized.compactMap(\.size).reduce(0, +)
        let of = listing.isComplete ? Format.count(loaded) : "\(Format.count(loaded))+"
        var text = viewMode == .columns
            ? String(localized: "\(Format.count(items.count)) selected")
            : String(localized: "\(Format.count(items.count)) of \(of) selected")
        if !sized.isEmpty { text += " — \(Format.size(total))" }
        if viewMode == .columns {
            text += " · \(folderLabel)\(Format.items(loaded, more: !listing.isComplete))"
        }
        return text
    }
}

/// The “Starts with” search token (server-side prefix query).
struct StartsWithToken: Identifiable, Hashable {
    var id: String { text }
    var text: String
}
