import AppKit
import BucketeerCore
import SwiftUI

/// The list view: a view-based `NSTableView` (smooth with 100k+ rows), with paging on scroll,
/// sortable columns, type-select, in-place rename and a flattened outline in Show Versions mode.
struct ObjectTableView: NSViewRepresentable {
    let browser: BrowserState
    let rows: [BrowserItem]
    /// Changes whenever `rows` may have changed (cheap identity instead of comparing 100k rows).
    let token: String
    let listing: FolderListing?
    let showVersions: Bool
    let sort: SortOrder
    let selection: Set<String>
    let renameRequest: String?
    /// Optional columns the user hid (View ▸ Columns and the header menu share it).
    var hiddenColumns: Set<String> = BrowserState.defaultHiddenColumns

    func makeCoordinator() -> Coordinator { Coordinator(browser: browser) }

    func makeNSView(context: Context) -> NSScrollView {
        let table = BrowserTableView()
        table.coordinator = context.coordinator
        table.style = .fullWidth
        table.usesAlternatingRowBackgroundColors = true
        table.allowsMultipleSelection = true
        table.allowsColumnReordering = true
        table.allowsColumnResizing = true
        table.allowsTypeSelect = true
        // Only Name stretches; the other columns keep their width so none is cut off next to the inspector (review P2-3).
        table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        table.rowSizeStyle = .default
        table.autosaveName = "ObjectTable.v2"
        table.setAccessibilityLabel(String(localized: "Objects"))

        for column in Coordinator.ColumnID.allCases {
            let tableColumn = NSTableColumn(identifier: column.identifier)
            tableColumn.title = column.title
            tableColumn.minWidth = column.minWidth
            tableColumn.width = column.width
            if let sortKey = column.sortKey {
                tableColumn.sortDescriptorPrototype = NSSortDescriptor(key: sortKey, ascending: true)
            }
            if column == .size { tableColumn.headerCell.alignment = .right }
            tableColumn.isHidden = column == .version || hiddenColumns.contains(column.rawValue)
            if column == .name { tableColumn.resizingMask = [.autoresizingMask, .userResizingMask] }
            else { tableColumn.resizingMask = .userResizingMask }
            table.addTableColumn(tableColumn)
        }
        table.autosaveTableColumns = true
        table.sizeLastColumnToFit()
        table.dataSource = context.coordinator
        table.delegate = context.coordinator
        table.target = context.coordinator
        table.doubleAction = #selector(Coordinator.doubleClicked(_:))
        // Drag & drop (spec 12): Finder files and in-app objects in, file promises out.
        table.registerForDraggedTypes([.fileURL, DraggedObject.pasteboardType])
        table.setDraggingSourceOperationMask([.copy, .move, .generic], forLocal: true)
        table.setDraggingSourceOperationMask(.copy, forLocal: false)
        table.draggingDestinationFeedbackStyle = .regular

        let menu = NSMenu()
        menu.delegate = context.coordinator
        table.menu = menu
        let headerMenu = NSMenu()
        headerMenu.delegate = context.coordinator.headerMenuDelegate
        table.headerView?.menu = headerMenu

        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = true
        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(context.coordinator, selector: #selector(Coordinator.scrolled(_:)),
                                               name: NSView.boundsDidChangeNotification, object: scroll.contentView)
        scroll.contentView.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(context.coordinator, selector: #selector(Coordinator.resized(_:)),
                                               name: NSView.frameDidChangeNotification, object: scroll.contentView)
        context.coordinator.table = table
        DispatchQueue.main.async { context.coordinator.fitNameColumn() }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let coordinator = context.coordinator
        coordinator.browser = browser
        coordinator.listing = listing
        guard let table = coordinator.table else { return }

        for column in Coordinator.ColumnID.allCases where column != .name {
            guard let tableColumn = table.tableColumn(withIdentifier: column.identifier) else { continue }
            let hidden = column == .version ? (!showVersions || hiddenColumns.contains(column.rawValue))
                : hiddenColumns.contains(column.rawValue)
            if tableColumn.isHidden != hidden {
                tableColumn.isHidden = hidden
                DispatchQueue.main.async { coordinator.fitNameColumn() }
            }
        }
        let descriptor = NSSortDescriptor(key: sort.column.rawValue, ascending: sort.ascending)
        if table.sortDescriptors.first != descriptor {
            coordinator.applyingState = true
            table.sortDescriptors = [descriptor]
            coordinator.applyingState = false
        }
        if coordinator.token != token {
            let scrollToTop = coordinator.lastLocationToken != browser.location.map { "\($0.accountID)\($0.bucket)\($0.prefix)\(showVersions)" }
            coordinator.token = token
            coordinator.rows = rows
            coordinator.applyingState = true
            table.reloadData()
            coordinator.applyingState = false
            coordinator.lastLocationToken = browser.location.map { "\($0.accountID)\($0.bucket)\($0.prefix)\(showVersions)" }
            if scrollToTop { table.scrollRowToVisible(0) }
            coordinator.applySelection(selection, scroll: scrollToTop)
            DispatchQueue.main.async { coordinator.checkPaging() }
        } else if coordinator.currentSelectionIDs() != selection {
            coordinator.applySelection(selection, scroll: true)
        }
        if let renameRequest, coordinator.pendingRename != renameRequest {
            coordinator.pendingRename = renameRequest
            DispatchQueue.main.async { coordinator.beginRename(id: renameRequest) }
        }
    }

