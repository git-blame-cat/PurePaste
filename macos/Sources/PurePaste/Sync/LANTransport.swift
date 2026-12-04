import Foundation
import Network
import NIOCore
import NIOHTTP1
import NIOTransportServices
import NIOWebSocket
import Security

public struct LANHTTPRequest: @unchecked Sendable {
    public let head: HTTPRequestHead
    public let body: Data
    public let remoteEndpoint: NWEndpoint?
    /// TLS 握手中客户端叶证书的 SPKI SHA-256；v2 成员路由必须与 sync_peers 固定值一致。
    public let tlsPeerPin: String?
}

public struct LANWebSocketHelloSnapshot: Sendable {
    public let payload: Data
    public let latestSeq: Int64?

    public init(payload: Data, latestSeq: Int64?) {
        self.payload = payload
        self.latestSeq = latestSeq
    }
}

public struct LANWebSocketUpgrade: @unchecked Sendable {
    public let clientKey: String
    public let peerId: String
    public let helloSnapshot: @Sendable () -> LANWebSocketHelloSnapshot
    public let onText: (@Sendable (Data) async -> Void)?
    public let onClose: (@Sendable (Bool) -> Void)?

    public init(
        clientKey: String,
        peerId: String,
        helloSnapshot: @escaping @Sendable () -> LANWebSocketHelloSnapshot,
        onText: (@Sendable (Data) async -> Void)? = nil,
        onClose: (@Sendable (Bool) -> Void)? = nil
    ) {
        self.clientKey = clientKey
        self.peerId = peerId
        self.helloSnapshot = helloSnapshot
        self.onText = onText
        self.onClose = onClose
    }
}

public struct LANHTTPResponse: @unchecked Sendable {
    public let status: HTTPResponseStatus
    public var headers: HTTPHeaders
    public let body: Data
    public let afterSend: (@Sendable () -> Void)?
    public let tlsPeerPin: String?
    public let webSocketUpgrade: LANWebSocketUpgrade?
    /// 仅由已完成成员 SPKI pin + v2 HMAC 校验的应用层路由写入。
    /// 传输层不会从可伪造请求头或 HTTP 状态码推断认证身份。
    public let authenticatedPeerId: String?

    public init(
        status: HTTPResponseStatus,
        headers: HTTPHeaders = HTTPHeaders(),
        body: Data = Data(),
        afterSend: (@Sendable () -> Void)? = nil,
        tlsPeerPin: String? = nil,
        webSocketUpgrade: LANWebSocketUpgrade? = nil,
        authenticatedPeerId: String? = nil
    ) {
        self.status = status
        self.headers = headers
        self.body = body
        self.afterSend = afterSend
        self.tlsPeerPin = tlsPeerPin
        self.webSocketUpgrade = webSocketUpgrade
        self.authenticatedPeerId = authenticatedPeerId
    }

    public static func json(status: HTTPResponseStatus = .ok, body: Data) -> LANHTTPResponse {
        var headers = HTTPHeaders()
        headers.add(name: "Content-Type", value: "application/json")
        return .init(status: status, headers: headers, body: body)
    }

    /// 应用层通过成员 pin/HMAC 后显式标记响应。pair 路由不得调用此方法。
    public func authenticated(peerId: String) -> LANHTTPResponse {
        precondition(!peerId.isEmpty)
        return .init(
            status: status,
            headers: headers,
            body: body,
            afterSend: afterSend,
            tlsPeerPin: tlsPeerPin,
            webSocketUpgrade: webSocketUpgrade,
            authenticatedPeerId: peerId
        )
    }

    public static func webSocket(
        request: LANHTTPRequest, hello: Data,
        onText: (@Sendable (Data) async -> Void)? = nil,
        onClose: (@Sendable (Bool) -> Void)? = nil
    ) -> LANHTTPResponse {
        let peerId = request.head.headers.first(name: "X-Device-Id") ?? ""
        let response = webSocket(
            request: request,
            peerId: peerId,
            helloSnapshot: { hello },
            onText: onText,
            onClose: onClose
        )
        // 兼容旧调用面，但旧 overload 的 peer id 来自请求头，不能建立认证事实。
        return .init(
            status: response.status,
            headers: response.headers,
            body: response.body,
            afterSend: response.afterSend,
            tlsPeerPin: response.tlsPeerPin,
            webSocketUpgrade: response.webSocketUpgrade
        )
    }

    /// `helloSnapshot` 会在服务器的 WebSocket 串行边界内执行。认证层传入已绑定的
    /// peer id，并在闭包中读取 cursor 快照，即可保证订阅登记、快照、首帧入队和
    /// 后续广播严格有序，避免握手期间的事件丢窗。
    public static func webSocket(
        request: LANHTTPRequest,
        peerId: String,
        helloSnapshot: @escaping @Sendable () -> Data,
        onText: (@Sendable (Data) async -> Void)? = nil,
        onClose: (@Sendable (Bool) -> Void)? = nil
    ) -> LANHTTPResponse {
        guard request.head.headers.first(name: "Upgrade")?.lowercased() == "websocket",
              request.head.headers.first(name: "Connection")?.lowercased().contains("upgrade") == true,
              request.head.headers.first(name: "Sec-WebSocket-Version") == "13",
              let key = request.head.headers.first(name: "Sec-WebSocket-Key"),
              Data(base64Encoded: key)?.count == 16,
              !peerId.isEmpty else {
            return .json(status: .badRequest, body: ProtocolV2.protocolError(code: "invalid_websocket_upgrade", message: "WebSocket Upgrade 无效"))
        }
        return .init(
            status: .switchingProtocols,
            webSocketUpgrade: .init(
                clientKey: key,
                peerId: peerId,
                helloSnapshot: { .init(payload: helloSnapshot(), latestSeq: nil) },
                onText: onText,
                onClose: onClose
            ),
            authenticatedPeerId: peerId
        )
    }

    public static func webSocket(
        request: LANHTTPRequest,
        peerId: String,
        helloSnapshotWithCursor: @escaping @Sendable () -> LANWebSocketHelloSnapshot,
        onText: (@Sendable (Data) async -> Void)? = nil,
        onClose: (@Sendable (Bool) -> Void)? = nil
    ) -> LANHTTPResponse {
        guard request.head.headers.first(name: "Upgrade")?.lowercased() == "websocket",
              request.head.headers.first(name: "Connection")?.lowercased().contains("upgrade") == true,
              request.head.headers.first(name: "Sec-WebSocket-Version") == "13",
              let key = request.head.headers.first(name: "Sec-WebSocket-Key"),
              Data(base64Encoded: key)?.count == 16,
              !peerId.isEmpty else {
            return .json(status: .badRequest, body: ProtocolV2.protocolError(code: "invalid_websocket_upgrade", message: "WebSocket Upgrade 无效"))
        }
        return .init(
            status: .switchingProtocols,
            webSocketUpgrade: .init(
                clientKey: key,
                peerId: peerId,
                helloSnapshot: helloSnapshotWithCursor,
                onText: onText,
                onClose: onClose
            ),
            authenticatedPeerId: peerId
        )
    }
}

private final class PeerCertificateBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: SecCertificate?
    func setIfEmpty(_ value: SecCertificate) { lock.withLock { if stored == nil { stored = value } } }
    var value: SecCertificate? { lock.withLock { stored } }
}

private final class LANServerConnectionContext: @unchecked Sendable {
    private let lock = NSLock()
    private var peerPin: String?
    private var remoteEndpoint: NWEndpoint?

    init(remoteEndpoint: NWEndpoint?) {
        self.remoteEndpoint = remoteEndpoint
    }

    func establish(peerPin: String, remoteEndpoint: NWEndpoint?) {
        lock.withLock {
            self.peerPin = peerPin
            if let remoteEndpoint { self.remoteEndpoint = remoteEndpoint }
        }
    }

    func snapshot() -> (peerPin: String?, remoteEndpoint: NWEndpoint?) {
        lock.withLock { (peerPin, remoteEndpoint) }
    }
}

