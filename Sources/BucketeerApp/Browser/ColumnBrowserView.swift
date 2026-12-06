import AppKit
import BucketeerCore
import SwiftUI

/// Finder-style column view over prefixes (spec 3.9). Each column pages on its own; sorting is by name only.
struct ColumnBrowserView: View {
    @Bindable var browser: BrowserState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let prefixes = browser.columnPrefixes
        ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                HStack(spacing: 0) {
                    ForEach(Array(prefixes.enumerated()), id: \.element) { index, prefix in
                        if let listing = browser.listing(prefix: prefix) {
                            PrefixColumn(browser: browser, listing: listing, prefix: prefix,
                                         highlighted: index + 1 < prefixes.count ? "d:" + prefixes[index + 1] : nil,
                                         position: index + 1, total: prefixes.count)
                                .frame(width: browser.columnWidth(prefix))
                                .id(prefix)
                            ColumnResizeHandle(browser: browser, prefix: prefix, listing: listing)
                        }
                    }
                    if browser.showVersions, let item = selectedVersionedObject {
                        VersionsColumn(browser: browser, key: item.key)
                            .frame(width: 260)
                            .id("versions")
                        Divider()
                    }
                }
                .frame(maxHeight: .infinity)
            }
            .onChange(of: prefixes) { _, new in
                // Reduce Motion: jump instead of animating (review P2-16).
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.15)) {
                    proxy.scrollTo(browser.showVersions ? "versions" : new.last, anchor: .trailing)
                }
            }
        }
        .background(Color(nsColor: .controlBackgroundColor))
    }

    private var selectedVersionedObject: BrowserItem? {
        let items = browser.selectedItems
        guard items.count == 1, [.versionGroup, .version, .deleteMarker].contains(items[0].kind) else { return nil }
        return items[0]
    }
}

/// Separator between columns: drag to resize (min 160 pt), double-click to fit the longest name,
/// ⌥ applies to all columns (spec 3.9, review P2-15).
private struct ColumnResizeHandle: View {
    let browser: BrowserState
    let prefix: String
    let listing: FolderListing
    @State private var startWidth: CGFloat?

    var body: some View {
        Divider()
            .overlay {
                Color.clear
                    .frame(width: 9)
                    .contentShape(Rectangle())
                    .onHover { inside in
                        if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
                    }
                    .gesture(
                        DragGesture(minimumDistance: 1, coordinateSpace: .global)
                            .onChanged { value in
                                let base = startWidth ?? browser.columnWidth(prefix)
                                startWidth = base
                                set(max(BrowserState.minimumColumnWidth, base + value.translation.width))
                            }
                            .onEnded { _ in startWidth = nil }
                    )
                    .simultaneousGesture(TapGesture(count: 2).onEnded { set(fittingWidth) })
            }
            .accessibilityHidden(true)
    }

    private func set(_ width: CGFloat) {
        if NSEvent.modifierFlags.contains(.option) {
            browser.columnDefaultWidth = width
            browser.columnWidths = [:]
        } else {
            browser.columnWidths[prefix] = width
        }
    }

    /// Longest name + icon, badge room and chevron.
    private var fittingWidth: CGFloat {
        let font = NSFont.preferredFont(forTextStyle: .body)
        let rows = RowBuilder.rows(for: listing, sort: SortOrder(), filter: "", expanded: [], includeFooter: false)
        let longest = rows.prefix(5_000).map { ($0.name as NSString).size(withAttributes: [.font: font]).width }.max() ?? 0
        return min(600, max(BrowserState.minimumColumnWidth, ceil(longest) + 4 + 16 + 5 + 5 + 10 + 6 + 24))
    }
}

/// One column: a single-column table plus a paging footer.
private struct PrefixColumn: View {
    let browser: BrowserState
    @Bindable var listing: FolderListing
    let prefix: String
    let highlighted: String?
    let position: Int
    let total: Int

