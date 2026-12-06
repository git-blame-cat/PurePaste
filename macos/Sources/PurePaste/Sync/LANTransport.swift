import dnssd
import Foundation
import Network
import NIOCore
import NIOHTTP1
import NIOPosix
import NIOSSL
import NIOTLS

/// 进程级共享 POSIX kqueue 事件循环组，供 LAN 服务端与客户端复用，避免热重启频繁建毁线程池。
private let sharedLANEventLoopGroup = MultiThreadedEventLoopGroup(numberOfThreads: 4)

public struct LANHTTPRequest: @unchecked Sendable {
    public let head: HTTPRequestHead
    public let body: Data
    public let remoteEndpoint: NWEndpoint?
    public let tlsPeerPin: String?
}

public struct LANHTTPResponse: @unchecked Sendable {
    public let status: HTTPResponseStatus
    public var headers: HTTPHeaders
    public let body: Data
    public let afterSend: (@Sendable () -> Void)?
    public let onBytesWritten: (@Sendable (Int) -> Void)?
    public let tlsPeerPin: String?
    public let authenticatedPeerId: String?

    public init(
        status: HTTPResponseStatus,
        headers: HTTPHeaders = HTTPHeaders(),
        body: Data = Data(),
        afterSend: (@Sendable () -> Void)? = nil,
        onBytesWritten: (@Sendable (Int) -> Void)? = nil,
        tlsPeerPin: String? = nil,
        authenticatedPeerId: String? = nil
    ) {
        self.status = status
        self.headers = headers
        self.body = body
        self.afterSend = afterSend
        self.onBytesWritten = onBytesWritten
        self.tlsPeerPin = tlsPeerPin
        self.authenticatedPeerId = authenticatedPeerId
    }

    public static func json(status: HTTPResponseStatus = .ok, body: Data, afterSend: (@Sendable () -> Void)? = nil) -> LANHTTPResponse {
        var headers = HTTPHeaders()
        headers.add(name: "Content-Type", value: "application/json; charset=utf-8")
        headers.add(name: "X-PurePaste-Protocol", value: "\(ProtocolV3.protocolVersion)")
        return .init(status: status, headers: headers, body: body, afterSend: afterSend)
    }

    public static func binary(
        status: HTTPResponseStatus = .ok,
        contentType: String,
        headers extra: [(String, String)] = [],
        body: Data,
        afterSend: (@Sendable () -> Void)? = nil,
        onBytesWritten: (@Sendable (Int) -> Void)? = nil
    ) -> LANHTTPResponse {
        var headers = HTTPHeaders()
        headers.add(name: "Content-Type", value: contentType)
        headers.add(name: "X-PurePaste-Protocol", value: "\(ProtocolV3.protocolVersion)")
        for (k, v) in extra { headers.add(name: k, value: v) }
        return .init(status: status, headers: headers, body: body, afterSend: afterSend, onBytesWritten: onBytesWritten)
    }

    public func authenticated(peerId: String) -> LANHTTPResponse {
        .init(
            status: status, headers: headers, body: body, afterSend: afterSend,
            onBytesWritten: onBytesWritten, tlsPeerPin: tlsPeerPin, authenticatedPeerId: peerId
        )
    }
}

private enum NIOSSLIdentityFactory {
    static func makeServerContext(identity: DeviceIdentity) throws -> NIOSSLContext {
        let cert = try NIOSSLCertificate(bytes: Array(identity.certificateDER), format: .der)
        let key = try NIOSSLPrivateKey(bytes: Array(identity.privateKeyDER), format: .der)
        var config = TLSConfiguration.makeServerConfiguration(
            certificateChain: [.certificate(cert)],
            privateKey: .privateKey(key)
        )
        config.minimumTLSVersion = .tlsv12
        config.maximumTLSVersion = .tlsv13
        config.certificateVerification = .optionalVerification
        return try NIOSSLContext(configuration: config)
    }

    static func makeClientContext(identity: DeviceIdentity?) throws -> NIOSSLContext {
        var config = TLSConfiguration.makeClientConfiguration()
        if let identity {
            let cert = try NIOSSLCertificate(bytes: Array(identity.certificateDER), format: .der)
            let key = try NIOSSLPrivateKey(bytes: Array(identity.privateKeyDER), format: .der)
            config.certificateChain = [.certificate(cert)]
            config.privateKey = .privateKey(key)
        }
        config.minimumTLSVersion = .tlsv12
        config.maximumTLSVersion = .tlsv13
        config.certificateVerification = .noHostnameVerification
        return try NIOSSLContext(configuration: config)
    }
}

private final class PeerPinBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: String?
    var value: String? { lock.withLock { stored } }
    func set(_ pin: String) { lock.withLock { stored = pin } }
}

