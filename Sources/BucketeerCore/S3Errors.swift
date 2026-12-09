import Foundation

/// An error returned by the S3 server (an `<Error>` document or a bare HTTP status).
public struct S3ServiceError: Error, Sendable, Equatable, CustomStringConvertible {
    public var operation: String
    public var statusCode: Int
    public var code: String
    public var message: String
    public var requestID: String?
    /// Raw response body, shown under “Show Details”.
    public var rawBody: String

    public var description: String {
        "\(operation) → HTTP \(statusCode)\nCode: \(code)\nMessage: \(message)" + (requestID.map { "\nRequestId: \($0)" } ?? "")
    }

    /// Errors meaning “this server doesn't implement the feature”, used for capability discovery.
    public var isNotImplemented: Bool {
        statusCode == 501 || ["NotImplemented", "MethodNotAllowed", "XNotImplemented"].contains(code)
    }

    static func from(operation: String, statusCode: Int, headers: [AnyHashable: Any], body: Data) -> S3ServiceError {
        let raw = String(decoding: body, as: UTF8.self)
        let headerRequestID = headers["x-amz-request-id"] as? String
        if !body.isEmpty, let root = try? XMLElementNode.parse(body), root.name == "Error" {
            return S3ServiceError(
                operation: operation,
                statusCode: statusCode,
                code: root.string("Code") ?? "HTTP\(statusCode)",
                message: root.string("Message") ?? HTTPURLResponse.localizedString(forStatusCode: statusCode),
                requestID: root.string("RequestId") ?? headerRequestID,
                rawBody: raw
            )
        }
        // HEAD responses and some proxies have no body.
        let code: String = switch statusCode {
        case 301: "PermanentRedirect"
        case 403: "AccessDenied"
        case 404: "NotFound"
        case 501: "NotImplemented"
        default: "HTTP\(statusCode)"
        }
        return S3ServiceError(
            operation: operation, statusCode: statusCode, code: code,
            message: HTTPURLResponse.localizedString(forStatusCode: statusCode),
            requestID: headerRequestID, rawBody: raw
        )
    }

    public init(operation: String, statusCode: Int, code: String, message: String, requestID: String? = nil, rawBody: String = "") {
        self.operation = operation
        self.statusCode = statusCode
        self.code = code
        self.message = message
        self.requestID = requestID
        self.rawBody = rawBody
    }
}

/// Client-side failures (transport, malformed responses).
public enum S3ClientError: Error, Sendable, Equatable {
    case invalidResponse(String)
    /// A transport failure without a `URLError` code (custom transports).
    case transport(String)
    /// A `URLSession` failure; keeps the `URLError` code so callers can tell “offline” from “unreachable”.
    case network(code: URLError.Code, description: String)

    /// Wraps any error thrown by a transport.
    public static func transportFailure(_ error: any Error) -> S3ClientError {
        if let client = error as? S3ClientError { return client }
        if let urlError = error as? URLError {
            return .network(code: urlError.code, description: describe(urlError as NSError))
        }
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain {
            return .network(code: URLError.Code(rawValue: nsError.code), description: describe(nsError))
        }
        return .transport(error.localizedDescription)
    }

    static let localNetworkProhibitedMarker = "Local network prohibited"

    /// The error text, plus the reason macOS blocked the path when it was the Local Network privacy setting
    /// (`URLSession` reports that only as “offline”).
    static func describe(_ error: NSError) -> String {
        let path = error.userInfo["_NSURLErrorNWPathKey"].map { String(describing: $0) } ?? ""
        if path.localizedCaseInsensitiveContains(localNetworkProhibitedMarker) {
            return "\(error.localizedDescription) (\(localNetworkProhibitedMarker))"
        }
        return error.localizedDescription
    }

    /// macOS denied this app access to the local network (System Settings → Privacy & Security → Local Network).
    public var isLocalNetworkDenied: Bool {
        guard case .network(_, let description) = self else { return false }
        return description.localizedCaseInsensitiveContains(Self.localNetworkProhibitedMarker)
    }

    /// The `URLError` code of a `.network` failure.
    public var urlErrorCode: URLError.Code? {
        if case .network(let code, _) = self { return code }
        return nil
    }

    /// Human-readable text of any case.
    public var message: String {
        switch self {
        case .invalidResponse(let text), .transport(let text): return text
        case .network(_, let description): return description
        }
    }

    /// This Mac has no network (not connected, data not allowed, roaming off).
    public var isOffline: Bool {
        guard let code = urlErrorCode else { return false }
        return [.notConnectedToInternet, .dataNotAllowed, .internationalRoamingOff, .callIsActive].contains(code)
    }

    /// The network works, but the server can't be reached (DNS, refused, timed out, dropped).
    public var isUnreachable: Bool {
        guard let code = urlErrorCode else { return false }
        return [.cannotFindHost, .cannotConnectToHost, .dnsLookupFailed, .timedOut, .networkConnectionLost,
                .resourceUnavailable, .cannotLoadFromNetwork].contains(code)
    }

    /// The request was cancelled (task cancelled or a TLS challenge was rejected).
    public var isCancelled: Bool {
        switch self {
        case .network(let code, _): return code == .cancelled
        case .transport(let text): return text.lowercased().contains("cancel")
        case .invalidResponse: return false
        }
    }

    /// A TLS failure (untrusted / invalid certificate, handshake failure).
    public var isSecureConnectionFailure: Bool {
        guard let code = urlErrorCode else { return false }
        return [.secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate,
                .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid, .clientCertificateRejected,
                .clientCertificateRequired].contains(code)
    }
}

extension S3ClientError: LocalizedError {
    public var errorDescription: String? { message }
}