private final class LANServerTLSMetadataHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer

    private let connection: NWConnection
    private let connectionContext: LANServerConnectionContext
    private let allowedInterfaceTypes: [NWInterface.InterfaceType]

    init(
        connection: NWConnection,
        connectionContext: LANServerConnectionContext,
        allowedInterfaceTypes: [NWInterface.InterfaceType]
    ) {
        self.connection = connection
        self.connectionContext = connectionContext
        self.allowedInterfaceTypes = allowedInterfaceTypes
    }

    func channelActive(context: ChannelHandlerContext) {
        guard allowedInterfaceTypes.contains(where: { connection.currentPath?.usesInterfaceType($0) == true }) else {
            context.close(promise: nil)
            return
        }
        do {
            guard let metadata = try context.channel.getMetadataSync(
                definition: NWProtocolTLS.definition
            ) as? NWProtocolTLS.Metadata,
            let pin = Self.peerCertificatePin(metadata) else {
                context.close(promise: nil)
                return
            }
            connectionContext.establish(
                peerPin: pin,
                remoteEndpoint: connection.currentPath?.remoteEndpoint ?? connection.endpoint
            )
            context.fireChannelActive()
        } catch {
            context.fireErrorCaught(error)
            context.close(promise: nil)
        }
    }

    private static func peerCertificatePin(_ metadata: NWProtocolTLS.Metadata) -> String? {
        let certificate = PeerCertificateBox()
        _ = sec_protocol_metadata_access_peer_certificate_chain(metadata.securityProtocolMetadata) { value in
            certificate.setIfEmpty(sec_certificate_copy_ref(value).takeRetainedValue())
        }
        return certificate.value.flatMap { try? SyncCrypto.certificateSPKIPin($0) }
    }
}

private final class LANHTTPServerChannelHandler: ChannelInboundHandler, RemovableChannelHandler, @unchecked Sendable {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart
    typealias ApplicationHandler = @Sendable (LANHTTPRequest) async -> LANHTTPResponse
    typealias AuthenticatedHandler = @Sendable (LANHTTPRequest, LANHTTPResponse) -> Void

    private let applicationHandler: ApplicationHandler
    private let authenticatedHandler: AuthenticatedHandler
    private let connectionContext: LANServerConnectionContext
    private let maximumBodyBytes = max(
        ProtocolV2.eventBatchLimit,
        ProtocolV2.blobChunkBytes + 64 * 1_024
    )
    private var requestHead: HTTPRequestHead?
    private var requestBody = Data()
    private var precomputedUpgradeRejection: LANHTTPResponse?
    private var pendingUpgrade: LANWebSocketUpgrade?
    private var responding = false

    init(
        connectionContext: LANServerConnectionContext,
        applicationHandler: @escaping ApplicationHandler,
        authenticatedHandler: @escaping AuthenticatedHandler
    ) {
        self.connectionContext = connectionContext
        self.applicationHandler = applicationHandler
        self.authenticatedHandler = authenticatedHandler
    }

    func prepareUpgrade(_ head: HTTPRequestHead, channel: Channel) -> EventLoopFuture<HTTPHeaders?> {
        let promise = channel.eventLoop.makePromise(of: HTTPHeaders?.self)
        guard let request = makeRequest(head: head, body: Data()) else {
            promise.fail(URLError(.secureConnectionFailed))
            return promise.futureResult
        }
        Task { [weak self] in
            guard let self else {
                promise.fail(URLError(.cancelled))
                return
            }
            let response = await applicationHandler(request)
            channel.eventLoop.execute { [weak self] in
                guard let self else {
                    promise.fail(URLError(.cancelled))
                    return
                }
                guard response.status == .switchingProtocols,
                      let upgrade = response.webSocketUpgrade else {
                    precomputedUpgradeRejection = response
                    promise.succeed(nil)
                    return
                }
                pendingUpgrade = upgrade
                authenticatedHandler(request, response)
                var headers = response.headers
                headers.replaceOrAdd(name: "X-PurePaste-Protocol", value: "2")
                promise.succeed(headers)
            }
        }
        return promise.futureResult
    }

    func takePendingUpgrade() -> LANWebSocketUpgrade? {
        defer { pendingUpgrade = nil }
        return pendingUpgrade
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard !responding else { return }
        switch unwrapInboundIn(data) {
        case .head(let head):
            guard requestHead == nil else {
                writeResponse(
                    .json(
                        status: .badRequest,
                        body: ProtocolV2.protocolError(code: "invalid_http", message: "不支持请求流水线")
                    ),
                    context: context
                )
                return
            }
            requestHead = head
            requestBody.removeAll(keepingCapacity: true)
        case .body(let buffer):
            guard requestBody.count + buffer.readableBytes <= maximumBodyBytes else {
                writeResponse(
                    .json(
                        status: .payloadTooLarge,
                        body: ProtocolV2.protocolError(code: "request_too_large", message: "请求体过大")
                    ),
                    context: context
                )
                return
            }
            requestBody.append(contentsOf: buffer.readableBytesView)
        case .end:
            guard let head = requestHead else {
                writeResponse(
                    .json(
                        status: .badRequest,
                        body: ProtocolV2.protocolError(code: "invalid_http", message: "HTTP 请求无效")
                    ),
                    context: context
                )
                return
            }
            if let response = precomputedUpgradeRejection {
                precomputedUpgradeRejection = nil
                finish(request: makeRequest(head: head, body: requestBody), response: response, context: context)
                return
            }
            guard let request = makeRequest(head: head, body: requestBody) else {
                writeResponse(
                    .json(
                        status: .unauthorized,
                        body: ProtocolV2.protocolError(code: "tls_peer_certificate_required", message: "缺少对端设备证书")
                    ),
                    context: context
                )
                return
            }
            let eventLoop = context.eventLoop
            let loopBoundContext = context.loopBound
            Task { [weak self] in
                guard let self else { return }
                let response = await applicationHandler(request)
                eventLoop.execute { [weak self] in
                    let context = loopBoundContext.value
                    self?.finish(request: request, response: response, context: context)
                }
            }
        }
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        // Upgrade 被应用层拒绝时，NIO 会先把该错误向后传递，再把原 HTTP 请求交还。
        // 保留连接，让预计算的 v2 JSON 响应由 channelRead(.end) 正常发出。
        if error is NIOWebSocketUpgradeError { return }
        context.close(promise: nil)
    }

    private func makeRequest(head: HTTPRequestHead, body: Data) -> LANHTTPRequest? {
        let peer = connectionContext.snapshot()
        guard let pin = peer.peerPin else { return nil }
        return LANHTTPRequest(
            head: head,
            body: body,
            remoteEndpoint: peer.remoteEndpoint,
            tlsPeerPin: pin
        )
    }

    private func finish(
        request: LANHTTPRequest?,
        response: LANHTTPResponse,
        context: ChannelHandlerContext
    ) {
        if let request, response.status.code < 400 {
            authenticatedHandler(request, response)
        }
        writeResponse(response, context: context)
    }

    private func writeResponse(_ response: LANHTTPResponse, context: ChannelHandlerContext) {
        guard !responding else { return }
        responding = true
        var headers = response.headers
        headers.replaceOrAdd(name: "X-PurePaste-Protocol", value: "2")
        headers.replaceOrAdd(name: "Content-Length", value: String(response.body.count))
        headers.replaceOrAdd(name: "Connection", value: "close")
        let head = HTTPResponseHead(version: .http1_1, status: response.status, headers: headers)
        context.write(wrapOutboundOut(.head(head)), promise: nil)
        if !response.body.isEmpty {
            var body = context.channel.allocator.buffer(capacity: response.body.count)
            body.writeBytes(response.body)
            context.write(wrapOutboundOut(.body(.byteBuffer(body))), promise: nil)
        }
        let loopBoundContext = context.loopBound
        context.writeAndFlush(wrapOutboundOut(.end(nil))).whenComplete { result in
            let context = loopBoundContext.value
            if case .success = result { response.afterSend?() }
            context.close(promise: nil)
        }
    }
}

private final class LANWebSocketServerFrameHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = WebSocketFrame
    typealias OutboundOut = WebSocketFrame

    private let sink: LANOrderedWebSocketTextSink?
    private let onTerminated: @Sendable (Bool) -> Void
    private var heartbeat: RepeatedTask?
    private var lastPong = NIODeadline.now()
    private var completed = false
    private var resumeOnClose = true

    init(
        onText: (@Sendable (Data) async -> Void)?,
        onTerminated: @escaping @Sendable (Bool) -> Void
    ) {
        sink = onText.map { LANOrderedWebSocketTextSink(handler: $0) }
        self.onTerminated = onTerminated
    }

    func handlerAdded(context: ChannelHandlerContext) {
        let loopBoundContext = context.loopBound
        heartbeat = context.eventLoop.scheduleRepeatedTask(
            initialDelay: .seconds(15),
            delay: .seconds(15)
        ) { [weak self] _ in
            guard let self, !completed else { return }
            let context = loopBoundContext.value
            guard NIODeadline.now().uptimeNanoseconds - lastPong.uptimeNanoseconds < 45_000_000_000 else {
                resumeOnClose = true
                context.close(promise: nil)
                return
            }
            context.writeAndFlush(
                wrapOutboundOut(Self.frame(opcode: .ping, payload: Data())),
                promise: nil
            )
        }
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let frame = unwrapInboundIn(data)
        guard frame.fin, frame.maskKey != nil else {
            close(context: context, code: 1002, reason: "invalid_frame", resume: true)
            return
        }
        var payload = frame.unmaskedData
        let bytes = Data(payload.readBytes(length: payload.readableBytes) ?? [])
        switch frame.opcode {
        case .text:
            if sink?.yield(bytes) == false {
                close(context: context, code: 1013, reason: "resume_required", resume: true)
            }
        case .ping:
            context.writeAndFlush(
                wrapOutboundOut(Self.frame(opcode: .pong, payload: bytes)),
                promise: nil
            )
        case .pong:
            lastPong = .now()
        case .connectionClose:
            let closeValue = Self.closeReason(bytes)
            let resume = closeValue.code == 1013 || closeValue.reason == "resume_required"
            close(
                context: context,
                code: closeValue.code ?? 1000,
                reason: closeValue.reason.isEmpty ? "closed" : closeValue.reason,
                resume: resume
            )
        default:
            close(context: context, code: 1003, reason: "unsupported_frame", resume: true)
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        complete()
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        resumeOnClose = true
        context.close(promise: nil)
    }

    func handlerRemoved(context: ChannelHandlerContext) {
        complete()
    }

    func prepareForLocalClose(resume: Bool) {
        resumeOnClose = resume
    }

    private func close(
        context: ChannelHandlerContext,
        code: UInt16,
        reason: String,
        resume: Bool
    ) {
        resumeOnClose = resume
        var payload = Data([UInt8(code >> 8), UInt8(code & 0xff)])
        payload.append(Data(reason.utf8))
        let loopBoundContext = context.loopBound
        context.writeAndFlush(
            wrapOutboundOut(Self.frame(opcode: .connectionClose, payload: payload))
        ).whenComplete { _ in
            loopBoundContext.value.close(promise: nil)
        }
    }

    private func complete() {
        guard !completed else { return }
        completed = true
        heartbeat?.cancel()
        heartbeat = nil
        sink?.finish()
        onTerminated(resumeOnClose)
    }

    static func frame(opcode: WebSocketOpcode, payload: Data) -> WebSocketFrame {
        var buffer = ByteBufferAllocator().buffer(capacity: payload.count)
        buffer.writeBytes(payload)
        return WebSocketFrame(fin: true, opcode: opcode, data: buffer)
    }

    private static func closeReason(_ payload: Data) -> (code: UInt16?, reason: String) {
        guard payload.count >= 2 else { return (nil, "") }
        let code = UInt16(payload[payload.startIndex]) << 8
            | UInt16(payload[payload.startIndex + 1])
        let reason = String(data: payload.dropFirst(2), encoding: .utf8) ?? ""
        return (code, reason)
    }
}

private final class LANWebSocketSession: @unchecked Sendable {
    struct PendingFrame: Sendable {
        let payload: Data
        let sequence: Int64?
    }

    let id = UUID()
    let channel: Channel
    let peerId: String
    let handler: LANWebSocketServerFrameHandler
    let onClose: (@Sendable (Bool) -> Void)?
    var broadcastAfterSeq: Int64?
    var queuedFrames: [PendingFrame] = []
    var queuedBytes = 0
    var inFlightBytes = 0
    var readyForBroadcast = false
    var closing = false

    init(
        channel: Channel,
        peerId: String,
        handler: LANWebSocketServerFrameHandler,
        onClose: (@Sendable (Bool) -> Void)?
    ) {
        self.channel = channel
        self.peerId = peerId
        self.handler = handler
        self.onClose = onClose
    }
}

private final class LANWeakWebSocketSessionBox: @unchecked Sendable {
    weak var value: LANWebSocketSession?
}

public final class LANHTTPServer: @unchecked Sendable {
    public typealias Handler = @Sendable (LANHTTPRequest) async -> LANHTTPResponse
    public typealias ReadyHandler = @Sendable (UInt16) -> Void
    public typealias InboundHandler = @Sendable (String, NWEndpoint?) -> Void
    public typealias OutboundDialCancellationHandler = @Sendable (String) -> Void

    private let queue = DispatchQueue(label: "com.purepaste.sync.lan-server", qos: .utility)
    private let eventLoopGroup = NIOTSEventLoopGroup(loopCount: 1, defaultQoS: .utility)
    private let deviceId: String
    private let deviceName: String
    private let spaceId: String
    private let identity: DeviceIdentity
    private let handler: Handler
    private let ready: ReadyHandler
    private let inbound: InboundHandler
    private let cancelOutboundDial: OutboundDialCancellationHandler
    private var listener: NWListener?
    private var generation: UInt64 = 0
    private var connections: [ObjectIdentifier: Channel] = [:]
    private var webSockets: [UUID: LANWebSocketSession] = [:]
    private var allowedInterfaceTypes: [NWInterface.InterfaceType] = [.wifi, .wiredEthernet]

    public init(
        deviceId: String,
        deviceName: String,
        spaceId: String,
        identity: DeviceIdentity,
        handler: @escaping Handler,
        ready: @escaping ReadyHandler,
        inbound: @escaping InboundHandler,
        cancelOutboundDial: @escaping OutboundDialCancellationHandler = { _ in }
    ) {
        self.deviceId = deviceId
        self.deviceName = deviceName
        self.spaceId = spaceId
        self.identity = identity
        self.handler = handler
        self.ready = ready
        self.inbound = inbound
        self.cancelOutboundDial = cancelOutboundDial
    }

    deinit {
        eventLoopGroup.shutdownGracefully(queue: .global(qos: .utility)) { _ in }
    }

    public func start(
        preferredPort: UInt16,
        allowedInterfaceTypes: [NWInterface.InterfaceType] = [.wifi, .wiredEthernet]
    ) throws {
        stop()
        self.allowedInterfaceTypes = allowedInterfaceTypes
        generation &+= 1
        try attempt(port: preferredPort, remaining: 26_001, generation: generation)
    }

    public func stop() {
        generation &+= 1
        listener?.cancel()
        listener = nil
        queue.async { [weak self] in
            guard let self else { return }
            for session in Array(webSockets.values) {
                closeWebSocket(session, code: 1000, reason: "server_stopped", resume: false)
            }
            for channel in connections.values { channel.close(promise: nil) }
            connections.removeAll()
        }
    }

    public func broadcastWebSocketText(_ payload: Data) {
        queue.async { [weak self] in
            guard let self else { return }
            for session in webSockets.values where !session.closing {
                enqueue(payload, sequence: nil, for: session)
            }
        }
    }

    public func broadcastWebSocketText(_ payload: Data, toPeer peerId: String) {
        queue.async { [weak self] in
            guard let self else { return }
            for session in webSockets.values where session.peerId == peerId && !session.closing {
                enqueue(payload, sequence: nil, for: session)
            }
        }
    }

    /// 向唯一的已认证 peer 会话发送控制帧。仅在 NIO channel 的 writeAndFlush
    /// 完成后返回；调用方可据此在 ACK 真正发出后再发布后续业务 intent。
    public func sendWebSocketText(_ payload: Data, toPeer peerId: String) async throws {
        let promise = eventLoopGroup.next().makePromise(of: Void.self)
        queue.async { [weak self] in
            guard let self else {
                promise.fail(URLError(.cancelled))
                return
            }
            guard payload.count <= ProtocolV2.eventBatchLimit else {
                promise.fail(URLError(.dataLengthExceedsMaximum))
                return
            }
            guard let session = self.webSockets.values.first(where: {
                $0.peerId == peerId && !$0.closing && $0.readyForBroadcast
            }) else {
                promise.fail(LANWebSocketTransportError.notConnected)
                return
            }
            self.writeFrame(payload, for: session) { result in
                switch result {
                case .success: promise.succeed(())
                case .failure(let error): promise.fail(error)
                }
            }
        }
        try await promise.futureResult.get()
    }