/// 纯 HTTP/1.1 Keep-Alive mTLS LAN 服务端（无 LAN WebSocket）。
private final class LANServerHTTPHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart

    private let maxBodyBytes = 12 * 1024 * 1024
    private let pinBox: PeerPinBox
    private let peerCertificateProvider: () -> NIOSSLCertificate?
    private let handler: @Sendable (LANHTTPRequest) async -> LANHTTPResponse
    private let onAuthenticatedPeer: @Sendable (String) -> Void
    private var currentHead: HTTPRequestHead?
    private var currentBody = Data()
    private var bodyOverflow = false

    init(
        pinBox: PeerPinBox,
        peerCertificateProvider: @escaping () -> NIOSSLCertificate?,
        handler: @escaping @Sendable (LANHTTPRequest) async -> LANHTTPResponse,
        onAuthenticatedPeer: @escaping @Sendable (String) -> Void
    ) {
        self.pinBox = pinBox
        self.peerCertificateProvider = peerCertificateProvider
        self.handler = handler
        self.onAuthenticatedPeer = onAuthenticatedPeer
    }

    private static func resolveRemoteEndpoint(from addr: SocketAddress?) -> NWEndpoint? {
        guard let addr, var ip = addr.ipAddress, let p = addr.port, let nwPort = NWEndpoint.Port(rawValue: UInt16(p)) else {
            return nil
        }
        if ip.hasPrefix("::ffff:") {
            ip = String(ip.dropFirst("::ffff:".count))
        }
        return NWEndpoint.hostPort(host: .init(ip), port: nwPort)
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let part = unwrapInboundIn(data)
        switch part {
        case .head(let head):
            currentHead = head
            currentBody = Data()
            bodyOverflow = false
        case .body(var buffer):
            guard !bodyOverflow else { return }
            if currentBody.count + buffer.readableBytes > maxBodyBytes {
                bodyOverflow = true
                return
            }
            if let bytes = buffer.readBytes(length: buffer.readableBytes) {
                currentBody.append(contentsOf: bytes)
            }
        case .end:
            guard let head = currentHead else { return }
            let body = currentBody
            let overflow = bodyOverflow
            currentHead = nil
            currentBody = Data()
            bodyOverflow = false

            let keepAlive = head.isKeepAlive
            if overflow {
                writeResponse(
                    .json(status: .payloadTooLarge, body: ProtocolV3.protocolError(code: "payload_too_large", message: "请求体过大")),
                    keepAlive: false,
                    context: context
                )
                return
            }

            // TLS 1.3 会话恢复（Session Ticket）不会重跑 customVerificationCallback，兜底在 eventLoop 上从 SSLConnection 读取对端证书
            if pinBox.value == nil,
               let leaf = peerCertificateProvider(),
               let der = try? leaf.toDERBytes(),
               let pin = try? SyncCrypto.certificateSPKIPin(derBytes: der) {
                pinBox.set(pin)
            }
            let req = LANHTTPRequest(
                head: head, body: body,
                remoteEndpoint: Self.resolveRemoteEndpoint(from: context.channel.remoteAddress),
                tlsPeerPin: pinBox.value
            )
            let channel = context.channel
            let eventLoop = context.eventLoop
            let fn = handler
            let authCb = onAuthenticatedPeer
            Task {
                let response = await fn(req)
                if let peerId = response.authenticatedPeerId {
                    authCb(peerId)
                }
                eventLoop.execute {
                    self.writeResponseOnChannel(response, keepAlive: keepAlive, channel: channel)
                }
            }
        }
    }

    private func writeResponse(_ response: LANHTTPResponse, keepAlive: Bool, context: ChannelHandlerContext) {
        writeResponseOnChannel(response, keepAlive: keepAlive, channel: context.channel)
    }

    private func writeResponseOnChannel(_ response: LANHTTPResponse, keepAlive: Bool, channel: any Channel) {
        var headers = response.headers
        headers.replaceOrAdd(name: "Content-Length", value: "\(response.body.count)")
        headers.replaceOrAdd(name: "X-PurePaste-Protocol", value: "\(ProtocolV3.protocolVersion)")
        headers.replaceOrAdd(name: "Connection", value: keepAlive ? "keep-alive" : "close")

        let head = HTTPResponseHead(version: .http1_1, status: response.status, headers: headers)
        channel.write(HTTPServerResponsePart.head(head), promise: nil)
        if !response.body.isEmpty {
            // 按 64 KiB 分片喂入 NIOSSL/POSIX TCP；若挂载了进度回调则每片真实写出成功后实时推进进度（断链取消绝不误记账）
            let total = response.body.count
            let sliceSize = 65_536
            let onWritten = response.onBytesWritten
            if total <= sliceSize {
                var buf = channel.allocator.buffer(capacity: total)
                buf.writeBytes(response.body)
                if let onWritten {
                    let slicePromise = channel.eventLoop.makePromise(of: Void.self)
                    slicePromise.futureResult.whenSuccess { onWritten(total) }
                    channel.writeAndFlush(HTTPServerResponsePart.body(.byteBuffer(buf)), promise: slicePromise)
                } else {
                    channel.write(HTTPServerResponsePart.body(.byteBuffer(buf)), promise: nil)
                }
            } else {
                var offset = 0
                while offset < total {
                    let end = min(total, offset + sliceSize)
                    let len = end - offset
                    var buf = channel.allocator.buffer(capacity: len)
                    buf.writeBytes(response.body[offset..<end])
                    if let onWritten {
                        let slicePromise = channel.eventLoop.makePromise(of: Void.self)
                        slicePromise.futureResult.whenSuccess { onWritten(len) }
                        channel.writeAndFlush(HTTPServerResponsePart.body(.byteBuffer(buf)), promise: slicePromise)
                    } else {
                        channel.write(HTTPServerResponsePart.body(.byteBuffer(buf)), promise: nil)
                    }
                    offset = end
                }
            }
        }
        let promise = channel.eventLoop.makePromise(of: Void.self)
        promise.futureResult.whenComplete { result in
            if case .success = result {
                response.afterSend?()
            }
            if !keepAlive {
                channel.close(promise: nil)
            }
        }
        channel.writeAndFlush(HTTPServerResponsePart.end(nil), promise: promise)
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        context.close(promise: nil)
    }
}

