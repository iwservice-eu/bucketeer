import Foundation

/// A bucket lifecycle configuration.
///
/// Rules are modelled losslessly: a rule that uses only the elements Bucketeer understands is a
/// `.standard` rule; anything else (unknown elements, unusual values) is kept as `.custom` with its
/// raw XML and written back unchanged.
public struct LifecycleConfiguration: Sendable, Equatable {
    public var rules: [LifecycleRule]

    public init(rules: [LifecycleRule] = []) { self.rules = rules }

    public init(xml data: Data) throws {
        let root = try XMLElementNode.parse(data)
        rules = root.children("Rule").map(LifecycleRule.init(node:))
    }

    /// The `PutBucketLifecycleConfiguration` request body.
    public var xmlData: Data {
        var output = #"<?xml version="1.0" encoding="UTF-8"?>"#
        output += #"<LifecycleConfiguration xmlns="http://s3.amazonaws.com/doc/2006-03-01/">"#
        for rule in rules { output += rule.xmlString }
        output += "</LifecycleConfiguration>"
        return Data(output.utf8)
    }
}

public struct S3Tag: Sendable, Equatable, Hashable, Codable {
    public var key: String
    public var value: String

    public init(key: String, value: String) {
        self.key = key
        self.value = value
    }
}

public enum LifecycleRule: Sendable, Equatable {
    case standard(StandardLifecycleRule)
    /// A rule with elements Bucketeer doesn't model; preserved verbatim.
    case custom(CustomLifecycleRule)

    public var id: String? {
        switch self {
        case .standard(let rule): rule.id
        case .custom(let rule): rule.id
        }
    }

    public var isEnabled: Bool {
        switch self {
        case .standard(let rule): rule.isEnabled
        case .custom(let rule): rule.isEnabled
        }
    }

    public var isCustom: Bool {
        if case .custom = self { return true }
        return false
    }

    /// Parses a `<Rule>` element, falling back to `.custom` when the model can't represent it exactly.
    init(node: XMLElementNode) {
        if let standard = StandardLifecycleRule(node: node),
           LifecycleCanonical.form(of: standard.node) == LifecycleCanonical.form(of: node) {
            self = .standard(standard)
        } else {
            self = .custom(CustomLifecycleRule(node: node))
        }
    }

    var xmlString: String {
        switch self {
        case .standard(let rule): rule.node.xmlString
        case .custom(let rule): rule.rawXML
        }
    }
}

/// A rule kept as raw XML (`<Rule>…</Rule>`).
public struct CustomLifecycleRule: Sendable, Equatable {
    public let rawXML: String
    public let id: String?
    public let isEnabled: Bool

    /// Wraps an XML `<Rule>` element. Throws if it isn't well-formed XML.
    public init(rawXML: String) throws {
        self.init(node: try XMLElementNode.parse(Data(rawXML.utf8)))
    }

    init(node: XMLElementNode) {
        rawXML = node.xmlString
        id = node.child("ID")?.text
        isEnabled = node.string("Status") == "Enabled"
    }
}

/// Which objects a rule applies to.
public enum LifecycleFilter: Sendable, Equatable {
    /// `<Filter/>` — every object.
    case all
    /// Deprecated top-level `<Prefix>` (no `<Filter>` element).
    case legacyPrefix(String)
    case prefix(String)
    case tag(S3Tag)
    case objectSizeGreaterThan(Int64)
    case objectSizeLessThan(Int64)
    case and(LifecycleFilterAnd)
}

public struct LifecycleFilterAnd: Sendable, Equatable {
    public var prefix: String?
    public var tags: [S3Tag]
    public var objectSizeGreaterThan: Int64?
    public var objectSizeLessThan: Int64?

    public init(prefix: String? = nil, tags: [S3Tag] = [], objectSizeGreaterThan: Int64? = nil, objectSizeLessThan: Int64? = nil) {
        self.prefix = prefix
        self.tags = tags
        self.objectSizeGreaterThan = objectSizeGreaterThan
        self.objectSizeLessThan = objectSizeLessThan
    }
}

public struct LifecycleExpiration: Sendable, Equatable {
    public var days: Int?
    public var date: Date?
    public var expiredObjectDeleteMarker: Bool?

    public init(days: Int? = nil, date: Date? = nil, expiredObjectDeleteMarker: Bool? = nil) {
        self.days = days
        self.date = date
        self.expiredObjectDeleteMarker = expiredObjectDeleteMarker
    }
}

public struct LifecycleTransition: Sendable, Equatable {
    public var days: Int?
    public var date: Date?
    /// Free text so non-AWS tier names (e.g. MinIO remote tiers) work.
    public var storageClass: String

    public init(days: Int? = nil, date: Date? = nil, storageClass: String) {
        self.days = days
        self.date = date
        self.storageClass = storageClass
    }
}

