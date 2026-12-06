import BucketeerAccounts
import BucketeerCore
import BucketeerSSH
import Foundation

/// One line of Test Connection (`SSH 1: connected to bastion.example.com as deploy`).
struct ConnectionTestStage: Identifiable, Equatable {
    enum Status: Equatable { case succeeded, failed, notTested }

    let id = UUID()
    var label: String
    var message: String
    var status: Status
    var details: String = ""

    var text: String { "\(label): \(message)" }

    static func == (lhs: ConnectionTestStage, rhs: ConnectionTestStage) -> Bool {
        lhs.label == rhs.label && lhs.message == rhs.message && lhs.status == rhs.status && lhs.details == rhs.details
    }
}

/// Result of Test Connection: per-stage lines (only with an SSH tunnel) and the overall outcome.
struct ConnectionTestReport: Equatable {
    var stages: [ConnectionTestStage] = []
    var result: ConnectionTestResult
}

/// Runs Test Connection for an account that may not be saved yet: every SSH hop, then S3 through the tunnel
/// (spec 9.7: stages after the first failed one aren't run).
@MainActor
enum ConnectionTester {
    /// - Parameters:
    ///   - secret / sessionToken: typed in the form (nil = use the Keychain).
    ///   - ssh: the tunnel draft (typed passwords / passphrases are used without saving them).
    ///   - onTrust: a host key the user trusted during the test, to keep in the draft.
    static func run(account: Account, secret: String?, sessionToken: String?, ssh: SSHTunnelDraft,
                    onTrust: @escaping @MainActor (UUID, SSHTrustedHostKey) -> Void) async -> ConnectionTestReport {
        guard let configuration = account.activeSSHTunnel else {
            let parts = AccountTransportFactory.makeSession(for: account, socksPort: nil)
            return ConnectionTestReport(result: await s3Stage(account: account, secret: secret, sessionToken: sessionToken,
                                                              parts: parts, viaTunnel: false))
        }
        let model = AppModel.shared
        let folderAccess = model.folderAccess
        _ = try? folderAccess.url(for: .sshAgentSocket)
        _ = try? folderAccess.url(for: .sshKeys)
        let credentials = KeychainSSHCredentialSource(
            accountID: account.id, secrets: model.secrets,
            sessionSecrets: model.session(account.id)?.tunnel?.sessionSecrets ?? SSHSessionSecrets(),
            overridePasswords: ssh.typedPasswords, overridePassphrases: ssh.typedPassphrases,
            keyFolder: { try? folderAccess.url(for: .sshKeys) },
            passphrasePrompt: { prompt in await PassphrasePrompt.ask(prompt) })
        let trust = ClosureHostKeyTrustDelegate(
            decide: { request in await HostKeyTrustPrompt.ask(request, accountName: account.name) },
            persist: { key, request in await MainActor.run { onTrust(request.hopID, key) } })

        let (sshStages, tunnel) = await SSHConnectionTest.run(configuration: configuration, credentials: credentials,
                                                              hostKeyTrust: trust)
        var stages = sshStages.map { stage -> ConnectionTestStage in
            switch stage.outcome {
            case .succeeded: return ConnectionTestStage(label: stage.label, message: stage.message, status: .succeeded)
            case .failed(let error): return ConnectionTestStage(label: stage.label, message: stage.message, status: .failed,
                                                                details: error.technicalDetails)
            case .notTested: return ConnectionTestStage(label: stage.label, message: stage.message, status: .notTested)
            }
        }
        guard let tunnel else {
            stages.append(ConnectionTestStage(label: "S3", message: String(localized: "not tested"), status: .notTested))
            let firstError = sshStages.lazy.compactMap { stage -> SSHTunnelError? in
                if case .failed(let error) = stage.outcome { return error }
                return nil
            }.first
            let error = firstError.map(AppError.fromTunnel)
                ?? AppError(kind: .sshTunnel, title: String(localized: "SSH Tunnel Disconnected"),
                            message: String(localized: "The SSH tunnel couldn’t be opened."))
            return ConnectionTestReport(stages: stages, result: .failure(error))
        }

        let endpointURL = account.endpoint.baseURL
        let host = endpointURL.host ?? ""
        let port = endpointURL.port ?? (endpointURL.scheme == "http" ? 80 : 443)
        do {
            try await tunnel.probeForwarding(host: host, port: port)
        } catch {
            stages.append(ConnectionTestStage(label: "S3", message: error.errorDescription ?? "\(error)", status: .failed,
                                              details: error.technicalDetails))
            await tunnel.stop()
            return ConnectionTestReport(stages: stages, result: .failure(AppError.fromTunnel(error)))
        }
        let socksPort = await tunnel.socksPort
        let parts = AccountTransportFactory.makeSession(for: account, socksPort: socksPort)
        let result = await s3Stage(account: account, secret: secret, sessionToken: sessionToken, parts: parts, viaTunnel: true)
        switch result {
        case .success(let text):
            stages.append(ConnectionTestStage(label: "S3", message: text, status: .succeeded))
            // The stage lines carry the details; the footer stays short.
            let summary = String(localized: "Connected")
            await tunnel.stop()
            return ConnectionTestReport(stages: stages, result: .success(summary))
        case .failure(let error):
            stages.append(ConnectionTestStage(label: "S3", message: lowercasedFirst(error.message), status: .failed,
                                              details: error.details))
            await tunnel.stop()
            return ConnectionTestReport(stages: stages, result: result)
        }
    }

    /// ListBuckets (or HeadBucket on the default bucket) with the given transport.
    static func s3Stage(account: Account, secret: String?, sessionToken: String?, parts: AccountSessionParts,
                        viaTunnel: Bool) async -> ConnectionTestResult {
        let hostLabel: String = {
            let url = account.endpoint.baseURL
            guard let host = url.host else { return url.absoluteString }
            return url.port.map { "\(host):\($0)" } ?? host
        }()
        do {
            let provider: any CredentialsProvider
            if case .keychain(let keyID) = account.credentials, let secret, !secret.isEmpty {
                let token = sessionToken.flatMap { $0.isEmpty ? nil : $0 }
                provider = StaticCredentialsProvider(AWSCredentials(accessKeyID: keyID, secretAccessKey: secret, sessionToken: token))
            } else {
                provider = try AppModel.shared.credentialsResolver(stsTransport: parts.transport).provider(for: account)
            }
            let client = S3Client(endpoint: account.endpoint, credentials: provider, transport: parts.transport)
            do {
                let count = try await client.listBuckets().count
                if viaTunnel {
                    return .success(count == 1 ? String(localized: "1 bucket at \(hostLabel)")
                                               : String(localized: "\(count) buckets at \(hostLabel)"))
                }
                return .success(count == 1 ? String(localized: "Connected — 1 bucket")
                                           : String(localized: "Connected — \(count) buckets"))
            } catch let error as S3ServiceError where error.code == "AccessDenied" {
                if let bucket = account.defaultBucket, !bucket.isEmpty {
                    try await client.headBucket(bucket)
                    return .success(String(localized: "Connected — can’t list buckets, “\(bucket)” is reachable"))
                }
                throw error
            }
        } catch {
            return .failure(AppError.from(error, host: hostLabel, accountName: account.name, trust: parts.trust))
        }
    }

    private static func lowercasedFirst(_ text: String) -> String {
        guard let first = text.first else { return text }
        var result = first.lowercased() + text.dropFirst()
        if result.hasSuffix(".") { result.removeLast() }
        return result
    }
}
