import BucketeerCore
import Foundation

/// One row of the object table / a column of the column browser.
struct BrowserItem: Identifiable, Hashable, Sendable {
    enum Kind: Hashable, Sendable {
        case folder
        case object
        /// Versions mode: a key with its versions as children.
        case versionGroup
        /// Versions mode: one version of a key.
        case version
        /// Versions mode: a delete marker of a key.
        case deleteMarker
        /// Table footer: “Loading more items…” / “Couldn’t load more items.”
        case footer
    }

    var id: String
    var kind: Kind
    /// Full key or folder prefix.
    var key: String
    var name: String
    var size: Int64?
    var lastModified: Date?
    var storageClass: String?
    var eTag: String?
    var versionID: String?
    var isLatest = false
    /// Versions mode: the key's latest entry is a delete marker (shown dimmed with a “Deleted” badge).
    var isDeleted = false
    var versionCount = 0
    var depth = 0

    var isFolder: Bool { kind == .folder }
    var isObjectLike: Bool { kind == .object || kind == .version || kind == .versionGroup }
    var isArchived: Bool { storageClass.map(S3StorageClass.isArchived) ?? false }
    var s3URI: String { "s3://\(key)" }

    static func folder(_ prefix: String) -> BrowserItem {
        BrowserItem(id: "d:" + prefix, kind: .folder, key: prefix, name: PathParser.lastSegment(prefix))
    }

    static func object(_ object: ListedObject) -> BrowserItem {
        BrowserItem(id: "o:" + object.key, kind: .object, key: object.key, name: object.name,
                    size: object.size, lastModified: object.lastModified, storageClass: object.storageClass,
                    eTag: object.eTag)
    }

    static func version(_ version: S3ObjectVersion, depth: Int) -> BrowserItem {
        BrowserItem(id: "v:\(version.key)#\(version.versionID)",
                    kind: version.isDeleteMarker ? .deleteMarker : .version,
                    key: version.key, name: PathParser.lastSegment(version.key),
                    size: version.isDeleteMarker ? nil : version.size, lastModified: version.lastModified,
                    storageClass: version.storageClass, eTag: version.eTag, versionID: version.versionID,
                    isLatest: version.isLatest, depth: depth)
    }
}

enum SortColumn: String, CaseIterable, Codable, Sendable {
    case name, size, modified, storageClass, kind

    var title: String {
        switch self {
        case .name: String(localized: "Name")
        case .size: String(localized: "Size")
        case .modified: String(localized: "Last Modified")
        case .storageClass: String(localized: "Storage Class")
        case .kind: String(localized: "Kind")
        }
    }
}

struct SortOrder: Equatable, Codable, Sendable {
    var column: SortColumn = .name
    var ascending = true

    /// Only name ascending matches the server's order — anything else on a partial list needs the banner.
    var isServerOrder: Bool { column == .name && ascending }
}

/// Builds the visible rows from a listing. Pure and fast enough for 100k+ items.
enum RowBuilder {
    struct Input: Equatable {
        var listingRevision: Int
        var sort: SortOrder
        var filter: String
        var expanded: Set<String>
        var versions: Bool
        var includeFooter: Bool
    }

    @MainActor
    static func rows(for listing: FolderListing, sort: SortOrder, filter: String,
                     expanded: Set<String>, includeFooter: Bool) -> [BrowserItem] {
        let needle = filter.trimmingCharacters(in: .whitespaces)
        func matches(_ name: String) -> Bool {
            needle.isEmpty || name.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive]) != nil
        }
        var folders: [BrowserItem] = listing.folders.map(BrowserItem.folder).filter { matches($0.name) }
        var files: [BrowserItem]
        if listing.key.versions {
            files = versionRows(listing.versions, expanded: expanded, matches: matches)
        } else {
            files = []
            files.reserveCapacity(listing.objects.count)
            for object in listing.objects {
                guard matches(object.name) else { continue }
                files.append(.object(object))
            }
        }

        if !sort.isServerOrder {
            if listing.key.versions {
                files = sortGroups(files, sort: sort)
            } else {
                files.sort { compare($0, $1, sort) }
            }
            if sort.column == .name && !sort.ascending { folders.reverse() }
        }
        var rows = folders + files
        if includeFooter && (!listing.isComplete || listing.error != nil) && listing.hasLoadedFirstPage {
            rows.append(BrowserItem(id: "footer", kind: .footer, key: "", name: ""))
        }
        return rows
    }

    private static func compare(_ a: BrowserItem, _ b: BrowserItem, _ sort: SortOrder) -> Bool {
        let result: ComparisonResult
        switch sort.column {
        case .name: result = a.name.localizedStandardCompare(b.name)
        case .size: result = (a.size ?? -1) == (b.size ?? -1) ? .orderedSame : ((a.size ?? -1) < (b.size ?? -1) ? .orderedAscending : .orderedDescending)
        case .modified:
            let x = a.lastModified ?? .distantPast, y = b.lastModified ?? .distantPast
            result = x == y ? .orderedSame : (x < y ? .orderedAscending : .orderedDescending)
        case .storageClass:
            result = S3StorageClass.displayName(a.storageClass ?? "").localizedStandardCompare(S3StorageClass.displayName(b.storageClass ?? ""))
        case .kind:
            result = FileKind.description(forName: a.name, isFolder: false).localizedStandardCompare(FileKind.description(forName: b.name, isFolder: false))
        }
        if result == .orderedSame { return a.key < b.key }
        return sort.ascending ? result == .orderedAscending : result == .orderedDescending
    }

    /// Groups versions by key (server order: by key, newest first within a key).
    private static func versionRows(_ entries: [S3ObjectVersion], expanded: Set<String>,
                                    matches: (String) -> Bool) -> [BrowserItem] {
        var rows: [BrowserItem] = []
        var index = 0
        while index < entries.count {
            let key = entries[index].key
            var end = index
            while end < entries.count && entries[end].key == key { end += 1 }
            let group = entries[index..<end]
            index = end
            let name = PathParser.lastSegment(key)
            guard matches(name) else { continue }
            let latest = group.first { $0.isLatest } ?? group.first!
            let newestData = group.first { !$0.isDeleteMarker }
            var row = BrowserItem(id: "g:" + key, kind: .versionGroup, key: key, name: name,
                                  size: latest.isDeleteMarker ? nil : latest.size,
                                  lastModified: latest.lastModified,
                                  storageClass: latest.isDeleteMarker ? newestData?.storageClass : latest.storageClass,
                                  eTag: latest.eTag, isLatest: true)
            row.isDeleted = latest.isDeleteMarker
            row.versionCount = group.count
            if group.count == 1 { row.versionID = latest.versionID }
            rows.append(row)
            if group.count > 1 && expanded.contains(key) {
                rows.append(contentsOf: group.map { BrowserItem.version($0, depth: 1) })
            }
        }
        return rows
    }

    /// Sorts version groups by their header row, keeping children under their group.
    private static func sortGroups(_ rows: [BrowserItem], sort: SortOrder) -> [BrowserItem] {
        var groups: [[BrowserItem]] = []
        for row in rows {
            if row.kind == .versionGroup || groups.isEmpty { groups.append([row]) } else { groups[groups.count - 1].append(row) }
        }
        groups.sort { compare($0[0], $1[0], sort) }
        return groups.flatMap { $0 }
    }
}
