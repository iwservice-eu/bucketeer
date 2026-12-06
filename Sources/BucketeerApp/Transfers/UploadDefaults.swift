import Foundation

/// Upload defaults per account (Settings ▸ Accounts ▸ Uploads) and per bucket (Bucket Settings ▸ General).
/// Stored locally on this Mac (spec 6.7, decision 3).
enum UploadDefaults {
    private static func key(accountID: UUID, bucket: String?) -> String {
        bucket.map { "uploadDefaults.\(accountID.uuidString).\($0)" } ?? "uploadDefaults.\(accountID.uuidString)"
    }

    static func get(accountID: UUID, bucket: String? = nil) -> UploadOptions? {
        guard let data = UserDefaults.standard.data(forKey: key(accountID: accountID, bucket: bucket)) else { return nil }
        return try? JSONDecoder().decode(UploadOptions.self, from: data)
    }

    static func set(_ options: UploadOptions?, accountID: UUID, bucket: String? = nil) {
        let key = key(accountID: accountID, bucket: bucket)
        if let options, let data = try? JSONEncoder().encode(options) {
            UserDefaults.standard.set(data, forKey: key)
        } else {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    /// Bucket default, else account default, else nil (= server/bucket default, no headers).
    static func effective(accountID: UUID, bucket: String) -> UploadOptions? {
        get(accountID: accountID, bucket: bucket) ?? get(accountID: accountID)
    }

    /// KMS keys recently used with an account (suggested in the KMS Key combo box).
    static func recentKMSKeys(accountID: UUID) -> [String] {
        UserDefaults.standard.stringArray(forKey: "recentKMSKeys.\(accountID.uuidString)") ?? []
    }

    static func noteKMSKey(_ key: String, accountID: UUID) {
        guard !key.isEmpty else { return }
        var keys = recentKMSKeys(accountID: accountID).filter { $0 != key }
        keys.insert(key, at: 0)
        UserDefaults.standard.set(Array(keys.prefix(8)), forKey: "recentKMSKeys.\(accountID.uuidString)")
    }
}