    public func broadcastWebSocketText(
        _ payload: Data,
        sequence: Int64,
        toPeer peerId: String? = nil
    ) {
        queue.async { [weak self] in
            guard let self else { return }
            for session in webSockets.values where !session.closing {
                guard peerId == nil || session.peerId == peerId else { continue }
                guard session.broadcastAfterSeq.map({ sequence > $0 }) ?? true else { continue }
                enqueue(payload, sequence: sequence, for: session)
            }
        }
    }

    public func closeWebSockets(forPeer peerId: String, resume: Bool = false) {
        queue.async { [weak self] in
            guard let self else { return }
            for session in webSockets.values where session.peerId == peerId {
                closeWebSocket(
                    session,
                    code: resume ? 1013 : 1008,
                    reason: resume ? "resume_required" : "peer_revoked",
                    resume: resume
                )
            }
        }
    }

    public func closeWebSocketsForResume() {
        queue.async { [weak self] in
            guard let self else { return }
            for session in webSockets.values {
                closeWebSocket(session, code: 1013, reason: "resume_required", resume: true)
            }
        }
    }

    private func attempt(port: UInt16, remaining: Int, generation expected: UInt64) throws {
        guard remaining > 0 else { throw POSIXError(.EADDRINUSE) }
        let parameters = try tlsParameters(identity: identity)
        parameters.includePeerToPeer = true
        guard let networkPort = NWEndpoint.Port(rawValue: port) else { throw POSIXError(.EINVAL) }
        let candidate: NWListener
        do {
            candidate = try NWListener(using: parameters, on: networkPort)
        } catch {
            guard Self.isAddressInUse(error) else { throw error }
            let next = port == 49_000 ? 23_000 : port + 1
            try attempt(port: next, remaining: remaining - 1, generation: expected)
            return
        }
        let txt = NWTXTRecord([
            "v": "2",
            "sid": spaceId,
            "did": deviceId,
            "name": deviceName,
            "plat": "macos",
            "port": String(port)
        ])
        candidate.service = .init(
            name: "\(deviceName)-\(deviceId.prefix(6))",
            type: "_purepaste._tcp",
            domain: "local.",
            txtRecord: txt
        )
        candidate.stateUpdateHandler = { [weak self, weak candidate] state in
            guard let self, generation == expected, let candidate else { return }
            switch state {
            case .ready:
                ready(port)
            case .failed(let error):
                candidate.cancel()
                guard generation == expected,
                      case .posix(let code) = error,
                      code == .EADDRINUSE else { return }
                let next = port == 49_000 ? 23_000 : port + 1
                try? attempt(port: next, remaining: remaining - 1, generation: expected)
            default:
                break
            }
        }
        candidate.newConnectionHandler = { [weak self] connection in
            self?.accept(connection, generation: expected)
        }
        listener = candidate
        candidate.start(queue: queue)
    }

    private func accept(_ connection: NWConnection, generation expected: UInt64) {
        guard generation == expected else {
            connection.cancel()
            return
        }
        let connectionContext = LANServerConnectionContext(
            remoteEndpoint: connection.currentPath?.remoteEndpoint ?? connection.endpoint
        )
        let requestHandler = LANHTTPServerChannelHandler(
            connectionContext: connectionContext,
            applicationHandler: handler,
            authenticatedHandler: { [weak self] request, response in
                self?.recordAuthenticatedInbound(request: request, response: response)
            }
        )
        let upgrader = NIOWebSocketServerUpgrader(
            maxFrameSize: 2 * 1_024 * 1_024,
            automaticErrorHandling: true,
            shouldUpgrade: { channel, head in
                requestHandler.prepareUpgrade(head, channel: channel)
            },
            upgradePipelineHandler: { [weak self] channel, _ in
                guard let self,
                      let upgrade = requestHandler.takePendingUpgrade() else {
                    return channel.eventLoop.makeFailedFuture(
                        NIOWebSocketUpgradeError.unsupportedWebSocketTarget
                    )
                }
                return installWebSocket(channel: channel, upgrade: upgrade)
            }
        )
        let upgradeConfiguration: NIOHTTPServerUpgradeSendableConfiguration = (
            upgraders: [upgrader],
            completionHandler: { context in
                context.pipeline.removeHandler(requestHandler, promise: nil)
            }
        )
        let tlsMetadataHandler = LANServerTLSMetadataHandler(
            connection: connection,
            connectionContext: connectionContext,
            allowedInterfaceTypes: allowedInterfaceTypes
        )
        let bootstrap = NIOTSConnectionBootstrap(group: eventLoopGroup)
            .connectTimeout(.seconds(30))

        Task { [weak self] in
            guard let self else {
                connection.cancel()
                return
            }
            do {
                let channel: Channel = try await bootstrap.withExistingNWConnection(connection) { channel in
                    channel.eventLoop.makeCompletedFuture {
                        try channel.pipeline.syncOperations.addHandler(tlsMetadataHandler)
                        try channel.pipeline.syncOperations.configureHTTPServerPipeline(
                            withPipeliningAssistance: false,
                            withServerUpgrade: upgradeConfiguration,
                            withErrorHandling: true
                        )
                        try channel.pipeline.syncOperations.addHandler(requestHandler)
                        return channel
                    }
                }
                queue.async { [weak self] in
                    guard let self, generation == expected else {
                        channel.close(promise: nil)
                        return
                    }
                    let identifier = ObjectIdentifier(channel)
                    self.connections[identifier] = channel
                    channel.closeFuture.whenComplete { [weak self] _ in
                        guard let server = self else { return }
                        server.queue.async {
                            server.connections.removeValue(forKey: identifier)
                        }
                    }
                }
            } catch {
                connection.cancel()
            }
        }
    }

    private func recordAuthenticatedInbound(
        request: LANHTTPRequest,
        response: LANHTTPResponse
    ) {
        let path = request.head.uri.split(separator: "?", maxSplits: 1).first.map(String.init) ?? ""
        guard path.hasPrefix("/v2/"),
              response.status.code < 400,
              request.tlsPeerPin != nil,
              let peerId = response.authenticatedPeerId,
              request.head.headers.first(name: "X-Device-Id") == peerId,
              !peerId.isEmpty else { return }
        cancelOutboundDial(peerId)
        inbound(peerId, request.remoteEndpoint)
    }

    private func installWebSocket(
        channel: Channel,
        upgrade: LANWebSocketUpgrade
    ) -> EventLoopFuture<Void> {
        let promise = channel.eventLoop.makePromise(of: Void.self)
        queue.async { [weak self] in
            guard let self else {
                promise.fail(URLError(.cancelled))
                return
            }
            for old in webSockets.values where old.peerId == upgrade.peerId {
                closeWebSocket(old, code: 1013, reason: "resume_required", resume: true)
            }

            let sessionBox = LANWeakWebSocketSessionBox()
            let frameHandler = LANWebSocketServerFrameHandler(
                onText: upgrade.onText,
                onTerminated: { [weak self] resume in
                    guard let server = self, let session = sessionBox.value else { return }
                    server.queue.async {
                        server.removeWebSocket(session, resume: resume)
                    }
                }
            )
            let session = LANWebSocketSession(
                channel: channel,
                peerId: upgrade.peerId,
                handler: frameHandler,
                onClose: upgrade.onClose
            )
            sessionBox.value = session
            webSockets[session.id] = session

            let hello = upgrade.helloSnapshot()
            session.broadcastAfterSeq = hello.latestSeq
            let helloFrame = LANWebSocketServerFrameHandler.frame(
                opcode: .text,
                payload: hello.payload
            )
            channel.pipeline.addHandler(frameHandler).flatMap {
                channel.writeAndFlush(helloFrame)
            }.whenComplete { [weak self] result in
                guard let self else {
                    promise.fail(URLError(.cancelled))
                    return
                }
                self.queue.async {
                    switch result {
                    case .success:
                        guard !session.closing else {
                            promise.fail(URLError(.cancelled))
                            return
                        }
                        session.readyForBroadcast = true
                        self.flushQueuedFrames(session)
                        promise.succeed(())
                    case .failure(let error):
                        self.removeWebSocket(session, resume: true)
                        promise.fail(error)
                    }
                }
            }
        }
        return promise.futureResult
    }

