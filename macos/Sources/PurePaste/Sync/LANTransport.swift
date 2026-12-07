import dnssd
import Foundation
import Network
import Security

// MARK: - 轻量纯原生 HTTP/1.1 模型（零 SwiftNIO 依赖）

public enum HTTPMethod: String, Sendable, Equatable {
    case GET
    case POST
    case HEAD
    case PUT
    case DELETE
}

public struct HTTPResponseStatus: Sendable, Equatable {
    public let code: UInt
    public let reasonPhrase: String

    public init(code: UInt, reasonPhrase: String) {
        self.code = code
        self.reasonPhrase = reasonPhrase
    }

    public static func == (lhs: HTTPResponseStatus, rhs: HTTPResponseStatus) -> Bool {
        lhs.code == rhs.code
    }

    public static let ok = HTTPResponseStatus(code: 200, reasonPhrase: "OK")
    public static let accepted = HTTPResponseStatus(code: 202, reasonPhrase: "Accepted")
    public static let badRequest = HTTPResponseStatus(code: 400, reasonPhrase: "Bad Request")
    public static let unauthorized = HTTPResponseStatus(code: 401, reasonPhrase: "Unauthorized")
    public static let forbidden = HTTPResponseStatus(code: 403, reasonPhrase: "Forbidden")
    public static let notFound = HTTPResponseStatus(code: 404, reasonPhrase: "Not Found")
    public static let conflict = HTTPResponseStatus(code: 409, reasonPhrase: "Conflict")
    public static let payloadTooLarge = HTTPResponseStatus(code: 413, reasonPhrase: "Payload Too Large")
    public static let upgradeRequired = HTTPResponseStatus(code: 426, reasonPhrase: "Upgrade Required")
    public static let internalServerError = HTTPResponseStatus(code: 500, reasonPhrase: "Internal Server Error")
    public static let serviceUnavailable = HTTPResponseStatus(code: 503, reasonPhrase: "Service Unavailable")

    public static func custom(code: UInt, reasonPhrase: String = "") -> HTTPResponseStatus {
        HTTPResponseStatus(code: code, reasonPhrase: reasonPhrase)
    }
}

public struct HTTPHeaders: Sendable {
    public private(set) var entries: [(name: String, value: String)]

    public init(_ entries: [(String, String)] = []) {
        self.entries = entries.map { (name: $0.0, value: $0.1) }
    }

    public mutating func add(name: String, value: String) {
        entries.append((name: name, value: value))
    }

    public mutating func replaceOrAdd(name: String, value: String) {
        let lower = name.lowercased()
        entries.removeAll { $0.name.lowercased() == lower }
        entries.append((name: name, value: value))
    }

    public func first(name: String) -> String? {
        let lower = name.lowercased()
        return entries.first(where: { $0.name.lowercased() == lower })?.value
    }

    public func values(for name: String) -> [String] {
        let lower = name.lowercased()
        return entries.filter { $0.name.lowercased() == lower }.map(\.value)
    }
}

public struct HTTPRequestHead: Sendable {
    public let method: HTTPMethod
    public let uri: String
    public let headers: HTTPHeaders
    public let isKeepAlive: Bool

    public init(method: HTTPMethod, uri: String, headers: HTTPHeaders, httpVersion: String = "HTTP/1.1") {
        self.method = method
        self.uri = uri
        self.headers = headers
        let connValues = headers.values(for: "Connection").flatMap { $0.split(separator: ",") }.map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
        if connValues.contains("close") {
            self.isKeepAlive = false
        } else if httpVersion.hasSuffix("1.0") {
            self.isKeepAlive = connValues.contains("keep-alive")
        } else {
            self.isKeepAlive = true
        }
    }
}

public struct LANHTTPRequest: Sendable {
    public let head: HTTPRequestHead
    public let body: Data
    public let remoteEndpoint: NWEndpoint?
    public let tlsPeerPin: String?
}

public struct LANHTTPResponse: Sendable {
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

// MARK: - 原生 Network.framework TLS 1.2/1.3 mTLS 参数构造（纯内存 SecIdentityCreate，零 Keychain 弹窗）

private final class PeerPinBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: String?
    var value: String? { lock.withLock { stored } }
    func set(_ pin: String) { lock.withLock { stored = pin } }
}

