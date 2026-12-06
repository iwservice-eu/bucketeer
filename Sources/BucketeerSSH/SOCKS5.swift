import Foundation
import NIOCore
import NIOPosix

/// Pure SOCKS5 (RFC 1928) server-side handshake parser: no authentication, CONNECT only.
public struct SOCKS5ServerHandshake: Sendable, Equatable {
    public enum Reply: UInt8, Sendable {
        case succeeded = 0x00
        case generalFailure = 0x01
        case notAllowed = 0x02
        case networkUnreachable = 0x03
        case hostUnreachable = 0x04
        case connectionRefused = 0x05
        case ttlExpired = 0x06
        case commandNotSupported = 0x07
        case addressTypeNotSupported = 0x08
    }

    public enum Address: Sendable, Equatable {
        case ipv4(String)
        case ipv6(String)
        case domain(String)

        public var host: String {
            switch self {
            case .ipv4(let value), .ipv6(let value), .domain(let value): return value
            }
        }
    }

    public struct ConnectRequest: Sendable, Equatable {
        public var address: Address
        public var port: Int
    }

    public enum Event: Sendable, Equatable {
        /// Need more bytes.
        case needMoreData
        /// Send these bytes to the client and continue.
        case reply([UInt8])
        /// Client asked to CONNECT; open the upstream channel, then send `connectReply(_:)`.
        case connect(ConnectRequest)
        /// Protocol error: send the bytes (if any) and close.
        case fail([UInt8], reason: String)
    }

    enum State: Sendable, Equatable {
        case greeting
        case request
        case connecting
        case failed
    }

    private(set) var state: State = .greeting
    private var buffer: [UInt8] = []

    public init() {}

    /// Feeds bytes; returns the events produced (call again with empty input to drain).
    public mutating func feed(_ bytes: [UInt8]) -> [Event] {
        buffer += bytes
        var events: [Event] = []
        while true {
            let event = step()
            if event == .needMoreData { break }
            events.append(event)
            if case .fail = event { break }
            if case .connect = event { break }
        }
        return events
    }

    /// Bytes received after the CONNECT request (to forward once connected).
    public mutating func takeRemainingBytes() -> [UInt8] {
        defer { buffer = [] }
        return buffer
    }

    private mutating func step() -> Event {
        switch state {
        case .greeting:
            guard buffer.count >= 2 else { return .needMoreData }
            guard buffer[0] == 0x05 else {
                state = .failed
                return .fail([], reason: "Unsupported SOCKS version \(buffer[0])")
            }
            let methodCount = Int(buffer[1])
            guard buffer.count >= 2 + methodCount else { return .needMoreData }
            let methods = buffer[2..<2 + methodCount]
            buffer.removeFirst(2 + methodCount)
            guard methods.contains(0x00) else {
                state = .failed
                return .fail([0x05, 0xFF], reason: "Client doesn't offer 'no authentication'")
            }
            state = .request
            return .reply([0x05, 0x00])

        case .request:
            guard buffer.count >= 4 else { return .needMoreData }
            guard buffer[0] == 0x05 else {
                state = .failed
                return .fail(Self.replyBytes(.generalFailure), reason: "Bad request version")
            }
            let command = buffer[1]
            let addressType = buffer[3]
            let address: Address
            var length: Int
            switch addressType {
            case 0x01:
                length = 4 + 4 + 2
                guard buffer.count >= length else { return .needMoreData }
                address = .ipv4(buffer[4..<8].map(String.init).joined(separator: "."))
            case 0x03:
                guard buffer.count >= 5 else { return .needMoreData }
                let nameLength = Int(buffer[4])
                length = 5 + nameLength + 2
                guard buffer.count >= length else { return .needMoreData }
                address = .domain(String(decoding: buffer[5..<5 + nameLength], as: UTF8.self))
            case 0x04:
                length = 4 + 16 + 2
                guard buffer.count >= length else { return .needMoreData }
                let groups = stride(from: 4, to: 20, by: 2).map { String(format: "%x", Int(buffer[$0]) << 8 | Int(buffer[$0 + 1])) }
                address = .ipv6(groups.joined(separator: ":"))
            default:
                state = .failed
                return .fail(Self.replyBytes(.addressTypeNotSupported), reason: "Unsupported address type \(addressType)")
            }
            let port = Int(buffer[length - 2]) << 8 | Int(buffer[length - 1])
            buffer.removeFirst(length)
            guard command == 0x01 else {
                state = .failed
                return .fail(Self.replyBytes(.commandNotSupported), reason: "Unsupported command \(command)")
            }
            state = .connecting
            return .connect(ConnectRequest(address: address, port: port))

        case .connecting, .failed:
            return .needMoreData
        }
    }

