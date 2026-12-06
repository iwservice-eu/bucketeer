import AppKit
import BucketeerAccounts
import BucketeerCore
import BucketeerSSH
import Foundation

/// The SSH tunnel of one account (UX spec 9.7): started lazily on first use, one per account, shared by
/// windows and transfers. Wraps `SSHTunnel` and mirrors its state for the sidebar and window subtitle.
@MainActor @Observable
final class AccountTunnel {
    let accountID: UUID
    /// The configuration the running tunnel uses (includes host keys trusted while connecting).
    private(set) var configuration: SSHTunnelConfiguration
    private(set) var state: SSHTunnelState = .disconnected
    /// Set once the local SOCKS listener runs; stays the same across reconnects of the same `SSHTunnel`.
    private(set) var socksPort: Int?

    @ObservationIgnored private(set) var sshTunnel: SSHTunnel?
    @ObservationIgnored private var startTask: Task<Int, any Error>?
    @ObservationIgnored private var observer: Task<Void, Never>?
    @ObservationIgnored private var presentedChangedKey: String?
    @ObservationIgnored private var wakeObserver: (any NSObjectProtocol)?
    @ObservationIgnored let sessionSecrets = SSHSessionSecrets()

    init(accountID: UUID, configuration: SSHTunnelConfiguration) {
        self.accountID = accountID
        self.configuration = configuration
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.reconnectAfterWake() }
        }
    }

    // MARK: Presentation helpers

    var hops: [SSHHop] { configuration.hops }
    var firstHost: String { configuration.hops.first?.host ?? "" }

    /// `bastion.example.com` or `bastion.example.com +1` (chain).
    var viaLabel: String {
        configuration.hops.count > 1 ? "\(firstHost) +\(configuration.hops.count - 1)" : firstHost
    }

    /// VoiceOver / tooltip: `Connected through SSH tunnel bastion.example.com` (`…through 2 SSH hosts`).
    var accessibilityDescription: String {
        configuration.hops.count > 1
            ? String(localized: "Connected through \(configuration.hops.count) SSH hosts")
            : String(localized: "Connected through SSH tunnel \(firstHost)")
    }

    var isBusy: Bool {
        switch state {
        case .connecting, .reconnecting: true
        default: false
        }
    }

    var failure: SSHTunnelFailure? {
        if case .failed(let failure) = state { return failure }
        return nil
    }

    // MARK: Lifecycle

    /// Starts the tunnel if needed and returns the SOCKS port. While (re)connecting the port is returned
    /// right away — requests wait inside the SOCKS listener for the tunnel.
    func ensureStarted() async throws -> Int {
        if let startTask { return try await startTask.value }
        // Authentication problems, a locked agent, a declined or changed host key wait for an explicit
        // Reconnect (spec 9.7); a request made after a transient failure tries again.
        if case .failed(let failure) = state, !failure.error.isRetryable { throw failure.error }
        if sshTunnel != nil, let port = socksPort {
            switch state {
            case .connected, .connecting, .reconnecting: return port
            case .failed, .disconnected: break
            }
        }
        return try await start()
    }

    private func start() async throws -> Int {
        if let startTask { return try await startTask.value }
        let tunnel = sshTunnel ?? makeTunnel()
        let task = Task<Int, any Error> { @MainActor in
            self.prepareSandboxAccess()
            do {
                return try await tunnel.start()
            } catch {
                self.handleStartFailure(error)
                throw error
            }
        }
        startTask = task
        defer { startTask = nil }
        let port = try await task.value
        socksPort = port
        return port
    }

    private func makeTunnel() -> SSHTunnel {
        let model = AppModel.shared
        let folderAccess = model.folderAccess
        let accountID = accountID
        let credentials = KeychainSSHCredentialSource(
            accountID: accountID, secrets: model.secrets, sessionSecrets: sessionSecrets,
            keyFolder: { try? folderAccess.url(for: .sshKeys) },
            passphrasePrompt: { prompt in await PassphrasePrompt.ask(prompt) })
        let trust = AccountHostKeyTrust(accountID: accountID)
        let tunnel = SSHTunnel(configuration: configuration, credentials: credentials, hostKeyTrust: trust)
        sshTunnel = tunnel
        observe(tunnel)
        return tunnel
    }

    private func observe(_ tunnel: SSHTunnel) {
        observer?.cancel()
        observer = Task { [weak self] in
            let updates = await tunnel.stateUpdates()
            for await state in updates {
                guard let self, !Task.isCancelled else { return }
                let previous = self.state
                self.state = state
                if case .connected = state {
                    switch previous {
                    case .failed, .reconnecting:
                        AppModel.shared.session(self.accountID)?.tunnelDidReconnect()
                    default: break
                    }
                }
                if case .failed(let failure) = state { self.handleFailure(failure.error) }
                if case .connected = state { self.presentedChangedKey = nil }
            }
        }
    }

    /// Manual `Reconnect` (sidebar popover, Settings, Go ▸ Reconnect): also after failures that are
    /// never retried automatically.
    func reconnect() {
        presentedChangedKey = nil
        if let tunnel = sshTunnel, socksPort != nil, case .reconnecting = state {
            Task { await tunnel.reconnect() }
            return
        }
        Task { _ = try? await start() }
    }

    private func reconnectAfterWake() {
        guard let tunnel = sshTunnel else { return }
        switch state {
        case .reconnecting: Task { await tunnel.reconnect() }
        case .failed(let failure) where failure.error.isRetryable: Task { await tunnel.reconnect() }
        default: break
        }
    }

    /// Closes the SSH connections and the SOCKS listener.
    func stop() async {
        observer?.cancel()
        observer = nil
        startTask?.cancel()
        let tunnel = sshTunnel
        sshTunnel = nil
        socksPort = nil
        state = .disconnected
        await tunnel?.stop()
    }

    /// Stops without waiting (account removed).
    func shutdown() {
        if let wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver) }
        wakeObserver = nil
        sessionSecrets.removeAll(accountID: accountID)
        Task { await stop() }
    }

    /// Replaces the configuration. A new `SSHTunnel` is made on next use (the SOCKS port changes).
    func update(configuration newConfiguration: SSHTunnelConfiguration) async {
        guard newConfiguration != configuration else { return }
        configuration = newConfiguration
        if sshTunnel != nil { await stop() }
    }

    /// A host key was trusted while connecting: keep the mirror in sync so persisting it doesn't restart the tunnel.
    func noteTrusted(_ key: SSHTrustedHostKey, hopID: UUID) {
        if let index = configuration.hops.firstIndex(where: { $0.id == hopID }) {
            configuration.hops[index].trustedHostKey = key
        }
    }

    /// The underlying tunnel's own error for a failed request (forwarding refused, tunnel down), if any.
    func diagnose() async -> SSHTunnelError? {
        guard let tunnel = sshTunnel else { return nil }
        if let forwarding = await tunnel.lastForwardingError { return forwarding }
        if case .failed(let failure) = await tunnel.state { return failure.error }
        return nil
    }

    // MARK: Failures

    private func prepareSandboxAccess() {
        // Agent sockets outside the container need the folder grant to be active (spec 9.8).
        if configuration.hops.contains(where: { if case .agent = $0.authentication { true } else { false } }) {
            _ = try? AppModel.shared.folderAccess.url(for: .sshAgentSocket)
        }
        if configuration.hops.contains(where: { if case .privateKey(_, nil) = $0.authentication { true } else { false } }) {
            _ = try? AppModel.shared.folderAccess.url(for: .sshKeys)
        }
    }

    private func handleStartFailure(_ error: any Error) {
        if let error = error as? SSHTunnelError { handleFailure(error) }
    }

    private func handleFailure(_ error: SSHTunnelError) {
        switch error {
        case .wrongPassphrase:
            // Ask again next time instead of reusing the rejected passphrase.
            sessionSecrets.removeAll(accountID: accountID)
        case .hostKeyChanged(let host, let port, let expected, let received):
            let token = "\(host):\(port):\(received.fingerprintSHA256)"
            guard presentedChangedKey != token else { return }
            presentedChangedKey = token
            Task { await self.presentChangedKey(host: host, port: port, expected: expected, received: received) }
        default:
            break
        }
    }

    private func presentChangedKey(host: String, port: Int, expected: SSHTrustedHostKey, received: SSHHostKeyInfo) async {
        let accountName = AppModel.shared.account(accountID)?.name ?? ""
        let decision = await HostKeyChangedPrompt.ask(host: host, port: port, accountName: accountName,
                                                      expected: expected, received: received)
        guard decision == .replace else { return }
        guard var account = AppModel.shared.account(accountID), var tunnel = account.sshTunnel,
              let index = tunnel.hops.firstIndex(where: { $0.host == host && $0.port == port }) else { return }
        tunnel.hops[index].trustedHostKey = SSHTrustedHostKey(received)
        account.sshTunnel = tunnel
        try? AppModel.shared.update(account)
        presentedChangedKey = nil
        if let session = AppModel.shared.session(accountID) {
            await session.applyTunnelConfiguration()
            await session.refreshBuckets()
        }
    }
}