    private func enqueue(
        _ payload: Data,
        sequence: Int64?,
        for session: LANWebSocketSession
    ) {
        let bytes = payload.count + 14
        guard session.queuedBytes + session.inFlightBytes + bytes <= 4 * 1_024 * 1_024 else {
            closeWebSocket(session, code: 1013, reason: "resume_required", resume: true)
            return
        }
        guard session.readyForBroadcast else {
            session.queuedFrames.append(.init(payload: payload, sequence: sequence))
            session.queuedBytes += bytes
            return
        }
        writeFrame(payload, for: session)
    }

    private func flushQueuedFrames(_ session: LANWebSocketSession) {
        let frames = session.queuedFrames
        session.queuedFrames.removeAll(keepingCapacity: false)
        session.queuedBytes = 0
        for frame in frames where !session.closing {
            if let sequence = frame.sequence,
               let cursor = session.broadcastAfterSeq,
               sequence <= cursor {
                continue
            }
            writeFrame(frame.payload, for: session)
        }
    }

    private func writeFrame(
        _ payload: Data,
        for session: LANWebSocketSession,
        completion: (@Sendable (Result<Void, Error>) -> Void)? = nil
    ) {
        guard !session.closing else {
            completion?(.failure(LANWebSocketTransportError.notConnected))
            return
        }
        let bytes = payload.count + 14
        guard session.queuedBytes + session.inFlightBytes + bytes <= 4 * 1_024 * 1_024 else {
            self.closeWebSocket(session, code: 1013, reason: "resume_required", resume: true)
            completion?(.failure(URLError(.dataLengthExceedsMaximum)))
            return
        }
        session.inFlightBytes += bytes
        session.channel.writeAndFlush(
            LANWebSocketServerFrameHandler.frame(opcode: .text, payload: payload)
        ).whenComplete { [weak self] result in
            guard let self else { return }
            self.queue.async {
                session.inFlightBytes = max(0, session.inFlightBytes - bytes)
                if case .failure = result {
                    self.removeWebSocket(session, resume: true)
                }
                completion?(result)
            }
        }
    }

    private func closeWebSocket(
        _ session: LANWebSocketSession,
        code: UInt16,
        reason: String,
        resume: Bool
    ) {
        guard !session.closing else { return }
        session.closing = true
        session.channel.eventLoop.execute {
            session.handler.prepareForLocalClose(resume: resume)
            var payload = Data([UInt8(code >> 8), UInt8(code & 0xff)])
            payload.append(Data(reason.utf8))
            session.channel.writeAndFlush(
                LANWebSocketServerFrameHandler.frame(
                    opcode: .connectionClose,
                    payload: payload
                )
            ).whenComplete { _ in session.channel.close(promise: nil) }
        }
    }

    private func removeWebSocket(_ session: LANWebSocketSession, resume: Bool) {
        guard webSockets.removeValue(forKey: session.id) != nil else { return }
        session.closing = true
        session.queuedFrames.removeAll()
        session.queuedBytes = 0
        session.onClose?(resume)
        session.channel.close(promise: nil)
    }

    private func tlsParameters(identity: DeviceIdentity) throws -> NWParameters {
        let options = NWProtocolTLS.Options()
        sec_protocol_options_set_min_tls_protocol_version(
            options.securityProtocolOptions,
            .TLSv12
        )
        sec_protocol_options_set_max_tls_protocol_version(
            options.securityProtocolOptions,
            .TLSv13
        )
        let secIdentity = try SyncCrypto.securityIdentity(identity)
        guard let networkIdentity = sec_identity_create(secIdentity) else {
            throw SyncCryptoError.invalidPairingMaterial
        }
        sec_protocol_options_set_local_identity(
            options.securityProtocolOptions,
            networkIdentity
        )
        sec_protocol_options_set_peer_authentication_required(
            options.securityProtocolOptions,
            true
        )
        sec_protocol_options_set_verify_block(
            options.securityProtocolOptions,
            { _, trust, complete in
                let trustRef = sec_trust_copy_ref(trust).takeRetainedValue()
                let chain = SecTrustCopyCertificateChain(trustRef) as? [SecCertificate]
                complete(chain?.isEmpty == false)
            },
            queue
        )
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        return NWParameters(tls: options, tcp: tcp)
    }

    private static func isAddressInUse(_ error: Error) -> Bool {
        if let networkError = error as? NWError,
           case .posix(.EADDRINUSE) = networkError {
            return true
        }
        if let posixError = error as? POSIXError,
           posixError.code == .EADDRINUSE {
            return true
        }
        return false
    }
}
private final class LANHTTPResponseGate: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<LANHTTPResponse, Error>?
    private var continuation: CheckedContinuation<LANHTTPResponse, Error>?

    func wait() async throws -> LANHTTPResponse {
        try await withCheckedThrowingContinuation { continuation in
            let completed = lock.withLock { () -> Result<LANHTTPResponse, Error>? in
                if let result { return result }
                self.continuation = continuation
                return nil
            }
            if let completed { continuation.resume(with: completed) }
        }
    }

    func succeed(_ response: LANHTTPResponse) { finish(.success(response)) }
    func fail(_ error: Error) { finish(.failure(error)) }

    private func finish(_ value: Result<LANHTTPResponse, Error>) {
        let waiting = lock.withLock { () -> CheckedContinuation<LANHTTPResponse, Error>? in
            guard result == nil else { return nil }
            result = value
            defer { continuation = nil }
            return continuation
        }
        waiting?.resume(with: value)
    }
}

private final class LANHTTPClientChannelHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = HTTPClientResponsePart
    typealias OutboundOut = HTTPClientRequestPart

    private let request: HTTPRequestHead
    private let body: Data
    private let gate: LANHTTPResponseGate
    private let activityTimeout: TimeAmount
    private let maximumResponseBytes = max(
        ProtocolV2.eventBatchLimit,
        ProtocolV2.blobChunkBytes + 64 * 1_024
    )
    private var timeoutTask: Scheduled<Void>?
    private var responseHead: HTTPResponseHead?
    private var responseBody = Data()
    private var completed = false

    init(
        request: HTTPRequestHead,
        body: Data,
        gate: LANHTTPResponseGate,
        activityTimeout: TimeAmount
    ) {
        self.request = request
        self.body = body
        self.gate = gate
        self.activityTimeout = activityTimeout
    }

    func channelActive(context: ChannelHandlerContext) {
        armTimeout(context: context)
        write(.head(request), context: context)
        var offset = 0
        while offset < body.count {
            let end = min(body.count, offset + 64 * 1_024)
            var buffer = context.channel.allocator.buffer(capacity: end - offset)
            buffer.writeBytes(body[offset..<end])
            write(.body(.byteBuffer(buffer)), context: context)
            offset = end
        }
        let loopBoundContext = context.loopBound
        let promise = context.eventLoop.makePromise(of: Void.self)
        promise.futureResult.whenComplete { [weak self] result in
            let context = loopBoundContext.value
            switch result {
            case .success:
                self?.armTimeout(context: context)
            case .failure(let error):
                self?.fail(error, context: context)
            }
        }
        context.writeAndFlush(wrapOutboundOut(.end(nil)), promise: promise)
        context.fireChannelActive()
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard !completed else { return }
        armTimeout(context: context)
        switch unwrapInboundIn(data) {
        case .head(let head):
            guard responseHead == nil else {
                fail(URLError(.cannotParseResponse), context: context)
                return
            }
            if let declared = head.headers.first(name: "Content-Length").flatMap(Int.init),
               declared < 0 || declared > maximumResponseBytes {
                fail(URLError(.dataLengthExceedsMaximum), context: context)
                return
            }
            responseHead = head
        case .body(let buffer):
            guard responseBody.count + buffer.readableBytes <= maximumResponseBytes else {
                fail(URLError(.dataLengthExceedsMaximum), context: context)
                return
            }
            responseBody.append(contentsOf: buffer.readableBytesView)
        case .end:
            guard let head = responseHead else {
                fail(URLError(.cannotParseResponse), context: context)
                return
            }
            completed = true
            timeoutTask?.cancel()
            timeoutTask = nil
            gate.succeed(
                LANHTTPResponse(
                    status: head.status,
                    headers: head.headers,
                    body: responseBody
                )
            )
            context.close(promise: nil)
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        if !completed {
            fail(URLError(.networkConnectionLost), context: context)
        }
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        fail(error, context: context)
    }

    private func write(_ part: HTTPClientRequestPart, context: ChannelHandlerContext) {
        let loopBoundContext = context.loopBound
        let promise = context.eventLoop.makePromise(of: Void.self)
        promise.futureResult.whenComplete { [weak self] result in
            let context = loopBoundContext.value
            switch result {
            case .success:
                self?.armTimeout(context: context)
            case .failure(let error):
                self?.fail(error, context: context)
            }
        }
        context.write(wrapOutboundOut(part), promise: promise)
    }

    private func armTimeout(context: ChannelHandlerContext) {
        guard !completed else { return }
        timeoutTask?.cancel()
        let loopBoundContext = context.loopBound
        timeoutTask = context.eventLoop.scheduleTask(in: activityTimeout) { [weak self] in
            guard let self else { return }
            fail(URLError(.timedOut), context: loopBoundContext.value)
        }
    }

    private func fail(_ error: Error, context: ChannelHandlerContext) {
        guard !completed else { return }
        completed = true
        timeoutTask?.cancel()
        timeoutTask = nil
        gate.fail(error)
        context.close(promise: nil)
    }
}

