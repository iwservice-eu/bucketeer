import BucketeerAccounts
import BucketeerCore
import BucketeerSSH
import Foundation

/// A server error from a request the app signs and sends itself (see `RawS3`), shaped like `S3ServiceError`.
struct RawS3Error: Error, Sendable, Equatable {
    var operation: String
    var statusCode: Int
    var code: String
    var message: String
    var requestID: String?
    var rawBody: String

    var isNotImplemented: Bool {
        statusCode == 501 || ["NotImplemented", "MethodNotAllowed", "XNotImplemented"].contains(code)
    }
}

/// An error prepared for display: a human sentence first, the raw truth under “Show Details”.
struct AppError: Error, Identifiable, Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case accessDenied
        case unreachable
        case offline
        /// macOS Local Network privacy blocks the connection to a LAN host.
        case localNetworkDenied
        case credentialsRejected
        case bucketNotFound
        case notFound
        case notImplemented
        case untrustedCertificate(UntrustedCertificate)
        case needsAccess(FolderPurpose)
        case missingSecret
        case unsupportedProfile
        case signInRequired
        case archived
        case cancelled
        /// The SSH tunnel couldn't connect or dropped (message from `SSHTunnelError`).
        case sshTunnel
        case other
    }

    let id = UUID()
    var kind: Kind
    var title: String
    var message: String
    /// Raw details (operation, HTTP status, code, message, request ID, endpoint).
    var details: String
    var code: String?

    static func == (lhs: AppError, rhs: AppError) -> Bool {
        lhs.kind == rhs.kind && lhs.title == rhs.title && lhs.message == rhs.message && lhs.details == rhs.details
    }

    init(kind: Kind = .other, title: String, message: String, details: String = "", code: String? = nil) {
        self.kind = kind
        self.title = title
        self.message = message
        self.details = details
        self.code = code
    }

    var isNotImplemented: Bool { kind == .notImplemented }

    /// Classifies any error coming out of the client, credentials or folder-access layers.
    /// - Parameters:
    ///   - host: shown in “Can’t Reach <host>”.
    ///   - trust: consulted after a transport failure to detect an untrusted certificate.
    static func from(_ error: any Error, host: String = "", accountName: String = "",
                     trust: PinnedTrustDelegate? = nil) -> AppError {
        if let error = error as? AppError { return error }
        if error is CancellationError {
            return AppError(kind: .cancelled, title: String(localized: "Cancelled"), message: "")
        }
        if let tunnel = error as? SSHTunnelError {
            return fromTunnel(tunnel)
        }
        if let service = error as? S3ServiceError {
            return fromService(operation: service.operation, status: service.statusCode, code: service.code,
                               message: service.message, requestID: service.requestID, raw: service.rawBody,
                               host: host, accountName: accountName)
        }
        if let raw = error as? RawS3Error {
            return fromService(operation: raw.operation, status: raw.statusCode, code: raw.code,
                               message: raw.message, requestID: raw.requestID, raw: raw.rawBody,
                               host: host, accountName: accountName)
        }
        if let client = error as? S3ClientError {
            switch client {
            case .transport, .network:
                let text = client.message
                if let untrusted = trust?.lastUntrusted {
                    return AppError(kind: .untrustedCertificate(untrusted),
                                    title: String(localized: "Bucketeer can’t verify the identity of “\(untrusted.host)”"),
                                    message: String(localized: "The server’s certificate isn’t trusted by this Mac."),
                                    details: text)
                }
                if client.isCancelled {
                    return AppError(kind: .cancelled, title: String(localized: "Cancelled"), message: "", details: text)
                }
                if client.isLocalNetworkDenied || (client.isOffline && LocalNetworkHost.isLocal(host)) {
                    return AppError(kind: .localNetworkDenied,
                                    title: String(localized: "Bucketeer Can’t Use the Local Network"),
                                    message: String(localized: "macOS is blocking the connection to \(host). Turn on Bucketeer in System Settings → Privacy & Security → Local Network, then try again."),
                                    details: text)
                }
                if client.isOffline {
                    return AppError(kind: .offline, title: String(localized: "You’re Offline"),
                                    message: String(localized: "Check your network connection."), details: text)
                }
                return AppError(kind: .unreachable, title: String(localized: "Can’t Reach \(host)"),
                                message: String(localized: "The server isn’t responding. Bucketeer will reconnect automatically."),
                                details: client.urlErrorCode.map { "\(text)\nURLError \($0.rawValue)" } ?? text)
            case .invalidResponse(let text):
                return AppError(title: String(localized: "Unexpected Response"),
                                message: String(localized: "The server sent a response Bucketeer doesn’t understand."),
                                details: text)
            }
        }
        if let credentials = error as? AccountCredentialsError {
            switch credentials {
            case .missingSecret:
                return AppError(kind: .missingSecret, title: String(localized: "Access Key Missing"),
                                message: String(localized: "The secret access key for “\(accountName)” isn’t in your keychain."),
                                details: "\(credentials)")
            case .awsFolderNeedsAccess:
                return AppError(kind: .needsAccess(.awsProfiles), title: String(localized: "Needs Access"),
                                message: String(localized: "Bucketeer needs access to ~/.aws to read this account’s profile."))
            }
        }
        if let folder = error as? FolderAccessError, case .needsAccess(let purpose) = folder {
            return AppError(kind: .needsAccess(purpose), title: String(localized: "Needs Access"),
                            message: FolderAccessCopy.needsAccessMessage(purpose))
        }
        if let credentials = error as? CredentialsError {
            switch credentials {
            case .ssoLoginRequired:
                return AppError(kind: .signInRequired, title: String(localized: "Sign-In Required"),
                                message: credentials.description, details: credentials.description)
            case .unsupported:
                return AppError(kind: .unsupportedProfile, title: String(localized: "Profile Not Supported"),
                                message: credentials.description, details: credentials.description)
            case .service(_, _, let code, _):
                return AppError(kind: .credentialsRejected, title: String(localized: "Sign-In Failed"),
                                message: String(localized: "The credentials service rejected the request (\(code))."),
                                details: credentials.description, code: code)
            }
        }
        let nsError = error as NSError
        return AppError(title: String(localized: "Something Went Wrong"), message: error.localizedDescription,
                        details: "\(nsError.domain) \(nsError.code): \(nsError)")
    }

    /// SSH errors read as sentences in the sidebar and content area (`SSH: wrong passphrase for id_ed25519`).
    static func fromTunnel(_ error: SSHTunnelError) -> AppError {
        let sentence = error.errorDescription ?? "\(error)"
        let message = sentence.prefix(1).uppercased() + sentence.dropFirst() + "."
        let title: String
        switch error {
        case .hostKeyChanged: title = String(localized: "SSH Host Key Changed")
        case .hostKeyNotTrusted: title = String(localized: "SSH Host Not Trusted")
        case .authenticationRejected, .authenticationMethodNotAccepted, .passwordMissing, .wrongPassphrase,
             .passphraseRequired, .verificationCodeRequired:
            title = String(localized: "SSH Sign-In Failed")
        case .keyFileUnreadable:
            return AppError(kind: .needsAccess(.sshKeys), title: String(localized: "Needs Access"),
                            message: message, details: error.technicalDetails)
        case .forwardingRefused: title = String(localized: "SSH Forwarding Refused")
        default: title = String(localized: "SSH Tunnel Disconnected")
        }
        return AppError(kind: .sshTunnel, title: title, message: message, details: error.technicalDetails)
    }

    private static func fromService(operation: String, status: Int, code: String, message: String,
                                    requestID: String?, raw: String, host: String, accountName: String) -> AppError {
        var details = "\(operation) → HTTP \(status)\nCode: \(code)\nMessage: \(message)"
        if let requestID { details += "\nRequestId: \(requestID)" }
        if !host.isEmpty { details += "\nEndpoint: \(host)" }
        if !raw.isEmpty, raw.count < 4000 { details += "\n\n\(raw)" }

        switch code {
        case "AccessDenied", "AllAccessDisabled":
            return AppError(kind: .accessDenied, title: String(localized: "You Don’t Have Access"),
                            message: String(localized: "Your access key isn’t allowed to do this (\(code))."),
                            details: details, code: code)
        case "InvalidAccessKeyId", "SignatureDoesNotMatch", "InvalidToken", "ExpiredToken", "TokenRefreshRequired":
            return AppError(kind: .credentialsRejected, title: String(localized: "Access Key Rejected"),
                            message: String(localized: "The access key for “\(accountName)” was rejected (\(code))."),
                            details: details, code: code)
        case "NoSuchBucket":
            return AppError(kind: .bucketNotFound, title: String(localized: "Bucket Not Found"),
                            message: String(localized: "The bucket doesn’t exist any more (\(code))."),
                            details: details, code: code)
        case "NoSuchKey", "NotFound", "NoSuchVersion":
            return AppError(kind: .notFound, title: String(localized: "Item Not Found"),
                            message: String(localized: "The item doesn’t exist any more (\(code))."),
                            details: details, code: code)
        case "InvalidObjectState":
            return AppError(kind: .archived, title: String(localized: "Object Is Archived"),
                            message: String(localized: "The object has to be restored before it can be read (\(code))."),
                            details: details, code: code)
        default:
            if status == 501 || ["NotImplemented", "MethodNotAllowed", "XNotImplemented"].contains(code) {
                return AppError(kind: .notImplemented, title: String(localized: "Not Supported"),
                                message: String(localized: "“\(host)” doesn’t support this (\(code))."),
                                details: details, code: code)
            }
            if status == 403 {
                return AppError(kind: .accessDenied, title: String(localized: "You Don’t Have Access"),
                                message: String(localized: "Your access key isn’t allowed to do this (\(code))."),
                                details: details, code: code)
            }
            let sentence = message.isEmpty ? String(localized: "The server returned an error.") : message
            return AppError(title: String(localized: "The Server Returned an Error"),
                            message: "\(sentence) (\(code))", details: details, code: code)
        }
    }
}

enum FolderAccessCopy {
    static func needsAccessMessage(_ purpose: FolderPurpose) -> String {
        switch purpose {
        case .awsProfiles: String(localized: "Bucketeer needs access to ~/.aws to read your AWS profiles.")
        case .sshKeys: String(localized: "Bucketeer needs access to the SSH key file.")
        case .sshAgentSocket: String(localized: "Bucketeer needs access to the SSH agent.")
        case .downloads: String(localized: "Bucketeer can’t write to the download folder any more.")
        }
    }

    static func purposeName(_ purpose: FolderPurpose) -> String {
        switch purpose {
        case .awsProfiles: String(localized: "AWS profiles")
        case .sshKeys: String(localized: "SSH key files")
        case .sshAgentSocket: String(localized: "SSH agent")
        case .downloads: String(localized: "Downloads")
        }
    }
}