/// Asks the user about unknown host keys (sheet) and stores trusted keys in the account's hop.
struct AccountHostKeyTrust: SSHHostKeyTrustDelegate {
    let accountID: UUID

    func shouldTrust(_ request: SSHHostKeyTrustRequest) async -> Bool {
        await HostKeyTrustPrompt.ask(request, accountName: AppModel.shared.account(accountID)?.name)
    }

    func didTrust(_ key: SSHTrustedHostKey, for request: SSHHostKeyTrustRequest) async {
        await MainActor.run {
            let model = AppModel.shared
            model.session(accountID)?.tunnel?.noteTrusted(key, hopID: request.hopID)
            guard var account = model.account(accountID), var tunnel = account.sshTunnel,
                  let index = tunnel.hops.firstIndex(where: { $0.id == request.hopID }) else { return }
            tunnel.hops[index].trustedHostKey = key
            account.sshTunnel = tunnel
            try? model.update(account)
        }
    }
}

/// `HTTPTransport` that starts the account's tunnel on first use and sends through its SOCKS port.
final class TunneledTransport: HTTPTransport, @unchecked Sendable {
    let tunnel: AccountTunnel
    let trust: PinnedTrustDelegate
    let account: Account
    private let lock = NSLock()
    private var inner: (port: Int, parts: AccountSessionParts)?