private enum NativeTLSFactory {
    private static let verifyQueue = DispatchQueue(label: "com.purepaste.lan.tls-verify", attributes: .concurrent)

    static func makeServerParameters(identity: DeviceIdentity) throws -> NWParameters {
        let secIdentity = try SyncCrypto.makeSecIdentity(from: identity)
        guard let protocolIdentity = sec_identity_create(secIdentity) else {
            throw ProtocolV3Error.invalidRecord("sec_protocol_identity_create_failed")
        }
        let tlsOptions = NWProtocolTLS.Options()
        let secOpts = tlsOptions.securityProtocolOptions
        sec_protocol_options_set_local_identity(secOpts, protocolIdentity)
        sec_protocol_options_set_min_tls_protocol_version(secOpts, .TLSv12)
        sec_protocol_options_set_max_tls_protocol_version(secOpts, .TLSv13)
        sec_protocol_options_set_tls_tickets_enabled(secOpts, false)
        // 强制 mTLS 请求客户端证书（macOS/Windows/Android 三端所有 LAN 端点均携带叶证书），放行自签叶证书后由每条连接独立读取 SPKI 做精确校验
        sec_protocol_options_set_peer_authentication_required(secOpts, true)
        sec_protocol_options_set_verify_block(secOpts, { _, _, completion in
            completion(true)
        }, verifyQueue)

        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true
        tcpOptions.enableKeepalive = true
        tcpOptions.keepaliveIdle = 30
        tcpOptions.keepaliveInterval = 10
        tcpOptions.keepaliveCount = 3

        let params = NWParameters(tls: tlsOptions, tcp: tcpOptions)
        params.allowLocalEndpointReuse = true
        return params
    }

    static func makeClientParameters(
        identity: DeviceIdentity,
        pinnedSPKI: String?,
        pinBox: PeerPinBox
    ) throws -> NWParameters {
        let secIdentity = try SyncCrypto.makeSecIdentity(from: identity)
        guard let protocolIdentity = sec_identity_create(secIdentity) else {
            throw ProtocolV3Error.invalidRecord("sec_protocol_identity_create_failed")
        }
        let tlsOptions = NWProtocolTLS.Options()
        let secOpts = tlsOptions.securityProtocolOptions
        sec_protocol_options_set_local_identity(secOpts, protocolIdentity)
        sec_protocol_options_set_min_tls_protocol_version(secOpts, .TLSv12)
        sec_protocol_options_set_max_tls_protocol_version(secOpts, .TLSv13)
        sec_protocol_options_set_tls_tickets_enabled(secOpts, false)
        sec_protocol_options_set_verify_block(secOpts, { _, secTrust, completion in
            let trust = sec_trust_copy_ref(secTrust).takeRetainedValue()
            guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
                  let leaf = chain.first else {
                completion(false)
                return
            }
            let der = SecCertificateCopyData(leaf) as Data
            guard let pin = try? SyncCrypto.certificateSPKIPin(derBytes: [UInt8](der)) else {
                completion(false)
                return
            }
            if let expected = pinnedSPKI, !SyncCrypto.secureCompare(Data(pin.utf8), Data(expected.utf8)) {
                completion(false)
                return
            }
            pinBox.set(pin)
            completion(true)
        }, verifyQueue)

        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true
        tcpOptions.connectionTimeout = 8
        return NWParameters(tls: tlsOptions, tcp: tcpOptions)
    }

    static func extractPeerSPKIPin(from connection: NWConnection) -> String? {
        guard let meta = connection.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata else {
            return nil
        }
        var leafPin: String?
        sec_protocol_metadata_access_peer_certificate_chain(meta.securityProtocolMetadata) { secCert in
            guard leafPin == nil else { return }
            let cert = sec_certificate_copy_ref(secCert).takeRetainedValue()
            let der = SecCertificateCopyData(cert) as Data
            leafPin = try? SyncCrypto.certificateSPKIPin(derBytes: [UInt8](der))
        }
        return leafPin
    }
}

// MARK: - 有背压缓冲异步 NWConnection 字节流 + HTTP/1.1 Keep-Alive 编解码

private enum HTTPStreamError: Error {
    case closed
    case malformedHeader
    case payloadTooLarge
    case cancelled
}

