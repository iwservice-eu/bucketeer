import AppKit
import BucketeerCore
import Foundation

/// One rule in the editable list (stable identity for the table).
struct EditableRule: Identifiable, Equatable {
    let id: UUID
    var rule: LifecycleRule
    /// Rule the server complained about at save time.
    var hasServerWarning = false

    init(id: UUID = UUID(), rule: LifecycleRule) {
        self.id = id
        self.rule = rule
    }

    static func == (lhs: EditableRule, rhs: EditableRule) -> Bool { lhs.id == rhs.id && lhs.rule == rhs.rule }
}

/// The rule editor's form state (spec 8.2), converted to/from `StandardLifecycleRule`.
struct RuleDraft: Equatable {
    enum Scope: Hashable { case all, matching }
    enum SizeMode: Hashable { case any, larger, smaller, between }
    enum ExpireMode: Hashable { case days, date }

    struct Transition: Identifiable, Equatable {
        var id = UUID()
        var storageClass = ""
        var days = 30
    }

    var name = ""
    var enabled = true
    var scope: Scope = .all
    var prefix = ""
    var tags: [S3Tag] = []
    var sizeMode: SizeMode = .any
    var sizeMin: Int64 = 0
    var sizeMax: Int64 = 0

    var transitionsEnabled = false
    var transitions: [Transition] = [Transition()]
    var expireEnabled = false
    var expireMode: ExpireMode = .days
    var expireDays = 365
    var expireDate = Calendar.current.startOfDay(for: Date().addingTimeInterval(86_400 * 30))

    var noncurrentTransitionEnabled = false
    var noncurrentTransition = Transition()
    var noncurrentExpireEnabled = false
    var noncurrentDays = 30
    var keepNewerEnabled = false
    var keepNewer = 3
    var removeExpiredMarkers = false

    var abortEnabled = false
    var abortDays = 7

    init() {}

    init(rule: StandardLifecycleRule) {
        name = rule.id ?? ""
        enabled = rule.isEnabled
        switch rule.filter {
        case .all: scope = .all
        case .legacyPrefix(let p), .prefix(let p):
            scope = p.isEmpty ? .all : .matching
            prefix = p
        case .tag(let tag): scope = .matching; tags = [tag]
        case .objectSizeGreaterThan(let v): scope = .matching; sizeMode = .larger; sizeMin = v
        case .objectSizeLessThan(let v): scope = .matching; sizeMode = .smaller; sizeMax = v
        case .and(let and):
            scope = .matching
            prefix = and.prefix ?? ""
            tags = and.tags
            switch (and.objectSizeGreaterThan, and.objectSizeLessThan) {
            case let (min?, max?): sizeMode = .between; sizeMin = min; sizeMax = max
            case let (min?, nil): sizeMode = .larger; sizeMin = min
            case let (nil, max?): sizeMode = .smaller; sizeMax = max
            default: break
            }
        }
        if !rule.transitions.isEmpty {
            transitionsEnabled = true
            transitions = rule.transitions.map { Transition(storageClass: $0.storageClass, days: $0.days ?? 30) }
        }
        if let expiration = rule.expiration {
            if let days = expiration.days { expireEnabled = true; expireDays = days }
            if let date = expiration.date { expireEnabled = true; expireMode = .date; expireDate = date }
            removeExpiredMarkers = expiration.expiredObjectDeleteMarker == true
        }
        if let transition = rule.noncurrentVersionTransitions.first {
            noncurrentTransitionEnabled = true
            noncurrentTransition = Transition(storageClass: transition.storageClass, days: transition.noncurrentDays ?? 30)
        }
        if let expiration = rule.noncurrentVersionExpiration {
            noncurrentExpireEnabled = true
            noncurrentDays = expiration.noncurrentDays ?? 30
            if let newer = expiration.newerNoncurrentVersions { keepNewerEnabled = true; keepNewer = newer }
        }
        if let abort = rule.abortIncompleteMultipartUploadDays { abortEnabled = true; abortDays = abort }
    }

