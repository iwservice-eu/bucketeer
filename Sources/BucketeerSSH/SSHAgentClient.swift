import Foundation

/// One key held by an SSH agent.
public struct SSHAgentIdentity: Sendable, Equatable, Hashable {
    /// Public key blob (wire format).
    public var publicKeyBlob: Data
    public var comment: String

    public init(publicKeyBlob: Data, comment: String) {
        self.publicKeyBlob = publicKeyBlob
        self.comment = comment
    }

    /// Wire name of the key type (`ssh-ed25519`, `ssh-rsa`, …).
    public var algorithmName: String {
        var reader = SSHWireReader(publicKeyBlob)
        return (try? reader.readUTF8String()) ?? "unknown"
    }

    public var algorithm: SSHKeyAlgorithm? { SSHKeyAlgorithm(wireName: algorithmName) }

    public var fingerprintSHA256: String { SSHHostKeyInfo.fingerprint(ofPublicKeyBlob: publicKeyBlob) }

    /// `ssh-ed25519 AAAA… comment`
    public var openSSHPublicKey: String {
        "\(algorithmName) \(publicKeyBlob.base64EncodedString())" + (comment.isEmpty ? "" : " \(comment)")
    }
}

public enum SSHAgentError: Error, Sendable, Equatable {
    case socketUnavailable(path: String, details: String)
    case agentFailure
    case invalidResponse(String)
}

/// The SSH agent protocol messages (draft-miller-ssh-agent) used by the client.
public enum SSHAgentProtocol {
    public static let failure: UInt8 = 5
    public static let requestIdentities: UInt8 = 11
    public static let identitiesAnswer: UInt8 = 12
    public static let signRequest: UInt8 = 13
    public static let signResponse: UInt8 = 14

    /// Signature flags for RSA keys.
    public static let flagRSASHA256: UInt32 = 2
    public static let flagRSASHA512: UInt32 = 4

    /// A framed message: uint32 length + payload.
    public static func frame(_ payload: [UInt8]) -> Data {
        var writer = SSHWireWriter()
        writer.writeString(payload)
        return writer.data
    }

    public static func encodeRequestIdentities() -> Data { frame([requestIdentities]) }

    public static func encodeSignRequest(publicKeyBlob: Data, data: Data, flags: UInt32 = 0) -> Data {
        var writer = SSHWireWriter()
        writer.writeByte(signRequest)
        writer.writeString(Array(publicKeyBlob))
        writer.writeString(Array(data))
        writer.writeUInt32(flags)
        return frame(writer.bytes)
    }

    /// Decodes the payload (without the length prefix) of an identities answer.
    public static func decodeIdentitiesAnswer(_ payload: Data) throws -> [SSHAgentIdentity] {
        var reader = SSHWireReader(payload)
        let type = try reader.readByte()
        if type == failure { throw SSHAgentError.agentFailure }
        guard type == identitiesAnswer else { throw SSHAgentError.invalidResponse("Unexpected message \(type)") }
        let count = try reader.readUInt32()
        guard count <= 4096 else { throw SSHAgentError.invalidResponse("Too many identities (\(count))") }
        var identities: [SSHAgentIdentity] = []
        for _ in 0..<count {
            let blob = try reader.readString()
            let comment = String(decoding: try reader.readString(), as: UTF8.self)
            identities.append(SSHAgentIdentity(publicKeyBlob: Data(blob), comment: comment))
        }
        return identities
    }

    /// Decodes a sign response payload; returns the signature blob (`string format, string sig`).
    public static func decodeSignResponse(_ payload: Data) throws -> Data {
        var reader = SSHWireReader(payload)
        let type = try reader.readByte()
        if type == failure { throw SSHAgentError.agentFailure }
        guard type == signResponse else { throw SSHAgentError.invalidResponse("Unexpected message \(type)") }
        return Data(try reader.readString())
    }
}

/// Client for an SSH agent over its unix socket (system `SSH_AUTH_SOCK` agent, 1Password, …).
///
/// The tunnel signs user authentication with agent keys through the vendored swift-nio-ssh's external-key offer
/// (`NIOSSHUserAuthenticationOffer.Offer.externalKey`, see Vendor/VENDORED.md): NIOSSH builds the payload
/// with the session identifier and this client asks the agent to sign it (RSA keys with `SSH_AGENT_RSA_SHA2_512`).
public struct SSHAgentClient: Sendable {
    public var socketPath: String
    public var timeout: TimeInterval

