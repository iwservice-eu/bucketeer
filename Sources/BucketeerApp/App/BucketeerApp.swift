import AppKit
import BucketeerSSH
import SwiftUI

@main
struct BucketeerApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    init() {
        SettingsKey.register()
    }

    var body: some Scene {
        WindowGroup(for: WindowValue.self) { $value in
            MainWindow(value: $value)
        }
        .defaultSize(width: 1160, height: 680)
        .commands { BucketeerCommands() }

        WindowGroup("Bucket Settings", id: "bucket-settings", for: BucketRef.self) { $ref in
            if let ref {
                BucketSettingsWindow(ref: ref)
            }
        }
        .defaultSize(width: 760, height: 680)
        .commandsRemoved()

        Window("Transfers", id: TransfersWindow.id) {
            TransfersWindow()
        }
        .defaultSize(width: 640, height: 460)
        .commandsRemoved()

        Settings {
            SettingsView()
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // Needed when launched as a bare executable (swift run) rather than an .app bundle.
        if Bundle.main.bundleIdentifier == nil { NSApp.setActivationPolicy(.regular) }
        NSWindow.allowsAutomaticWindowTabbing = true
        #if DEBUG
        DebugHooks.applyAtLaunch()
        #endif
        // Unfinished transfers come back as “Interrupted” (spec 6.8).
        MainActor.assumeIsolated { AppModel.shared.transfers.start() }
        NSApp.activate()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        MainActor.assumeIsolated {
            // Unsaved lifecycle rules ask first (Save / Don’t Save / Cancel); the quit resumes afterwards.
            if UnsavedChangesGuard.interceptTermination() { return .terminateCancel }
            return TransferQuitHandler.shouldTerminate(sender)
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        // Close SSH tunnels (SSH sessions and the local SOCKS listeners) before exiting.
        AccountTunnel.stopAllForTermination()
        // The cache for opened files is cleared on quit (spec 3.5).
        if let cache = try? FileManager.default.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: false)
            .appending(path: "Opened"), let enumerator = FileManager.default.enumerator(at: cache, includingPropertiesForKeys: nil) {
            for case let url as URL in enumerator {
                try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
            }
            try? FileManager.default.removeItem(at: cache)
        }
    }
}

#if DEBUG
/// Launch-time hooks for automated screenshots / manual testing of debug builds.
/// `BUCKETEER_DEBUG_APPEARANCE=dark|light`, `BUCKETEER_DEBUG_LOCATION=bucket/prefix/`,
/// `BUCKETEER_DEBUG_VIEW=columns`, `BUCKETEER_DEBUG_VERSIONS=1`, `BUCKETEER_DEBUG_SELECT=<key>`,
/// `BUCKETEER_DEBUG_SHEET=addAccount|newBucket|goToPath`, `BUCKETEER_DEBUG_SETTINGS=general|accounts|transfers|advanced`,
/// `BUCKETEER_DEBUG_BUCKET_SETTINGS=general|versioning|lifecycle`, `BUCKETEER_DEBUG_ACTION=delete|newRule|editRule`,
/// `BUCKETEER_DEBUG_INSPECTOR=info|metadata|versions|hidden`, `BUCKETEER_DEBUG_HOSTKEY_SHEET=1|details` (changed-host-key sheet; `details` opens Show Details),
/// `BUCKETEER_DEBUG_DIRTY_CLOSE=1` / `BUCKETEER_DEBUG_CONFLICT=1` (Lifecycle tab: unsaved-changes sheet / conflict alert).
@MainActor
enum DebugHooks {
    static var environment: [String: String] { ProcessInfo.processInfo.environment }
    static var consumed = false
    static var openSettings: (() -> Void)?

    static func applyAtLaunch() {
        switch environment["BUCKETEER_DEBUG_APPEARANCE"] {
        case "dark": NSApp.appearance = NSAppearance(named: .darkAqua)
        case "light": NSApp.appearance = NSAppearance(named: .aqua)
        default: break
        }
    }

