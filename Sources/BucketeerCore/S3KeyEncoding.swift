import Foundation

/// `encoding-type=url` handling for listing responses.
///
/// Listings always request URL-encoded keys (so keys with characters XML 1.0 can't carry survive) and decode
/// them like the AWS SDKs do (`+` → space, then percent-decoding).
///
/// Keys are decoded only when the response declares `<EncodingType>url</EncodingType>`: a server that ignores the
/// request returns raw keys, which may legitimately contain `%` or `+`.
public enum S3KeyEncoding {
    static let requestItem = URLQueryItem(name: "encoding-type", value: "url")

    /// Decodes one URL-encoded key.
    public static func decode(_ value: String) -> String {
        value.replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? value
    }

    /// The decoder to apply to keys and prefixes of one listing page.
    static func decoder(for root: XMLElementNode) -> @Sendable (String) -> String {
        let shouldDecode = root.string("EncodingType")?.lowercased() == "url"
        return { (value: String) -> String in shouldDecode ? S3KeyEncoding.decode(value) : value }
    }
}