public final class LANHTTPServer: @unchecked Sendable {
    // 统一使用进程级 NIOPosix 多线程 kqueue 内核 POSIX TCP 栈，彻底消除 NIOTS 用户态大缓冲膨胀与降速
    private let group = sharedLANEventLoopGroup
    private let deviceId: String
    private let deviceName: String
    private let spaceId: String
    private let identity: DeviceIdentity
    private let handler: @Sendable (LANHTTPRequest) async -> LANHTTPResponse
    private let ready: @Sendable (UInt16) -> Void
    private let inbound: @Sendable (String) -> Void
    private let cancelOutboundDial: @Sendable (String) -> Void
    private var serverChannel: (any Channel)?
    private var dnsServiceRef: DNSServiceRef?
    private let lock = NSLock()
    private var startedPort: UInt16 = 0

    public init(
        deviceId: String,
        deviceName: String,
        spaceId: String,
        identity: DeviceIdentity,
        handler: @escaping @Sendable (LANHTTPRequest) async -> LANHTTPResponse,
        ready: @escaping @Sendable (UInt16) -> Void,
        inbound: @escaping @Sendable (String) -> Void,
        cancelOutboundDial: @escaping @Sendable (String) -> Void
    ) {
        self.deviceId = deviceId.lowercased()
        self.deviceName = deviceName
        self.spaceId = spaceId.lowercased()
        self.identity = identity
        self.handler = handler
        self.ready = ready
        self.inbound = inbound
        self.cancelOutboundDial = cancelOutboundDial
    }

    public func start(preferredPort: UInt16) throws {
        let sslContext = try NIOSSLIdentityFactory.makeServerContext(identity: identity)
        let reqHandler = handler
        let inboundCb = inbound
        let cancelDial = cancelOutboundDial

        func tryBind(port: Int) throws -> any Channel {
            let bootstrap = ServerBootstrap(group: group)
                .serverChannelOption(ChannelOptions.backlog, value: 128)
                .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
                .childChannelOption(ChannelOptions.socketOption(.tcp_nodelay), value: 1)
                .childChannelOption(ChannelOptions.socketOption(.so_sndbuf), value: 1_048_576)
                .childChannelOption(ChannelOptions.socketOption(.so_rcvbuf), value: 1_048_576)
                .childChannelOption(ChannelOptions.maxMessagesPerRead, value: 32)
                .childChannelInitializer { channel in
                    let pinBox = PeerPinBox()
                    let sslHandler = NIOSSLServerHandler(context: sslContext) { certificates, promise in
                        if let leaf = certificates.first,
                           let der = try? leaf.toDERBytes(),
                           let pin = try? SyncCrypto.certificateSPKIPin(derBytes: der) {
                            pinBox.set(pin)
                        }
                        promise.succeed(.certificateVerified)
                    }
                    return channel.pipeline.addHandlers([
                        sslHandler,
                        ByteToMessageHandler(HTTPRequestDecoder(leftOverBytesStrategy: .forwardBytes)),
                        HTTPResponseEncoder(),
                        LANServerHTTPHandler(
                            pinBox: pinBox,
                            peerCertificateProvider: { sslHandler.peerCertificate },
                            handler: reqHandler,
                            onAuthenticatedPeer: { peerId in
                                cancelDial(peerId)
                                inboundCb(peerId)
                            }
                        )
                    ])
                }
            return try bootstrap.bind(host: "0.0.0.0", port: port).wait()
        }

        let boundChannel: any Channel
        if let ch = try? tryBind(port: Int(preferredPort)) {
            boundChannel = ch
        } else {
            boundChannel = try tryBind(port: 0)
        }
        let actualPort = UInt16(boundChannel.localAddress?.port ?? Int(preferredPort))
        lock.withLock {
            serverChannel = boundChannel
            startedPort = actualPort
        }
        startBonjour(port: actualPort)
        ready(actualPort)
    }

