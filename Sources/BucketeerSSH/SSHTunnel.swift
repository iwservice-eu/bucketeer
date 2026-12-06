import Foundation
import NIOCore
import NIOPosix
import NIOSSH

/// Lifecycle of a tunnel (UX spec 9.7).
public enum SSHTunnelState: Sendable, Equatable {
    /// Not started, or stopped.
    case disconnected
    /// Initial connection; `hop` is 1-based (`Connecting via bastion… (2 of 2)`).
    case connecting(hop: Int, of: Int)
    case connected
    /// Automatic reconnection after a drop; `attempt` is 1-based.
    case reconnecting(attempt: Int, lastError: SSHTunnelError?)
    /// Gave up (or a non-retryable error). Needs a manual `reconnect()`.
    case failed(SSHTunnelFailure)
}

public struct SSHTunnelFailure: Sendable, Equatable, Error {
    /// 0-based hop where it failed (nil when not hop-specific).
    public var hopIndex: Int?
    public var host: String?
    public var error: SSHTunnelError
}

/// Progress of the hop-by-hop connection (Test Connection stages).
public enum SSHHopEvent: Sendable, Equatable {
    case connecting(hopIndex: Int, host: String)
    case connected(SSHHopSummary)
    case failed(hopIndex: Int, host: String, error: SSHTunnelError)
}

public struct SSHHopSummary: Sendable, Equatable {
    public var hopIndex: Int
    public var host: String
    public var port: Int
    public var username: String
    /// `key id_ed25519`, nil for password.
    public var authenticationSummary: String?
    public var hostKey: SSHHostKeyInfo?
    /// The host key was trusted during this connection.
    public var hostKeyNewlyTrusted: Bool

    /// `connected to bastion.example.com as deploy (key id_ed25519)`
    public var message: String {
        var text = "connected to \(host) as \(username)"
        if let authenticationSummary { text += " (\(authenticationSummary))" }
        return text
    }
}