    static func dismantleNSView(_ nsView: NSScrollView, coordinator: Coordinator) {
        NotificationCenter.default.removeObserver(coordinator)
    }

    // MARK: - Coordinator

    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate, NSTextFieldDelegate {
        enum ColumnID: String, CaseIterable {
            case name, version, size, modified, storageClass, kind, etag

            var identifier: NSUserInterfaceItemIdentifier { NSUserInterfaceItemIdentifier(rawValue) }
            var title: String {
                switch self {
                case .name: String(localized: "Name")
                case .version: String(localized: "Version ID")
                case .size: String(localized: "Size")
                case .modified: String(localized: "Last Modified")
                case .storageClass: String(localized: "Storage Class")
                case .kind: String(localized: "Kind")
                case .etag: String(localized: "ETag")
                }
            }
            var width: CGFloat {
                switch self {
                case .name: 300
                case .version: 170
                case .size: 84
                case .modified: 150
                case .storageClass: 128
                case .kind: 120
                case .etag: 220
                }
            }
            var minWidth: CGFloat { self == .name ? 180 : 60 }
            var sortKey: String? {
                switch self {
                case .name: SortColumn.name.rawValue
                case .size: SortColumn.size.rawValue
                case .modified: SortColumn.modified.rawValue
                case .storageClass: SortColumn.storageClass.rawValue
                case .kind: SortColumn.kind.rawValue
                case .version, .etag: nil
                }
            }
            var hiddenByDefault: Bool { self == .version || self == .kind || self == .etag }
        }

        var browser: BrowserState
        weak var table: BrowserTableView?
        var listing: FolderListing?
        var rows: [BrowserItem] = []
        var token = ""
        var lastLocationToken: String?
        var applyingState = false
        var pendingRename: String?
        private var editingItem: BrowserItem?
        private var editCancelled = false
        lazy var headerMenuDelegate = HeaderMenuDelegate(coordinator: self)

        init(browser: BrowserState) {
            self.browser = browser
        }

        // MARK: Data source

        func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard rows.indices.contains(row), let tableColumn, let column = ColumnID(rawValue: tableColumn.identifier.rawValue) else { return nil }
            let item = rows[row]
            if item.kind == .footer {
                guard column == .name else { return nil }
                let cell = tableView.makeView(withIdentifier: .init("FooterCell"), owner: nil) as? FooterCellView ?? FooterCellView()
                cell.identifier = .init("FooterCell")
                cell.configure(listing: listing)
                return cell
            }
            switch column {
            case .name:
                let cell = tableView.makeView(withIdentifier: .init("NameCell"), owner: nil) as? NameCellView ?? NameCellView()
                cell.identifier = .init("NameCell")
                cell.configure(item, expanded: browser.expandedGroups.contains(item.key), coordinator: self)
                return cell
            default:
                let cell = tableView.makeView(withIdentifier: .init("TextCell"), owner: nil) as? TextCellView ?? TextCellView()
                cell.identifier = .init("TextCell")
                cell.configure(text(for: item, column: column), alignment: column == .size ? .right : .left,
                               monospaced: column == .version || column == .etag,
                               dimmed: item.isDeleted || item.kind == .deleteMarker,
                               tooltip: column == .storageClass ? item.storageClass : nil)
                return cell
            }
        }

