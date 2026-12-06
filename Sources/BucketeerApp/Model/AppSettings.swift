import Foundation

/// UserDefaults keys for Settings (⌘,). Views read them with `@AppStorage`, model code with `AppSettings`.
enum SettingsKey {
    // General
    static let newWindowsOpen = "newWindowsOpen"
    static let defaultView = "defaultView"
    static let relativeDates = "relativeDates"
    static let binarySizes = "binarySizes"
    static let alwaysConfirmDeletes = "alwaysConfirmDeletes"
    static let largeOperationObjects = "largeOperationObjects"
    static let largeOperationGB = "largeOperationGB"
    static let autoCheckUpdates = "autoCheckUpdates"

    // Transfers
    static let saveDownloadsTo = "saveDownloadsTo"
    static let simultaneousTransfers = "simultaneousTransfers"
    static let partsPerFile = "partsPerFile"
    static let multipartThresholdMB = "multipartThresholdMB"
    static let partSizeMB = "partSizeMB"
    static let limitUpload = "limitUpload"
    static let uploadLimitMBps = "uploadLimitMBps"
    static let limitDownload = "limitDownload"
    static let downloadLimitMBps = "downloadLimitMBps"
    static let retryCount = "retryCount"
    static let conflictPolicy = "conflictPolicy"
    static let verifyChecksums = "verifyChecksums"
    static let removeFinished = "removeFinished"
    static let resumeOnLaunch = "resumeOnLaunch"
    static let notifyInBackground = "notifyInBackground"

    // Advanced
    static let createFolderMarkers = "createFolderMarkers"
    static let guessContentType = "guessContentType"
    static let cacheLimitGB = "cacheLimitGB"
    static let listingPageSize = "listingPageSize"
    static let requestTimeout = "requestTimeout"
    static let useSystemProxy = "useSystemProxy"
    static let logRequests = "logRequests"

    // Window chrome
    static let showPathBar = "showPathBar"
    static let showStatusBar = "showStatusBar"

    static var defaults: [String: Any] { [
        newWindowsOpen: "lastLocation",
        defaultView: "list",
        relativeDates: true,
        binarySizes: false,
        alwaysConfirmDeletes: false,
        largeOperationObjects: 10_000,
        largeOperationGB: 100,
        autoCheckUpdates: true,
        saveDownloadsTo: "downloads",
        simultaneousTransfers: 4,
        partsPerFile: 4,
        multipartThresholdMB: 16,
        partSizeMB: 0,
        limitUpload: false,
        uploadLimitMBps: 10,
        limitDownload: false,
        downloadLimitMBps: 10,
        retryCount: 3,
        conflictPolicy: "ask",
        verifyChecksums: true,
        removeFinished: "day",
        resumeOnLaunch: false,
        notifyInBackground: true,
        createFolderMarkers: true,
        guessContentType: true,
        cacheLimitGB: 2,
        listingPageSize: 1000,
        requestTimeout: 60,
        useSystemProxy: true,
        logRequests: false,
        showPathBar: true,
        showStatusBar: true,
    ] }

    static func register() {
        UserDefaults.standard.register(defaults: defaults)
    }
}

/// Typed access for model code.
enum AppSettings {
    private static var store: UserDefaults { .standard }

    static var alwaysConfirmDeletes: Bool { store.bool(forKey: SettingsKey.alwaysConfirmDeletes) }
    static var largeOperationObjects: Int { max(1, store.integer(forKey: SettingsKey.largeOperationObjects)) }
    static var largeOperationBytes: Int64 { Int64(max(1, store.integer(forKey: SettingsKey.largeOperationGB))) * 1_000_000_000 }
    static var createFolderMarkers: Bool { store.bool(forKey: SettingsKey.createFolderMarkers) }
    static var listingPageSize: Int { min(1000, max(1, store.integer(forKey: SettingsKey.listingPageSize))) }
    static var binarySizes: Bool { store.bool(forKey: SettingsKey.binarySizes) }
    static var relativeDates: Bool { store.bool(forKey: SettingsKey.relativeDates) }
    static var defaultView: BrowserViewMode { store.string(forKey: SettingsKey.defaultView) == "columns" ? .columns : .list }
}