public struct NoncurrentVersionExpiration: Sendable, Equatable {
    public var noncurrentDays: Int?
    public var newerNoncurrentVersions: Int?

    public init(noncurrentDays: Int? = nil, newerNoncurrentVersions: Int? = nil) {
        self.noncurrentDays = noncurrentDays
        self.newerNoncurrentVersions = newerNoncurrentVersions
    }
}

public struct NoncurrentVersionTransition: Sendable, Equatable {
    public var noncurrentDays: Int?
    public var newerNoncurrentVersions: Int?
    public var storageClass: String

    public init(noncurrentDays: Int? = nil, newerNoncurrentVersions: Int? = nil, storageClass: String) {
        self.noncurrentDays = noncurrentDays
        self.newerNoncurrentVersions = newerNoncurrentVersions
        self.storageClass = storageClass
    }
}

/// A lifecycle rule made only of elements Bucketeer models.
public struct StandardLifecycleRule: Sendable, Equatable {
    public var id: String?
    public var isEnabled: Bool
    public var filter: LifecycleFilter
    public var expiration: LifecycleExpiration?
    public var transitions: [LifecycleTransition]
    public var noncurrentVersionExpiration: NoncurrentVersionExpiration?
    public var noncurrentVersionTransitions: [NoncurrentVersionTransition]
    public var abortIncompleteMultipartUploadDays: Int?

    public init(id: String? = nil, isEnabled: Bool = true, filter: LifecycleFilter = .all,
                expiration: LifecycleExpiration? = nil, transitions: [LifecycleTransition] = [],
                noncurrentVersionExpiration: NoncurrentVersionExpiration? = nil,
                noncurrentVersionTransitions: [NoncurrentVersionTransition] = [],
                abortIncompleteMultipartUploadDays: Int? = nil) {
        self.id = id
        self.isEnabled = isEnabled
        self.filter = filter
        self.expiration = expiration
        self.transitions = transitions
        self.noncurrentVersionExpiration = noncurrentVersionExpiration
        self.noncurrentVersionTransitions = noncurrentVersionTransitions
        self.abortIncompleteMultipartUploadDays = abortIncompleteMultipartUploadDays
    }

    // MARK: Parsing (tolerant; exactness is checked by comparing canonical forms)

    init?(node: XMLElementNode) {
        guard let status = node.string("Status"), status == "Enabled" || status == "Disabled" else { return nil }
        id = node.child("ID")?.text
        isEnabled = status == "Enabled"

        if let filterNode = node.child("Filter") {
            guard let filter = Self.parseFilter(filterNode) else { return nil }
            self.filter = filter
        } else if let prefix = node.child("Prefix") {
            filter = .legacyPrefix(prefix.text)
        } else {
            return nil
        }

        expiration = node.child("Expiration").map { exp in
            LifecycleExpiration(days: Self.int(exp, "Days"), date: Self.date(exp, "Date"),
                                expiredObjectDeleteMarker: exp.string("ExpiredObjectDeleteMarker").map { $0 == "true" })
        }
        transitions = node.children("Transition").map { tr in
            LifecycleTransition(days: Self.int(tr, "Days"), date: Self.date(tr, "Date"), storageClass: tr.string("StorageClass") ?? "")
        }
        noncurrentVersionExpiration = node.child("NoncurrentVersionExpiration").map { exp in
            NoncurrentVersionExpiration(noncurrentDays: Self.int(exp, "NoncurrentDays"),
                                        newerNoncurrentVersions: Self.int(exp, "NewerNoncurrentVersions"))
        }
        noncurrentVersionTransitions = node.children("NoncurrentVersionTransition").map { tr in
            NoncurrentVersionTransition(noncurrentDays: Self.int(tr, "NoncurrentDays"),
                                        newerNoncurrentVersions: Self.int(tr, "NewerNoncurrentVersions"),
                                        storageClass: tr.string("StorageClass") ?? "")
        }
        abortIncompleteMultipartUploadDays = node.child("AbortIncompleteMultipartUpload").flatMap { Self.int($0, "DaysAfterInitiation") }
    }

    private static func parseFilter(_ node: XMLElementNode) -> LifecycleFilter? {
        guard let first = node.children.first else { return .all }
        guard node.children.count == 1 else { return nil }
        switch first.name {
        case "Prefix": return .prefix(first.text)
        case "Tag": return parseTag(first).map(LifecycleFilter.tag)
        case "ObjectSizeGreaterThan": return Int64(first.text).map(LifecycleFilter.objectSizeGreaterThan)
        case "ObjectSizeLessThan": return Int64(first.text).map(LifecycleFilter.objectSizeLessThan)
        case "And":
            return .and(LifecycleFilterAnd(
                prefix: first.child("Prefix")?.text,
                tags: first.children("Tag").compactMap(parseTag),
                objectSizeGreaterThan: first.string("ObjectSizeGreaterThan").flatMap { Int64($0) },
                objectSizeLessThan: first.string("ObjectSizeLessThan").flatMap { Int64($0) }))
        default: return nil
        }
    }