    var body: some View {
        let isActive = prefix == browser.actionPrefix
        let rows = isActive ? browser.rows
            : RowBuilder.rows(for: listing, sort: SortOrder(), filter: "", expanded: [], includeFooter: false)
        VStack(spacing: 0) {
            if let error = listing.error, !listing.hasLoadedFirstPage {
                VStack(spacing: 6) {
                    Spacer()
                    Image(systemName: "exclamationmark.triangle").foregroundStyle(.secondary)
                    Text("Couldn’t load.").font(.callout)
                    Text(error.message).font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    HStack {
                        Button("Retry") { listing.retry() }
                        Button("Show Details") { browser.sheet = .errorDetails(error) }
                    }
                    .controlSize(.small)
                    Spacer()
                }
                .padding(8)
            } else if listing.hasLoadedFirstPage && rows.isEmpty {
                Text("No Items").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if !listing.hasLoadedFirstPage {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ColumnTable(browser: browser, listing: listing, prefix: prefix, rows: rows,
                            token: "\(listing.revision)-\(isActive ? browser.filterText : "")-\(browser.showVersions)",
                            selection: isActive ? browser.selection : Set(highlighted.map { [$0] } ?? []),
                            label: "\(prefix.isEmpty ? (browser.location?.bucket ?? "") : PathParser.lastSegment(prefix)), column \(position) of \(total)")
            }
            Divider()
            footer
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 8)
                .frame(minHeight: 22)
        }
        .onAppear { listing.ensureLoaded() }
    }

    @ViewBuilder private var footer: some View {
        HStack(spacing: 4) {
            if listing.isComplete {
                Text(listing.loadedCount == 1 ? "1 item" : "\(Format.count(listing.loadedCount)) items")
            } else if listing.hasLoadedFirstPage {
                Text("\(Format.count(listing.loadedCount)) loaded ·")
                if listing.isLoading { ProgressView().controlSize(.mini) }
                Button("Load More") { listing.loadNextPage() }.buttonStyle(.link).disabled(listing.isLoading)
                    .accessibilityLabel("Load more items")
                Text("·")
                Button("Load All") { listing.loadAll() }.buttonStyle(.link).disabled(listing.isLoadingAll)
            }
        }
        .lineLimit(1)
    }
}

/// Single-column `NSTableView` for one prefix level.
private struct ColumnTable: NSViewRepresentable {
    let browser: BrowserState
    let listing: FolderListing
    let prefix: String
    let rows: [BrowserItem]
    let token: String
    let selection: Set<String>
    let label: String

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let table = ColumnNSTableView()
        table.coordinator = context.coordinator
        table.headerView = nil
        table.style = .fullWidth
        table.allowsMultipleSelection = true
        table.allowsTypeSelect = true
        table.rowSizeStyle = .default
        let column = NSTableColumn(identifier: .init("name"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        table.dataSource = context.coordinator
        table.delegate = context.coordinator
        table.target = context.coordinator
        table.doubleAction = #selector(Coordinator.doubleClicked(_:))
        table.registerForDraggedTypes([.fileURL, DraggedObject.pasteboardType])
        table.setDraggingSourceOperationMask([.copy, .move, .generic], forLocal: true)
        table.setDraggingSourceOperationMask(.copy, forLocal: false)
        let menu = NSMenu()
        menu.delegate = context.coordinator
        table.menu = menu
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(context.coordinator, selector: #selector(Coordinator.scrolled(_:)),
                                               name: NSView.boundsDidChangeNotification, object: scroll.contentView)
        context.coordinator.table = table
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let coordinator = context.coordinator
        coordinator.browser = browser
        coordinator.listing = listing
        coordinator.prefix = prefix
        guard let table = coordinator.table else { return }
        table.setAccessibilityLabel(label)
        if coordinator.token != token {
            coordinator.token = token
            coordinator.rows = rows
            coordinator.applying = true
            table.reloadData()
            coordinator.applying = false
        }
        let current = Set(table.selectedRowIndexes.compactMap { coordinator.rows.indices.contains($0) ? coordinator.rows[$0].id : nil })
        if current != selection {
            var indexes = IndexSet()
            for (offset, row) in coordinator.rows.enumerated() where selection.contains(row.id) { indexes.insert(offset) }
            coordinator.applying = true
            table.selectRowIndexes(indexes, byExtendingSelection: false)
            coordinator.applying = false
            if let first = indexes.first { table.scrollRowToVisible(first) }
        }
        if prefix == browser.actionPrefix, browser.viewMode == .columns, let window = table.window,
           !(window.firstResponder is NSText), window.firstResponder !== table,
           window.firstResponder is ColumnNSTableView {
            window.makeFirstResponder(table)
        }
    }

    static func dismantleNSView(_ nsView: NSScrollView, coordinator: Coordinator) {
        NotificationCenter.default.removeObserver(coordinator)
    }

    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
        var browser: BrowserState?
        var listing: FolderListing?
        var prefix = ""
        var rows: [BrowserItem] = []
        var token = ""
        var applying = false
        weak var table: ColumnNSTableView?

        func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard rows.indices.contains(row) else { return nil }
            let cell = tableView.makeView(withIdentifier: .init("ColumnCell"), owner: nil) as? ColumnCellView ?? ColumnCellView()
            cell.identifier = .init("ColumnCell")
            cell.configure(rows[row])
            return cell
        }