    /// Reply with bound address 0.0.0.0:0.
    public static func replyBytes(_ reply: Reply) -> [UInt8] {
        [0x05, reply.rawValue, 0x00, 0x01, 0, 0, 0, 0, 0, 0]
    }
}

/// Opens upstream connections for the SOCKS server. The returned channel carries raw bytes
/// (ByteBuffer in/out) and must live on `eventLoop`.
protocol SOCKSUpstreamConnector: Sendable {
    func openChannel(host: String, port: Int, on eventLoop: any EventLoop) -> EventLoopFuture<any Channel>
    func reply(for error: any Error) -> SOCKS5ServerHandshake.Reply
}

/// Handles one SOCKS client connection until the upstream is glued in.
final class SOCKS5ServerHandler: ChannelInboundHandler, RemovableChannelHandler {
    typealias InboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer

    private var handshake = SOCKS5ServerHandshake()
    private let connector: any SOCKSUpstreamConnector
    private var pending: [ByteBuffer] = []
    private var connecting = false

    init(connector: any SOCKSUpstreamConnector) {
        self.connector = connector
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var buffer = unwrapInboundIn(data)
        if connecting {
            pending.append(buffer)
            return
        }
        let bytes = buffer.readBytes(length: buffer.readableBytes) ?? []
        for event in handshake.feed(bytes) {
            switch event {
            case .needMoreData:
                break
            case .reply(let reply):
                context.writeAndFlush(wrapOutboundOut(context.channel.allocator.buffer(bytes: reply)), promise: nil)
            case .fail(let reply, _):
                if reply.isEmpty {
                    context.close(promise: nil)
                } else {
                    let channel = context.channel
                    context.writeAndFlush(wrapOutboundOut(context.channel.allocator.buffer(bytes: reply))).whenComplete { _ in
                        channel.close(promise: nil)
                    }
                }
                return
            case .connect(let request):
                connecting = true
                let leftover = handshake.takeRemainingBytes()
                if !leftover.isEmpty { pending.append(context.channel.allocator.buffer(bytes: leftover)) }
                startConnect(request, context: context)
                return
            }
        }
    }

    private func startConnect(_ request: SOCKS5ServerHandshake.ConnectRequest, context: ChannelHandlerContext) {
        let inbound = context.channel
        let loop = context.eventLoop
        let connector = self.connector
        let boundContext = NIOLoopBound(context, eventLoop: loop)
        let boundSelf = NIOLoopBound(self, eventLoop: loop)
        connector.openChannel(host: request.address.host, port: request.port, on: loop)
            .hop(to: loop)
            .whenComplete { result in
                let context = boundContext.value
                let handler = boundSelf.value
                switch result {
                case .success(let upstream):
                    guard inbound.isActive else {
                        upstream.close(promise: nil)
                        return
                    }
                    handler.glue(upstream: upstream, context: context)
                case .failure(let error):
                    let reply = connector.reply(for: error)
                    let bytes = SOCKS5ServerHandshake.replyBytes(reply)
                    context.writeAndFlush(handler.wrapOutboundOut(inbound.allocator.buffer(bytes: bytes))).whenComplete { _ in
                        inbound.close(promise: nil)
                    }
                }
            }
    }