    private func startBonjour(port: UInt16) {
        // 使用 Darwin dnssd 直接把实际 mTLS 端口注册为 Bonjour SRV + TXT，绝不额外监听假端口
        var txt = TXTRecordRef()
        TXTRecordCreate(&txt, 0, nil)
        defer { TXTRecordDeallocate(&txt) }
        let entries: [(String, String)] = [
            ("v", "\(ProtocolV3.protocolVersion)"),
            ("sid", spaceId),
            ("did", deviceId),
            ("name", String(deviceName.prefix(40))),
            ("plat", "macos"),
            ("port", "\(port)")
        ]
        for (k, v) in entries {
            let bytes = Array(v.utf8)
            guard bytes.count <= 255 else { continue }
            bytes.withUnsafeBufferPointer { ptr in
                _ = TXTRecordSetValue(&txt, k, UInt8(bytes.count), ptr.baseAddress)
            }
        }
        var sdRef: DNSServiceRef?
        let err = DNSServiceRegister(
            &sdRef,
            0,
            0,
            "pp-\(deviceId.prefix(8))",
            "_purepaste._tcp",
            "local.",
            nil,
            port.bigEndian,
            TXTRecordGetLength(&txt),
            TXTRecordGetBytesPtr(&txt),
            nil,
            nil
        )
        if err == kDNSServiceErr_NoError, let ref = sdRef {
            let oldRef = lock.withLock { () -> DNSServiceRef? in
                let prev = dnsServiceRef
                dnsServiceRef = ref
                return prev
            }
            if let oldRef { DNSServiceRefDeallocate(oldRef) }
        }
    }

    public func stop() {
        let (ch, sdRef) = lock.withLock { () -> ((any Channel)?, DNSServiceRef?) in
            let c = serverChannel; serverChannel = nil
            let r = dnsServiceRef; dnsServiceRef = nil
            return (c, r)
        }
        if let sdRef { DNSServiceRefDeallocate(sdRef) }
        try? ch?.close().wait()
    }
}

// MARK: - Bonjour .service -> IPv4 .hostPort 解析器（dnssd 轻量直解）

/// 将 NWBrowser 发现的 `.service(name, type, domain, interface)` 经 Darwin `dnssd` 解析为直连 IPv4 `.hostPort`。
/// 优先选择非回环、非链路本地（非 169.254.x.x）的局域网 IPv4，短超时兜底。
public enum LANServiceResolver {
    private static let queue = DispatchQueue(label: "com.purepaste.lan.dnssd-resolver")

    private final class Session: @unchecked Sendable {
        let queue: DispatchQueue
        var resolveRef: DNSServiceRef?
        var addrRef: DNSServiceRef?
        var timeoutItem: DispatchWorkItem?
        var continuation: CheckedContinuation<NWEndpoint, Error>?
        var resolvedPort: UInt16 = 0
        var fallbackIPv4: String?
        var finished = false
        var selfRetention: Session?

        init(queue: DispatchQueue, continuation: CheckedContinuation<NWEndpoint, Error>) {
            self.queue = queue
            self.continuation = continuation
        }

        func start(name: String, type: String, domain: String, interfaceIndex: UInt32, timeoutSeconds: TimeInterval) {
            selfRetention = self
            let ctx = Unmanaged.passUnretained(self).toOpaque()
            var ref: DNSServiceRef?
            let err = DNSServiceResolve(
                &ref,
                0,
                interfaceIndex,
                name,
                type,
                domain,
                { _, _, ifaceIdx, errorCode, _, hostTarget, portBigEndian, _, _, context in
                    guard let context else { return }
                    let session = Unmanaged<Session>.fromOpaque(context).takeUnretainedValue()
                    session.handleResolve(errorCode: errorCode, ifaceIdx: ifaceIdx, hostTarget: hostTarget, portBigEndian: portBigEndian)
                },
                ctx
            )
            guard err == kDNSServiceErr_NoError, let resolveRef = ref else {
                finish(with: .failure(URLError(.cannotFindHost)))
                return
            }
            self.resolveRef = resolveRef
            let qErr = DNSServiceSetDispatchQueue(resolveRef, queue)
            guard qErr == kDNSServiceErr_NoError else {
                finish(with: .failure(URLError(.cannotFindHost)))
                return
            }

            let timeout = DispatchWorkItem { [weak self] in
                guard let self, !self.finished else { return }
                if let ip = self.fallbackIPv4, let port = NWEndpoint.Port(rawValue: self.resolvedPort), self.resolvedPort > 0 {
                    self.finish(with: .success(.hostPort(host: .init(ip), port: port)))
                } else {
                    self.finish(with: .failure(URLError(.timedOut)))
                }
            }
            self.timeoutItem = timeout
            queue.asyncAfter(deadline: .now() + max(0.3, timeoutSeconds), execute: timeout)
        }