    init(tunnel: AccountTunnel, account: Account, trust: PinnedTrustDelegate) {
        self.tunnel = tunnel
        self.account = account
        self.trust = trust
    }

    /// The session pieces for the current SOCKS port (starts the tunnel).
    func sessionParts() async throws -> AccountSessionParts {
        let port = try await tunnel.ensureStarted()
        return lock.withLock {
            if let inner, inner.port == port { return inner.parts }
            let configuration = AccountSessionFactory.configuration(socksPort: port)
            let session = URLSession(configuration: configuration, delegate: trust, delegateQueue: nil)
            let parts = AccountSessionParts(transport: URLSessionTransport(session: session), trust: trust,
                                            configuration: configuration)
            inner = (port, parts)
            return parts
        }
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let parts = try await sessionParts()
        do {
            return try await parts.transport.send(request)
        } catch let error as S3ClientError {
            // A refused forward or a dropped tunnel says more than CFNetwork's SOCKS error.
            if error.isCancelled || trust.lastUntrusted != nil { throw error }
            if let tunnelError = await tunnel.diagnose() { throw tunnelError }
            throw error
        }
    }
}

extension SSHTunnelState {
    /// `Connecting via bastion.example.com… (2 of 2)` etc. for the window subtitle; nil when nothing to say.
    func subtitle(via: String) -> String? {
        switch self {
        case .connecting(let hop, let count):
            return count > 1 ? String(localized: "Connecting via \(via)… (\(hop) of \(count))")
                             : String(localized: "Connecting via \(via)…")
        case .reconnecting(let attempt, _):
            return String(localized: "Reconnecting SSH tunnel… (attempt \(attempt))")
        case .failed:
            return String(localized: "SSH tunnel disconnected")
        case .connected, .disconnected:
            return nil
        }
    }
}

extension AccountTunnel {
    /// Stops every running tunnel, waiting up to a second (app quit).
    static func stopAllForTermination() {
        let tunnels = AppModel.shared.sessions.values.compactMap { $0.tunnel?.sshTunnel }
        guard !tunnels.isEmpty else { return }
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            await withTaskGroup(of: Void.self) { group in
                for tunnel in tunnels { group.addTask { await tunnel.stop() } }
            }
            done.signal()
        }
        _ = done.wait(timeout: .now() + 1)
    }
}