public final class LANHTTPClient: @unchecked Sendable {
    private let eventLoopGroup = NIOTSEventLoopGroup(loopCount: 1, defaultQoS: .utility)
    private let verifyQueue = DispatchQueue(label: "com.purepaste.sync.lan-http-verify", qos: .utility)
    private let localIdentity: sec_identity_t?
    private let activeLock = NSLock()
    private var activeConnections: [String: [UUID: NWConnection]] = [:]

    public init(identity: DeviceIdentity? = nil) {
        if let identity, let value = try? SyncCrypto.securityIdentity(identity) {
            localIdentity = sec_identity_create(value)
        } else {
            localIdentity = nil
        }
    }

    deinit {
        let connections = activeLock.withLock {
            activeConnections.values.flatMap { $0.values }
        }
        for connection in connections { connection.cancel() }
        eventLoopGroup.shutdownGracefully(queue: .global(qos: .utility)) { _ in }
    }

    public func request(
        endpoint: NWEndpoint,
        pinnedSPKI: String?,
        method: HTTPMethod,
        pathAndQuery: String,
        headers: HTTPHeaders,
        body: Data = Data(),
        timeout: Duration = .seconds(30),
        dialKey: String? = nil
    ) async throws -> LANHTTPResponse {
        let tls = NWProtocolTLS.Options()
        let observed = PeerPinBox()
        sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)
        sec_protocol_options_set_max_tls_protocol_version(tls.securityProtocolOptions, .TLSv13)
        if let localIdentity {
            sec_protocol_options_set_local_identity(tls.securityProtocolOptions, localIdentity)
        }
        sec_protocol_options_set_peer_authentication_required(tls.securityProtocolOptions, true)
        sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { _, trust, complete in
            let trustRef = sec_trust_copy_ref(trust).takeRetainedValue()
            guard let chain = SecTrustCopyCertificateChain(trustRef) as? [SecCertificate],
                  let certificate = chain.first,
                  let pin = try? SyncCrypto.certificateSPKIPin(certificate) else {
                complete(false)
                return
            }
            observed.set(pin)
            complete(pinnedSPKI == nil || pin == pinnedSPKI)
        }, verifyQueue)

        var requestHeaders = headers
        requestHeaders.replaceOrAdd(name: "Host", value: "purepaste.local")
        requestHeaders.replaceOrAdd(name: "Content-Length", value: String(body.count))
        requestHeaders.replaceOrAdd(name: "Connection", value: "close")
        let requestHead = HTTPRequestHead(
            version: .http1_1,
            method: method,
            uri: pathAndQuery,
            headers: requestHeaders
        )
        let gate = LANHTTPResponseGate()
        let interval = Self.timeAmount(timeout)
        let responseHandler = LANHTTPClientChannelHandler(
            request: requestHead,
            body: body,
            gate: gate,
            activityTimeout: interval
        )

        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let parameters = NWParameters(tls: tls, tcp: tcp)
        parameters.includePeerToPeer = true
        let connection = NWConnection(to: endpoint, using: parameters)
        let requestId = UUID()
        if let dialKey {
            activeLock.withLock {
                activeConnections[dialKey, default: [:]][requestId] = connection
            }
        }
        defer {
            if let dialKey {
                activeLock.withLock {
                    activeConnections[dialKey]?.removeValue(forKey: requestId)
                    if activeConnections[dialKey]?.isEmpty == true {
                        activeConnections.removeValue(forKey: dialKey)
                    }
                }
            }
        }

        let bootstrap = NIOTSConnectionBootstrap(group: eventLoopGroup)
            .connectTimeout(interval)
        do {
            let channel: Channel = try await bootstrap.withExistingNWConnection(connection) { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHTTPClientHandlers()
                    try channel.pipeline.syncOperations.addHandler(responseHandler)
                    return channel
                }
            }
            let response = try await gate.wait()
            channel.close(promise: nil)
            return LANHTTPResponse(
                status: response.status,
                headers: response.headers,
                body: response.body,
                afterSend: nil,
                tlsPeerPin: observed.value
            )
        } catch {
            connection.cancel()
            throw error
        }
    }

    public func cancelOutstandingRequests(for dialKey: String) {
        let connections = activeLock.withLock {
            activeConnections.removeValue(forKey: dialKey).map { Array($0.values) } ?? []
        }
        for connection in connections { connection.cancel() }
    }

    private static func timeAmount(_ duration: Duration) -> TimeAmount {
        let components = duration.components
        let seconds = max(0, components.seconds)
        let nanosFromSeconds = seconds.multipliedReportingOverflow(by: 1_000_000_000)
        let nanosFromAttoseconds = components.attoseconds / 1_000_000_000
        if nanosFromSeconds.overflow {
            return .nanoseconds(Int64.max)
        }
        let total = nanosFromSeconds.partialValue.addingReportingOverflow(nanosFromAttoseconds)
        return .nanoseconds(total.overflow ? Int64.max : max(1_000_000, total.partialValue))
    }
}
public enum LANWebSocketTransportError: Error, Sendable {
    case invalidPeer
    case localIdentityUnavailable
    case notConnected
    case upgradeRejected(Int)
    case protocolMismatch
    case handshakeTimedOut
}

private final class LANWebSocketUpgradeGate: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<Channel, Error>?
    private var continuation: CheckedContinuation<Channel, Error>?

    func wait() async throws -> Channel {
        try await withCheckedThrowingContinuation { continuation in
            let completed = lock.withLock { () -> Result<Channel, Error>? in
                if let result { return result }
                self.continuation = continuation
                return nil
            }
            if let completed { continuation.resume(with: completed) }
        }
    }

    func succeed(_ channel: Channel) { finish(.success(channel)) }
    func fail(_ error: Error) { finish(.failure(error)) }

    private func finish(_ value: Result<Channel, Error>) {
        let waiting = lock.withLock { () -> CheckedContinuation<Channel, Error>? in
            guard result == nil else { return nil }
            result = value
            defer { continuation = nil }
            return continuation
        }
        waiting?.resume(with: value)
    }
}

private final class LANWebSocketUpgradeRequestHandler: ChannelInboundHandler, RemovableChannelHandler, @unchecked Sendable {
    typealias InboundIn = HTTPClientResponsePart
    typealias OutboundOut = HTTPClientRequestPart

    private let request: HTTPRequestHead
    private let gate: LANWebSocketUpgradeGate
    private var sent = false
    private var timeout: Scheduled<Void>?

    init(request: HTTPRequestHead, gate: LANWebSocketUpgradeGate) {
        self.request = request
        self.gate = gate
    }