private final class NWByteStream: @unchecked Sendable {
    let connection: NWConnection
    private var buffer = Data()
    private var eof = false
    private let stateLock = NSLock()
    private var cancelled = false

    init(connection: NWConnection) {
        self.connection = connection
    }

    var isOpen: Bool {
        stateLock.withLock { !cancelled && !eof } && connection.state == .ready
    }

    func close() {
        let shouldCancel = stateLock.withLock { () -> Bool in
            if cancelled { return false }
            cancelled = true
            return true
        }
        if shouldCancel {
            connection.cancel()
        }
    }

    private func receiveChunk() async throws -> Data {
        if stateLock.withLock({ cancelled }) {
            throw CancellationError()
        }
        return try await withCheckedThrowingContinuation { cont in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, isComplete, error in
                if let error {
                    cont.resume(throwing: error)
                    return
                }
                if let data, !data.isEmpty {
                    cont.resume(returning: data)
                    return
                }
                if isComplete {
                    self.eof = true
                    cont.resume(throwing: HTTPStreamError.closed)
                } else {
                    cont.resume(returning: Data())
                }
            }
        }
    }

    private func readUntil(_ delimiter: Data, maxBytes: Int) async throws -> Data {
        while true {
            if let range = buffer.range(of: delimiter) {
                let result = Data(buffer[buffer.startIndex..<range.lowerBound])
                buffer.removeSubrange(buffer.startIndex..<range.upperBound)
                return result
            }
            if buffer.count > maxBytes {
                throw HTTPStreamError.payloadTooLarge
            }
            let chunk = try await receiveChunk()
            if !chunk.isEmpty {
                buffer.append(chunk)
            }
        }
    }

    private func readExact(_ count: Int) async throws -> Data {
        guard count > 0 else { return Data() }
        var out = Data()
        out.reserveCapacity(count)
        if !buffer.isEmpty {
            let take = min(count, buffer.count)
            out.append(buffer.prefix(take))
            buffer.removeFirst(take)
        }
        while out.count < count {
            let chunk = try await receiveChunk()
            guard !chunk.isEmpty else { continue }
            let remaining = count - out.count
            if chunk.count <= remaining {
                out.append(chunk)
            } else {
                out.append(chunk.prefix(remaining))
                buffer.append(chunk.suffix(chunk.count - remaining))
            }
        }
        return out
    }

    private func readChunkedBody(maxBytes: Int) async throws -> Data {
        let crlf = Data("\r\n".utf8)
        var body = Data()
        while true {
            let sizeLineData = try await readUntil(crlf, maxBytes: 4096)
            guard let sizeLine = String(data: sizeLineData, encoding: .utf8) else {
                throw HTTPStreamError.malformedHeader
            }
            let hexPart = sizeLine.split(separator: ";", maxSplits: 1).first?.trimmingCharacters(in: .whitespaces) ?? ""
            guard let chunkSize = Int(hexPart, radix: 16), chunkSize >= 0 else {
                throw HTTPStreamError.malformedHeader
            }
            if chunkSize == 0 {
                // 消费尾随空行（以及可选 trailer 头）
                while true {
                    let trailer = try await readUntil(crlf, maxBytes: 4096)
                    if trailer.isEmpty { break }
                }
                return body
            }
            if body.count + chunkSize > maxBytes {
                throw HTTPStreamError.payloadTooLarge
            }
            let piece = try await readExact(chunkSize)
            body.append(piece)
            let sep = try await readExact(2)
            guard sep == crlf else { throw HTTPStreamError.malformedHeader }
        }
    }

    func readHTTPRequest(maxBodyBytes: Int) async throws -> (head: HTTPRequestHead, body: Data, overflow: Bool) {
        let headerBytes = try await readUntil(Data("\r\n\r\n".utf8), maxBytes: 65_536)
        guard let headerText = String(data: headerBytes, encoding: .utf8) else {
            throw HTTPStreamError.malformedHeader
        }
        let lines = headerText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first, !requestLine.isEmpty else {
            throw HTTPStreamError.malformedHeader
        }
        let parts = requestLine.split(separator: " ", maxSplits: 2)
        guard parts.count >= 2, let method = HTTPMethod(rawValue: String(parts[0]).uppercased()) else {
            throw HTTPStreamError.malformedHeader
        }
        let uri = String(parts[1])
        let version = parts.count >= 3 ? String(parts[2]) : "HTTP/1.1"
        var headers = HTTPHeaders()
        for line in lines.dropFirst() where !line.isEmpty {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces)
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers.add(name: name, value: value)
        }
        let head = HTTPRequestHead(method: method, uri: uri, headers: headers, httpVersion: version)

        let transferEncoding = headers.first(name: "Transfer-Encoding")?.lowercased() ?? ""
        if transferEncoding.contains("chunked") {
            do {
                let body = try await readChunkedBody(maxBytes: maxBodyBytes)
                return (head, body, false)
            } catch HTTPStreamError.payloadTooLarge {
                return (head, Data(), true)
            }
        }
        let contentLength = headers.first(name: "Content-Length").flatMap { Int($0.trimmingCharacters(in: .whitespaces)) } ?? 0
        if contentLength > maxBodyBytes {
            return (head, Data(), true)
        }
        let body = contentLength > 0 ? try await readExact(contentLength) : Data()
        return (head, body, false)
    }

    func readHTTPResponse(forMethod method: HTTPMethod, maxBodyBytes: Int = 16 * 1024 * 1024) async throws -> (status: HTTPResponseStatus, headers: HTTPHeaders, body: Data) {
        let headerBytes = try await readUntil(Data("\r\n\r\n".utf8), maxBytes: 65_536)
        guard let headerText = String(data: headerBytes, encoding: .utf8) else {
            throw HTTPStreamError.malformedHeader
        }
        let lines = headerText.components(separatedBy: "\r\n")
        guard let statusLine = lines.first else {
            throw HTTPStreamError.malformedHeader
        }
        let parts = statusLine.split(separator: " ", maxSplits: 2)
        guard parts.count >= 2, let code = UInt(parts[1]) else {
            throw HTTPStreamError.malformedHeader
        }
        let reason = parts.count >= 3 ? String(parts[2]) : ""
        var headers = HTTPHeaders()
        for line in lines.dropFirst() where !line.isEmpty {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces)
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers.add(name: name, value: value)
        }
        let status = HTTPResponseStatus(code: code, reasonPhrase: reason)

        // HEAD 请求或 204/304 响应不读取响应体
        if method == .HEAD || code == 204 || code == 304 || (code >= 100 && code < 200) {
            return (status, headers, Data())
        }
        let transferEncoding = headers.first(name: "Transfer-Encoding")?.lowercased() ?? ""
        if transferEncoding.contains("chunked") {
            let body = try await readChunkedBody(maxBytes: maxBodyBytes)
            return (status, headers, body)
        }
        if let lenStr = headers.first(name: "Content-Length"),
           let contentLength = Int(lenStr.trimmingCharacters(in: .whitespaces)),
           contentLength >= 0 {
            if contentLength > maxBodyBytes { throw HTTPStreamError.payloadTooLarge }
            let body = contentLength > 0 ? try await readExact(contentLength) : Data()
            return (status, headers, body)
        }
        // 无 Content-Length 且非 chunked：读到对端关闭
        var body = buffer
        buffer.removeAll(keepingCapacity: false)
        while true {
            do {
                let chunk = try await receiveChunk()
                if !chunk.isEmpty {
                    if body.count + chunk.count > maxBodyBytes { throw HTTPStreamError.payloadTooLarge }
                    body.append(chunk)
                }
            } catch HTTPStreamError.closed {
                break
            }
        }
        return (status, headers, body)
    }

    func sendData(_ data: Data) async throws {
        guard !data.isEmpty else { return }
        if stateLock.withLock({ cancelled }) {
            throw CancellationError()
        }
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error {
                    cont.resume(throwing: error)
                } else {
                    cont.resume()
                }
            })
        }
    }

    /// 逐片 64 KiB 背压写出，避免大块传输缓冲膨胀，并在每片真正写出到内核后回调 onBytesWritten。
    func sendBodyWithBackpressure(_ body: Data, onBytesWritten: (@Sendable (Int) -> Void)?) async throws {
        guard !body.isEmpty else { return }
        let sliceSize = 65_536
        if body.count <= sliceSize {
            try await sendData(body)
            onBytesWritten?(body.count)
            return
        }
        var offset = 0
        let total = body.count
        while offset < total {
            let end = min(total, offset + sliceSize)
            let slice = body.subdata(in: offset..<end)
            try await sendData(slice)
            onBytesWritten?(end - offset)
            offset = end
        }
    }
}