/// An SSH tunnel (one per account): a chain of SSH connections (ProxyJump) plus a local SOCKS5 server
/// on 127.0.0.1 whose CONNECT requests become `direct-tcpip` channels through the last hop.
///
/// The SOCKS port stays the same across reconnects, so a `URLSession` configured once keeps working.
/// Call `stop()` when done — it closes the listener and the SSH connections.
public actor SSHTunnel {
    public nonisolated let id = UUID()
    public private(set) var configuration: SSHTunnelConfiguration
    public private(set) var state: SSHTunnelState = .disconnected {
        didSet { if state != oldValue { broadcast(state) } }
    }
    /// The last error opening a forwarded channel (e.g. `forwardingRefused` for the S3 endpoint).
    public private(set) var lastForwardingError: SSHTunnelError?
    /// Summaries of the hops of the current connection.
    public private(set) var hopSummaries: [SSHHopSummary] = []

    private let credentials: any SSHCredentialSource
    private let trustDelegate: any SSHHostKeyTrustDelegate
    private let options: SSHTunnelOptions
    private let eventLoop: any EventLoop
    private var socksServer: SOCKS5Server?
    private var hopChannels: [any Channel] = []
    private var generation = 0
    private var reconnectTask: Task<Void, Never>?
    private var observers: [UUID: AsyncStream<SSHTunnelState>.Continuation] = [:]
    private var waiters: [UUID: CheckedContinuation<any Channel, any Error>] = [:]
    private var stopped = false

    public init(configuration: SSHTunnelConfiguration,
                credentials: any SSHCredentialSource,
                hostKeyTrust: any SSHHostKeyTrustDelegate,
                options: SSHTunnelOptions = SSHTunnelOptions(),
                eventLoopGroup: any EventLoopGroup = MultiThreadedEventLoopGroup.singleton) {
        self.configuration = configuration
        self.credentials = credentials
        self.trustDelegate = hostKeyTrust
        self.options = options
        self.eventLoop = eventLoopGroup.next()
    }

    // MARK: Public API

    /// Local SOCKS5 port, once started.
    public var socksPort: Int? { socksServer?.port }

    /// A stream of state changes, starting with the current state.
    public func stateUpdates() -> AsyncStream<SSHTunnelState> {
        let (stream, continuation) = AsyncStream<SSHTunnelState>.makeStream(bufferingPolicy: .bufferingNewest(32))
        let token = UUID()
        observers[token] = continuation
        continuation.yield(state)
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeObserver(token) }
        }
        return stream
    }

    /// Connects all hops and starts the SOCKS listener. Returns the SOCKS port.
    /// Does not retry: a failure leaves the tunnel `failed` (use `reconnect()`).
    @discardableResult
    public func start(progress: (@Sendable (SSHHopEvent) -> Void)? = nil) async throws(SSHTunnelError) -> Int {
        stopped = false
        try configuration.validate()
        if socksServer == nil {
            do {
                socksServer = try await SOCKS5Server.start(on: eventLoop, connector: TunnelConnector(tunnel: WeakTunnelRef(self)))
            } catch {
                throw SSHTunnelError.protocolError(host: "127.0.0.1", details: "Can’t start the local SOCKS proxy: \(error)")
            }
        }
        if case .connected = state, !hopChannels.isEmpty { return socksServer?.port ?? 0 }
        reconnectTask?.cancel()
        reconnectTask = nil
        do {
            try await establish(progress: progress, reconnectAttempt: nil)
        } catch {
            failTunnel(error)
            throw error.error
        }
        return socksServer?.port ?? 0
    }

    /// Closes the SSH connections and the SOCKS listener.
    public func stop() async {
        stopped = true
        reconnectTask?.cancel()
        reconnectTask = nil
        generation += 1
        closeHops()
        if let socksServer {
            await socksServer.close()
            self.socksServer = nil
        }
        failWaiters(SSHTunnelError.stopped)
        state = .disconnected
    }

    /// Manual `Reconnect` (or after wake / network change): retries immediately, then with backoff.
    public func reconnect() {
        guard !stopped else { return }
        startReconnectLoop(lastError: nil, immediate: true)
    }

    /// Opens and closes a forwarded channel to check that the last hop can reach `host:port`
    /// (Test Connection: `<last host> refused to forward to minio.internal:9000`).
    public func probeForwarding(host: String, port: Int) async throws(SSHTunnelError) {
        do {
            let channel = try await openForwardedChannel(host: host, port: port)
            try? await channel.close()
        } catch let error as SSHTunnelError {
            throw error
        } catch {
            throw SSHTunnelError.protocolError(host: host, details: String(describing: error))
        }
    }

    /// A `URLSessionConfiguration` routed through this tunnel (nil until started).
    public func urlSessionConfiguration(base: URLSessionConfiguration = .ephemeral) -> URLSessionConfiguration? {
        guard let port = socksPort else { return nil }
        return SSHTunnelProxy.configuration(socksPort: port, base: base)
    }

    // MARK: Connection

    private func establish(progress: (@Sendable (SSHHopEvent) -> Void)?, reconnectAttempt: Int?) async throws(SSHTunnelFailure) {
        generation += 1
        let currentGeneration = generation
        closeHops()
        var channels: [any Channel] = []
        var summaries: [SSHHopSummary] = []
        let hops = configuration.hops
        for (index, hop) in hops.enumerated() {
            if reconnectAttempt == nil { state = .connecting(hop: index + 1, of: hops.count) }
            progress?(.connecting(hopIndex: index, host: hop.host))
            do {
                let (channel, summary) = try await connectHop(index: index, parent: channels.last)
                channels.append(channel)
                summaries.append(summary)
                progress?(.connected(summary))
            } catch {
                progress?(.failed(hopIndex: index, host: hop.host, error: error))
                for channel in channels.reversed() { channel.close(promise: nil) }
                throw SSHTunnelFailure(hopIndex: index, host: hop.host, error: error)
            }
            if stopped || currentGeneration != generation {
                for channel in channels.reversed() { channel.close(promise: nil) }
                throw SSHTunnelFailure(hopIndex: nil, host: nil, error: .stopped)
            }
        }
        hopChannels = channels
        hopSummaries = summaries
        for channel in channels {
            channel.closeFuture.whenComplete { [weak self] _ in
                Task { await self?.hopClosed(generation: currentGeneration) }
            }
        }
        state = .connected
        resumeWaiters(with: channels.last!)
    }

    private func connectHop(index: Int, parent: (any Channel)?) async throws(SSHTunnelError) -> (any Channel, SSHHopSummary) {
        let hop = configuration.hops[index]
        let authentication = try await prepareAuthentication(for: hop, index: index)
        let descriptor = HopDescriptor(index: index, count: configuration.hops.count, hop: hop,
                                       reachedThrough: index > 0 ? configuration.hops[index - 1].host : nil)
        let presented = LockedBox<SSHHostKeyInfo?>(nil)
        let newlyTrusted = LockedBox<SSHTrustedHostKey?>(nil)
        let handshake = LockedBox<EventLoopFuture<Void>?>(nil)
        let offered = LockedBox<Int>(0)
        let trustDelegate = self.trustDelegate
        let timeout = TimeAmount.milliseconds(Int64(options.handshakeTimeout * 1000))

        let install: @Sendable (any Channel, Bool) throws -> Void = { channel, isChild in
            let promise = channel.eventLoop.makePromise(of: Void.self)
            handshake.value = promise.futureResult
            let watcher = HopHandshakeHandler(promise: promise, host: hop.host, timeout: timeout)
            let validator = HopHostKeyValidator(descriptor: descriptor, trustDelegate: trustDelegate, watcher: watcher,
                                                presented: presented, newlyTrusted: newlyTrusted)
            let boundWatcher = NIOLoopBound(watcher, eventLoop: channel.eventLoop)
            // The handshake timeout doesn't run while the agent waits for the user to approve a signature.
            let userAuth = HopUserAuthDelegate(username: hop.username, host: hop.host, authentication: authentication,
                                               offered: offered) { signing in
                if signing { boundWatcher.value.pauseTimeout() } else { boundWatcher.value.resumeTimeout() }
            }
            let ssh = NIOSSHHandler(role: .client(.init(userAuthDelegate: userAuth, serverAuthDelegate: validator)),
                                    allocator: channel.allocator, inboundChildChannelInitializer: nil)
            let sync = channel.pipeline.syncOperations
            if isChild { try sync.addHandler(SSHChannelDataWrapper()) }
            try sync.addHandler(ssh)
            try sync.addHandler(watcher)
        }

        let channel: any Channel
        if let parent {
            let via = configuration.hops[index - 1].host
            do {
                channel = try await Self.openDirectTCPIP(over: parent, host: hop.host, port: hop.port) { child in
                    try install(child, true)
                }.get()
            } catch {
                recordTrust(newlyTrusted.value, hopIndex: index)
                throw SSHErrorMapper.mapChannelOpen(error, via: via, target: hop.host, port: hop.port)
            }
        } else {
            let options = self.options
            let bootstrap = ClientBootstrap(group: eventLoop)
                .connectTimeout(.milliseconds(Int64(options.connectTimeout * 1000)))
                .channelOption(ChannelOptions.socketOption(.tcp_nodelay), value: 1)
                .channelOption(ChannelOptions.socketOption(.so_keepalive), value: 1)
                .channelOption(ChannelOptions.socket(IPPROTO_TCP, TCP_KEEPALIVE), value: Int32(options.keepAliveIdle))
                .channelOption(ChannelOptions.socket(IPPROTO_TCP, TCP_KEEPINTVL), value: Int32(options.keepAliveInterval))
                .channelOption(ChannelOptions.socket(IPPROTO_TCP, TCP_KEEPCNT), value: Int32(options.keepAliveCount))
                .channelInitializer { channel in
                    channel.eventLoop.makeCompletedFuture { try install(channel, false) }
                }
            do {
                channel = try await bootstrap.connect(host: hop.host, port: hop.port).get()
            } catch {
                throw SSHErrorMapper.map(error, host: hop.host, port: hop.port)
            }
        }

        do {
            guard let future = handshake.value else {
                throw SSHTunnelError.protocolError(host: hop.host, details: "SSH handler wasn’t installed")
            }
            try await future.get()
        } catch {
            channel.close(promise: nil)
            recordTrust(newlyTrusted.value, hopIndex: index)
            let mapped = SSHErrorMapper.map(error, host: hop.host, port: hop.port)
            // sshd drops the connection after MaxAuthTries rejected keys (agents with many keys).
            if case .agent = authentication, case .connectionClosed = mapped, offered.value > 1 {
                throw .authenticationRejected(host: hop.host, username: hop.username, method: .agent, keyCount: offered.value)
            }
            throw mapped
        }
        recordTrust(newlyTrusted.value, hopIndex: index)
        let summary = SSHHopSummary(hopIndex: index, host: hop.host, port: hop.port, username: hop.username,
                                    authenticationSummary: authentication.summary(acceptedIndex: offered.value - 1),
                                    hostKey: presented.value,
                                    hostKeyNewlyTrusted: newlyTrusted.value != nil)
        return (channel, summary)
    }

    private func recordTrust(_ key: SSHTrustedHostKey?, hopIndex: Int) {
        guard let key, configuration.hops.indices.contains(hopIndex) else { return }
        configuration.hops[hopIndex].trustedHostKey = key
    }

    private func prepareAuthentication(for hop: SSHHop, index: Int) async throws(SSHTunnelError) -> PreparedAuthentication {
        switch hop.authentication {
        case .password:
            let password: String?
            do {
                password = try await credentials.password(for: hop, index: index)
            } catch {
                throw .passwordMissing(host: hop.host, username: hop.username)
            }
            guard let password else { throw .passwordMissing(host: hop.host, username: hop.username) }
            return .password(password)

        case .privateKey(let path, let bookmark):
            let data: Data
            do {
                data = try await credentials.privateKeyData(at: path, bookmark: bookmark, hop: hop, index: index)
            } catch {
                throw .keyFileUnreadable(path: path, details: error.localizedDescription)
            }
            var passphrase: String?
            if SSHPrivateKeyParser.inspect(data).isEncrypted {
                passphrase = try? await credentials.passphrase(forKeyAt: path, hop: hop, index: index)
                if passphrase == nil {
                    // Still parse: unsupported key types are reported before asking for a passphrase.
                    do throws(SSHKeyFileError) {
                        _ = try SSHPrivateKeyParser.parse(data, passphrase: nil)
                    } catch {
                        throw Self.mapKeyError(error, path: path)
                    }
                }
            }
            do throws(SSHKeyFileError) {
                let key = try SSHPrivateKeyParser.parse(data, passphrase: passphrase)
                return .privateKey(key.userAuthKey, keyFile: path)
            } catch {
                throw Self.mapKeyError(error, path: path)
            }

        case .agent(let socket, let fingerprint):
            guard let path = socket.resolvedPath() else {
                throw .agentUnavailable(socketPath: nil, details: "SSH_AUTH_SOCK is not set")
            }
            let identities: [SSHAgentIdentity]
            do {
                identities = try await SSHAgentClient(socketPath: path).identities()
            } catch {
                throw .agentUnavailable(socketPath: path, details: String(describing: error))
            }
            guard !identities.isEmpty else { throw .agentHasNoKeys(socketPath: path) }
            var candidates = identities
            if let fingerprint {
                candidates = candidates.filter { $0.fingerprintSHA256 == fingerprint }
                guard !candidates.isEmpty else {
                    throw .agentNoUsableKeys(socketPath: path, details: "the agent doesn’t have the key \(fingerprint)")
                }
            }
            let usable = candidates.filter(\.isUsableForAuthentication)
            guard !usable.isEmpty else {
                let types = Set(candidates.map { $0.algorithm?.displayName ?? $0.algorithmName }).sorted().joined(separator: ", ")
                throw .agentNoUsableKeys(socketPath: path, details: "the agent only has keys Bucketeer can’t use (\(types)) — use an Ed25519, ECDSA or RSA key")
            }
            return .agent(socketPath: path, keys: usable.map { identity in
                PreparedAuthentication.AgentKey(key: identity.externalKey(socketPath: path),
                                                label: identity.comment.isEmpty ? identity.fingerprintSHA256 : identity.comment)
            })
        }
    }

    static func mapKeyError(_ error: SSHKeyFileError, path: String) -> SSHTunnelError {
        switch error {
        case .passphraseRequired: return .passphraseRequired(keyFile: path)
        case .wrongPassphrase: return .wrongPassphrase(keyFile: path)
        case .unsupportedKeyType(let algorithm): return .unsupportedKeyType(keyFile: path, algorithm: algorithm)
        case .unknownKeyType(let name): return .invalidKeyFile(path: path, details: "unknown key type \(name)")
        case .unsupportedFormat(let message): return .invalidKeyFile(path: path, details: message)
        case .unsupportedCipher(let cipher): return .invalidKeyFile(path: path, details: "the cipher \(cipher) isn’t supported")
        case .invalidFormat(let message): return .invalidKeyFile(path: path, details: message)
        }
    }

    /// Opens a `direct-tcpip` channel on the SSH connection running in `sshChannel`.
    nonisolated static func openDirectTCPIP(over sshChannel: any Channel, host: String, port: Int,
                                            initializer: @escaping @Sendable (any Channel) throws -> Void) -> EventLoopFuture<any Channel> {
        let loop = sshChannel.eventLoop
        return loop.flatSubmit {
            let promise = loop.makePromise(of: (any Channel).self)
            do {
                let handler = try sshChannel.pipeline.syncOperations.handler(type: NIOSSHHandler.self)
                let originator = try SocketAddress(ipAddress: "127.0.0.1", port: 0)
                let type = SSHChannelType.directTCPIP(.init(targetHost: host, targetPort: port, originatorAddress: originator))
                handler.createChannel(promise, channelType: type) { child, _ in
                    child.eventLoop.makeCompletedFuture { try initializer(child) }
                }
            } catch {
                promise.fail(error)
            }
            return promise.futureResult
        }
    }

    /// A forwarded byte stream to `host:port` through the last hop (waits while reconnecting).
    func openForwardedChannel(host: String, port: Int) async throws -> any Channel {
        let last = try await readyLastHop()
        let via = configuration.hops.last?.host ?? "SSH host"
        do {
            let channel = try await Self.openDirectTCPIP(over: last, host: host, port: port) { child in
                try child.syncOptions?.setOption(ChannelOptions.allowRemoteHalfClosure, value: true)
                try child.pipeline.syncOperations.addHandler(SSHChannelDataWrapper())
            }.get()
            lastForwardingError = nil
            return channel
        } catch {
            let mapped = SSHErrorMapper.mapChannelOpen(error, via: via, target: host, port: port)
            lastForwardingError = mapped
            throw mapped
        }
    }

    private func readyLastHop() async throws -> any Channel {
        switch state {
        case .connected:
            if let last = hopChannels.last { return last }
        case .failed(let failure):
            throw failure.error
        case .disconnected:
            throw SSHTunnelError.stopped
        case .connecting, .reconnecting:
            break
        }
        let token = UUID()
        let wait = options.channelWaitTimeout
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(wait))
            await self?.timeoutWaiter(token)
        }
        return try await withCheckedThrowingContinuation { continuation in
            waiters[token] = continuation
        }
    }

    // MARK: Lifecycle

    private func hopClosed(generation closedGeneration: Int) {
        guard closedGeneration == generation, !stopped, case .connected = state else { return }
        let host = hopChannels.isEmpty ? "SSH host" : (configuration.hops.first?.host ?? "SSH host")
        closeHops()
        startReconnectLoop(lastError: .connectionClosed(host: host, details: "An SSH connection in the chain was closed."),
                           immediate: false)
    }

    private func startReconnectLoop(lastError: SSHTunnelError?, immediate: Bool) {
        reconnectTask?.cancel()
        reconnectTask = Task { [weak self] in
            await self?.reconnectLoop(lastError: lastError, immediate: immediate)
        }
    }

    private func reconnectLoop(lastError: SSHTunnelError?, immediate: Bool) async {
        var last = lastError
        var delays = options.reconnectDelays
        if immediate { delays.insert(0, at: 0) }
        for (attempt, delay) in delays.enumerated() {
            state = .reconnecting(attempt: attempt + 1, lastError: last)
            if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
            if Task.isCancelled || stopped { return }
            do {
                try await establish(progress: nil, reconnectAttempt: attempt + 1)
                return
            } catch {
                if Task.isCancelled || stopped { return }
                last = error.error
                if !error.error.isRetryable {
                    failTunnel(error)
                    return
                }
            }
        }
        failTunnel(SSHTunnelFailure(hopIndex: nil, host: configuration.hops.first?.host,
                                    error: last ?? .connectionClosed(host: configuration.hops.first?.host ?? "", details: "Reconnect failed")))
    }

    private func failTunnel(_ failure: SSHTunnelFailure) {
        closeHops()
        if failure.error == .stopped { return }
        state = .failed(failure)
        failWaiters(failure.error)
    }

    private func closeHops() {
        for channel in hopChannels.reversed() { channel.close(promise: nil) }
        hopChannels = []
    }

    private func broadcast(_ state: SSHTunnelState) {
        for continuation in observers.values { continuation.yield(state) }
    }

    private func removeObserver(_ token: UUID) {
        observers[token] = nil
    }

    private func resumeWaiters(with channel: any Channel) {
        let pending = waiters
        waiters = [:]
        for continuation in pending.values { continuation.resume(returning: channel) }
    }

    private func failWaiters(_ error: any Error) {
        let pending = waiters
        waiters = [:]
        for continuation in pending.values { continuation.resume(throwing: error) }
    }

    private func timeoutWaiter(_ token: UUID) {
        guard let continuation = waiters.removeValue(forKey: token) else { return }
        let error: SSHTunnelError
        if case .reconnecting(_, let last) = state, let last { error = last } else {
            error = .connectionClosed(host: configuration.hops.first?.host ?? "SSH host", details: "The SSH tunnel isn’t connected.")
        }
        continuation.resume(throwing: error)
    }
}

final class WeakTunnelRef: @unchecked Sendable {
    weak var tunnel: SSHTunnel?
    init(_ tunnel: SSHTunnel) { self.tunnel = tunnel }
}

/// SOCKS upstream = direct-tcpip channel through the tunnel's last hop.
struct TunnelConnector: SOCKSUpstreamConnector {
    let tunnel: WeakTunnelRef

    func openChannel(host: String, port: Int, on eventLoop: any EventLoop) -> EventLoopFuture<any Channel> {
        let promise = eventLoop.makePromise(of: (any Channel).self)
        let reference = tunnel
        promise.completeWithTask {
            guard let tunnel = reference.tunnel else { throw SSHTunnelError.stopped }
            return try await tunnel.openForwardedChannel(host: host, port: port)
        }
        return promise.futureResult
    }

    func reply(for error: any Error) -> SOCKS5ServerHandshake.Reply {
        SSHErrorMapper.socksReply(for: error)
    }
}