    var filter: LifecycleFilter {
        guard scope == .matching else { return .all }
        let trimmedPrefix = prefix
        let validTags = tags.filter { !$0.key.isEmpty }
        let min: Int64? = (sizeMode == .larger || sizeMode == .between) ? sizeMin : nil
        let max: Int64? = (sizeMode == .smaller || sizeMode == .between) ? sizeMax : nil
        let parts = (trimmedPrefix.isEmpty ? 0 : 1) + validTags.count + (min == nil ? 0 : 1) + (max == nil ? 0 : 1)
        if parts == 0 { return .all }
        if parts == 1 {
            if !trimmedPrefix.isEmpty { return .prefix(trimmedPrefix) }
            if let tag = validTags.first { return .tag(tag) }
            if let min { return .objectSizeGreaterThan(min) }
            if let max { return .objectSizeLessThan(max) }
        }
        return .and(LifecycleFilterAnd(prefix: trimmedPrefix.isEmpty ? nil : trimmedPrefix, tags: validTags,
                                       objectSizeGreaterThan: min, objectSizeLessThan: max))
    }

    var rule: StandardLifecycleRule {
        var expiration: LifecycleExpiration?
        if expireEnabled {
            expiration = expireMode == .days ? LifecycleExpiration(days: expireDays) : LifecycleExpiration(date: expireDate)
        } else if removeExpiredMarkers {
            expiration = LifecycleExpiration(expiredObjectDeleteMarker: true)
        }
        return StandardLifecycleRule(
            id: name.isEmpty ? nil : name,
            isEnabled: enabled,
            filter: filter,
            expiration: expiration,
            transitions: transitionsEnabled ? transitions.map { LifecycleTransition(days: $0.days, storageClass: $0.storageClass) } : [],
            noncurrentVersionExpiration: noncurrentExpireEnabled
                ? NoncurrentVersionExpiration(noncurrentDays: noncurrentDays, newerNoncurrentVersions: keepNewerEnabled ? keepNewer : nil)
                : nil,
            noncurrentVersionTransitions: noncurrentTransitionEnabled
                ? [NoncurrentVersionTransition(noncurrentDays: noncurrentTransition.days, storageClass: noncurrentTransition.storageClass)]
                : [],
            abortIncompleteMultipartUploadDays: abortEnabled ? abortDays : nil)
    }

    var hasAction: Bool {
        transitionsEnabled || expireEnabled || noncurrentTransitionEnabled || noncurrentExpireEnabled || removeExpiredMarkers || abortEnabled
    }

    /// Schema-level validation only (spec 8.2) — the server judges everything else.
    func problems(otherNames: [String]) -> [String] {
        var problems: [String] = []
        if name.trimmingCharacters(in: .whitespaces).isEmpty { problems.append(String(localized: "Enter a name for the rule.")) }
        if otherNames.contains(name) { problems.append(String(localized: "Another rule already uses this name.")) }
        if !hasAction { problems.append(String(localized: "Choose at least one action.")) }
        if transitionsEnabled && transitions.contains(where: { $0.storageClass.trimmingCharacters(in: .whitespaces).isEmpty }) {
            problems.append(String(localized: "Enter a storage class for each transition."))
        }
        if noncurrentTransitionEnabled && noncurrentTransition.storageClass.trimmingCharacters(in: .whitespaces).isEmpty {
            problems.append(String(localized: "Enter a storage class for noncurrent versions."))
        }
        let days = (transitionsEnabled ? transitions.map(\.days) : []) + (expireEnabled && expireMode == .days ? [expireDays] : [])
            + (noncurrentExpireEnabled ? [noncurrentDays] : []) + (abortEnabled ? [abortDays] : [])
            + (noncurrentTransitionEnabled ? [noncurrentTransition.days] : [])
        if days.contains(where: { $0 < 1 }) { problems.append(String(localized: "Days must be 1 or more.")) }
        if scope == .matching, sizeMode == .between, sizeMin >= sizeMax {
            problems.append(String(localized: "The minimum size must be smaller than the maximum."))
        }
        return problems
    }
}