private func normalizeRemoteEndpoint(_ endpoint: NWEndpoint?) -> NWEndpoint? {
    guard case .hostPort(let host, let port) = endpoint else { return nil }
    var raw = "\(host)"
    if let pct = raw.firstIndex(of: "%") {
        raw = String(raw[..<pct])
    }
    if raw.hasPrefix("::ffff:") {
        raw = String(raw.dropFirst("::ffff:".count))
    }
    return .hostPort(host: NWEndpoint.Host(raw), port: port)
}

// MARK: - 纯原生 Network.framework mTLS HTTP/1.1 Keep-Alive 服务端

public final class LANHTTPServer: @unchecked Sendable {
    private static let serverQueue = DispatchQueue(label: "com.purepaste.lan.server", qos: .userInitiated)
    private static let maxBodyBytes = 12 * 1024 * 1024

    private let deviceId: String
    private let deviceName: String
    private let spaceId: String
    private let identity: DeviceIdentity
    private let handler: @Sendable (LANHTTPRequest) async -> LANHTTPResponse
    private let ready: @Sendable (UInt16) -> Void
    private let inbound: @Sendable (String) -> Void
    private let cancelOutboundDial: @Sendable (String) -> Void
    private var listener: NWListener?
    private var dnsServiceRef: DNSServiceRef?
    private let lock = NSLock()
    private var startedPort: UInt16 = 0
    private var activeConnections: [ObjectIdentifier: NWConnection] = [:]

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
        let params = try NativeTLSFactory.makeServerParameters(identity: identity)

