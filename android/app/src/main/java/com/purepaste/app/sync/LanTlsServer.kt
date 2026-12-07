package com.purepaste.app.sync

import com.purepaste.app.crypto.ProtocolCrypto
import com.purepaste.app.crypto.TlsIdentityStore
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.launch
import java.io.BufferedInputStream
import java.io.BufferedOutputStream
import java.net.InetSocketAddress
import java.net.Socket
import java.net.SocketTimeoutException
import java.security.cert.X509Certificate
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicBoolean
import javax.net.ssl.SSLServerSocket
import javax.net.ssl.SSLSocket

/**
 * Protocol Suite v3 纯 HTTP/1.1 Keep-Alive mTLS LAN 服务端（零手搓 WebSocket、零 runBlocking）。
 * 使用有界协程并发（Dispatchers.IO.limitedParallelism(32)）与 activeSockets 跟踪，stop() 瞬间断链无泄漏。
 */
class LanTlsServer(
    private val identity: TlsIdentityStore,
    private val authenticator: LanRequestAuthenticator,
    private val onAuthenticatedInbound: suspend (AuthenticatedPeer, String, Int?) -> Unit,
    private val handler: suspend (LanHttpRequest, AuthenticatedPeer?) -> LanHttpResponse,
) {
    private val running = AtomicBoolean(false)
    private val activeSockets = ConcurrentHashMap.newKeySet<Socket>()
    @OptIn(kotlinx.coroutines.ExperimentalCoroutinesApi::class)
    private val ioDispatcher = Dispatchers.IO.limitedParallelism(32)
    private var serverScope: CoroutineScope? = null
    private var server: SSLServerSocket? = null
    @Volatile var boundPort: Int = 0; private set

    fun start(preferredPort: Int): Int {
        if (running.get()) return boundPort
        val factory = identity.serverSslContext().serverSocketFactory
        var last: Throwable? = null
        for (offset in 0 until 64) {
            val port = 23000 + ((preferredPort - 23000 + offset) % 26001)
            try {
                val candidate = factory.createServerSocket() as SSLServerSocket
                candidate.enabledProtocols = candidate.supportedProtocols.filter { it == "TLSv1.2" || it == "TLSv1.3" }.toTypedArray()
                candidate.wantClientAuth = true
                candidate.reuseAddress = true
                candidate.bind(InetSocketAddress(port))
                val scope = CoroutineScope(SupervisorJob() + ioDispatcher)
                server = candidate
                serverScope = scope
                boundPort = port
                running.set(true)
                scope.launch { acceptLoop(candidate, scope) }
                return port
            } catch (error: Throwable) {
                last = error
            }
        }
        throw IllegalStateException("lan_port_unavailable", last)
    }

    fun stop() {
        running.set(false)
        runCatching { server?.close() }
        server = null
        boundPort = 0
        val toClose = activeSockets.toList()
        activeSockets.clear()
        toClose.forEach { runCatching { it.close() } }
        serverScope?.cancel()
        serverScope = null
    }

    private fun acceptLoop(listener: SSLServerSocket, scope: CoroutineScope) {
        while (running.get()) {
            val socket = runCatching { listener.accept() }.getOrNull() ?: break
            activeSockets.add(socket)
            scope.launch {
                try {
                    socket.use { serveKeepAlive(it) }
                } catch (error: Throwable) {
                    if (error !is SocketTimeoutException && running.get()) {
                        android.util.Log.w("PurePasteLan", "LAN serve error: ${error.javaClass.simpleName}: ${error.message}")
                    }
                } finally {
                    activeSockets.remove(socket)
                }
            }
        }
    }

    private suspend fun serveKeepAlive(socket: Socket) {
        socket.soTimeout = 60_000
        socket.tcpNoDelay = true
        val sslSocket = socket as SSLSocket
        sslSocket.startHandshake()
        val peerPin = runCatching {
            val certificate = sslSocket.session.peerCertificates.first() as X509Certificate
            ProtocolCrypto.base64Url(ProtocolCrypto.sha256(certificate.publicKey.encoded))
        }.getOrNull()
        val input = BufferedInputStream(socket.getInputStream(), 65_536)
        val output = BufferedOutputStream(socket.getOutputStream(), 65_536)

        var requestsServed = 0
        while (running.get() && requestsServed < 256) {
            val head = try {
                readHeaders(input)
            } catch (_: SocketTimeoutException) {
                return
            } ?: return
            requestsServed += 1

            val requestLine = head.firstOrNull()?.split(' ') ?: return
            if (requestLine.size != 3 || !requestLine[2].startsWith("HTTP/1.")) {
                writeResponse(output, ProtocolValidator.error(400, "invalid_request"), keepAlive = false)
                return
            }
            val headers = head.drop(1).associate { line ->
                line.substringBefore(':').trim().lowercase() to line.substringAfter(':', "").trim()
            }
            val clientWantsClose = headers["connection"]?.lowercase()?.contains("close") == true
            val canKeepAlive = !clientWantsClose && requestLine[2] == "HTTP/1.1" && requestsServed < 256

            val preliminary = LanHttpRequest(
                method = requestLine[0],
                target = requestLine[1],
                headers = headers,
                body = ByteArray(0),
                remoteHost = socket.inetAddress.hostAddress.orEmpty(),
                peerSpkiSha256 = peerPin,
            )

            val isChunked = headers["transfer-encoding"]?.lowercase()?.contains("chunked") == true
            val body: ByteArray? = if (isChunked) {
                readChunked(input, maxBytes = 16 * 1024 * 1024)
            } else {
                val length = headers["content-length"]?.toIntOrNull() ?: 0
                if (length !in 0..(16 * 1024 * 1024)) {
                    writeResponse(output, ProtocolValidator.error(413, "body_too_large"), keepAlive = false)
                    return
                }
                if (length > 0) readExact(input, length) else ByteArray(0)
            }
            if (body == null) {
                writeResponse(output, ProtocolValidator.error(400, "truncated_body"), keepAlive = false)
                return
            }

            val preflightErr = ProtocolValidator.preflight(preliminary)
            if (preflightErr != null) {
                writeResponse(output, preflightErr, keepAlive = canKeepAlive)
                if (!canKeepAlive) return
                continue
            }

            val request = preliminary.copy(body = body)
            val unauthenticatedRoute = request.path.startsWith("/lan/v3/pair/") || request.path == "/lan/v3/health" || request.path == "/v3/health"
            val peer = if (unauthenticatedRoute) {
                null
            } else {
                runCatching { authenticator.authenticate(request) }.getOrElse {
                    writeResponse(
                        output,
                        ProtocolValidator.error(401, (it as? ProtocolFailure)?.code ?: "authentication_failed"),
                        keepAlive = false,
                    )
                    return
                }
            }
            if (peer != null) {
                val advertisedPort = request.header("X-Lan-Port")?.toIntOrNull()?.takeIf { it in 1..65535 }
                normalizeIpv4Host(request.remoteHost)?.let { ipv4Host ->
                    onAuthenticatedInbound(peer, ipv4Host, advertisedPort)
                }
                if (peer.isStaleEpochKnock) {
                    // 已验证离线旧代次对端敲门：路由已刷新并将由运行时异步补发 /lan/v3/key-rotate，普通数据接口仍返回 409
                    writeResponse(output, ProtocolValidator.error(409, "key_epoch_mismatch"), keepAlive = canKeepAlive)
                    if (!canKeepAlive) return
                    continue
                }
            }

            val response = runCatching { handler(request, peer) }.getOrElse {
                ProtocolValidator.error(400, (it as? ProtocolFailure)?.code ?: "invalid_request")
            }
            writeResponse(output, response, keepAlive = canKeepAlive, includeBody = request.method != "HEAD")
            response.afterFlush?.invoke()
            if (!canKeepAlive) return
        }
    }

    private fun normalizeIpv4Host(raw: String): String? {
        val stripped = raw.trim().removePrefix("::ffff:").substringBefore('%')
        val parts = stripped.split('.')
        if (parts.size != 4) return null
        return if (parts.all { it.toIntOrNull() in 0..255 }) stripped else null
    }

    private fun readHeaders(input: BufferedInputStream): List<String>? {
        val bytes = ArrayList<Byte>(256)
        while (bytes.size < 64 * 1024) {
            val value = input.read()
            if (value < 0) return null
            bytes.add(value.toByte())
            val n = bytes.size
            if (n >= 4 && bytes[n - 4] == 13.toByte() && bytes[n - 3] == 10.toByte() &&
                bytes[n - 2] == 13.toByte() && bytes[n - 1] == 10.toByte()
            ) {
                return bytes.toByteArray().decodeToString().dropLast(4).split("\r\n")
            }
        }
        return null
    }

    private fun readExact(input: BufferedInputStream, length: Int): ByteArray? {
        val buf = ByteArray(length)
        var offset = 0
        while (offset < length) {
            val read = input.read(buf, offset, length - offset)
            if (read < 0) return null
            offset += read
        }
        return buf
    }

    /** 支持 HTTP/1.1 Transfer-Encoding: chunked 解码，防止部分客户端（如 .NET/OkHttp 流式请求）被读成空体。 */
    private fun readChunked(input: BufferedInputStream, maxBytes: Int): ByteArray? {
        val out = java.io.ByteArrayOutputStream()
        while (true) {
            val sizeLine = readCrLfLine(input) ?: return null
            val chunkSize = sizeLine.substringBefore(';').trim().toIntOrNull(16) ?: return null
            if (chunkSize < 0) return null
            if (chunkSize == 0) {
                // 吞掉可选 trailer headers 直到空行
                while (true) {
                    val trailer = readCrLfLine(input) ?: return null
                    if (trailer.isEmpty()) break
                }
                return out.toByteArray()
            }
            if (out.size() + chunkSize > maxBytes) return null
            val chunk = readExact(input, chunkSize) ?: return null
            out.write(chunk)
            val crlf = readExact(input, 2) ?: return null
            if (crlf[0] != 13.toByte() || crlf[1] != 10.toByte()) return null
        }
    }

    private fun readCrLfLine(input: BufferedInputStream): String? {
        val line = ArrayList<Byte>(64)
        while (line.size < 4096) {
            val b = input.read()
            if (b < 0) return null
            line.add(b.toByte())
            val n = line.size
            if (n >= 2 && line[n - 2] == 13.toByte() && line[n - 1] == 10.toByte()) {
                return line.toByteArray().decodeToString(0, n - 2)
            }
        }
        return null
    }

    private fun writeResponse(
        output: BufferedOutputStream,
        response: LanHttpResponse,
        keepAlive: Boolean,
        includeBody: Boolean = true,
    ) {
        val reason = mapOf(
            200 to "OK", 201 to "Created", 202 to "Accepted", 204 to "No Content", 206 to "Partial Content",
            400 to "Bad Request", 401 to "Unauthorized", 403 to "Forbidden", 404 to "Not Found",
            409 to "Conflict", 413 to "Payload Too Large", 415 to "Unsupported Media Type",
            426 to "Upgrade Required", 429 to "Too Many Requests",
        )[response.status] ?: "Error"

        val streamPair = if (includeBody) response.streamProvider?.invoke() else null
        val contentLength = streamPair?.second ?: response.body.size.toLong()
        val headers = linkedMapOf(
            "Content-Length" to contentLength.toString(),
            "Content-Type" to response.contentType,
            "Connection" to if (keepAlive) "keep-alive" else "close",
            "X-PurePaste-Protocol" to "3",
        )
        if (keepAlive) headers["Keep-Alive"] = "timeout=60, max=256"
        headers.putAll(response.headers)

        output.write("HTTP/1.1 ${response.status} $reason\r\n".toByteArray(Charsets.UTF_8))
        headers.forEach { (key, value) -> output.write("$key: $value\r\n".toByteArray(Charsets.UTF_8)) }
        output.write("\r\n".toByteArray(Charsets.UTF_8))
        if (includeBody) {
            if (streamPair != null) {
                streamPair.first.use { stream ->
                    val buf = ByteArray(64 * 1024)
                    while (true) {
                        val n = stream.read(buf)
                        if (n < 0) break
                        output.write(buf, 0, n)
                        response.onBytesWritten?.invoke(n)
                    }
                }
            } else if (response.body.isNotEmpty()) {
                output.write(response.body)
                response.onBytesWritten?.invoke(response.body.size)
            }
        }
        output.flush()
        response.onBodySent?.invoke()
    }
}
