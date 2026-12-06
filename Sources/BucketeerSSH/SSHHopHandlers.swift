import Foundation
import NIOCore
import NIOPosix
import NIOSSH

/// Context of one hop shared by the per-connection handlers.
struct HopDescriptor: Sendable {
    var index: Int
    var count: Int
    var hop: SSHHop
    var reachedThrough: String?

    var trustRequestBase: (UUID, Int, Int, String, Int, String?) {
        (hop.id, index, count, hop.host, hop.port, reachedThrough)
    }
}

/// Credentials resolved before the hop connects.
enum PreparedAuthentication: Sendable {
    case password(String)
    case privateKey(SSHUserAuthKey, keyFile: String)
    /// Agent keys, offered in order until the server accepts one.
    case agent(socketPath: String, keys: [AgentKey])

    struct AgentKey: Sendable {
        var key: SSHExternalSigningKey
        /// `id_ed25519` (comment) or the fingerprint.
        var label: String
    }

    var kind: SSHAuthenticationMethod.Kind {
        switch self {
        case .password: return .password
        case .privateKey: return .privateKey
        case .agent: return .agent
        }
    }

    /// Number of keys that can be offered.
    var offerCount: Int {
        if case .agent(_, let keys) = self { return keys.count }
        return 1
    }

    /// `key id_ed25519` / `agent key deploy@laptop`; `acceptedIndex` = the offer the server accepted.
    func summary(acceptedIndex: Int?) -> String? {
        switch self {
        case .password: return nil
        case .privateKey(_, let keyFile): return "key \((keyFile as NSString).lastPathComponent)"
        case .agent(_, let keys):
            guard let index = acceptedIndex, keys.indices.contains(index) else { return "agent key" }
            return "agent key \(keys[index].label)"
        }
    }
}

/// Thread-safe slot for values produced on the event loop and read by the tunnel.
final class LockedBox<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: Value

    init(_ value: Value) { _value = value }

    var value: Value {
        get { lock.withLock { _value } }
        set { lock.withLock { _value = newValue } }
    }
}

/// Classifies a failed user-auth round. Pure, for unit tests.
enum UserAuthFailureClassifier {
    static func classify(available: NIOSSHAvailableUserAuthenticationMethods, offered: SSHAuthenticationMethod.Kind,
                         host: String, username: String, keyCount: Int? = nil) -> SSHTunnelError {
        if available.isEmpty {
            // Only methods NIOSSH doesn't implement are left — in practice keyboard-interactive (2FA / OTP),
            // possibly after a partial success of our method.
            return .verificationCodeRequired(host: host)
        }
        let needed: NIOSSHAvailableUserAuthenticationMethods = offered == .password ? .password : .publicKey
        if !available.contains(needed) {
            return .authenticationMethodNotAccepted(host: host, username: username, method: offered)
        }
        return .authenticationRejected(host: host, username: username, method: offered, keyCount: offered == .agent ? keyCount : nil)
    }
}

/// Offers the prepared credential (each agent key in turn); a request after the last offer means the server
/// rejected them all. `offered` counts the offers made (shared with the tunnel for error reporting and the summary).
final class HopUserAuthDelegate: NIOSSHClientUserAuthenticationDelegate {
    private let username: String
    private let host: String
    private let authentication: PreparedAuthentication
    private let offered: LockedBox<Int>
    private let onSigning: @Sendable (Bool) -> Void

    /// `onSigning(true/false)` runs on the event loop around external signatures (agent approval may take a while).
    init(username: String, host: String, authentication: PreparedAuthentication, offered: LockedBox<Int>,
         onSigning: @escaping @Sendable (Bool) -> Void = { _ in }) {
        self.username = username
        self.host = host
        self.authentication = authentication
        self.offered = offered
        self.onSigning = onSigning
    }

    func nextAuthenticationType(availableMethods: NIOSSHAvailableUserAuthenticationMethods,
                                nextChallengePromise: EventLoopPromise<NIOSSHUserAuthenticationOffer?>) {
        let index = offered.value
        guard index < authentication.offerCount, index == 0 || availableMethods.contains(.publicKey) else {
            nextChallengePromise.fail(UserAuthFailureClassifier.classify(
                available: availableMethods, offered: authentication.kind, host: host, username: username, keyCount: index))
            return
        }
        offered.value = index + 1
        let offer: NIOSSHUserAuthenticationOffer.Offer
        switch authentication {
        case .password(let password):
            guard availableMethods.contains(.password) else {
                nextChallengePromise.fail(SSHTunnelError.authenticationMethodNotAccepted(host: host, username: username, method: .password))
                return
            }
            offer = .password(.init(password: password))
        case .privateKey(let key, _):
            guard availableMethods.contains(.publicKey) else {
                nextChallengePromise.fail(SSHTunnelError.authenticationMethodNotAccepted(host: host, username: username, method: .privateKey))
                return
            }
            switch key {
            case .inMemory(let privateKey): offer = .privateKey(.init(privateKey: privateKey))
            case .external(let external): offer = .externalKey(external.offer(onSigning: onSigning))
            }
        case .agent(_, let keys):
            guard availableMethods.contains(.publicKey) else {
                nextChallengePromise.fail(SSHTunnelError.authenticationMethodNotAccepted(host: host, username: username, method: .agent))
                return
            }
            offer = .externalKey(keys[index].key.offer(onSigning: onSigning))
        }
        nextChallengePromise.succeed(NIOSSHUserAuthenticationOffer(username: username, serviceName: "", offer: offer))
    }
}