        private func text(for item: BrowserItem, column: ColumnID) -> String {
            switch column {
            case .name: return item.name
            case .version:
                if item.kind == .versionGroup { return item.versionID ?? "" }
                return item.versionID ?? ""
            case .size:
                return item.isFolder || item.kind == .deleteMarker ? "--" : Format.size(item.size)
            case .modified:
                return item.isFolder ? "--" : Format.date(item.lastModified)
            case .storageClass:
                if item.isFolder || item.kind == .deleteMarker { return "--" }
                return item.storageClass.map(S3StorageClass.displayName) ?? "--"
            case .kind:
                return FileKind.description(forName: item.name, isFolder: item.isFolder)
            case .etag:
                return item.eTag ?? ""
            }
        }

        func tableView(_ tableView: NSTableView, typeSelectStringFor tableColumn: NSTableColumn?, row: Int) -> String? {
            guard rows.indices.contains(row), tableColumn?.identifier == ColumnID.name.identifier else { return nil }
            return rows[row].kind == .footer || rows[row].depth > 0 ? nil : rows[row].name
        }

        func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
            rows.indices.contains(row) && rows[row].kind != .footer
        }

        func tableView(_ tableView: NSTableView, rowActionsForRow row: Int, edge: NSTableView.RowActionEdge) -> [NSTableViewRowAction] { [] }

        // MARK: Drag & drop

        let spring = SpringLoader()

        func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> (any NSPasteboardWriting)? {
            guard rows.indices.contains(row) else { return nil }
            return browser.pasteboardWriter(for: rows[row])
        }

        /// Folder rows take the drop (and spring-load); anything else drops into the shown folder (whole table highlighted).
        func tableView(_ tableView: NSTableView, validateDrop info: any NSDraggingInfo, proposedRow row: Int,
                       proposedDropOperation dropOperation: NSTableView.DropOperation) -> NSDragOperation {
            let folder = rows.indices.contains(row) && dropOperation == .on && rows[row].isFolder ? rows[row] : nil
            guard let target = browser.dropLocation(prefix: folder?.key) else { return [] }
            if folder == nil { tableView.setDropRow(-1, dropOperation: .on) }
            let action = browser.dropAction(info, to: target)
            if let folder, action != .reject {
                let browser = self.browser
                spring.hover(folder.id) { browser.open(folder) }
            } else {
                spring.hover(nil) {}
            }
            return DropRules.dragOperation(action)
        }

        func tableView(_ tableView: NSTableView, acceptDrop info: any NSDraggingInfo, row: Int,
                       dropOperation: NSTableView.DropOperation) -> Bool {
            spring.cancel()
            let folder = rows.indices.contains(row) && dropOperation == .on && rows[row].isFolder ? rows[row] : nil
            guard let target = browser.dropLocation(prefix: folder?.key) else { return false }
            return browser.performDrop(info.draggingPasteboard, mask: info.draggingSourceOperationMask, to: target)
        }

        func tableView(_ tableView: NSTableView, draggingSession session: NSDraggingSession, endedAt screenPoint: NSPoint,
                       operation: NSDragOperation) {
            spring.cancel()
        }

        // MARK: Selection

        func currentSelectionIDs() -> Set<String> {
            guard let table else { return [] }
            return Set(table.selectedRowIndexes.compactMap { rows.indices.contains($0) ? rows[$0].id : nil })
        }

        func applySelection(_ ids: Set<String>, scroll: Bool) {
            guard let table else { return }
            var indexes = IndexSet()
            if !ids.isEmpty {
                for (offset, row) in rows.enumerated() where ids.contains(row.id) { indexes.insert(offset) }
            }
            applyingState = true
            table.selectRowIndexes(indexes, byExtendingSelection: false)
            applyingState = false
            if scroll, let first = indexes.first { table.scrollRowToVisible(first) }
        }

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !applyingState else { return }
            let ids = currentSelectionIDs()
            if browser.selection != ids { browser.selection = ids }
        }

        func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
            guard !applyingState, let descriptor = tableView.sortDescriptors.first, let key = descriptor.key,
                  let column = SortColumn(rawValue: key) else { return }
            browser.sort = SortOrder(column: column, ascending: descriptor.ascending)
        }

        // MARK: Paging

        @objc func scrolled(_ notification: Notification) { checkPaging() }

        @objc func resized(_ notification: Notification) { fitNameColumn() }

        /// Name takes whatever width the other columns leave, so no column is cut off — also after a restored
        /// (autosaved) layout from a wider window or after showing/hiding columns (review P2-3).
        func fitNameColumn() {
            guard let table, let clip = table.enclosingScrollView?.contentView,
                  let name = table.tableColumn(withIdentifier: ColumnID.name.identifier) else { return }
            let visible = table.tableColumns.filter { !$0.isHidden }
            let others = visible.filter { $0 !== name }.reduce(0) { $0 + $1.width }
            let spacing = table.intercellSpacing.width * CGFloat(visible.count)
            let target = max(name.minWidth, floor(clip.bounds.width - others - spacing))
            if abs(name.width - target) >= 1 { name.width = target }
        }

        func checkPaging() {
            guard let table, let listing, !listing.isComplete, !listing.isLoading, listing.error == nil else { return }
            let visible = table.rows(in: table.visibleRect)
            let lastVisible = visible.location + visible.length
            if lastVisible >= rows.count - 2 * AppSettings.listingPageSize { listing.loadNextPage() }
        }

        // MARK: Actions

        @objc func doubleClicked(_ sender: Any?) {
            guard let table, table.clickedRow >= 0, rows.indices.contains(table.clickedRow) else { return }
            let item = rows[table.clickedRow]
            if item.kind == .versionGroup && item.versionCount > 1 && browser.showVersions {
                toggleExpansion(item)
                return
            }
            browser.open(item)
        }

        func toggleExpansion(_ item: BrowserItem, all: Bool = false) {
            guard item.kind == .versionGroup, item.versionCount > 1 else { return }
            if all {
                let groups = rows.filter { $0.kind == .versionGroup && $0.versionCount > 1 }.map(\.key)
                if browser.expandedGroups.contains(item.key) { browser.expandedGroups = [] } else { browser.expandedGroups = Set(groups) }
            } else if browser.expandedGroups.contains(item.key) {
                browser.expandedGroups.remove(item.key)
            } else {
                browser.expandedGroups.insert(item.key)
            }
        }

        func selectedItem() -> BrowserItem? {
            guard let table, table.selectedRowIndexes.count == 1, let row = table.selectedRowIndexes.first,
                  rows.indices.contains(row) else { return nil }
            return rows[row]
        }

        // MARK: Rename in place

        func beginRename(id: String) {
            guard let table, let row = rows.firstIndex(where: { $0.id == id }) else {
                browser.renameRequest = nil
                pendingRename = nil
                return
            }
            let item = rows[row]
            table.scrollRowToVisible(row)
            table.selectRowIndexes([row], byExtendingSelection: false)
            guard let cell = table.view(atColumn: table.column(withIdentifier: ColumnID.name.identifier), row: row,
                                        makeIfNecessary: true) as? NameCellView, let field = cell.textField else { return }
            editingItem = item
            editCancelled = false
            field.isEditable = true
            field.delegate = self
            field.stringValue = item.name
            table.window?.makeFirstResponder(field)
            if let editor = field.currentEditor() {
                let ext = (item.name as NSString).pathExtension
                let length = item.isFolder || ext.isEmpty ? item.name.utf16.count : item.name.utf16.count - ext.utf16.count - 1
                editor.selectedRange = NSRange(location: 0, length: max(0, length))
            }
            browser.renameRequest = nil
            pendingRename = nil
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
                editCancelled = true
                control.window?.makeFirstResponder(table)
                return true
            }
            return false
        }

        func controlTextDidEndEditing(_ notification: Notification) {
            guard let field = notification.object as? NSTextField, let item = editingItem else { return }
            field.isEditable = false
            editingItem = nil
            let newName = field.stringValue
            field.stringValue = item.name
            if !editCancelled { browser.rename(item, to: newName) }
            if field.window?.firstResponder == nil || field.window?.firstResponder === field.window {
                field.window?.makeFirstResponder(table)
            }
        }

        // MARK: Context menu

        func menuNeedsUpdate(_ menu: NSMenu) {
            menu.removeAllItems()
            guard let table else { return }
            let clicked = table.clickedRow
            if clicked >= 0, rows.indices.contains(clicked), !table.selectedRowIndexes.contains(clicked) {
                table.selectRowIndexes([clicked], byExtendingSelection: false)
            }
            let items: [BrowserItem] = clicked >= 0 ? browser.selectedItems : []
            ContextMenuBuilder.build(menu, items: items, browser: browser)
        }
    }

    /// Header menu: column checkboxes, Size Columns to Fit, Reset Columns.
    @MainActor
    final class HeaderMenuDelegate: NSObject, NSMenuDelegate {
        weak var coordinator: Coordinator?
        init(coordinator: Coordinator) { self.coordinator = coordinator }

        func menuNeedsUpdate(_ menu: NSMenu) {
            menu.removeAllItems()
            guard let table = coordinator?.table else { return }
            for column in table.tableColumns {
                guard column.identifier != Coordinator.ColumnID.name.identifier else { continue }
                if column.identifier == Coordinator.ColumnID.version.identifier && !(coordinator?.browser.showVersions ?? false) { continue }
                let id = column.identifier.rawValue
                let item = ClosureMenuItem(title: column.title) { [weak coordinator] in coordinator?.browser.toggleColumn(id) }
                item.state = column.isHidden ? .off : .on
                menu.addItem(item)
            }
            menu.addItem(.separator())
            menu.addItem(ClosureMenuItem(title: String(localized: "Size Columns to Fit")) { table.sizeToFit() })
            menu.addItem(ClosureMenuItem(title: String(localized: "Reset Columns")) {
                for id in Coordinator.ColumnID.allCases {
                    guard let column = table.tableColumn(withIdentifier: id.identifier) else { continue }
                    column.width = id.width
                }
                self.coordinator?.browser.hiddenColumns = BrowserState.defaultHiddenColumns
                table.sizeLastColumnToFit()
            })
        }
    }
}