/// Plain-language sentences for rules (spec 8.1, 8.2). Built from whole sentences per case, no fragments glued
/// across languages beyond list joining.
enum LifecycleSummary {
    static func scope(_ filter: LifecycleFilter) -> String {
        switch filter {
        case .all: return String(localized: "Whole bucket")
        case .legacyPrefix(let p), .prefix(let p): return p.isEmpty ? String(localized: "Whole bucket") : p
        case .tag(let tag): return "\(tag.key)=\(tag.value)"
        case .objectSizeGreaterThan(let v): return String(localized: "Objects > \(Format.size(v))")
        case .objectSizeLessThan(let v): return String(localized: "Objects < \(Format.size(v))")
        case .and(let and):
            var parts: [String] = []
            if let prefix = and.prefix { parts.append(prefix) }
            parts += and.tags.map { "\($0.key)=\($0.value)" }
            if let min = and.objectSizeGreaterThan { parts.append("> \(Format.size(min))") }
            if let max = and.objectSizeLessThan { parts.append("< \(Format.size(max))") }
            return parts.joined(separator: " ")
        }
    }

    /// Short form for the rule list: `app/ → GLACIER_IR after 30 days, delete after 365 days`.
    static func short(_ rule: LifecycleRule) -> String {
        guard case .standard(let rule) = rule else { return String(localized: "Custom rule — view the XML for details") }
        var actions: [String] = []
        for transition in rule.transitions {
            actions.append(transition.days.map { String(localized: "\(transition.storageClass) after \($0) days") }
                           ?? String(localized: "\(transition.storageClass) on \(transition.date?.formatted(date: .abbreviated, time: .omitted) ?? "")"))
        }
        if let expiration = rule.expiration {
            if let days = expiration.days { actions.append(String(localized: "delete after \(days) days")) }
            if let date = expiration.date { actions.append(String(localized: "delete on \(date.formatted(date: .abbreviated, time: .omitted))")) }
            if expiration.expiredObjectDeleteMarker == true { actions.append(String(localized: "remove expired delete markers")) }
        }
        for transition in rule.noncurrentVersionTransitions {
            actions.append(String(localized: "noncurrent versions to \(transition.storageClass) after \(transition.noncurrentDays ?? 0) days"))
        }
        if let expiration = rule.noncurrentVersionExpiration {
            actions.append(String(localized: "delete noncurrent versions after \(expiration.noncurrentDays ?? 0) days"))
        }
        if let abort = rule.abortIncompleteMultipartUploadDays {
            actions.append(String(localized: "abort incomplete uploads after \(abort) days"))
        }
        let scopeText = scope(rule.filter)
        let list = actions.joined(separator: ", ")
        if rule.filter == .all || scopeText == String(localized: "Whole bucket") { return "\(scopeText): \(list)" }
        return "\(scopeText) → \(list)"
    }

    /// Full sentence for the editor, with “permanently deleted” emphasised.
    static func sentence(_ draft: RuleDraft, versioned: Bool) -> AttributedString {
        let rule = draft.rule
        var subject: String
        switch rule.filter {
        case .all: subject = String(localized: "All objects in the bucket")
        default:
            var parts: [String] = []
            if !draft.prefix.isEmpty { parts.append(String(localized: "under \(draft.prefix)")) }
            let tags = draft.tags.filter { !$0.key.isEmpty }
            if !tags.isEmpty { parts.append(String(localized: "tagged \(tags.map { "\($0.key)=\($0.value)" }.joined(separator: ", "))")) }
            switch draft.sizeMode {
            case .larger: parts.append(String(localized: "larger than \(Format.size(draft.sizeMin))"))
            case .smaller: parts.append(String(localized: "smaller than \(Format.size(draft.sizeMax))"))
            case .between: parts.append(String(localized: "between \(Format.size(draft.sizeMin)) and \(Format.size(draft.sizeMax))"))
            case .any: break
            }
            subject = String(localized: "Objects") + " " + parts.joined(separator: " ")
        }
        var result = AttributedString(subject)
        var clauses: [AttributedString] = []
        if draft.transitionsEnabled {
            for transition in draft.transitions {
                clauses.append(AttributedString(String(localized: "move to \(transition.storageClass.isEmpty ? "…" : transition.storageClass) \(transition.days) days after creation")))
            }
        }
        if draft.expireEnabled {
            let when = draft.expireMode == .days ? String(localized: "after \(draft.expireDays) days")
                : String(localized: "on \(draft.expireDate.formatted(date: .long, time: .omitted))")
            if versioned {
                clauses.append(AttributedString(String(localized: "get a delete marker \(when)")))
            } else {
                var text = AttributedString(String(localized: "are "))
                var bold = AttributedString(String(localized: "permanently deleted"))
                bold.inlinePresentationIntent = .stronglyEmphasized
                text += bold
                text += AttributedString(" " + when)
                clauses.append(text)
            }
        }
        if draft.noncurrentTransitionEnabled {
            clauses.append(AttributedString(String(localized: "previous versions move to \(draft.noncurrentTransition.storageClass.isEmpty ? "…" : draft.noncurrentTransition.storageClass) \(draft.noncurrentTransition.days) days after they become noncurrent")))
        }
        if draft.noncurrentExpireEnabled {
            var text = AttributedString(String(localized: "previous versions are "))
            var bold = AttributedString(String(localized: "permanently deleted"))
            bold.inlinePresentationIntent = .stronglyEmphasized
            text += bold
            text += AttributedString(" " + String(localized: "after \(draft.noncurrentDays) days"))
            if draft.keepNewerEnabled { text += AttributedString(String(localized: ", keeping the newest \(draft.keepNewer)")) }
            clauses.append(text)
        }
        if draft.removeExpiredMarkers { clauses.append(AttributedString(String(localized: "expired delete markers are removed"))) }
        if draft.abortEnabled {
            clauses.append(AttributedString(String(localized: "incomplete multipart uploads are aborted after \(draft.abortDays) days")))
        }
        if clauses.isEmpty {
            result += AttributedString(String(localized: ": no actions yet."))
            return result
        }
        result += AttributedString(" ")
        for (index, clause) in clauses.enumerated() {
            if index > 0 { result += AttributedString(index == clauses.count - 1 ? String(localized: " and ") : ", ") }
            result += clause
        }
        result += AttributedString(".")
        return result
    }