        private func handleResolve(
            errorCode: DNSServiceErrorType,
            ifaceIdx: UInt32,
            hostTarget: UnsafePointer<CChar>?,
            portBigEndian: UInt16
        ) {
            guard !finished else { return }
            guard errorCode == kDNSServiceErr_NoError, let hostTarget else {
                finish(with: .failure(URLError(.cannotFindHost)))
                return
            }
            let port = UInt16(bigEndian: portBigEndian)
            guard port > 0 else {
                finish(with: .failure(URLError(.badURL)))
                return
            }
            resolvedPort = port

            // 已拿到 SRV 主机名与端口，立即释放 resolve 句柄并启动 IPv4 地址查询
            if let r = resolveRef {
                resolveRef = nil
                DNSServiceRefDeallocate(r)
            }

            let ctx = Unmanaged.passUnretained(self).toOpaque()
            var aRef: DNSServiceRef?
            let err = DNSServiceGetAddrInfo(
                &aRef,
                0,
                ifaceIdx,
                DNSServiceProtocol(kDNSServiceProtocol_IPv4),
                hostTarget,
                { _, flags, _, errorCode, _, address, _, context in
                    guard let context else { return }
                    let session = Unmanaged<Session>.fromOpaque(context).takeUnretainedValue()
                    session.handleAddrInfo(flags: flags, errorCode: errorCode, address: address)
                },
                ctx
            )
            guard err == kDNSServiceErr_NoError, let addrRef = aRef else {
                finish(with: .failure(URLError(.cannotFindHost)))
                return
            }
            self.addrRef = addrRef
            let qErr = DNSServiceSetDispatchQueue(addrRef, queue)
            if qErr != kDNSServiceErr_NoError {
                finish(with: .failure(URLError(.cannotFindHost)))
            }
        }

        private func handleAddrInfo(
            flags: DNSServiceFlags,
            errorCode: DNSServiceErrorType,
            address: UnsafePointer<sockaddr>?
        ) {
            guard !finished else { return }
            let moreComing = (flags & DNSServiceFlags(kDNSServiceFlagsMoreComing)) != 0
            if errorCode == kDNSServiceErr_NoError,
               (flags & DNSServiceFlags(kDNSServiceFlagsAdd)) != 0,
               let address,
               address.pointee.sa_family == UInt8(AF_INET) {
                var sin = sockaddr_in()
                memcpy(&sin, address, MemoryLayout<sockaddr_in>.size)
                var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                if inet_ntop(AF_INET, &sin.sin_addr, &buf, socklen_t(INET_ADDRSTRLEN)) != nil {
                    let length = buf.firstIndex(of: 0) ?? buf.count
                    let ip = String(decoding: buf[..<length].map { UInt8(bitPattern: $0) }, as: UTF8.self)
                    if !ip.hasPrefix("127.") {
                        if !ip.hasPrefix("169.254.") {
                            if let port = NWEndpoint.Port(rawValue: resolvedPort) {
                                finish(with: .success(.hostPort(host: .init(ip), port: port)))
                                return
                            }
                        } else if fallbackIPv4 == nil {
                            fallbackIPv4 = ip
                        }
                    }
                }
            }
            if !moreComing, let ip = fallbackIPv4, let port = NWEndpoint.Port(rawValue: resolvedPort) {
                finish(with: .success(.hostPort(host: .init(ip), port: port)))
            }
        }

        func cancel() {
            finish(with: .failure(CancellationError()))
        }

        private func finish(with result: Result<NWEndpoint, Error>) {
            guard !finished else { return }
            finished = true
            timeoutItem?.cancel()
            timeoutItem = nil
            if let r = resolveRef {
                resolveRef = nil
                DNSServiceRefDeallocate(r)
            }
            if let a = addrRef {
                addrRef = nil
                DNSServiceRefDeallocate(a)
            }
            let cont = continuation
            continuation = nil
            selfRetention = nil
            cont?.resume(with: result)
        }
    }

