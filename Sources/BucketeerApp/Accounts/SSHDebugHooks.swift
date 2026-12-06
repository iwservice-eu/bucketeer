#if DEBUG
import BucketeerAccounts
import BucketeerSSH
import Foundation

/// Debug-build hooks for automated end-to-end runs of the SSH tunnel UI (no effect in release builds).
/// - `BUCKETEER_DEBUG_ADD_ACCOUNT_JSON`: prefilled Add Account form, e.g.
///   `{"name":"Silo via SSH","endpoint":"http://silo:9000","accessKey":"…","secret":"…","test":true,"add":true,
///     "hops":[{"host":"127.0.0.1","port":12222,"user":"tunnel","password":"…"},{"host":"ssh-inner","user":"tunnel","keyPath":"…"}]}`
///   `"tickTunnelAfter": <seconds>` starts with the tunnel off and ticks `Connect through SSH tunnel` after the
///   delay (exercises scroll-to and focus of `SSH Host`); `"moreOptions": true` expands `More Options`.
/// - `BUCKETEER_DEBUG_AUTOTRUST_AFTER=<seconds>`: answers the first-connection host-key sheet with
///   “Trust and Connect” after the delay (so it can be captured first).
/// - `BUCKETEER_DEBUG_ACCOUNT_TAB=ssh|connection|uploads`: tab of Settings ▸ Accounts.
enum SSHDebugHooks {
    struct AddAccount: Decodable {
        struct Hop: Decodable {
            var host: String
            var port: Int?
            var user: String
            var password: String?
            var keyPath: String?
        }
        var name: String
        var endpoint: String
        var accessKey: String
        var secret: String
        var hops: [Hop]
        var test = false
        var add = false
        var tickTunnelAfter: Double?
        var moreOptions = false

        enum CodingKeys: String, CodingKey { case name, endpoint, accessKey, secret, hops, test, add, tickTunnelAfter, moreOptions }

        init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            name = try c.decode(String.self, forKey: .name)
            endpoint = try c.decode(String.self, forKey: .endpoint)
            accessKey = try c.decode(String.self, forKey: .accessKey)
            secret = try c.decode(String.self, forKey: .secret)
            hops = try c.decode([Hop].self, forKey: .hops)
            test = try c.decodeIfPresent(Bool.self, forKey: .test) ?? false
            add = try c.decodeIfPresent(Bool.self, forKey: .add) ?? false
            tickTunnelAfter = try c.decodeIfPresent(Double.self, forKey: .tickTunnelAfter)
            moreOptions = try c.decodeIfPresent(Bool.self, forKey: .moreOptions) ?? false
        }

        func apply(to draft: inout AccountDraft) {
            draft.name = name
            draft.endpoint = endpoint
            draft.accessKeyID = accessKey
            draft.secret = secret
            draft.allowHTTP = true
            draft.ssh.enabled = tickTunnelAfter == nil
            draft.ssh.hops = hops.map { hop in
                var value = SSHHopDraft()
                value.host = hop.host
                value.port = String(hop.port ?? 22)
                value.username = hop.user
                if let password = hop.password {
                    value.method = .password
                    value.password = password
                } else if let keyPath = hop.keyPath {
                    value.method = .privateKey
                    value.keyPath = keyPath
                }
                return value
            }
        }
    }

    static var environment: [String: String] { ProcessInfo.processInfo.environment }

    static var addAccount: AddAccount? {
        guard let json = environment["BUCKETEER_DEBUG_ADD_ACCOUNT_JSON"] else { return nil }
        return try? JSONDecoder().decode(AddAccount.self, from: Data(json.utf8))
    }

    static var autoTrustDelay: Double? { environment["BUCKETEER_DEBUG_AUTOTRUST_AFTER"].flatMap(Double.init) }

    static var accountTab: String? { environment["BUCKETEER_DEBUG_ACCOUNT_TAB"] }
}
#endif
