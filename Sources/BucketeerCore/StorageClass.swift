import Foundation

/// Display helpers for raw S3 storage class names. Unknown classes (e.g. MinIO tiers) are shown as-is.
public enum S3StorageClass {
    /// AWS storage classes in the order they are offered in pickers.
    public static let knownClasses = [
        "STANDARD", "INTELLIGENT_TIERING", "STANDARD_IA", "ONEZONE_IA", "GLACIER_IR",
        "GLACIER", "DEEP_ARCHIVE", "REDUCED_REDUNDANCY", "EXPRESS_ONEZONE", "OUTPOSTS", "SNOW",
    ]

    /// Classes that can be targets of lifecycle transitions on AWS.
    public static let transitionClasses = ["STANDARD_IA", "INTELLIGENT_TIERING", "ONEZONE_IA", "GLACIER_IR", "GLACIER", "DEEP_ARCHIVE"]

    public static func displayName(_ raw: String) -> String {
        switch raw.uppercased() {
        case "STANDARD": "Standard"
        case "STANDARD_IA": "Standard-IA"
        case "ONEZONE_IA": "One Zone-IA"
        case "INTELLIGENT_TIERING": "Intelligent-Tiering"
        case "GLACIER_IR": "Glacier Instant Retrieval"
        case "GLACIER": "Glacier Flexible Retrieval"
        case "DEEP_ARCHIVE": "Glacier Deep Archive"
        case "REDUCED_REDUNDANCY": "Reduced Redundancy"
        case "EXPRESS_ONEZONE": "Express One Zone"
        case "OUTPOSTS": "Outposts"
        case "SNOW": "Snow"
        default: raw
        }
    }

    /// True for classes whose objects must be restored before download (not Glacier Instant Retrieval).
    public static func isArchived(_ raw: String) -> Bool {
        ["GLACIER", "DEEP_ARCHIVE"].contains(raw.uppercased())
    }
}

extension S3Object {
    public var storageClassDisplayName: String { S3StorageClass.displayName(storageClass) }
    public var isArchived: Bool { S3StorageClass.isArchived(storageClass) }
}