// MARK: - Table subclass (keyboard, responder actions)

final class BrowserTableView: NSTableView {
    weak var coordinator: ObjectTableView.Coordinator?

    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        super.draggingExited(sender)
        coordinator?.spring.cancel()
    }

    override func keyDown(with event: NSEvent) {
        guard let coordinator else { return super.keyDown(with: event) }
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        switch event.keyCode {
        case 36, 76 where modifiers.isEmpty: // Return / Enter → rename (Finder)
            coordinator.browser.beginRename()
        case 125 where modifiers == .command: // ⌘↓ → open (Finder); no separate menu item (review P2-9)
            coordinator.browser.openSelection()
        case 49 where modifiers.isEmpty: // Space → inspector (Quick Look is post-MVP)
            coordinator.browser.showInspector.toggle()
        case 123, 124 where coordinator.browser.showVersions: // ← → collapse / expand
            if let item = coordinator.selectedItem() {
                let expanded = coordinator.browser.expandedGroups.contains(item.key)
                if (event.keyCode == 124) != expanded { coordinator.toggleExpansion(item, all: modifiers.contains(.option)) }
            }
        default:
            super.keyDown(with: event)
        }
    }

    @objc func copy(_ sender: Any?) { coordinator?.browser.copySelection() }
    @objc func paste(_ sender: Any?) { coordinator?.browser.paste(move: false) }

    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        switch item.action {
        case #selector(copy(_:)): return !(coordinator?.browser.selection.isEmpty ?? true)
        case #selector(paste(_:)): return coordinator?.browser.canPaste ?? false
        default: return super.validateUserInterfaceItem(item)
        }
    }
}