        func bindListener(port: NWEndpoint.Port?) throws -> (NWListener, UInt16) {
            let newListener = if let port {
                try NWListener(using: params, on: port)
            } else {
                try NWListener(using: params)
            }
            let sem = DispatchSemaphore(value: 0)
            let stateBox = ListenerBindBox()
            newListener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if let bound = newListener.port?.rawValue, bound > 0 {
                        stateBox.complete(.success(bound), semaphore: sem)
                    } else {
                        stateBox.complete(.failure(URLError(.cannotConnectToHost)), semaphore: sem)
                    }
                case .failed(let err):
                    stateBox.complete(.failure(err), semaphore: sem)
                case .cancelled:
                    stateBox.complete(.failure(CancellationError()), semaphore: sem)
                default:
                    break
                }
            }
            newListener.newConnectionHandler = { [weak self] conn in
                self?.accept(connection: conn)
            }
            newListener.start(queue: Self.serverQueue)
            if sem.wait(timeout: .now() + 3.0) == .timedOut {
                newListener.cancel()
                throw URLError(.timedOut)
            }
            let boundPort = try stateBox.result.get()
            return (newListener, boundPort)
        }

        let (boundListener, actualPort): (NWListener, UInt16)
        if preferredPort > 0, let nwPort = NWEndpoint.Port(rawValue: preferredPort),
           let result = try? bindListener(port: nwPort) {
            (boundListener, actualPort) = result
        } else {
            (boundListener, actualPort) = try bindListener(port: nil)
        }

        lock.withLock {
            listener = boundListener
            startedPort = actualPort
        }
        startBonjour(port: actualPort)
        ready(actualPort)
    }

    private func accept(connection: NWConnection) {
        let connId = ObjectIdentifier(connection)
        lock.withLock { activeConnections[connId] = connection }

        let reqHandler = handler
        let inboundCb = inbound
        let cancelDial = cancelOutboundDial

        Task.detached(priority: .userInitiated) { [weak self] in
            defer {
                connection.cancel()
                self?.lock.withLock { _ = self?.activeConnections.removeValue(forKey: connId) }
            }
            guard (try? await Self.waitForReady(connection: connection, timeoutSeconds: 8)) != nil else {
                return
            }
            let stream = NWByteStream(connection: connection)
            let remoteEP = normalizeRemoteEndpoint(connection.endpoint) ?? normalizeRemoteEndpoint(connection.currentPath?.remoteEndpoint)
            let tlsPeerPin = NativeTLSFactory.extractPeerSPKIPin(from: connection)

            while true {
                let parsed: (head: HTTPRequestHead, body: Data, overflow: Bool)
                do {
                    parsed = try await stream.readHTTPRequest(maxBodyBytes: Self.maxBodyBytes)
                } catch {
                    break
                }

                let keepAlive = parsed.head.isKeepAlive && !parsed.overflow
                let response: LANHTTPResponse
                if parsed.overflow {
                    response = .json(status: .payloadTooLarge, body: ProtocolV3.protocolError(code: "payload_too_large", message: "请求体过大"))
                } else {
                    let req = LANHTTPRequest(
                        head: parsed.head,
                        body: parsed.body,
                        remoteEndpoint: remoteEP,
                        tlsPeerPin: tlsPeerPin ?? NativeTLSFactory.extractPeerSPKIPin(from: connection)
                    )
                    response = await reqHandler(req)
                    if let peerId = response.authenticatedPeerId {
                        cancelDial(peerId)
                        inboundCb(peerId)
                    }
                }

                var headers = response.headers
                if parsed.head.method != .HEAD || headers.first(name: "Content-Length") == nil {
                    headers.replaceOrAdd(name: "Content-Length", value: "\(response.body.count)")
                }
                headers.replaceOrAdd(name: "X-PurePaste-Protocol", value: "\(ProtocolV3.protocolVersion)")
                headers.replaceOrAdd(name: "Connection", value: keepAlive ? "keep-alive" : "close")

                var headText = "HTTP/1.1 \(response.status.code) \(response.status.reasonPhrase)\r\n"
                for (k, v) in headers.entries {
                    headText += "\(k): \(v)\r\n"
                }
                headText += "\r\n"

                do {
                    try await stream.sendData(Data(headText.utf8))
                    if parsed.head.method != .HEAD && !response.body.isEmpty {
                        try await stream.sendBodyWithBackpressure(response.body, onBytesWritten: response.onBytesWritten)
                    }
                    response.afterSend?()
                } catch {
                    break
                }
                if !keepAlive {
                    break
                }
            }
        }
    }

    fileprivate static func waitForReady(connection: NWConnection, timeoutSeconds: TimeInterval) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let gate = OneShotResume(cont)
            let timer = DispatchSource.makeTimerSource(queue: serverQueue)
            timer.schedule(deadline: .now() + max(1.0, timeoutSeconds))
            timer.setEventHandler {
                timer.cancel()
                if gate.resume(throwing: URLError(.timedOut)) {
                    connection.cancel()
                }
            }
            timer.resume()

            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    timer.cancel()
                    connection.stateUpdateHandler = nil
                    _ = gate.resume()
                case .failed(let err):
                    timer.cancel()
                    connection.stateUpdateHandler = nil
                    _ = gate.resume(throwing: err)
                case .cancelled:
                    timer.cancel()
                    connection.stateUpdateHandler = nil
                    _ = gate.resume(throwing: CancellationError())
                default:
                    break
                }
            }
            connection.start(queue: serverQueue)
        }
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
        let (l, sdRef, conns) = lock.withLock { () -> (NWListener?, DNSServiceRef?, [NWConnection]) in
            let prevL = listener; listener = nil
            let prevR = dnsServiceRef; dnsServiceRef = nil
            let prevC = Array(activeConnections.values)
            activeConnections.removeAll()
            return (prevL, prevR, prevC)
        }
        if let sdRef { DNSServiceRefDeallocate(sdRef) }
        l?.cancel()
        for c in conns { c.cancel() }
    }
}