/// TOFU host key verification for one hop.
final class HopHostKeyValidator: NIOSSHClientServerAuthenticationDelegate {
    private let descriptor: HopDescriptor
    private var trusted: SSHTrustedHostKey?
    private let trustDelegate: any SSHHostKeyTrustDelegate
    private let watcher: HopHandshakeHandler
    private let presented: LockedBox<SSHHostKeyInfo?>
    private let newlyTrusted: LockedBox<SSHTrustedHostKey?>

    init(descriptor: HopDescriptor, trustDelegate: any SSHHostKeyTrustDelegate, watcher: HopHandshakeHandler,
         presented: LockedBox<SSHHostKeyInfo?>, newlyTrusted: LockedBox<SSHTrustedHostKey?>) {
        self.descriptor = descriptor
        self.trusted = descriptor.hop.trustedHostKey
        self.trustDelegate = trustDelegate
        self.watcher = watcher
        self.presented = presented
        self.newlyTrusted = newlyTrusted
    }

    func validateHostKey(hostKey: NIOSSHPublicKey, validationCompletePromise: EventLoopPromise<Void>) {
        let info = SSHHostKeyInfo(hostKey)
        presented.value = info
        let hop = descriptor.hop
        switch SSHHostKeyPolicy.evaluate(presented: info, trusted: trusted) {
        case .trusted:
            validationCompletePromise.succeed(())
        case .changed(let expected):
            validationCompletePromise.fail(SSHTunnelError.hostKeyChanged(host: hop.host, port: hop.port, expected: expected, received: info))
        case .unknown:
            let request = SSHHostKeyTrustRequest(hopID: hop.id, hopIndex: descriptor.index, hopCount: descriptor.count,
                                                 host: hop.host, port: hop.port, key: info,
                                                 reachedThrough: descriptor.reachedThrough)
            let delegate = trustDelegate
            let loop = validationCompletePromise.futureResult.eventLoop
            let boundSelf = NIOLoopBound(self, eventLoop: loop)
            let newlyTrusted = self.newlyTrusted
            watcher.pauseTimeout()
            Task {
                let accepted = await delegate.shouldTrust(request)
                var accepted_: SSHTrustedHostKey?
                if accepted {
                    let key = SSHTrustedHostKey(info)
                    newlyTrusted.value = key
                    await delegate.didTrust(key, for: request)
                    accepted_ = key
                }
                let trustedKey = accepted_
                loop.execute {
                    let validator = boundSelf.value
                    validator.watcher.resumeTimeout()
                    if let trustedKey {
                        validator.trusted = trustedKey
                        validationCompletePromise.succeed(())
                    } else {
                        validationCompletePromise.fail(SSHTunnelError.hostKeyNotTrusted(host: hop.host))
                    }
                }
            }
        }
    }
}

/// Watches one hop's SSH handshake: succeeds on `UserAuthSuccessEvent`, fails on errors, close or timeout.
final class HopHandshakeHandler: ChannelInboundHandler {
    typealias InboundIn = Any

    private let promise: EventLoopPromise<Void>
    private let host: String
    private let timeout: TimeAmount
    private var timeoutTask: Scheduled<Void>?
    private var context: ChannelHandlerContext?
    private var completed = false
    private var paused = false

    init(promise: EventLoopPromise<Void>, host: String, timeout: TimeAmount) {
        self.promise = promise
        self.host = host
        self.timeout = timeout
    }

    func handlerAdded(context: ChannelHandlerContext) {
        self.context = context
        armTimeout()
    }

    func handlerRemoved(context: ChannelHandlerContext) {
        fail(SSHTunnelError.connectionClosed(host: host, details: "The connection was closed before the SSH handshake finished."))
        timeoutTask?.cancel()
        self.context = nil
    }

    func pauseTimeout() {
        paused = true
        timeoutTask?.cancel()
        timeoutTask = nil
    }

    func resumeTimeout() {
        paused = false
        armTimeout()
    }

    private func armTimeout() {
        guard !completed, !paused, let context else { return }
        timeoutTask?.cancel()
        let loop = context.eventLoop
        let boundSelf = NIOLoopBound(self, eventLoop: loop)
        timeoutTask = loop.scheduleTask(in: timeout) {
            let handler = boundSelf.value
            handler.fail(SSHTunnelError.handshakeTimedOut(host: handler.host))
            handler.context?.close(promise: nil)
        }
    }

