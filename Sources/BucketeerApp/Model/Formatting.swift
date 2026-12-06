import Foundation
import UniformTypeIdentifiers
import AppKit

enum Format {
    /// “3 KB”, “52.4 MB”, “0 bytes” — like Finder (review P3-1).
    static func size(_ bytes: Int64?) -> String {
        guard let bytes else { return "--" }
        return (AppSettings.binarySizes ? binaryFormatter : fileFormatter).string(fromByteCount: bytes)
    }

    // Formatting is thread-safe once configured.
    nonisolated(unsafe) private static let fileFormatter = makeByteFormatter(.file)
    nonisolated(unsafe) private static let binaryFormatter = makeByteFormatter(.binary)

    private static func makeByteFormatter(_ style: ByteCountFormatter.CountStyle) -> ByteCountFormatter {
        let formatter = ByteCountFormatter()
        formatter.countStyle = style
        formatter.allowsNonnumericFormatting = false
        return formatter
    }

    /// “1 item” / “2,000 items” (review P2-4).
    static func items(_ value: Int, more: Bool = false) -> String {
        if more { return String(localized: "\(count(value))+ items") }
        return value == 1 ? String(localized: "1 item") : String(localized: "\(count(value)) items")
    }

    static func exactBytes(_ bytes: Int64) -> String {
        String(localized: "\(bytes.formatted(.number)) bytes")
    }

    static func count(_ value: Int) -> String { value.formatted(.number) }

    /// “Today, 09:14” / “Yesterday, 17:42” / “12 Nov 2026, 11:03” like Finder.
    static func date(_ date: Date?) -> String {
        guard let date else { return "--" }
        let calendar = Calendar.current
        let time = date.formatted(date: .omitted, time: .shortened)
        if AppSettings.relativeDates {
            if calendar.isDateInToday(date) { return String(localized: "Today, \(time)") }
            if calendar.isDateInYesterday(date) { return String(localized: "Yesterday, \(time)") }
        }
        return date.formatted(.dateTime.day().month(.abbreviated).year().hour().minute())
    }

    /// Full date with seconds for the inspector.
    static func longDate(_ date: Date?) -> String {
        guard let date else { return "--" }
        return date.formatted(.dateTime.day().month(.wide).year().hour().minute().second())
    }

    /// File-name-safe timestamp for “Download This Version”: `2026-12-02 19.40`.
    static func versionStamp(_ date: Date?) -> String {
        guard let date else { return "unknown" }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH.mm"
        return formatter.string(from: date)
    }

    /// Truncates in the middle, keeping both ends readable.
    static func middleTruncated(_ value: String, max: Int = 28) -> String {
        guard value.count > max, max > 3 else { return value }
        let head = (max - 1) / 2, tail = max - 1 - head
        return String(value.prefix(head)) + "…" + String(value.suffix(tail))
    }
}

enum FileKind {
    static func type(forName name: String) -> UTType? {
        let ext = (name as NSString).pathExtension
        guard !ext.isEmpty else { return nil }
        return UTType(filenameExtension: ext)
    }

    static func description(forName name: String, isFolder: Bool) -> String {
        if isFolder { return String(localized: "Folder") }
        if let type = type(forName: name), let text = type.localizedDescription { return text }
        let ext = (name as NSString).pathExtension
        return ext.isEmpty ? String(localized: "Document") : String(localized: "\(ext.uppercased()) file")
    }

    @MainActor private static var iconCache: [String: NSImage] = [:]

    @MainActor static func icon(forName name: String, isFolder: Bool) -> NSImage {
        let cacheKey = isFolder ? "/folder" : (name as NSString).pathExtension.lowercased()
        if let cached = iconCache[cacheKey] { return cached }
        let image: NSImage
        if isFolder {
            image = NSWorkspace.shared.icon(for: .folder)
        } else {
            image = NSWorkspace.shared.icon(for: type(forName: name) ?? .data)
        }
        iconCache[cacheKey] = image
        return image
    }

    /// Common MIME types offered in the Content-Type combo box.
    static let commonMIMETypes = [
        "application/octet-stream", "application/json", "application/pdf", "application/zip", "application/gzip",
        "application/xml", "application/javascript", "text/plain", "text/html", "text/css", "text/csv",
        "text/markdown", "image/jpeg", "image/png", "image/gif", "image/webp", "image/svg+xml", "image/heic",
        "video/mp4", "video/quicktime", "audio/mpeg", "font/woff2",
    ]

    static func mimeType(forName name: String) -> String? {
        type(forName: name)?.preferredMIMEType
    }
}

/// Location parsing for “Go to Path…”.
enum PathParser {
    /// Accepts `s3://bucket/prefix/`, `bucket/prefix`, HTTP(S) object URLs and relative prefixes.
    static func parse(_ text: String, currentBucket: String?, currentPrefix: String) -> (bucket: String, prefix: String)? {
        var value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return nil }
        if value.lowercased().hasPrefix("s3://") {
            value = String(value.dropFirst(5))
            return split(value)
        }
        if let url = URL(string: value), let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" {
            let path = url.path(percentEncoded: false).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            if let host = url.host, host.contains(".s3"), let bucket = host.split(separator: ".").first {
                return (String(bucket), folderPrefix(path))
            }
            return split(path)
        }
        if value.hasPrefix("/") {
            return split(String(value.dropFirst()))
        }
        if let currentBucket, !value.contains("://") {
            // Relative to the current folder when it doesn't start with a known bucket.
            if value.hasPrefix("./") { value = String(value.dropFirst(2)) }
            if value == ".." {
                return (currentBucket, parent(of: currentPrefix))
            }
            return (currentBucket, folderPrefix(currentPrefix + value))
        }
        return split(value)
    }

    private static func split(_ value: String) -> (String, String)? {
        let parts = value.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
        guard let bucket = parts.first, !bucket.isEmpty else { return nil }
        let rest = parts.count > 1 ? String(parts[1]) : ""
        return (String(bucket), folderPrefix(rest))
    }

    static func folderPrefix(_ value: String) -> String {
        guard !value.isEmpty else { return "" }
        return value.hasSuffix("/") ? value : value + "/"
    }

    static func parent(of prefix: String) -> String {
        var trimmed = prefix
        if trimmed.hasSuffix("/") { trimmed.removeLast() }
        guard let slash = trimmed.lastIndex(of: "/") else { return "" }
        return String(trimmed[...slash])
    }

    /// The last path segment of a key or prefix, without the trailing slash.
    static func lastSegment(_ key: String) -> String {
        var trimmed = key
        if trimmed.hasSuffix("/") { trimmed.removeLast() }
        if let slash = trimmed.lastIndex(of: "/") { return String(trimmed[trimmed.index(after: slash)...]) }
        return trimmed
    }
}