    /// True when an enabled rule deletes data (for the save summary warning).
    static func deletesData(_ rule: LifecycleRule) -> Bool {
        guard rule.isEnabled else { return false }
        switch rule {
        case .custom(let custom): return custom.rawXML.contains("Expiration")
        case .standard(let rule):
            return (rule.expiration?.days != nil || rule.expiration?.date != nil) || rule.noncurrentVersionExpiration != nil
        }
    }

    static func xml(_ rule: LifecycleRule) -> String {
        prettyXML(LifecycleConfiguration(rules: [rule]).xmlData)
    }

    static func prettyXML(_ data: Data) -> String {
        if let document = try? XMLDocument(data: data, options: []) {
            return document.xmlString(options: [.nodePrettyPrint])
        }
        return String(decoding: data, as: UTF8.self)
    }
}

/// Bucket Settings ▸ Lifecycle: draft + explicit Save to Bucket… (spec 8.1).
@MainActor @Observable
final class LifecycleEditorModel {
    enum State: Equatable {
        case loading
        case loaded
        case unavailable(AppError)
        case failed(AppError)
    }

    let ref: BucketRef
    private(set) var state: State = .loading
    private(set) var original: [LifecycleRule] = []
    var rules: [EditableRule] = []
    var saveError: AppError?
    private(set) var isSaving = false
    var serverChanged = false
    /// Set by the unsaved-changes sheet: the Lifecycle tab starts “Save to Bucket…” when it sees it.
    var saveRequested = false
    /// Runs after a successful save that was started from the unsaved-changes sheet (closes the window or quits).
    @ObservationIgnored var afterSave: (@MainActor () -> Void)?

    init(ref: BucketRef) { self.ref = ref }

    var isDirty: Bool { rules.map(\.rule) != original }

    var changeSummary: (added: [LifecycleRule], changed: [LifecycleRule], removed: [LifecycleRule]) {
        let originalByID = Dictionary(original.map { ($0.id ?? UUID().uuidString, $0) }, uniquingKeysWith: { a, _ in a })
        let currentIDs = Set(rules.compactMap(\.rule.id))
        var added: [LifecycleRule] = [], changed: [LifecycleRule] = []
        for rule in rules.map(\.rule) {
            if let id = rule.id, let old = originalByID[id] {
                if old != rule { changed.append(rule) }
            } else {
                added.append(rule)
            }
        }
        let removed = original.filter { !currentIDs.contains($0.id ?? "") }
        return (added, changed, removed)
    }

