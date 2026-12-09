import AppKit

/// Opens System Settings → Privacy & Security → Local Network.
enum LocalNetworkSettings {
    static func open() {
        let urls = ["x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_LocalNetwork",
                    "x-apple.systempreferences:com.apple.preference.security?Privacy_LocalNetwork"]
        for string in urls {
            if let url = URL(string: string), NSWorkspace.shared.open(url) { return }
        }
    }
}

/// Hosts covered by macOS Local Network privacy (private/link-local addresses, `.local` names).
enum LocalNetworkHost {
    static func isLocal(_ hostLabel: String) -> Bool {
        var host = hostLabel.lowercased()
        if host.hasPrefix("[") { host = String(host.dropFirst().prefix { $0 != "]" }) }
        else if host.filter({ $0 == ":" }).count == 1 { host = String(host.prefix { $0 != ":" }) }
        if host.hasSuffix(".local") { return true }
        let octets = host.split(separator: ".").compactMap { Int($0) }
        if octets.count == 4, host.split(separator: ".").count == 4 {
            switch (octets[0], octets[1]) {
            case (10, _), (192, 168), (169, 254): return true
            case (172, 16...31): return true
            default: return false
            }
        }
        return host.hasPrefix("fe80:") || host.hasPrefix("fc") || host.hasPrefix("fd")
    }
}