    private func fail(_ error: any Error) {
        guard !completed else { return }
        completed = true
        timeoutTask?.cancel()
        promise.fail(error)
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if event is UserAuthSuccessEvent, !completed {
            completed = true
            timeoutTask?.cancel()
            promise.succeed(())
        }
        context.fireUserInboundEventTriggered(event)
    }

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        fail(error)
        context.close(promise: nil)
    }

    func channelInactive(context: ChannelHandlerContext) {
        fail(SSHTunnelError.connectionClosed(host: host, details: "The server closed the connection during the SSH handshake."))
        context.fireChannelInactive()
    }
}

/// Converts between `SSHChannelData` (child channel) and raw `ByteBuffer`s.
final class SSHChannelDataWrapper: ChannelDuplexHandler {
    typealias InboundIn = SSHChannelData
    typealias InboundOut = ByteBuffer
    typealias OutboundIn = ByteBuffer
    typealias OutboundOut = SSHChannelData

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let data = unwrapInboundIn(data)
        guard case .channel = data.type, case .byteBuffer(let buffer) = data.data else { return }
        context.fireChannelRead(wrapInboundOut(buffer))
    }

    func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
        let buffer = unwrapOutboundIn(data)
        context.write(wrapOutboundOut(SSHChannelData(type: .channel, data: .byteBuffer(buffer))), promise: promise)
    }
}

/// Closes the channel on errors (end of every pipeline we build).
final class CloseOnErrorHandler: ChannelInboundHandler {
    typealias InboundIn = Any

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        context.close(promise: nil)
    }
}

enum SSHErrorMapper {
    /// Maps errors from NIO / NIOSSH / delegates to a presentable error for `host`.
    static func map(_ error: any Error, host: String, port: Int) -> SSHTunnelError {
        if let error = error as? SSHTunnelError { return error }
        if let error = error as? NIOConnectionError {
            if error.connectionErrors.isEmpty, error.dnsAError != nil || error.dnsAAAAError != nil {
                return .hostUnreachable(host: host, port: port, reason: .cannotResolve)
            }
            if let first = error.connectionErrors.first {
                return map(first.error, host: host, port: port)
            }
            return .hostUnreachable(host: host, port: port, reason: .other(String(describing: error)))
        }
        if let error = error as? ChannelError {
            switch error {
            case .connectTimeout: return .hostUnreachable(host: host, port: port, reason: .timedOut)
            case .eof, .ioOnClosedChannel, .alreadyClosed, .outputClosed, .inputClosed:
                return .connectionClosed(host: host, details: String(describing: error))
            default:
                return .protocolError(host: host, details: String(describing: error))
            }
        }
        if let error = error as? IOError {
            switch error.errnoCode {
            case ECONNREFUSED: return .hostUnreachable(host: host, port: port, reason: .refused)
            case ETIMEDOUT: return .hostUnreachable(host: host, port: port, reason: .timedOut)
            case ENETUNREACH, EHOSTUNREACH, ENETDOWN, EHOSTDOWN: return .hostUnreachable(host: host, port: port, reason: .networkUnreachable)
            case ECONNRESET, EPIPE: return .connectionClosed(host: host, details: String(describing: error))
            default: return .hostUnreachable(host: host, port: port, reason: .other(String(describing: error)))
            }
        }
        if let error = error as? NIOSSHError {
            if error.type == .tcpShutdown { return .connectionClosed(host: host, details: String(describing: error)) }
            return .protocolError(host: host, details: String(describing: error))
        }
        let description = String(describing: error)
        if description.contains("getaddrinfo") || description.contains("nodename nor servname") {
            return .hostUnreachable(host: host, port: port, reason: .cannotResolve)
        }
        return .protocolError(host: host, details: description)
    }

    /// Maps a failed direct-tcpip channel open.
    static func mapChannelOpen(_ error: any Error, via: String, target: String, port: Int) -> SSHTunnelError {
        if let error = error as? SSHTunnelError { return error }
        if let error = error as? NIOSSHError, error.type == .channelSetupRejected {
            let text = String(describing: error)
            let reason: String
            if text.contains("Reason: 1 ") {
                reason = "Administratively prohibited (code 1): \(text)"
            } else if text.contains("Reason: 2 ") {
                reason = "Connect failed (code 2): \(target):\(port) is unreachable or unknown from \(via). \(text)"
            } else {
                reason = text
            }
            return .forwardingRefused(via: via, target: target, port: port, reason: reason)
        }
        return map(error, host: via, port: port)
    }

    /// SOCKS reply code for an error opening an upstream channel.
    static func socksReply(for error: any Error) -> SOCKS5ServerHandshake.Reply {
        if let error = error as? NIOSSHError, error.type == .channelSetupRejected {
            let text = String(describing: error)
            if text.contains("Reason: 1 ") { return .notAllowed }
            if text.contains("Reason: 2 ") { return .hostUnreachable }
            return .generalFailure
        }
        if let error = error as? SSHTunnelError {
            switch error {
            case .forwardingRefused(_, _, _, let reason):
                return reason.hasPrefix("Administratively") ? .notAllowed : .hostUnreachable
            default:
                return .networkUnreachable
            }
        }
        return .generalFailure
    }
}