// MARK: - Cells

final class NameCellView: NSTableCellView {
    private let disclosure = NSButton()
    private let icon = NSImageView()
    private let label = NSTextField(labelWithString: "")
    private let badge = BadgeLabel()
    private let detail = NSTextField(labelWithString: "")
    private var leading: NSLayoutConstraint!
    private var item: BrowserItem?
    private weak var coordinator: ObjectTableView.Coordinator?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        disclosure.bezelStyle = .disclosure
        disclosure.setButtonType(.onOff)
        disclosure.title = ""
        disclosure.target = self
        disclosure.action = #selector(toggle(_:))
        disclosure.setAccessibilityLabel(String(localized: "Show versions"))
        icon.imageScaling = .scaleProportionallyUpOrDown
        label.lineBreakMode = .byTruncatingMiddle
        label.cell?.truncatesLastVisibleLine = true
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        detail.textColor = .secondaryLabelColor
        detail.lineBreakMode = .byTruncatingTail
        detail.setContentCompressionResistancePriority(.defaultLow - 1, for: .horizontal)
        textField = label
        imageView = icon

        let stack = NSStackView(views: [disclosure, icon, label, detail, badge])
        stack.orientation = .horizontal
        stack.spacing = 5
        stack.alignment = .centerY
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        leading = stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2)
        NSLayoutConstraint.activate([
            leading,
            stack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -2),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 16),
            icon.heightAnchor.constraint(equalToConstant: 16),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    @objc private func toggle(_ sender: NSButton) {
        guard let item else { return }
        let all = NSEvent.modifierFlags.contains(.option)
        coordinator?.toggleExpansion(item, all: all)
    }

    @MainActor
    func configure(_ item: BrowserItem, expanded: Bool, coordinator: ObjectTableView.Coordinator) {
        self.item = item
        self.coordinator = coordinator
        label.isEditable = false
        let dimmed = item.isDeleted || item.kind == .deleteMarker
        label.textColor = dimmed ? .tertiaryLabelColor : .labelColor
        // Follows the system text size (review P2-18).
        label.font = NSFont.preferredFont(forTextStyle: .body)
        detail.font = NSFont.preferredFont(forTextStyle: .body)
        detail.isHidden = true
        badge.isHidden = true
        disclosure.isHidden = true
        leading.constant = 2

        switch item.kind {
        case .folder:
            icon.image = FileKind.icon(forName: item.name, isFolder: true)
            label.stringValue = item.name
        case .object:
            icon.image = FileKind.icon(forName: item.name, isFolder: false)
            label.stringValue = item.name
            if item.isArchived { badge.set(String(localized: "Archived"), tint: .systemOrange) }
        case .versionGroup:
            icon.image = FileKind.icon(forName: item.name, isFolder: false)
            label.stringValue = item.name
            if item.versionCount > 1 {
                disclosure.isHidden = false
                disclosure.state = expanded ? .on : .off
                detail.stringValue = String(localized: "— \(item.versionCount) versions")
                detail.isHidden = false
            } else {
                leading.constant = 2 + 18
            }
            if item.isDeleted { badge.set(String(localized: "Deleted"), tint: .secondaryLabelColor) }
            else if item.isArchived { badge.set(String(localized: "Archived"), tint: .systemOrange) }
        case .version:
            leading.constant = 2 + 18 + 18
            icon.image = NSImage(systemSymbolName: "doc", accessibilityDescription: nil)
            // “Version from <date>” — the Last Modified column keeps the date (review P3-3).
            label.stringValue = item.versionID == "null"
                ? String(localized: "Version from \(Format.date(item.lastModified)) (null)")
                : String(localized: "Version from \(Format.date(item.lastModified))")
            if item.isLatest { badge.set(String(localized: "Current"), tint: .controlAccentColor) }
        case .deleteMarker:
            leading.constant = 2 + 18 + 18
            icon.image = NSImage(systemSymbolName: "circle.dashed", accessibilityDescription: String(localized: "Delete marker"))
            label.stringValue = String(localized: "Delete Marker")
            if item.isLatest { badge.set(String(localized: "Current"), tint: .controlAccentColor) }
        case .footer:
            break
        }
        toolTip = item.kind == .version || item.kind == .deleteMarker ? item.versionID : item.key
        setAccessibilityLabel(accessibilityText(item))
        setAccessibilityCustomActions(rotorActions(item, coordinator: coordinator))
    }

    /// VoiceOver actions on the row (spec 14.1, review P2-17).
    @MainActor
    private func rotorActions(_ item: BrowserItem, coordinator: ObjectTableView.Coordinator) -> [NSAccessibilityCustomAction] {
        guard item.kind != .footer else { return [] }
        func action(_ name: String, _ run: @escaping @MainActor (BrowserState) -> Void) -> NSAccessibilityCustomAction {
            NSAccessibilityCustomAction(name: name) { [weak coordinator] in
                MainActor.assumeIsolated {
                    guard let browser = coordinator?.browser else { return false }
                    browser.selection = [item.id]
                    run(browser)
                    return true
                }
            }
        }
        var actions = [action(String(localized: "Download")) { $0.download([item]) }]
        if item.kind == .object || item.kind == .folder {
            actions.append(action(String(localized: "Rename")) { $0.beginRename() })
        }
        actions.append(action(String(localized: "Delete")) { $0.delete([item]) })
        actions.append(action(String(localized: "Get Info")) { browser in
            browser.showInspector = true
            browser.inspectorTab = .info
        })
        if item.kind == .version && !item.isLatest {
            actions.append(action(String(localized: "Restore This Version")) { $0.restoreVersion(item) })
        }
        return actions
    }

    private func accessibilityText(_ item: BrowserItem) -> String {
        switch item.kind {
        case .folder: return String(localized: "\(item.name), folder")
        case .version, .deleteMarker:
            let what = item.kind == .deleteMarker ? String(localized: "delete marker") : String(localized: "version")
            let name = PathParser.lastSegment(item.key)
            return "\(name), \(what) from \(Format.date(item.lastModified))\(item.isLatest ? ", current" : "")"
        default:
            var text = "\(item.name), \(FileKind.description(forName: item.name, isFolder: false)), \(Format.size(item.size)), modified \(Format.date(item.lastModified))"
            if let storageClass = item.storageClass { text += ", \(S3StorageClass.displayName(storageClass))" }
            if item.isDeleted { text += ", deleted" }
            if item.isArchived { text += ", archived" }
            return text
        }
    }
}

