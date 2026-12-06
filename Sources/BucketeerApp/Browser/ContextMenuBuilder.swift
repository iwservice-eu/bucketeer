import AppKit
import BucketeerCore

/// Context menus mirror the menu bar (spec 11.3): nothing here that isn't in the menu bar.
@MainActor
enum ContextMenuBuilder {
    static func build(_ menu: NSMenu, items: [BrowserItem], browser: BrowserState) {
        func add(_ title: String, enabled: Bool = true, _ action: @escaping @MainActor () -> Void) {
            menu.addItem(ClosureMenuItem(title: title, enabled: enabled, handler: action))
        }
        func separator() { if menu.items.last?.isSeparatorItem == false { menu.addItem(.separator()) } }

        guard let location = browser.location else { return }
        if items.isEmpty {
            add(String(localized: "New Folder")) { browser.newFolder() }
            add(String(localized: "Upload…")) { browser.chooseFilesToUpload(withOptions: false) }
            add(String(localized: "Paste"), enabled: browser.canPaste) { browser.paste(move: false) }
            separator()
            add(String(localized: "Refresh")) { browser.refresh() }
            add(browser.showVersions ? String(localized: "Hide Versions") : String(localized: "Show Versions"),
                enabled: browser.canShowVersions) { browser.showVersions.toggle() }
            separator()
            add(String(localized: "Get Info")) { browser.selection = []; browser.showInspector = true; browser.inspectorTab = .info }
            add(String(localized: "Bucket Settings…")) { browser.openBucketSettings() }
            return
        }

        if items.count == 1, items[0].kind == .deleteMarker {
            let item = items[0]
            add(String(localized: "Remove Delete Marker"), enabled: item.isLatest) { browser.removeDeleteMarker(item) }
            add(String(localized: "Copy Version ID")) { browser.copyVersionID(item) }
            separator()
            add(String(localized: "Delete Version Permanently…")) { browser.deleteVersionsPermanently([item]) }
            return
        }

        if items.allSatisfy({ $0.kind == .version }) {
            let item = items[0]
            add(String(localized: "Restore This Version"), enabled: items.count == 1 && !item.isLatest) { browser.restoreVersion(item) }
            add(String(localized: "Download This Version")) { browser.download(items) }
            add(String(localized: "Get Info")) { browser.showInspector = true; browser.inspectorTab = .info }
            separator()
            add(String(localized: "Copy Version ID"), enabled: items.count == 1) { browser.copyVersionID(item) }
            add(String(localized: "Copy S3 URI")) { browser.copyS3URIs(items) }
            separator()
            add(String(localized: "Delete Version Permanently…")) { browser.deleteVersionsPermanently(items) }
            return
        }

        let single = items.count == 1 ? items[0] : nil
        let hasFolders = items.contains(where: \.isFolder)
        add(String(localized: "Open")) { browser.openSelection() }
        if let single, single.isFolder {
            add(String(localized: "Open in New Tab")) {
                browser.openInNewTab(Location(accountID: location.accountID, bucket: location.bucket, prefix: single.key))
            }
        }
        add(String(localized: "Download")) { browser.download(items) }
        add(String(localized: "Download To…")) { browser.downloadTo(items) }
        separator()
        add(String(localized: "Get Info")) { browser.showInspector = true; browser.inspectorTab = .info }
        add(String(localized: "Rename"), enabled: single != nil && !(single?.isDeleted ?? false)) { browser.beginRename() }
        if !hasFolders {
            add(String(localized: "Duplicate")) { browser.duplicate(items) }
        }
        if let single, single.isFolder {
            add(String(localized: "Add to Favorites")) {
                browser.model.addFavorite(Location(accountID: location.accountID, bucket: location.bucket, prefix: single.key))
            }
            add(String(localized: "Calculate Size")) { browser.calculateSize(single) }
        }
        separator()
        add(String(localized: "Copy")) { browser.copySelection() }
        add(String(localized: "Copy S3 URI")) { browser.copyS3URIs(items) }
        add(String(localized: "Copy Object URL")) { browser.copyObjectURLs(items) }
        separator()
        add(String(localized: "Show Versions"), enabled: single != nil && !hasFolders && browser.canShowVersions) {
            browser.showInspector = true
            browser.inspectorTab = .versions
        }
        separator()
        add(String(localized: "Delete")) { browser.delete(items) }
    }
}