        func tableView(_ tableView: NSTableView, typeSelectStringFor tableColumn: NSTableColumn?, row: Int) -> String? {
            rows.indices.contains(row) ? rows[row].name : nil
        }

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !applying, let table, let browser else { return }
            let ids = Set(table.selectedRowIndexes.compactMap { rows.indices.contains($0) ? rows[$0].id : nil })
            browser.columnSelectionChanged(prefix: prefix, ids: ids)
        }

        @objc func doubleClicked(_ sender: Any?) {
            guard let table, table.clickedRow >= 0, rows.indices.contains(table.clickedRow) else { return }
            let item = rows[table.clickedRow]
            if !item.isFolder { browser?.open(item) }
        }

        @objc func scrolled(_ notification: Notification) {
            guard let table, let listing, !listing.isComplete, !listing.isLoading, listing.error == nil else { return }
            let visible = table.rows(in: table.visibleRect)
            if visible.location + visible.length >= rows.count - AppSettings.listingPageSize { listing.loadNextPage() }
        }

        // MARK: Drag & drop (spec 12): folder rows take the drop, otherwise this column's folder.

        let spring = SpringLoader()

        func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> (any NSPasteboardWriting)? {
            guard rows.indices.contains(row) else { return nil }
            return browser?.pasteboardWriter(for: rows[row])
        }

        func tableView(_ tableView: NSTableView, validateDrop info: any NSDraggingInfo, proposedRow row: Int,
                       proposedDropOperation dropOperation: NSTableView.DropOperation) -> NSDragOperation {
            guard let browser else { return [] }
            let folder = rows.indices.contains(row) && dropOperation == .on && rows[row].isFolder ? rows[row] : nil
            guard let target = browser.dropLocation(prefix: folder?.key ?? prefix) else { return [] }
            if folder == nil { tableView.setDropRow(-1, dropOperation: .on) }
            let action = browser.dropAction(info, to: target)
            if let folder, action != .reject {
                let column = prefix
                spring.hover(folder.id) { browser.columnSelectionChanged(prefix: column, ids: [folder.id]) }
            } else {
                spring.hover(nil) {}
            }
            return DropRules.dragOperation(action)
        }

        func tableView(_ tableView: NSTableView, acceptDrop info: any NSDraggingInfo, row: Int,
                       dropOperation: NSTableView.DropOperation) -> Bool {
            spring.cancel()
            guard let browser else { return false }
            let folder = rows.indices.contains(row) && dropOperation == .on && rows[row].isFolder ? rows[row] : nil
            guard let target = browser.dropLocation(prefix: folder?.key ?? prefix) else { return false }
            return browser.performDrop(info.draggingPasteboard, mask: info.draggingSourceOperationMask, to: target)
        }

        func menuNeedsUpdate(_ menu: NSMenu) {
            menu.removeAllItems()
            guard let table, let browser else { return }
            let clicked = table.clickedRow
            if clicked >= 0, !table.selectedRowIndexes.contains(clicked) {
                table.selectRowIndexes([clicked], byExtendingSelection: false)
            }
            ContextMenuBuilder.build(menu, items: clicked >= 0 ? browser.selectedItems : [], browser: browser)
        }

        func moveToColumn(next: Bool) {
            guard let browser else { return }
            let prefixes = browser.columnPrefixes
            guard let index = prefixes.firstIndex(of: prefix) else { return }
            if next {
                guard index + 1 < prefixes.count, let listing = browser.listing(prefix: prefixes[index + 1]) else { return }
                let rows = RowBuilder.rows(for: listing, sort: SortOrder(), filter: "", expanded: [], includeFooter: false)
                if let first = rows.first { browser.columnSelectionChanged(prefix: prefixes[index + 1], ids: [first.id]) }
            } else if index > 0 {
                browser.columnSelectionChanged(prefix: prefixes[index - 1], ids: ["d:" + prefix])
            }
        }
    }
}