final class TextCellView: NSTableCellView {
    private let label = NSTextField(labelWithString: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        label.lineBreakMode = .byTruncatingMiddle
        label.translatesAutoresizingMaskIntoConstraints = false
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        addSubview(label)
        textField = label
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    func configure(_ text: String, alignment: NSTextAlignment, monospaced: Bool, dimmed: Bool, tooltip: String?) {
        label.stringValue = text
        label.alignment = alignment
        // Text styles follow the system text size (review P2-18); all columns but Name are secondary, as in Finder (P3-2).
        label.font = monospaced
            ? .monospacedSystemFont(ofSize: NSFont.preferredFont(forTextStyle: .callout).pointSize, weight: .regular)
            : .monospacedDigitSystemFont(ofSize: NSFont.preferredFont(forTextStyle: .body).pointSize, weight: .regular)
        label.textColor = dimmed ? .tertiaryLabelColor : .secondaryLabelColor
        toolTip = tooltip
    }
}

/// Last row of a partial list: “Loading more items…” or “Couldn’t load more items. Retry”.
final class FooterCellView: NSTableCellView {
    private let spinner = NSProgressIndicator()
    private let label = NSTextField(labelWithString: "")
    private let retry = NSButton(title: String(localized: "Retry"), target: nil, action: nil)
    private weak var listing: FolderListing?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        spinner.style = .spinning
        spinner.controlSize = .small
        label.textColor = .secondaryLabelColor
        retry.bezelStyle = .inline
        retry.target = self
        retry.action = #selector(retryTapped)
        let stack = NSStackView(views: [spinner, label, retry])
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 24),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    @objc private func retryTapped() {
        listing?.retry()
    }