    public static func resolve(_ endpoint: NWEndpoint, timeoutSeconds: TimeInterval = 2.5) async throws -> NWEndpoint {
        switch endpoint {
        case .hostPort:
            return endpoint
        case .service(let name, let type, let domain, let interface):
            let ifaceIdx = UInt32(interface?.index ?? 0)
            let box = LockedSessionBox()
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    let session = Session(queue: queue, continuation: continuation)
                    box.set(session)
                    queue.async {
                        if Task.isCancelled {
                            session.cancel()
                        } else {
                            session.start(
                                name: name, type: type, domain: domain,
                                interfaceIndex: ifaceIdx, timeoutSeconds: timeoutSeconds
                            )
                        }
                    }
                }
            } onCancel: {
                if let session = box.get() {
                    queue.async { session.cancel() }
                }
            }
        default:
            throw URLError(.badURL)
        }
    }

    private final class LockedSessionBox: @unchecked Sendable {
        private let lock = NSLock()
        private var session: Session?
        func set(_ s: Session) { lock.withLock { session = s } }
        func get() -> Session? { lock.withLock { session } }
    }
}

// MARK: - HTTP/1.1 Keep-Alive mTLS 客户端（SPKI Pinning + 连接池 + 单请求活跃超时）

private final class LANClientHTTPHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = HTTPClientResponsePart

    private let pinBox: PeerPinBox
    private var activePromise: EventLoopPromise<LANHTTPResponse>?
    private var head: HTTPResponseHead?
    private var body = Data()

    init(pinBox: PeerPinBox) {
        self.pinBox = pinBox
    }

    /// 必须在 channel.eventLoop 上调用，安装本次请求的响应 promise。
    func prepareRequest(promise: EventLoopPromise<LANHTTPResponse>) {
        head = nil
        body = Data()
        activePromise = promise
    }

    /// 必须在 channel.eventLoop 上调用，主动中止当前在途请求。
    func abortActiveRequest(error: Error) {
        let p = activePromise
        activePromise = nil
        head = nil
        body = Data()
        p?.fail(error)
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        switch unwrapInboundIn(data) {
        case .head(let h):
            head = h
            body = Data()
        case .body(var buf):
            if let bytes = buf.readBytes(length: buf.readableBytes) {
                body.append(contentsOf: bytes)
            }
        case .end:
            let resp = LANHTTPResponse(
                status: head?.status ?? .internalServerError,
                headers: head?.headers ?? HTTPHeaders(),
                body: body,
                tlsPeerPin: pinBox.value
            )
            let shouldClose = head.map { !$0.isKeepAlive } ?? true
            head = nil
            body = Data()
            let p = activePromise
            activePromise = nil
            p?.succeed(resp)
            if shouldClose {
                context.close(promise: nil)
            }
        }
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        abortActiveRequest(error: error)
        context.close(promise: nil)
    }

    func channelInactive(context: ChannelHandlerContext) {
        abortActiveRequest(error: URLError(.networkConnectionLost))
    }
}

public final class LANHTTPClient: @unchecked Sendable {
    private struct PoolKey: Hashable {
        let peerId: String
        let endpointDescription: String
        let pinnedSPKI: String
    }

    private struct PooledConnection {
        let channel: any Channel
        let handler: LANClientHTTPHandler
        let idleSince: Date
    }

    private static let maxIdlePerKey = 4
    private static let idleTTLSeconds: TimeInterval = 30

    private let group = sharedLANEventLoopGroup
    private let identity: DeviceIdentity
    private let lock = NSLock()
    private var cachedSSLContext: NIOSSLContext?
    private var idlePool: [PoolKey: [PooledConnection]] = [:]
    private var activeRequestsByPeer: [String: [ObjectIdentifier: (channel: any Channel, promise: EventLoopPromise<LANHTTPResponse>)]] = [:]

    public init(identity: DeviceIdentity) {
        self.identity = identity
    }

    deinit {
        let allIdle = lock.withLock { () -> [PooledConnection] in
            let conns = idlePool.values.flatMap { $0 }
            idlePool.removeAll()
            return conns
        }
        for conn in allIdle {
            conn.channel.close(promise: nil)
        }
    }

    private func sharedSSLContext() throws -> NIOSSLContext {
        if let existing = lock.withLock({ cachedSSLContext }) {
            return existing
        }
        let created = try NIOSSLIdentityFactory.makeClientContext(identity: identity)
        return lock.withLock {
            if let existing = cachedSSLContext { return existing }
            cachedSSLContext = created
            return created
        }
    }