private final class ColumnNSTableView: NSTableView {
    weak var coordinator: ColumnTable.Coordinator?

    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        super.draggingExited(sender)
        coordinator?.spring.cancel()
    }

    override func keyDown(with event: NSEvent) {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        switch event.keyCode {
        case 124 where modifiers.subtracting([.function, .numericPad]).isEmpty: coordinator?.moveToColumn(next: true)
        case 123 where modifiers.subtracting([.function, .numericPad]).isEmpty: coordinator?.moveToColumn(next: false)
        case 36, 76 where modifiers.isEmpty: coordinator?.browser?.beginRename()
        case 125 where modifiers.subtracting([.function, .numericPad]) == .command: // ⌘↓ → open (review P2-9)
            coordinator?.browser?.openSelection()
        case 49 where modifiers.isEmpty: coordinator?.browser?.showInspector.toggle()
        default: super.keyDown(with: event)
        }
    }

    override func becomeFirstResponder() -> Bool {
        let result = super.becomeFirstResponder()
        // Clicking into a column makes it the active one.
        if result, let coordinator, let browser = coordinator.browser, coordinator.prefix != browser.actionPrefix {
            let ids = Set(selectedRowIndexes.compactMap { coordinator.rows.indices.contains($0) ? coordinator.rows[$0].id : nil })
            if !ids.isEmpty { browser.columnSelectionChanged(prefix: coordinator.prefix, ids: ids) }
        }
        return result
    }

    @objc func copy(_ sender: Any?) { coordinator?.browser?.copySelection() }
    @objc func paste(_ sender: Any?) { coordinator?.browser?.paste(move: false) }
}

private final class ColumnCellView: NSTableCellView {
    private let icon = NSImageView()
    private let label = NSTextField(labelWithString: "")
    private let badge = BadgeLabel()
    private let chevron = NSImageView()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        label.lineBreakMode = .byTruncatingMiddle
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        chevron.image = NSImage(systemSymbolName: "chevron.right", accessibilityDescription: nil)
        chevron.contentTintColor = .secondaryLabelColor
        chevron.symbolConfiguration = NSImage.SymbolConfiguration(textStyle: .caption1, scale: .small)
        textField = label
        imageView = icon
        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let stack = NSStackView(views: [icon, label, badge, spacer, chevron])
        stack.spacing = 5
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 16),
            icon.heightAnchor.constraint(equalToConstant: 16),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    @MainActor func configure(_ item: BrowserItem) {
        label.font = NSFont.preferredFont(forTextStyle: .body)
        icon.image = FileKind.icon(forName: item.name, isFolder: item.isFolder)
        label.stringValue = item.name
        label.textColor = item.isDeleted ? .tertiaryLabelColor : .labelColor
        chevron.isHidden = !item.isFolder
        badge.isHidden = true
        if item.isDeleted { badge.set(String(localized: "Deleted"), tint: .secondaryLabelColor) }
        else if item.isArchived { badge.set(String(localized: "Archived"), tint: .systemOrange) }
        else if item.kind == .versionGroup && item.versionCount > 1 { badge.set("\(item.versionCount)", tint: .secondaryLabelColor) }
        var tip = item.key
        if !item.isFolder {
            tip += "\n\(Format.size(item.size)) · \(Format.date(item.lastModified))"
            if let storageClass = item.storageClass { tip += " · \(S3StorageClass.displayName(storageClass))" }
        }
        toolTip = tip
    }
}

/// Show Versions in column view: the versions of the selected object (spec 3.9).
private struct VersionsColumn: View {
    let browser: BrowserState
    let key: String

    var body: some View {
        let listing = browser.currentListing
        let versions = (listing?.versions ?? []).filter { $0.key == key }
        // Selecting a version drives the inspector and the shortcuts, like a row in the list (review P2-15).
        List(versions, id: \.versionID, selection: Binding(
            get: { browser.selection.first { $0.hasPrefix("v:") }.map { String($0.dropFirst("v:\(key)#".count)) } },
            set: { id in
                if let id { browser.selection = ["v:\(key)#\(id)"] } else { browser.selection = ["g:" + key] }
            })) { version in
            let item = BrowserItem.version(version, depth: 1)
            HStack(spacing: 6) {
                Image(systemName: version.isDeleteMarker ? "circle.dashed" : "doc")
                    .foregroundStyle(.secondary)
                Text(version.isDeleteMarker ? String(localized: "Delete Marker") : Format.date(version.lastModified))
                    .foregroundStyle(version.isDeleteMarker ? .secondary : .primary)
                Spacer()
                if version.isLatest { Badge(text: String(localized: "Current"), tint: .accentColor) }
            }
            .contextMenu {
                if version.isDeleteMarker {
                    Button("Remove Delete Marker") { browser.removeDeleteMarker(item) }.disabled(!version.isLatest)
                } else {
                    Button("Restore This Version") { browser.restoreVersion(item) }.disabled(version.isLatest)
                    Button("Download This Version") { browser.download([item]) }
                }
                Divider()
                Button("Copy Version ID") { browser.copyVersionID(item) }
                Divider()
                Button("Delete Version Permanently…") { browser.deleteVersionsPermanently([item]) }
            }
            .help(version.versionID)
        }
        .listStyle(.plain)
    }
}