    private static func parseTag(_ node: XMLElementNode) -> S3Tag? {
        guard let key = node.child("Key")?.text else { return nil }
        return S3Tag(key: key, value: node.child("Value")?.text ?? "")
    }

    private static func int(_ node: XMLElementNode, _ name: String) -> Int? {
        node.child(name).flatMap { Int($0.text) }
    }

    private static func date(_ node: XMLElementNode, _ name: String) -> Date? {
        S3DateParser.parse(node.string(name))
    }

    // MARK: Serialisation

    var node: XMLElementNode {
        typealias N = XMLElementNode
        var children: [N] = []
        if let id { children.append(.make("ID", text: id)) }
        switch filter {
        case .legacyPrefix(let prefix): children.append(.make("Prefix", text: prefix))
        default: children.append(.make("Filter", children: Self.filterChildren(filter)))
        }
        children.append(.make("Status", text: isEnabled ? "Enabled" : "Disabled"))
        if let expiration {
            var parts: [N] = []
            if let days = expiration.days { parts.append(.make("Days", text: String(days))) }
            if let date = expiration.date { parts.append(.make("Date", text: LifecycleCanonical.format(date))) }
            if let marker = expiration.expiredObjectDeleteMarker { parts.append(.make("ExpiredObjectDeleteMarker", text: marker ? "true" : "false")) }
            children.append(.make("Expiration", children: parts))
        }
        for transition in transitions {
            var parts: [N] = []
            if let days = transition.days { parts.append(.make("Days", text: String(days))) }
            if let date = transition.date { parts.append(.make("Date", text: LifecycleCanonical.format(date))) }
            parts.append(.make("StorageClass", text: transition.storageClass))
            children.append(.make("Transition", children: parts))
        }
        for transition in noncurrentVersionTransitions {
            var parts: [N] = []
            if let days = transition.noncurrentDays { parts.append(.make("NoncurrentDays", text: String(days))) }
            if let newer = transition.newerNoncurrentVersions { parts.append(.make("NewerNoncurrentVersions", text: String(newer))) }
            parts.append(.make("StorageClass", text: transition.storageClass))
            children.append(.make("NoncurrentVersionTransition", children: parts))
        }
        if let exp = noncurrentVersionExpiration {
            var parts: [N] = []
            if let days = exp.noncurrentDays { parts.append(.make("NoncurrentDays", text: String(days))) }
            if let newer = exp.newerNoncurrentVersions { parts.append(.make("NewerNoncurrentVersions", text: String(newer))) }
            children.append(.make("NoncurrentVersionExpiration", children: parts))
        }
        if let days = abortIncompleteMultipartUploadDays {
            children.append(.make("AbortIncompleteMultipartUpload", children: [.make("DaysAfterInitiation", text: String(days))]))
        }
        return .make("Rule", children: children)
    }

    private static func filterChildren(_ filter: LifecycleFilter) -> [XMLElementNode] {
        typealias N = XMLElementNode
        func tag(_ tag: S3Tag) -> N { .make("Tag", children: [.make("Key", text: tag.key), .make("Value", text: tag.value)]) }
        switch filter {
        case .all, .legacyPrefix: return []
        case .prefix(let prefix): return [.make("Prefix", text: prefix)]
        case .tag(let value): return [tag(value)]
        case .objectSizeGreaterThan(let size): return [.make("ObjectSizeGreaterThan", text: String(size))]
        case .objectSizeLessThan(let size): return [.make("ObjectSizeLessThan", text: String(size))]
        case .and(let and):
            var parts: [N] = []
            if let prefix = and.prefix { parts.append(.make("Prefix", text: prefix)) }
            parts += and.tags.map(tag)
            if let size = and.objectSizeGreaterThan { parts.append(.make("ObjectSizeGreaterThan", text: String(size))) }
            if let size = and.objectSizeLessThan { parts.append(.make("ObjectSizeLessThan", text: String(size))) }
            return [.make("And", children: parts)]
        }
    }
}

/// Order-insensitive canonical form of an element tree, used to verify that a parsed rule
/// re-serialises to exactly the same content.
enum LifecycleCanonical {
    static func form(of node: XMLElementNode) -> String {
        if node.children.isEmpty {
            var text = node.text
            if text.allSatisfy(\.isWhitespace) { text = "" }
            if node.name == "Date", let date = S3DateParser.parse(text.trimmingCharacters(in: .whitespaces)) {
                text = format(date)
            }
            return "\(node.name)=\(text.debugDescription)"
        }
        return "\(node.name){" + node.children.map(form(of:)).sorted().joined(separator: ",") + "}"
    }

    static func format(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }
}