private final class ListenerBindBox: @unchecked Sendable {
    private let lock = NSLock()
    private var completed = false
    private(set) var result: Result<UInt16, Error> = .failure(URLError(.unknown))

    func complete(_ value: Result<UInt16, Error>, semaphore: DispatchSemaphore) {
        let shouldSignal = lock.withLock { () -> Bool in
            if completed { return false }
            completed = true
            result = value
            return true
        }
        if shouldSignal {
            semaphore.signal()
        }
    }
}

private final class OneShotResume: @unchecked Sendable {
    private let lock = NSLock()
    private var cont: CheckedContinuation<Void, Error>?

    init(_ cont: CheckedContinuation<Void, Error>) {
        self.cont = cont
    }

    func resume() -> Bool {
        guard let c = lock.withLock({ let tmp = cont; cont = nil; return tmp }) else { return false }
        c.resume()
        return true
    }

    func resume(throwing error: Error) -> Bool {
        guard let c = lock.withLock({ let tmp = cont; cont = nil; return tmp }) else { return false }
        c.resume(throwing: error)
        return true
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

// MARK: - 纯原生 Network.framework HTTP/1.1 Keep-Alive mTLS 客户端（SPKI Pinning + 连接池 + 活跃超时）

public final class LANHTTPClient: @unchecked Sendable {
    private struct PoolKey: Hashable {
        let peerId: String
        let endpointDescription: String
        let pinnedSPKI: String
    }

    private struct PooledConnection {
        let stream: NWByteStream
        let peerPin: String?
        let idleSince: Date
    }

    private final class ActiveHandle: @unchecked Sendable {
        let stream: NWByteStream
        private let lock = NSLock()
        private var cancelledByPeer = false

        init(stream: NWByteStream) {
            self.stream = stream
        }

        var wasCancelledByPeer: Bool { lock.withLock { cancelledByPeer } }

        func cancelByPeer() {
            lock.withLock { cancelledByPeer = true }
            stream.close()
        }
    }

    private static let maxIdlePerKey = 4
    private static let idleTTLSeconds: TimeInterval = 30

    private let identity: DeviceIdentity
    private let lock = NSLock()
    private var idlePool: [PoolKey: [PooledConnection]] = [:]
    private var activeRequestsByPeer: [String: [ObjectIdentifier: ActiveHandle]] = [:]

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
            conn.stream.close()
        }
    }