    func channelActive(context: ChannelHandlerContext) {
        guard !sent else { context.fireChannelActive(); return }
        sent = true
        context.write(wrapOutboundOut(.head(request)), promise: nil)
        context.writeAndFlush(wrapOutboundOut(.end(nil)), promise: nil)
        let loopBoundContext = context.loopBound
        timeout = context.eventLoop.scheduleTask(in: .seconds(30)) { [weak self] in
            guard let self else { return }
            self.gate.fail(LANWebSocketTransportError.handshakeTimedOut)
            let context = loopBoundContext.value
            context.close(promise: nil)
        }
        context.fireChannelActive()
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let part = unwrapInboundIn(data)
        if case .head(let head) = part, head.status != .switchingProtocols {
            timeout?.cancel()
            gate.fail(LANWebSocketTransportError.upgradeRejected(Int(head.status.code)))
            context.close(promise: nil)
            return
        }
        context.fireChannelRead(data)
    }

    func channelInactive(context: ChannelHandlerContext) {
        timeout?.cancel()
        gate.fail(URLError(.networkConnectionLost))
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        timeout?.cancel()
        gate.fail(error)
        context.close(promise: nil)
    }

    func upgraded() { timeout?.cancel(); timeout = nil }
}

private final class LANOrderedWebSocketTextSink: @unchecked Sendable {
    private let continuation: AsyncStream<Data>.Continuation
    private let task: Task<Void, Never>

    init(handler: @escaping @Sendable (Data) async -> Void) {
        let pair = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingNewest(256))
        continuation = pair.continuation
        task = Task {
            for await payload in pair.stream {
                guard !Task.isCancelled else { break }
                await handler(payload)
            }
        }
    }

    func yield(_ payload: Data) -> Bool {
        switch continuation.yield(payload) {
        case .enqueued: return true
        case .dropped, .terminated: return false
        @unknown default: return false
        }
    }

    func finish() {
        continuation.finish()
        task.cancel()
    }
}

private final class LANWebSocketClientHandler: ChannelDuplexHandler, @unchecked Sendable {
    typealias InboundIn = WebSocketFrame
    typealias OutboundIn = WebSocketFrame
    typealias OutboundOut = WebSocketFrame

    private let sink: LANOrderedWebSocketTextSink
    private let onClosed: @Sendable (Bool) -> Void
    private var heartbeat: RepeatedTask?
    private var lastPong = NIODeadline.now()
    private var completed = false
    private var expectedClosure = false
    private var resumeRequested = false

    init(
        onText: @escaping @Sendable (Data) async -> Void,
        onClosed: @escaping @Sendable (Bool) -> Void
    ) {
        sink = LANOrderedWebSocketTextSink(handler: onText)
        self.onClosed = onClosed
    }

    func handlerAdded(context: ChannelHandlerContext) {
        let loopBoundContext = context.loopBound
        heartbeat = context.eventLoop.scheduleRepeatedTask(
            initialDelay: .seconds(15), delay: .seconds(15)
        ) { [weak self] _ in
            guard let self, !self.completed else { return }
            let context = loopBoundContext.value
            guard NIODeadline.now().uptimeNanoseconds - self.lastPong.uptimeNanoseconds < 45_000_000_000 else {
                self.resumeRequested = true
                context.close(promise: nil)
                return
            }
            context.writeAndFlush(self.wrapOutboundOut(Self.maskedFrame(opcode: .ping)), promise: nil)
        }
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let frame = unwrapInboundIn(data)
        guard frame.fin, frame.maskKey == nil else {
            resumeRequested = true
            context.close(promise: nil)
            return
        }
        var payload = frame.unmaskedData
        let bytes = Data(payload.readBytes(length: payload.readableBytes) ?? [])
        switch frame.opcode {
        case .text:
            guard sink.yield(bytes) else {
                resumeRequested = true
                context.close(promise: nil)
                return
            }
        case .ping:
            context.writeAndFlush(
                wrapOutboundOut(Self.maskedFrame(opcode: .pong, payload: bytes)), promise: nil
            )
        case .pong:
            lastPong = .now()
        case .connectionClose:
            let close = Self.closeReason(bytes)
            resumeRequested = close.code == 1013 || close.reason == "resume_required"
            expectedClosure = !resumeRequested
            context.writeAndFlush(
                wrapOutboundOut(Self.maskedFrame(opcode: .connectionClose, payload: bytes)), promise: nil
            )
            context.close(promise: nil)
        default:
            resumeRequested = true
            context.close(promise: nil)
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        complete(resume: resumeRequested || !expectedClosure)
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        resumeRequested = true
        context.close(promise: nil)
    }

    func handlerRemoved(context: ChannelHandlerContext) { complete(resume: resumeRequested || !expectedClosure) }

    private func complete(resume: Bool) {
        guard !completed else { return }
        completed = true
        heartbeat?.cancel(); heartbeat = nil
        sink.finish()
        onClosed(resume)
    }

    static func maskedFrame(opcode: WebSocketOpcode, payload: Data = Data()) -> WebSocketFrame {
        var data = ByteBufferAllocator().buffer(capacity: payload.count)
        data.writeBytes(payload)
        var generator = SystemRandomNumberGenerator()
        let keyBytes = (0..<4).map { _ in UInt8.random(in: .min ... .max, using: &generator) }
        let maskKey = WebSocketMaskingKey(keyBytes)!
        return WebSocketFrame(
            fin: true,
            opcode: opcode,
            maskKey: maskKey,
            data: data
        )
    }

    private static func closeReason(_ payload: Data) -> (code: UInt16?, reason: String) {
        guard payload.count >= 2 else { return (nil, "") }
        let code = UInt16(payload[payload.startIndex]) << 8 | UInt16(payload[payload.startIndex + 1])
        let reason = String(data: payload.dropFirst(2), encoding: .utf8) ?? ""
        return (code, reason)
    }
}

private struct LANWebSocketReconnectConfiguration: @unchecked Sendable {
    let endpoint: NWEndpoint
    let pinnedSPKI: String
    let headers: HTTPHeaders
    let peerId: String
    let onText: @Sendable (Data) async -> Void
    let onResume: @Sendable () async -> Void
}

private struct LANWebSocketClientSession: @unchecked Sendable {
    let generation: UUID
    let channel: Channel
}

private struct LANWebSocketPendingDial: @unchecked Sendable {
    let generation: UUID
    let connection: NWConnection?
}

/// 基于 Network.framework TLS 的 NIOTS HTTP/1.1 + NIOWebSocket 持久客户端。
/// 每个 peer 只有一个代次；旧代次的关闭回调不会清理或重连新连接。
public final class LANWebSocketClient: @unchecked Sendable {
    public typealias TextHandler = @Sendable (Data) async -> Void
    public typealias ResumeHandler = @Sendable () async -> Void

    private let eventLoopGroup = NIOTSEventLoopGroup(loopCount: 1, defaultQoS: .utility)
    private let verifyQueue = DispatchQueue(label: "com.purepaste.sync.lan-wss-verify", qos: .utility)
    private let localIdentity: sec_identity_t?
    private let lock = NSLock()
    private var generations: [String: UUID] = [:]
    private var sessions: [String: LANWebSocketClientSession] = [:]
    private var pendingDials: [String: LANWebSocketPendingDial] = [:]
    private var configurations: [String: LANWebSocketReconnectConfiguration] = [:]

    public init(identity: DeviceIdentity) {
        localIdentity = (try? SyncCrypto.securityIdentity(identity)).flatMap(sec_identity_create)
    }

    deinit {
        let (channels, dials) = lock.withLock {
            (sessions.values.map(\.channel), pendingDials.values.compactMap(\.connection))
        }
        for channel in channels { channel.close(promise: nil) }
        for dial in dials { dial.cancel() }
        eventLoopGroup.shutdownGracefully(queue: .global(qos: .utility)) { _ in }
    }

    public func connect(
        endpoint: NWEndpoint,
        pinnedSPKI: String,
        headers: HTTPHeaders,
        peerId: String,
        onText: @escaping TextHandler,
        onResume: @escaping ResumeHandler
    ) async throws {
        let configuration = LANWebSocketReconnectConfiguration(
            endpoint: endpoint,
            pinnedSPKI: pinnedSPKI,
            headers: headers,
            peerId: peerId,
            onText: onText,
            onResume: onResume
        )
        try await connect(configuration)
    }

    public func resume(peerId: String) async throws {
        guard let configuration = lock.withLock({ configurations[peerId] }) else {
            throw LANWebSocketTransportError.invalidPeer
        }
        try await connect(configuration)
    }