    public func cancelOutstandingRequests(for peerId: String) {
        let lower = peerId.lowercased()
        let (entries, pooled) = lock.withLock { () -> ([ObjectIdentifier: (channel: any Channel, promise: EventLoopPromise<LANHTTPResponse>)], [PooledConnection]) in
            let active = activeRequestsByPeer.removeValue(forKey: lower) ?? [:]
            var idle: [PooledConnection] = []
            for key in idlePool.keys where key.peerId == lower {
                if let list = idlePool.removeValue(forKey: key) {
                    idle.append(contentsOf: list)
                }
            }
            return (active, idle)
        }
        for entry in entries.values {
            // 先以 CancellationError 终止 promise，避免上层把入站接管引起的主动取消误判为对端离线
            entry.promise.fail(CancellationError())
            entry.channel.close(promise: nil)
        }
        for conn in pooled {
            conn.channel.close(promise: nil)
        }
    }

    private func checkoutIdleConnection(for key: PoolKey) -> PooledConnection? {
        let now = Date()
        var stale: [PooledConnection] = []
        let chosen: PooledConnection? = lock.withLock {
            guard var list = idlePool[key], !list.isEmpty else { return nil }
            var found: PooledConnection?
            while let last = list.popLast() {
                if last.channel.isActive && now.timeIntervalSince(last.idleSince) < Self.idleTTLSeconds {
                    found = last
                    break
                }
                stale.append(last)
            }
            if list.isEmpty {
                idlePool.removeValue(forKey: key)
            } else {
                idlePool[key] = list
            }
            return found
        }
        for conn in stale {
            conn.channel.close(promise: nil)
        }
        return chosen
    }

    private func returnConnection(_ conn: PooledConnection, for key: PoolKey) {
        guard conn.channel.isActive else {
            conn.channel.close(promise: nil)
            return
        }
        var evicted: [PooledConnection] = []
        let now = Date()
        lock.withLock {
            var list = idlePool[key] ?? []
            list.removeAll { existing in
                if !existing.channel.isActive || now.timeIntervalSince(existing.idleSince) >= Self.idleTTLSeconds {
                    evicted.append(existing)
                    return true
                }
                return false
            }
            list.append(conn)
            while list.count > Self.maxIdlePerKey {
                evicted.append(list.removeFirst())
            }
            idlePool[key] = list
        }
        for old in evicted {
            old.channel.close(promise: nil)
        }
    }

    private func openConnection(
        endpoint: NWEndpoint,
        pinnedSPKI: String?,
        timeoutSeconds: Int64
    ) async throws -> (channel: any Channel, handler: LANClientHTTPHandler) {
        let resolvedEndpoint: NWEndpoint
        if case .service = endpoint {
            resolvedEndpoint = try await LANServiceResolver.resolve(
                endpoint,
                timeoutSeconds: min(TimeInterval(max(1, timeoutSeconds)), 2.5)
            )
        } else {
            resolvedEndpoint = endpoint
        }
        guard case .hostPort(let nwHost, let nwPort) = resolvedEndpoint else {
            throw URLError(.badURL)
        }
        let rawHost = "\(nwHost)"
        // 剥离链路本地 IPv6 接口后缀（若存在）后交给 POSIX ClientBootstrap 直连
        let host = rawHost.split(separator: "%", maxSplits: 1).first.map(String.init) ?? rawHost
        let port = Int(nwPort.rawValue)

        let sslContext = try sharedSSLContext()
        let pinBox = PeerPinBox()
        let clientHandler = LANClientHTTPHandler(pinBox: pinBox)

        let bootstrap = ClientBootstrap(group: group)
            .connectTimeout(.seconds(min(timeoutSeconds, 8)))
            .channelOption(ChannelOptions.socketOption(.tcp_nodelay), value: 1)
            .channelInitializer { channel in
                do {
                    let sslHandler = try NIOSSLClientHandler(context: sslContext, serverHostname: nil) { certificates, promise in
                        guard let leaf = certificates.first,
                              let der = try? leaf.toDERBytes(),
                              let pin = try? SyncCrypto.certificateSPKIPin(derBytes: der),
                              pinnedSPKI == nil || SyncCrypto.secureCompare(Data(pin.utf8), Data(pinnedSPKI!.utf8)) else {
                            promise.succeed(.failed)
                            return
                        }
                        pinBox.set(pin)
                        promise.succeed(.certificateVerified)
                    }
                    return channel.pipeline.addHandlers([
                        sslHandler,
                        HTTPRequestEncoder(),
                        ByteToMessageHandler(HTTPResponseDecoder(leftOverBytesStrategy: .dropBytes)),
                        clientHandler
                    ])
                } catch {
                    return channel.eventLoop.makeFailedFuture(error)
                }
            }
        let channel = try await bootstrap.connect(host: host, port: port).get()
        return (channel, clientHandler)
    }

