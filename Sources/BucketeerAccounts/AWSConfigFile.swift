import BucketeerCore
import Foundation

/// A named profile merged from `~/.aws/config` and `~/.aws/credentials`.
public struct AWSProfile: Sendable, Equatable {
    public var name: String
    /// Lowercased keys. Nested settings are flattened as `section.key` (e.g. `s3.addressing_style`).
    public var values: [String: String]

    public subscript(_ key: String) -> String? {
        values[key].flatMap { $0.isEmpty ? nil : $0 }
    }

    public var region: String? { self["region"] }
    public var endpointURL: URL? { self["endpoint_url"].flatMap(URL.init(string:)) }
    public var addressingStyle: AddressingStyle? {
        switch self["s3.addressing_style"] {
        case "path": .path
        case "virtual": .virtualHosted
        case "auto": .automatic
        default: nil
        }
    }
}

/// An `[sso-session name]` section.
public struct AWSSSOSession: Sendable, Equatable {
    public var name: String
    public var startURL: String?
    public var region: String?
}

/// Parsed contents of the shared AWS config and credentials files.
public struct AWSConfigFile: Sendable, Equatable {
    public var profiles: [String: AWSProfile]
    public var ssoSessions: [String: AWSSSOSession]

    public init(profiles: [String: AWSProfile] = [:], ssoSessions: [String: AWSSSOSession] = [:]) {
        self.profiles = profiles
        self.ssoSessions = ssoSessions
    }

    /// Profile names sorted with `default` first.
    public var profileNames: [String] {
        profiles.keys.sorted { lhs, rhs in
            if lhs == "default" { return rhs != "default" }
            if rhs == "default" { return false }
            return lhs.localizedStandardCompare(rhs) == .orderedAscending
        }
    }

    /// Loads both files from a directory (normally `~/.aws`). Missing files are treated as empty.
    public static func load(directory: URL) throws -> AWSConfigFile {
        func read(_ name: String) throws -> String? {
            let url = directory.appending(path: name)
            guard FileManager.default.fileExists(atPath: url.path) else { return nil }
            return try String(contentsOf: url, encoding: .utf8)
        }
        return parse(config: try read("config") ?? "", credentials: try read("credentials") ?? "")
    }

    /// Merges the two files. Values from the credentials file win, as in the AWS CLI.
    public static func parse(config: String, credentials: String) -> AWSConfigFile {
        var result = AWSConfigFile()

        for (section, values) in INI.parse(config) {
            if section == "default" {
                result.mergeProfile("default", values)
            } else if section.hasPrefix("profile ") {
                result.mergeProfile(String(section.dropFirst("profile ".count)).trimmingCharacters(in: .whitespaces), values)
            } else if section.hasPrefix("sso-session ") {
                let name = String(section.dropFirst("sso-session ".count)).trimmingCharacters(in: .whitespaces)
                result.ssoSessions[name] = AWSSSOSession(name: name, startURL: values["sso_start_url"],
                                                         region: values["sso_region"])
            }
            // Other sections (e.g. `services`) are not used by Bucketeer.
        }
        for (section, values) in INI.parse(credentials) {
            result.mergeProfile(section, values)
        }
        return result
    }

    private mutating func mergeProfile(_ name: String, _ values: [String: String]) {
        var profile = profiles[name] ?? AWSProfile(name: name, values: [:])
        profile.values.merge(values) { $1 }
        profiles[name] = profile
    }
}

/// Minimal INI reader matching the AWS CLI's dialect (comments, nested sub-sections).
enum INI {
    static func parse(_ text: String) -> [(String, [String: String])] {
        var sections: [(String, [String: String])] = []
        var current: String?
        var values: [String: String] = [:]
        var nestedParent: String?

        func flush() {
            if let current { sections.append((current, values)) }
            values = [:]
            nestedParent = nil
        }

        for rawLine in text.components(separatedBy: .newlines) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") || trimmed.hasPrefix(";") { continue }

            if trimmed.hasPrefix("[") && trimmed.hasSuffix("]") {
                flush()
                current = String(trimmed.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
                continue
            }
            guard current != nil, let equals = trimmed.firstIndex(of: "=") else { continue }
            let key = trimmed[..<equals].trimmingCharacters(in: .whitespaces).lowercased()
            let value = stripInlineComment(trimmed[trimmed.index(after: equals)...].trimmingCharacters(in: .whitespaces))
            let indented = rawLine.first == " " || rawLine.first == "\t"

            if indented, let parent = nestedParent {
                values["\(parent).\(key)"] = value
            } else if value.isEmpty {
                nestedParent = key          // `s3 =` followed by indented keys
                values[key] = ""
            } else {
                nestedParent = nil
                values[key] = value
            }
        }
        flush()
        return sections
    }

    /// `value  # comment` → `value` (a `#` needs whitespace before it to start a comment).
    private static func stripInlineComment(_ value: String) -> String {
        for marker in [" #", "\t#", " ;", "\t;"] {
            if let range = value.range(of: marker) {
                return value[..<range.lowerBound].trimmingCharacters(in: .whitespaces)
            }
        }
        return value
    }
}