    public func sendText(_ payload: Data, to peerId: String) async throws {
        guard payload.count <= ProtocolV2.eventBatchLimit else {
            throw URLError(.dataLengthExceedsMaximum)
        }
        guard let channel = lock.withLock({ sessions[peerId]?.channel }) else {
            throw LANWebSocketTransportError.notConnected
        }
        try await channel.writeAndFlush(
            LANWebSocketClientHandler.maskedFrame(opcode: .text, payload: payload)
        ).get()
    }

    public func closePeer(_ peerId: String, resume: Bool = false) {
        let (session, dial) = lock.withLock { () -> (LANWebSocketClientSession?, NWConnection?) in
            generations.removeValue(forKey: peerId)
            let dial = pendingDials.removeValue(forKey: peerId)?.connection
            if !resume { configurations.removeValue(forKey: peerId) }
            return (sessions.removeValue(forKey: peerId), dial)
        }
        dial?.cancel()
        guard let channel = session?.channel else { return }
        let code: UInt16 = resume ? 1013 : 1000
        var payload = Data([UInt8(code >> 8), UInt8(code & 0xff)])
        payload.append(Data((resume ? "resume_required" : "closed").utf8))
        channel.writeAndFlush(
            LANWebSocketClientHandler.maskedFrame(opcode: .connectionClose, payload: payload)
        ).flatMap { channel.close() }.whenFailure { _ in channel.close(promise: nil) }
    }

    public func disconnect(peerId: String, resume: Bool = false) { closePeer(peerId, resume: resume) }

    /// 只取消该 peer 尚未完成握手的 outbound NWConnection，不会触碰由 LANHTTPServer
    /// 持有的 inbound server Channel，也不会误关已经建立的其他 peer 会话。
    public func cancelOutboundDial(for peerId: String) {
        let dial = lock.withLock { () -> NWConnection? in
            guard let pending = pendingDials.removeValue(forKey: peerId) else { return nil }
            if generations[peerId] == pending.generation {
                generations.removeValue(forKey: peerId)
            }
            return pending.connection
        }
        dial?.cancel()
    }

    public func disconnectAll() {
        let peerIds = lock.withLock { Array(Set(sessions.keys).union(pendingDials.keys)) }
        for peerId in peerIds { closePeer(peerId) }
    }

    private func connect(_ configuration: LANWebSocketReconnectConfiguration) async throws {
        guard !configuration.peerId.isEmpty, !configuration.pinnedSPKI.isEmpty else {
            throw LANWebSocketTransportError.invalidPeer
        }
        guard let localIdentity else { throw LANWebSocketTransportError.localIdentityUnavailable }

        let generation = UUID()
        let previous = lock.withLock { () -> (Channel?, NWConnection?) in
            configurations[configuration.peerId] = configuration
            generations[configuration.peerId] = generation
            let oldChannel = sessions.removeValue(forKey: configuration.peerId)?.channel
            let oldDial = pendingDials.removeValue(forKey: configuration.peerId)?.connection
            pendingDials[configuration.peerId] = .init(generation: generation, connection: nil)
            return (oldChannel, oldDial)
        }
        previous.0?.close(promise: nil)
        previous.1?.cancel()

        let gate = LANWebSocketUpgradeGate()
        let observedPin = PeerPinBox()
        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)
        sec_protocol_options_set_max_tls_protocol_version(tls.securityProtocolOptions, .TLSv13)
        sec_protocol_options_set_local_identity(tls.securityProtocolOptions, localIdentity)
        sec_protocol_options_set_peer_authentication_required(tls.securityProtocolOptions, true)
        sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { _, trust, complete in
            let trustRef = sec_trust_copy_ref(trust).takeRetainedValue()
            guard let chain = SecTrustCopyCertificateChain(trustRef) as? [SecCertificate],
                  let certificate = chain.first,
                  let pin = try? SyncCrypto.certificateSPKIPin(certificate) else {
                complete(false)
                return
            }
            observedPin.set(pin)
            complete(pin == configuration.pinnedSPKI)
        }, verifyQueue)

        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let parameters = NWParameters(tls: tls, tcp: tcp)
        parameters.includePeerToPeer = true
        let outboundConnection = NWConnection(to: configuration.endpoint, using: parameters)
        let dialAccepted = lock.withLock { () -> Bool in
            guard pendingDials[configuration.peerId]?.generation == generation else { return false }
            pendingDials[configuration.peerId] = .init(
                generation: generation,
                connection: outboundConnection
            )
            return true
        }
        guard dialAccepted else {
            outboundConnection.cancel()
            throw CancellationError()
        }

        var requestHeaders = configuration.headers
        requestHeaders.replaceOrAdd(name: "Host", value: "purepaste.local")
        requestHeaders.replaceOrAdd(name: "X-PurePaste-Protocol", value: "2")
        requestHeaders.replaceOrAdd(name: "Content-Length", value: "0")
        let request = HTTPRequestHead(
            version: .http1_1,
            method: .GET,
            uri: "/v2/ws",
            headers: requestHeaders
        )
        let requestHandler = LANWebSocketUpgradeRequestHandler(request: request, gate: gate)
        let socketHandler = LANWebSocketClientHandler(
            onText: configuration.onText,
            onClosed: { [weak self] shouldResume in
                self?.handleClosed(
                    peerId: configuration.peerId,
                    generation: generation,
                    shouldResume: shouldResume
                )
            }
        )
        let upgrader = NIOWebSocketClientUpgrader(
            maxFrameSize: 2 * 1_024 * 1_024,
            automaticErrorHandling: true
        ) { channel, response in
            guard response.headers.first(name: "X-PurePaste-Protocol") == "2" else {
                gate.fail(LANWebSocketTransportError.protocolMismatch)
                return channel.eventLoop.makeFailedFuture(LANWebSocketTransportError.protocolMismatch)
            }
            return channel.pipeline.addHandler(socketHandler).map {
                requestHandler.upgraded()
                gate.succeed(channel)
            }
        }
        let upgrade: NIOHTTPClientUpgradeSendableConfiguration = (
            upgraders: [upgrader],
            completionHandler: { context in
                context.pipeline.removeHandler(requestHandler, promise: nil)
            }
        )

        let bootstrap = NIOTSConnectionBootstrap(group: eventLoopGroup)
            .connectTimeout(.seconds(30))

        let bootstrapChannel: Channel
        do {
            bootstrapChannel = try await bootstrap.withExistingNWConnection(outboundConnection) { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHTTPClientHandlers(withClientUpgrade: upgrade)
                    try channel.pipeline.syncOperations.addHandler(requestHandler)
                    return channel
                }
            }
            _ = try await gate.wait()
        } catch {
            lock.withLock {
                if generations[configuration.peerId] == generation {
                    generations.removeValue(forKey: configuration.peerId)
                    sessions.removeValue(forKey: configuration.peerId)
                    pendingDials.removeValue(forKey: configuration.peerId)
                }
            }
            outboundConnection.cancel()
            throw error
        }

        guard observedPin.value == configuration.pinnedSPKI else {
            lock.withLock {
                if generations[configuration.peerId] == generation {
                    generations.removeValue(forKey: configuration.peerId)
                    pendingDials.removeValue(forKey: configuration.peerId)
                }
            }
            bootstrapChannel.close(promise: nil)
            throw LANWebSocketTransportError.protocolMismatch
        }
        let accepted = lock.withLock { () -> Bool in
            guard generations[configuration.peerId] == generation else { return false }
            pendingDials.removeValue(forKey: configuration.peerId)
            sessions[configuration.peerId] = .init(generation: generation, channel: bootstrapChannel)
            return true
        }
        guard accepted else {
            bootstrapChannel.close(promise: nil)
            throw CancellationError()
        }
    }

    private func handleClosed(peerId: String, generation: UUID, shouldResume: Bool) {
        let callback = lock.withLock { () -> ResumeHandler? in
            guard generations[peerId] == generation else { return nil }
            generations.removeValue(forKey: peerId)
            sessions.removeValue(forKey: peerId)
            return shouldResume ? configurations[peerId]?.onResume : nil
        }
        if let callback { Task { await callback() } }
    }
}

private final class PeerPinBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: String?
    var value: String? { lock.withLock { stored } }
    func set(_ value: String) { lock.withLock { stored = value } }
}