    private func glue(upstream: any Channel, context: ChannelHandlerContext) {
        let inbound = context.channel
        let (ours, theirs) = GlueHandler.matchedPair()
        do {
            try upstream.pipeline.syncOperations.addHandler(theirs)
            try inbound.pipeline.syncOperations.addHandler(ours)
        } catch {
            upstream.close(promise: nil)
            inbound.close(promise: nil)
            return
        }
        let reply = SOCKS5ServerHandshake.replyBytes(.succeeded)
        context.write(wrapOutboundOut(inbound.allocator.buffer(bytes: reply)), promise: nil)
        context.flush()
        let buffered = pending
        pending = []
        for buffer in buffered { upstream.write(buffer, promise: nil) }
        upstream.flush()
        context.pipeline.syncOperations.removeHandler(context: context, promise: nil)
    }

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        context.close(promise: nil)
    }
}

/// Local SOCKS5 listener bound to 127.0.0.1 on an ephemeral port.
final class SOCKS5Server: Sendable {
    let channel: any Channel
    var port: Int { channel.localAddress?.port ?? 0 }

    private init(channel: any Channel) {
        self.channel = channel
    }

    static func start(on eventLoop: any EventLoop, connector: any SOCKSUpstreamConnector,
                      host: String = "127.0.0.1", port: Int = 0) async throws -> SOCKS5Server {
        let channel = try await ServerBootstrap(group: eventLoop)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelOption(ChannelOptions.socketOption(.tcp_nodelay), value: 1)
            .childChannelOption(ChannelOptions.allowRemoteHalfClosure, value: true)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandler(SOCKS5ServerHandler(connector: connector))
                }
            }
            .bind(host: host, port: port)
            .get()
        return SOCKS5Server(channel: channel)
    }

    func close() async {
        try? await channel.close()
    }
}

/// Pairs two channels so bytes flow both ways with backpressure (from swift-nio-ssh's example).
final class GlueHandler: ChannelDuplexHandler {
    typealias InboundIn = NIOAny
    typealias OutboundIn = NIOAny
    typealias OutboundOut = NIOAny

    private var partner: GlueHandler?
    private var context: ChannelHandlerContext?
    private var pendingRead = false

    private init() {}

    static func matchedPair() -> (GlueHandler, GlueHandler) {
        let first = GlueHandler()
        let second = GlueHandler()
        first.partner = second
        second.partner = first
        return (first, second)
    }

    private func partnerWrite(_ data: NIOAny) { context?.write(data, promise: nil) }
    private func partnerFlush() { context?.flush() }
    private func partnerWriteEOF() { context?.close(mode: .output, promise: nil) }
    private func partnerCloseFull() { context?.close(promise: nil) }
    private func partnerBecameWritable() {
        if pendingRead {
            pendingRead = false
            context?.read()
        }
    }
    private var partnerWritable: Bool { context?.channel.isWritable ?? false }

    func handlerAdded(context: ChannelHandlerContext) {
        self.context = context
        if context.channel.isWritable { partner?.partnerBecameWritable() }
    }

    func handlerRemoved(context: ChannelHandlerContext) {
        self.context = nil
        self.partner = nil
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) { partner?.partnerWrite(data) }
    func channelReadComplete(context: ChannelHandlerContext) { partner?.partnerFlush() }
    func channelInactive(context: ChannelHandlerContext) { partner?.partnerCloseFull() }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if let event = event as? ChannelEvent, case .inputClosed = event {
            partner?.partnerWriteEOF()
        }
    }

    func errorCaught(context: ChannelHandlerContext, error: any Error) { partner?.partnerCloseFull() }

    func channelWritabilityChanged(context: ChannelHandlerContext) {
        if context.channel.isWritable { partner?.partnerBecameWritable() }
    }

    func read(context: ChannelHandlerContext) {
        if let partner, partner.partnerWritable {
            context.read()
        } else {
            pendingRead = true
        }
    }
}
