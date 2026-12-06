import Foundation

/// How bucket names are placed in request URLs.
public enum AddressingStyle: String, Sendable, Codable, CaseIterable {
    /// Virtual-hosted for AWS when the bucket name allows it, path-style otherwise.
    case automatic
    /// `https://endpoint/bucket/key`
    case path
    /// `https://bucket.endpoint/key`
    case virtualHosted
}

/// Where an account's S3 API lives and how to address it.
public struct S3Endpoint: Sendable, Equatable {
    public var baseURL: URL
    public var region: String
    public var addressingStyle: AddressingStyle

    public init(baseURL: URL, region: String, addressingStyle: AddressingStyle = .automatic) {
        self.baseURL = baseURL
        self.region = region
        self.addressingStyle = addressingStyle
    }

    /// The AWS S3 endpoint for a region.
    public static func aws(region: String) -> S3Endpoint {
        let host = region == "us-east-1" ? "s3.amazonaws.com" : "s3.\(region).amazonaws.com"
        return S3Endpoint(baseURL: URL(string: "https://\(host)")!, region: region, addressingStyle: .automatic)
    }

    public var isTLS: Bool { baseURL.scheme?.lowercased() == "https" }

    public var isAWS: Bool {
        guard let host = baseURL.host?.lowercased() else { return false }
        return host.hasSuffix(".amazonaws.com") || host.hasSuffix(".amazonaws.com.cn")
    }

    /// The style actually used for a given bucket.
    public func resolvedStyle(for bucket: String) -> AddressingStyle {
        switch addressingStyle {
        case .path, .virtualHosted:
            return addressingStyle
        case .automatic:
            guard isAWS, Self.isDNSCompatible(bucket) else { return .path }
            // A wildcard TLS certificate does not cover dotted bucket names.
            if isTLS && bucket.contains(".") { return .path }
            return .virtualHosted
        }
    }

    /// Bucket names that can be used as a DNS label prefix.
    public static func isDNSCompatible(_ bucket: String) -> Bool {
        guard (3...63).contains(bucket.count) else { return false }
        let allowed = Set("abcdefghijklmnopqrstuvwxyz0123456789.-")
        guard bucket.allSatisfy({ allowed.contains($0) }) else { return false }
        guard let first = bucket.first, let last = bucket.last,
              first.isLetter || first.isNumber, last.isLetter || last.isNumber else { return false }
        return !bucket.contains("..")
    }

    /// Builds the request URL. `key` is the raw object key (not encoded).
    public func url(bucket: String?, key: String? = nil, query: [URLQueryItem] = []) -> URL {
        var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)!
        let basePath = components.percentEncodedPath.hasSuffix("/")
            ? String(components.percentEncodedPath.dropLast())
            : components.percentEncodedPath
        var path = basePath

        if let bucket {
            switch resolvedStyle(for: bucket) {
            case .virtualHosted:
                components.host = "\(bucket).\(components.host ?? "")"
            case .path, .automatic:
                path += "/" + S3Encoding.encodePathComponent(bucket)
            }
        }
        if let key {
            path += "/" + S3Encoding.encodeKey(key)
        }
        components.percentEncodedPath = path.isEmpty ? "/" : path
        components.percentEncodedQuery = S3Encoding.canonicalQuery(query).nilIfEmpty
        return components.url!
    }
}

/// RFC 3986 encoding as required by SigV4 for S3.
public enum S3Encoding {
    static let unreserved = CharacterSet(charactersIn:
        "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

    /// Encodes everything except unreserved characters.
    public static func encodePathComponent(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: unreserved) ?? value
    }

    /// Encodes an object key, keeping `/` separators.
    public static func encodeKey(_ key: String) -> String {
        key.split(separator: "/", omittingEmptySubsequences: false)
            .map { encodePathComponent(String($0)) }
            .joined(separator: "/")
    }

    /// Query string sorted by name then value, with RFC 3986 encoding.
    /// Items without a value are encoded as `name=` (required by SigV4).
    public static func canonicalQuery(_ items: [URLQueryItem]) -> String {
        let pairs: [(name: String, value: String)] = items.map { item in
            (encodePathComponent(item.name), encodePathComponent(item.value ?? ""))
        }
        let sorted = pairs.sorted { lhs, rhs in
            lhs.name == rhs.name ? lhs.value < rhs.value : lhs.name < rhs.name
        }
        return sorted.map { "\($0.name)=\($0.value)" }.joined(separator: "&")
    }
}

extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