    public func send(
        endpoint: NWEndpoint,
        peerId: String? = nil,
        pinnedSPKI: String?,
        method: HTTPMethod,
        pathAndQuery: String,
        headers: [(String, String)],
        body: Data = Data(),
        timeoutSeconds: Int64 = 30
    ) async throws -> LANHTTPResponse {
        let poolKey: PoolKey? = if let peerId, let pinnedSPKI, !pinnedSPKI.isEmpty {
            PoolKey(peerId: peerId.lowercased(), endpointDescription: String(describing: endpoint), pinnedSPKI: pinnedSPKI)
        } else {
            nil
        }

        // 若命中已复用 Keep-Alive 连接且发生陈旧断链（非主动取消），透明重建连接重试 1 次
        if let poolKey, let pooled = checkoutIdleConnection(for: poolKey) {
            do {
                return try await performRequest(
                    channel: pooled.channel, handler: pooled.handler,
                    peerId: peerId, poolKey: poolKey,
                    method: method, pathAndQuery: pathAndQuery,
                    headers: headers, body: body, timeoutSeconds: timeoutSeconds
                )
            } catch is CancellationError {
                pooled.channel.close(promise: nil)
                throw CancellationError()
            } catch {
                pooled.channel.close(promise: nil)
            }
        }

        let (channel, handler) = try await openConnection(endpoint: endpoint, pinnedSPKI: pinnedSPKI, timeoutSeconds: timeoutSeconds)
        return try await performRequest(
            channel: channel, handler: handler,
            peerId: peerId, poolKey: poolKey,
            method: method, pathAndQuery: pathAndQuery,
            headers: headers, body: body, timeoutSeconds: timeoutSeconds
        )
    }

    private func performRequest(
        channel: any Channel,
        handler: LANClientHTTPHandler,
        peerId: String?,
        poolKey: PoolKey?,
        method: HTTPMethod,
        pathAndQuery: String,
        headers: [(String, String)],
        body: Data,
        timeoutSeconds: Int64
    ) async throws -> LANHTTPResponse {
        let responsePromise = channel.eventLoop.makePromise(of: LANHTTPResponse.self)
        let key = peerId?.lowercased()
        let chId = ObjectIdentifier(channel)
        if let key {
            lock.withLock { activeRequestsByPeer[key, default: [:]][chId] = (channel, responsePromise) }
        }
        defer {
            if let key {
                lock.withLock { _ = activeRequestsByPeer[key]?.removeValue(forKey: chId) }
            }
        }

        let deadlineTask = channel.eventLoop.scheduleTask(in: .seconds(timeoutSeconds)) {
            handler.abortActiveRequest(error: URLError(.timedOut))
            channel.close(promise: nil)
        }
        defer { deadlineTask.cancel() }

        var reqHeaders = HTTPHeaders()
        reqHeaders.add(name: "Host", value: "purepaste.lan")
        reqHeaders.add(name: "X-PurePaste-Protocol", value: "\(ProtocolV3.protocolVersion)")
        reqHeaders.add(name: "Content-Length", value: "\(body.count)")
        reqHeaders.add(name: "Connection", value: poolKey != nil ? "keep-alive" : "close")
        for (k, v) in headers { reqHeaders.replaceOrAdd(name: k, value: v) }

        let head = HTTPRequestHead(version: .http1_1, method: method, uri: pathAndQuery, headers: reqHeaders)
        return try await withTaskCancellationHandler {
            do {
                try await channel.eventLoop.flatSubmit {
                    handler.prepareRequest(promise: responsePromise)
                    channel.write(HTTPClientRequestPart.head(head), promise: nil)
                    if !body.isEmpty {
                        var buf = channel.allocator.buffer(capacity: body.count)
                        buf.writeBytes(body)
                        channel.write(HTTPClientRequestPart.body(.byteBuffer(buf)), promise: nil)
                    }
                    return channel.writeAndFlush(HTTPClientRequestPart.end(nil))
                }.get()
                let resp = try await responsePromise.futureResult.get()
                let serverRequestsClose = resp.headers[canonicalForm: "connection"].contains { $0.lowercased() == "close" }
                if let poolKey, !serverRequestsClose, channel.isActive {
                    returnConnection(PooledConnection(channel: channel, handler: handler, idleSince: Date()), for: poolKey)
                } else {
                    channel.close(promise: nil)
                }
                return resp
            } catch {
                responsePromise.fail(error)
                channel.close(promise: nil)
                throw error
            }
        } onCancel: {
            // 上层 Task 取消时毫秒级中断底层 POSIX TCP 连接并抛 CancellationError
            responsePromise.fail(CancellationError())
            channel.close(promise: nil)
        }
    }
}
