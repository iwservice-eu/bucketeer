import BucketeerCore
import Foundation

/// How a profile obtains its credentials.
public indirect enum ProfileCredentialSource: Sendable, Equatable {
    case staticKeys(AWSCredentials)
    case assumeRole(AssumeRoleSpec, source: ProfileCredentialSource)
    case sso(SSOSpec)
    /// Recognised but not supported in this version — shown to the user with a clear message.
    case unsupported(UnsupportedProfileReason)
}

public struct AssumeRoleSpec: Sendable, Equatable {
    public var roleARN: String
    /// nil = generated at request time.
    public var sessionName: String?
    public var externalID: String?
    public var durationSeconds: Int?
    /// Region for the STS endpoint.
    public var region: String
}

public struct SSOSpec: Sendable, Equatable {
    public var startURL: String
    public var region: String
    public var accountID: String
    public var roleName: String
    /// `sso-session` name; nil for legacy profiles that set `sso_start_url` directly.
    public var sessionName: String?

    /// Key used by the AWS CLI for the token cache file (`~/.aws/sso/cache/<sha1>.json`).
    public var cacheKey: String { sessionName ?? startURL }
}

public enum UnsupportedProfileReason: Sendable, Equatable, CustomStringConvertible {
    case mfa(profile: String)
    case credentialProcess(profile: String)
    case webIdentity(profile: String)
    case credentialSource(profile: String, source: String)
    case missingCredentials(profile: String)
    case missingProfile(String)
    case cycle([String])
    case incompleteSSO(profile: String, missing: [String])

    public var description: String {
        switch self {
        case .mfa(let p): "Profile “\(p)” requires an MFA code, which isn’t supported yet."
        case .credentialProcess(let p): "Profile “\(p)” uses credential_process, which isn’t supported yet."
        case .webIdentity(let p): "Profile “\(p)” uses web identity tokens, which aren’t supported."
        case .credentialSource(let p, let s): "Profile “\(p)” uses credential_source = \(s), which only works on AWS compute."
        case .missingCredentials(let p): "Profile “\(p)” has no access keys, role or SSO settings."
        case .missingProfile(let p): "Profile “\(p)” doesn’t exist in ~/.aws."
        case .cycle(let chain): "Profiles reference each other in a loop: \(chain.joined(separator: " → "))."
        case .incompleteSSO(let p, let missing): "Profile “\(p)” is missing SSO settings: \(missing.joined(separator: ", "))."
        }
    }
}

/// Classifies profiles following the AWS CLI's precedence rules.
public struct ProfileResolver: Sendable {
    public let file: AWSConfigFile
    public let defaultRegion: String

    public init(file: AWSConfigFile, defaultRegion: String = "us-east-1") {
        self.file = file
        self.defaultRegion = defaultRegion
    }

    public func resolve(_ name: String) -> ProfileCredentialSource {
        resolve(name, visited: [])
    }

    private func resolve(_ name: String, visited: [String]) -> ProfileCredentialSource {
        if visited.contains(name) { return .unsupported(.cycle(visited + [name])) }
        guard let profile = file.profiles[name] else { return .unsupported(.missingProfile(name)) }
        let chain = visited + [name]

        if let roleARN = profile["role_arn"] {
            if profile["mfa_serial"] != nil { return .unsupported(.mfa(profile: name)) }
            if profile["web_identity_token_file"] != nil { return .unsupported(.webIdentity(profile: name)) }
            let spec = AssumeRoleSpec(
                roleARN: roleARN,
                sessionName: profile["role_session_name"],
                externalID: profile["external_id"],
                durationSeconds: profile["duration_seconds"].flatMap(Int.init),
                region: profile.region ?? defaultRegion)
            if let sourceName = profile["source_profile"] {
                // A profile may use its own static keys as the source.
                let source: ProfileCredentialSource
                if sourceName == name {
                    guard let keys = staticKeys(profile) else { return .unsupported(.missingCredentials(profile: name)) }
                    source = .staticKeys(keys)
                } else {
                    source = resolve(sourceName, visited: chain)
                }
                if case .unsupported = source { return source }
                return .assumeRole(spec, source: source)
            }
            if let credentialSource = profile["credential_source"] {
                return .unsupported(.credentialSource(profile: name, source: credentialSource))
            }
            return .unsupported(.missingCredentials(profile: name))
        }

        if profile["web_identity_token_file"] != nil { return .unsupported(.webIdentity(profile: name)) }

        if profile["sso_session"] != nil || profile["sso_start_url"] != nil {
            return resolveSSO(profile)
        }

        if profile["credential_process"] != nil { return .unsupported(.credentialProcess(profile: name)) }

        if let keys = staticKeys(profile) { return .staticKeys(keys) }
        return .unsupported(.missingCredentials(profile: name))
    }

    private func staticKeys(_ profile: AWSProfile) -> AWSCredentials? {
        guard let id = profile["aws_access_key_id"], let secret = profile["aws_secret_access_key"] else { return nil }
        return AWSCredentials(accessKeyID: id, secretAccessKey: secret, sessionToken: profile["aws_session_token"])
    }

    private func resolveSSO(_ profile: AWSProfile) -> ProfileCredentialSource {
        let session = profile["sso_session"].flatMap { file.ssoSessions[$0] }
        let startURL = session?.startURL ?? profile["sso_start_url"]
        let region = session?.region ?? profile["sso_region"]
        let account = profile["sso_account_id"]
        let role = profile["sso_role_name"]

        var missing: [String] = []
        if profile["sso_session"] != nil && session == nil { missing.append("[sso-session \(profile["sso_session"]!)]") }
        if startURL == nil { missing.append("sso_start_url") }
        if region == nil { missing.append("sso_region") }
        if account == nil { missing.append("sso_account_id") }
        if role == nil { missing.append("sso_role_name") }
        guard missing.isEmpty, let startURL, let region, let account, let role else {
            return .unsupported(.incompleteSSO(profile: profile.name, missing: missing))
        }
        return .sso(SSOSpec(startURL: startURL, region: region, accountID: account, roleName: role,
                            sessionName: profile["sso_session"]))
    }
}