    static func apply(to browser: BrowserState) {
        guard !consumed else { return }
        consumed = true
        let env = environment
        if let path = env["BUCKETEER_DEBUG_LOCATION"], let account = AppModel.shared.accounts.first,
           let parsed = PathParser.parse(path, currentBucket: nil, currentPrefix: "") {
            browser.navigate(to: Location(accountID: account.id, bucket: parsed.bucket, prefix: parsed.prefix))
        }
        if env["BUCKETEER_DEBUG_VIEW"] == "columns" { browser.setViewMode(.columns) }
        if env["BUCKETEER_DEBUG_VERSIONS"] == "1" { browser.showVersions = true }
        if let column = env["BUCKETEER_DEBUG_SORT"].flatMap(SortColumn.init(rawValue:)) { browser.sort = SortOrder(column: column, ascending: false) }
        if let filter = env["BUCKETEER_DEBUG_FILTER"] { browser.filterText = filter }
        if let tab = env["BUCKETEER_DEBUG_INSPECTOR"], let value = InspectorTab(rawValue: tab) { browser.inspectorTab = value }
        if env["BUCKETEER_DEBUG_INSPECTOR"] == "hidden" { browser.showInspector = false }
        Task {
            try? await Task.sleep(for: .seconds(2))
            if let key = env["BUCKETEER_DEBUG_SELECT"] {
                let match = browser.rows.first { $0.key == key || $0.name == key }
                if let match { browser.selection = [match.id] }
                if env["BUCKETEER_DEBUG_EXPAND"] == "1", let match { browser.expandedGroups.insert(match.key) }
            }
            switch env["BUCKETEER_DEBUG_SHEET"] {
            case "addAccount": browser.sheet = .addAccount(startWithImport: false)
            case "importAWS": browser.sheet = .addAccount(startWithImport: true)
            case "newBucket": browser.sheet = .newBucket(accountID: browser.location?.accountID)
            case "goToPath": browser.sheet = .goToPath
            case "grantAWS": browser.sheet = .grantAccess(.awsProfiles)
            case "archived": if let item = browser.selectedItems.first { browser.sheet = .archived(item) }
            default: break
            }
            switch env["BUCKETEER_DEBUG_ACTION"] {
            case "delete": browser.delete(browser.selectedItems)
            case "deleteVersion": browser.deleteVersionsPermanently(browser.selectedItems)
            case "loadAll": browser.currentListing?.loadAll()
            case "renameObject": if let item = browser.selectedItems.first { browser.rename(item, to: "renamed-" + item.name) }
            case "applyMetadata":
                if let item = browser.selectedItems.first, let location = browser.location {
                    let model = ObjectInspectorModel(target: .init(accountID: location.accountID, bucket: location.bucket, key: item.key))
                    await model.load()
                    model.draft.cacheControl = "public, max-age=60"
                    model.draft.metadata.append(.init(key: "uploaded-by", value: "bucketeer-ui"))
                    model.tagDraft.append(.init(key: "env", value: "dev"))
                    do { try await model.apply(browser: browser) } catch { browser.show(error) }
                }
            case "deleteUndo":
                browser.delete(browser.selectedItems)
                try? await Task.sleep(for: .seconds(2))
                browser.undoManager?.undo()
            case "renameFolder": if let item = browser.selectedItems.first { browser.rename(item, to: item.name + "-renamed") }
            default: break
            }
            if env["BUCKETEER_DEBUG_HOSTKEY_SHEET"] == "1" || env["BUCKETEER_DEBUG_HOSTKEY_SHEET"] == "details" {
                // Shows the changed-host-key sheet with sample fingerprints.
                let expected = SSHTrustedHostKey(algorithm: "ssh-ed25519",
                                                 fingerprintSHA256: "SHA256:Zq8Lw2HnB5tCA-AAAAAAAAAAAAAAAAAAAAAx0PaYe4")
                let received = SSHHostKeyInfo(algorithm: "ssh-ed25519",
                                              fingerprintSHA256: "SHA256:tGfstdbC0xzwswtF/FzJjQKOFMQ+D7oJP9nRfyRhi8Q",
                                              openSSHPublicKey: "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDebugDebugDebugDebug")
                _ = await HostKeyChangedPrompt.ask(host: "127.0.0.1", port: 2222, accountName: "Local Silo",
                                                   expected: expected, received: received)
            }
            if let tab = env["BUCKETEER_DEBUG_BUCKET_SETTINGS"], let value = BucketSettingsTab(rawValue: tab) {
                browser.openBucketSettings(tab: value)
            }
            if let tab = env["BUCKETEER_DEBUG_SETTINGS"], let value = SettingsTab(rawValue: tab) {
                AppModel.shared.settingsTab = value
                // `BUCKETEER_DEBUG_SETTINGS_ACCOUNT=<name>` selects that account in Settings ▸ Accounts.
                let named = env["BUCKETEER_DEBUG_SETTINGS_ACCOUNT"].flatMap { name in AppModel.shared.accounts.first { $0.name == name } }
                AppModel.shared.settingsAccountSelection = (named ?? AppModel.shared.accounts.first)?.id
                openSettings?()
            }
        }
    }
}
#endif