    var unsavedDescription: String {
        let summary = changeSummary
        var parts: [String] = []
        if !summary.added.isEmpty { parts.append(summary.added.count == 1 ? String(localized: "1 rule added") : String(localized: "\(summary.added.count) rules added")) }
        if !summary.changed.isEmpty { parts.append(summary.changed.count == 1 ? String(localized: "1 rule edited") : String(localized: "\(summary.changed.count) rules edited")) }
        if !summary.removed.isEmpty { parts.append(summary.removed.count == 1 ? String(localized: "1 rule removed") : String(localized: "\(summary.removed.count) rules removed")) }
        if parts.isEmpty { parts.append(String(localized: "order changed")) }
        return String(localized: "Unsaved changes — \(parts.joined(separator: ", "))")
    }

    func load(force: Bool = false) async {
        guard let session = AppModel.shared.session(ref.accountID) else { return }
        if !force, await session.capabilities.isUnsupported(.lifecycle, bucket: ref.bucket),
           let known = session.unsupportedFeatures[ref.bucket]?[.lifecycle] {
            state = .unavailable(known)
            return
        }
        state = .loading
        do {
            let connection = try session.connection()
            let configuration = try await session.capabilities.run(.lifecycle, bucket: ref.bucket) {
                try await connection.client.getBucketLifecycle(bucket: self.ref.bucket)
            }
            original = configuration.rules
            rules = configuration.rules.map { EditableRule(rule: $0) }
            noteClasses(configuration.rules)
            state = .loaded
        } catch {
            let appError = session.appError(error)
            if appError.isNotImplemented {
                session.markUnsupported(.lifecycle, bucket: ref.bucket, error: appError)
                state = .unavailable(appError)
            } else {
                state = .failed(appError)
            }
        }
    }

    private func noteClasses(_ rules: [LifecycleRule]) {
        var classes: [String] = []
        for rule in rules {
            if case .standard(let rule) = rule {
                classes += rule.transitions.map(\.storageClass) + rule.noncurrentVersionTransitions.map(\.storageClass)
            }
        }
        AppModel.shared.session(ref.accountID)?.noteStorageClasses(classes)
    }

    func revert() {
        rules = original.map { EditableRule(rule: $0) }
        saveError = nil
    }

    /// Checks for concurrent changes; true when the server still has what we loaded.
    func serverUnchanged() async -> Bool {
        guard let session = AppModel.shared.session(ref.accountID), let connection = try? session.connection(),
              let current = try? await connection.client.getBucketLifecycle(bucket: ref.bucket) else { return true }
        return current.rules == original
    }

    func save() async -> Bool {
        guard let session = AppModel.shared.session(ref.accountID) else { return false }
        isSaving = true
        defer { isSaving = false }
        let configuration = LifecycleConfiguration(rules: rules.map(\.rule))
        do {
            let connection = try session.connection()
            try await connection.client.putBucketLifecycle(bucket: ref.bucket, configuration: configuration)
            original = configuration.rules
            for index in rules.indices { rules[index].hasServerWarning = false }
            noteClasses(configuration.rules)
            saveError = nil
            return true
        } catch {
            let appError = session.appError(error)
            saveError = appError
            // Mark the rule the server named, if any.
            for index in rules.indices {
                if let id = rules[index].rule.id, !id.isEmpty, appError.details.contains(id) { rules[index].hasServerWarning = true }
            }
            return false
        }
    }

    func setEnabled(_ enabled: Bool, for id: UUID) {
        guard let index = rules.firstIndex(where: { $0.id == id }) else { return }
        switch rules[index].rule {
        case .standard(var rule):
            rule.isEnabled = enabled
            rules[index].rule = .standard(rule)
        case .custom(let custom):
            let xml = custom.rawXML
                .replacingOccurrences(of: "<Status>\(enabled ? "Disabled" : "Enabled")</Status>",
                                      with: "<Status>\(enabled ? "Enabled" : "Disabled")</Status>")
            if let updated = try? CustomLifecycleRule(rawXML: xml) { rules[index].rule = .custom(updated) }
        }
    }

    func uniqueName(_ base: String) -> String {
        let names = Set(rules.compactMap(\.rule.id))
        guard names.contains(base) else { return base }
        var counter = 2
        while names.contains("\(base)-\(counter)") { counter += 1 }
        return "\(base)-\(counter)"
    }
}