    public func cancelOutstandingRequests(for peerId: String) {
        let lower = peerId.lowercased()
        let (handles, pooled) = lock.withLock { () -> ([ActiveHandle], [PooledConnection]) in
            let active = activeRequestsByPeer.removeValue(forKey: lower).map { Array($0.values) } ?? []
            var idle: [PooledConnection] = []
            for key in idlePool.keys where key.peerId == lower {
                if let list = idlePool.removeValue(forKey: key) {
                    idle.append(contentsOf: list)
                }
            }
            return (active, idle)
        }
        for h in handles { h.cancelByPeer() }
        for conn in pooled { conn.stream.close() }
    }

    private func checkoutIdleConnection(for key: PoolKey) -> PooledConnection? {
        let now = Date()
        var stale: [PooledConnection] = []
        let chosen: PooledConnection? = lock.withLock {
            guard var list = idlePool[key], !list.isEmpty else { return nil }
            var found: PooledConnection?
            while let last = list.popLast() {
                if last.stream.isOpen && now.timeIntervalSince(last.idleSince) < Self.idleTTLSeconds {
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
        for conn in stale { conn.stream.close() }
        return chosen
    }

    private func returnConnection(_ conn: PooledConnection, for key: PoolKey) {
        guard conn.stream.isOpen else {
            conn.stream.close()
            return
        }
        var evicted: [PooledConnection] = []
        let now = Date()
        lock.withLock {
            var list = idlePool[key] ?? []
            list.removeAll { existing in
                if !existing.stream.isOpen || now.timeIntervalSince(existing.idleSince) >= Self.idleTTLSeconds {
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
        for old in evicted { old.stream.close() }
    }

    private func openConnection(
        endpoint: NWEndpoint,
        pinnedSPKI: String?,
        timeoutSeconds: Int64
    ) async throws -> (stream: NWByteStream, peerPin: String?) {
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
        let cleanHost = rawHost.split(separator: "%", maxSplits: 1).first.map(String.init) ?? rawHost
        let target = NWEndpoint.hostPort(host: NWEndpoint.Host(cleanHost), port: nwPort)

        let pinBox = PeerPinBox()
        let params = try NativeTLSFactory.makeClientParameters(
            identity: identity,
            pinnedSPKI: pinnedSPKI,
            pinBox: pinBox
        )
        let connection = NWConnection(to: target, using: params)
        do {
            try await withTaskCancellationHandler {
                try await LANHTTPServer.waitForReady(
                    connection: connection,
                    timeoutSeconds: TimeInterval(min(max(2, timeoutSeconds), 8))
                )
            } onCancel: {
                connection.cancel()
            }
        } catch {
            connection.cancel()
            throw error
        }
        let verifiedPin = pinBox.value ?? NativeTLSFactory.extractPeerSPKIPin(from: connection)
        if let expected = pinnedSPKI {
            guard let actual = verifiedPin, SyncCrypto.secureCompare(Data(actual.utf8), Data(expected.utf8)) else {
                connection.cancel()
                throw URLError(.serverCertificateUntrusted)
            }
        }
        return (NWByteStream(connection: connection), verifiedPin)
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
                    stream: pooled.stream, peerPin: pooled.peerPin,
                    peerId: peerId, poolKey: poolKey,
                    method: method, pathAndQuery: pathAndQuery,
                    headers: headers, body: body, timeoutSeconds: timeoutSeconds
                )
            } catch is CancellationError {
                pooled.stream.close()
                throw CancellationError()
            } catch {
                pooled.stream.close()
            }
        }

        let (stream, peerPin) = try await openConnection(endpoint: endpoint, pinnedSPKI: pinnedSPKI, timeoutSeconds: timeoutSeconds)
        return try await performRequest(
            stream: stream, peerPin: peerPin,
            peerId: peerId, poolKey: poolKey,
            method: method, pathAndQuery: pathAndQuery,
            headers: headers, body: body, timeoutSeconds: timeoutSeconds
        )
    }

    private func performRequest(
        stream: NWByteStream,
        peerPin: String?,
        peerId: String?,
        poolKey: PoolKey?,
        method: HTTPMethod,
        pathAndQuery: String,
        headers: [(String, String)],
        body: Data,
        timeoutSeconds: Int64
    ) async throws -> LANHTTPResponse {
        let handle = ActiveHandle(stream: stream)
        let handleId = ObjectIdentifier(handle)
        let key = peerId?.lowercased()
        if let key {
            lock.withLock { activeRequestsByPeer[key, default: [:]][handleId] = handle }
        }
        defer {
            if let key {
                lock.withLock { _ = activeRequestsByPeer[key]?.removeValue(forKey: handleId) }
            }
        }

        let timeoutTask = Task {
            try? await Task.sleep(for: .seconds(max(1, timeoutSeconds)))
            guard !Task.isCancelled else { return }
            stream.close()
        }
        defer { timeoutTask.cancel() }

        var reqHeaders = HTTPHeaders()
        reqHeaders.add(name: "Host", value: "purepaste.lan")
        reqHeaders.add(name: "X-PurePaste-Protocol", value: "\(ProtocolV3.protocolVersion)")
        reqHeaders.add(name: "Content-Length", value: "\(body.count)")
        reqHeaders.add(name: "Connection", value: poolKey != nil ? "keep-alive" : "close")
        for (k, v) in headers { reqHeaders.replaceOrAdd(name: k, value: v) }

        var headText = "\(method.rawValue) \(pathAndQuery) HTTP/1.1\r\n"
        for (k, v) in reqHeaders.entries {
            headText += "\(k): \(v)\r\n"
        }
        headText += "\r\n"

        return try await withTaskCancellationHandler {
            do {
                try await stream.sendData(Data(headText.utf8))
                if !body.isEmpty {
                    try await stream.sendBodyWithBackpressure(body, onBytesWritten: nil)
                }
                let (status, respHeaders, respBody) = try await stream.readHTTPResponse(forMethod: method)
                let resp = LANHTTPResponse(
                    status: status,
                    headers: respHeaders,
                    body: respBody,
                    tlsPeerPin: peerPin
                )
                let connHeader = respHeaders.values(for: "Connection").joined(separator: ",").lowercased()
                let serverRequestsClose = connHeader.contains("close")
                if let poolKey, !serverRequestsClose, stream.isOpen {
                    returnConnection(PooledConnection(stream: stream, peerPin: peerPin, idleSince: Date()), for: poolKey)
                } else {
                    stream.close()
                }
                return resp
            } catch {
                stream.close()
                if handle.wasCancelledByPeer || Task.isCancelled {
                    throw CancellationError()
                }
                throw error
            }
        } onCancel: {
            stream.close()
        }
    }
}