    @MainActor
    func configure(listing: FolderListing?) {
        self.listing = listing
        if listing?.error != nil {
            spinner.stopAnimation(nil)
            spinner.isHidden = true
            label.stringValue = String(localized: "Couldn’t load more items.")
            retry.isHidden = false
        } else {
            spinner.isHidden = false
            spinner.startAnimation(nil)
            label.stringValue = String(localized: "Loading more items…")
            retry.isHidden = true
        }
    }
}

final class BadgeLabel: NSTextField {
    convenience init() {
        self.init(labelWithString: "")
        font = .systemFont(ofSize: NSFont.preferredFont(forTextStyle: .caption2).pointSize, weight: .medium)
        wantsLayer = true
        layer?.cornerRadius = 6
        layer?.borderWidth = 0.5
        alignment = .center
        isHidden = true
    }

    private var tint: NSColor = .secondaryLabelColor

    func set(_ text: String, tint: NSColor) {
        stringValue = " \(text) "
        self.tint = tint
        textColor = tint
        applyLayerColors()
        isHidden = false
    }

    /// `CGColor`s don't follow appearance changes — resolve them again for the current appearance (review P3-10).
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyLayerColors()
    }

    private func applyLayerColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.borderColor = tint.withAlphaComponent(0.5).cgColor
            layer?.backgroundColor = tint.withAlphaComponent(0.1).cgColor
        }
    }
}

/// `NSMenuItem` running a closure.
@MainActor
final class ClosureMenuItem: NSMenuItem {
    private let handler: @MainActor () -> Void

    init(title: String, keyEquivalent: String = "", modifiers: NSEvent.ModifierFlags = [], enabled: Bool = true,
         handler: @escaping @MainActor () -> Void) {
        self.handler = handler
        super.init(title: title, action: enabled ? #selector(run) : nil, keyEquivalent: keyEquivalent)
        keyEquivalentModifierMask = modifiers
        target = self
        isEnabled = enabled
    }

    required init(coder: NSCoder) { fatalError() }

    @objc private func run() { handler() }
}