    public init(socketPath: String, timeout: TimeInterval = 10) {
        self.socketPath = socketPath
        self.timeout = timeout
    }

    public func identities() async throws -> [SSHAgentIdentity] {
        let response = try await roundTrip(SSHAgentProtocol.encodeRequestIdentities())
        return try SSHAgentProtocol.decodeIdentitiesAnswer(response)
    }

    public func sign(_ data: Data, with identity: SSHAgentIdentity, flags: UInt32 = 0) async throws -> Data {
        let response = try await roundTrip(SSHAgentProtocol.encodeSignRequest(publicKeyBlob: identity.publicKeyBlob,
                                                                              data: data, flags: flags))
        return try SSHAgentProtocol.decodeSignResponse(response)
    }

    private func roundTrip(_ request: Data) async throws -> Data {
        let path = socketPath
        let timeout = timeout
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result { try Self.blockingRoundTrip(path: path, request: request, timeout: timeout) })
            }
        }
    }

    private static func blockingRoundTrip(path: String, request: Data, timeout: TimeInterval) throws -> Data {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw SSHAgentError.socketUnavailable(path: path, details: String(cString: strerror(errno))) }
        defer { close(fd) }

        var noSigPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: Int(timeout), tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(path.utf8)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        guard pathBytes.count < capacity else {
            throw SSHAgentError.socketUnavailable(path: path, details: "Socket path is too long")
        }
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            for (index, byte) in pathBytes.enumerated() { raw[index] = byte }
            raw[pathBytes.count] = 0
        }
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else {
            throw SSHAgentError.socketUnavailable(path: path, details: String(cString: strerror(errno)))
        }

        try request.withUnsafeBytes { raw in
            var sent = 0
            while sent < raw.count {
                let result = write(fd, raw.baseAddress!.advanced(by: sent), raw.count - sent)
                guard result > 0 else {
                    throw SSHAgentError.socketUnavailable(path: path, details: "write: \(String(cString: strerror(errno)))")
                }
                sent += result
            }
        }

        let header = try readExactly(fd, count: 4, path: path)
        let length = Int(header[0]) << 24 | Int(header[1]) << 16 | Int(header[2]) << 8 | Int(header[3])
        guard length > 0, length <= 256 * 1024 else { throw SSHAgentError.invalidResponse("Invalid length \(length)") }
        return Data(try readExactly(fd, count: length, path: path))
    }

    private static func readExactly(_ fd: Int32, count: Int, path: String) throws -> [UInt8] {
        var buffer = [UInt8](repeating: 0, count: count)
        var received = 0
        while received < count {
            let result = buffer.withUnsafeMutableBytes { raw in
                read(fd, raw.baseAddress!.advanced(by: received), count - received)
            }
            if result == 0 { throw SSHAgentError.invalidResponse("Agent closed the connection") }
            guard result > 0 else {
                throw SSHAgentError.socketUnavailable(path: path, details: "read: \(String(cString: strerror(errno)))")
            }
            received += result
        }
        return buffer
    }
}

/// Agent status for the account sheet (`3 keys available` / `Agent not running` / `Locked`).
public enum SSHAgentStatus: Sendable, Equatable {
    case notConfigured
    case notRunning(details: String)
    case noKeys
    case keys([SSHAgentIdentity])

    public var summary: String {
        switch self {
        case .notConfigured: return "No agent configured"
        case .notRunning: return "Agent not running"
        case .noKeys: return "No keys — is the agent locked?"
        case .keys(let keys): return "\(keys.count) key\(keys.count == 1 ? "" : "s") available"
        }
    }

    public static func check(_ socket: SSHAgentSocket, environment: [String: String] = ProcessInfo.processInfo.environment) async -> SSHAgentStatus {
        guard let path = socket.resolvedPath(environment: environment) else { return .notConfigured }
        do {
            let keys = try await SSHAgentClient(socketPath: path, timeout: 5).identities()
            return keys.isEmpty ? .noKeys : .keys(keys)
        } catch {
            return .notRunning(details: String(describing: error))
        }
    }
}
