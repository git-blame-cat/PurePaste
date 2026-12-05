package com.purepaste.app.sync

import com.purepaste.app.crypto.ProtocolCrypto
import com.purepaste.app.crypto.TlsIdentityStore
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.runBlocking
import java.io.BufferedInputStream
import java.io.BufferedOutputStream
import java.io.ByteArrayOutputStream
import java.net.InetSocketAddress
import java.net.Socket
import java.security.MessageDigest
import java.util.Base64
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean
import javax.net.ssl.SSLServerSocket
import javax.net.ssl.SSLSocket
import java.security.cert.X509Certificate

class LanTlsServer(
    private val identity: TlsIdentityStore,
    private val authenticator: LanRequestAuthenticator,
    private val onAuthenticatedInbound: suspend (AuthenticatedPeer, String, Int?) -> Unit,
    private val handler: suspend (LanHttpRequest, AuthenticatedPeer?) -> LanHttpResponse,
    private val webSocketHello: suspend (AuthenticatedPeer) -> String,
    private val webSocketHandler: suspend (String, AuthenticatedPeer) -> WebSocketReply?,
) {
    private val running = AtomicBoolean(false)
    private val executor = Executors.newCachedThreadPool()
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
                server = candidate
                boundPort = port
                running.set(true)
                executor.execute { acceptLoop(candidate) }
                return port
            } catch (error: Throwable) { last = error }
        }
        throw IllegalStateException("lan_port_unavailable", last)
    }

    fun stop() {
        running.set(false)
        runCatching { server?.close() }
        server = null
        boundPort = 0
    }

    private fun acceptLoop(listener: SSLServerSocket) {
        while (running.get()) {
            val socket = runCatching { listener.accept() }.getOrNull() ?: break
            executor.execute { socket.use(::serve) }
        }
    }

    private fun serve(socket: Socket) {
        socket.soTimeout = 30_000
        val sslSocket = socket as SSLSocket
        sslSocket.startHandshake()
        val peerPin = runCatching {
            val certificate = sslSocket.session.peerCertificates.first() as X509Certificate
            ProtocolCrypto.base64Url(ProtocolCrypto.sha256(certificate.publicKey.encoded))
        }.getOrNull()
        val input = BufferedInputStream(socket.getInputStream())
        val output = BufferedOutputStream(socket.getOutputStream())
        val head = readHeaders(input) ?: return
        val requestLine = head.first().split(' ')
        if (requestLine.size != 3 || requestLine[2] != "HTTP/1.1") return write(output, ProtocolValidator.error(400, "invalid_request"))
        val headers = head.drop(1).associate { line -> line.substringBefore(':').trim().lowercase() to line.substringAfter(':').trim() }
        val preliminary = LanHttpRequest(requestLine[0], requestLine[1], headers, ByteArray(0), socket.inetAddress.hostAddress.orEmpty(), peerPin)
        ProtocolValidator.preflight(preliminary)?.let { return write(output, it) }
        val length = headers["content-length"]?.toIntOrNull() ?: 0
        if (length !in 0..(8 * 1024 * 1024)) return write(output, ProtocolValidator.error(413, "body_too_large"))
        val body = input.readNBytes(length)
        if (body.size != length) return write(output, ProtocolValidator.error(400, "truncated_body"))
        val request = preliminary.copy(body = body)
        val unauthenticatedRoute = request.path.startsWith("/lan/v2/pair/") || request.path == "/v2/health"
        val peer = if (unauthenticatedRoute) null else runCatching { runBlocking { authenticator.authenticate(request) } }.getOrElse {
            return write(output, ProtocolValidator.error(401, (it as? ProtocolFailure)?.code ?: "authentication_failed"))
        }
        if (peer != null) {
            val advertisedPort = request.header("X-Lan-Port")?.toIntOrNull()?.takeIf { it in 1..65535 }
            runBlocking { onAuthenticatedInbound(peer, request.remoteHost, advertisedPort) }
        }
        if (headers["upgrade"]?.equals("websocket", true) == true) {
            if (peer == null || request.path != "/v2/ws") return write(output, ProtocolValidator.error(403, "pairing_websocket_forbidden"))
            return upgradeWebSocket(input, output, headers, peer)
        }
        val response = runCatching { runBlocking { handler(request, peer) } }
            .getOrElse { ProtocolValidator.error(400, (it as? ProtocolFailure)?.code ?: "invalid_request") }
        write(output, response, includeBody = request.method != "HEAD")
        response.afterFlush?.let { runBlocking { it() } }
    }

    private fun readHeaders(input: BufferedInputStream): List<String>? {
        val bytes = ArrayList<Byte>()
        while (bytes.size < 64 * 1024) {
            val value = input.read()
            if (value < 0) return null
            bytes.add(value.toByte())
            val n = bytes.size
            if (n >= 4 && bytes[n-4] == 13.toByte() && bytes[n-3] == 10.toByte() && bytes[n-2] == 13.toByte() && bytes[n-1] == 10.toByte()) {
                return bytes.toByteArray().decodeToString().dropLast(4).split("\r\n")
            }
        }
        return null
    }

    private fun write(output: BufferedOutputStream, response: LanHttpResponse, includeBody: Boolean = true) {
        val reason = mapOf(200 to "OK", 201 to "Created", 202 to "Accepted", 204 to "No Content", 206 to "Partial Content", 400 to "Bad Request", 401 to "Unauthorized", 403 to "Forbidden", 404 to "Not Found", 409 to "Conflict", 413 to "Payload Too Large", 415 to "Unsupported Media Type", 426 to "Upgrade Required", 429 to "Too Many Requests")[response.status] ?: "Error"
        val headers = linkedMapOf("Content-Length" to response.body.size.toString(), "Content-Type" to response.contentType, "Connection" to "close", "X-PurePaste-Protocol" to "2") + response.headers
        output.write("HTTP/1.1 ${response.status} $reason\r\n".toByteArray())
        headers.forEach { (key, value) -> output.write("$key: $value\r\n".toByteArray()) }
        output.write("\r\n".toByteArray())
        if (includeBody) output.write(response.body)
        output.flush()
    }

    private fun upgradeWebSocket(input: BufferedInputStream, output: BufferedOutputStream, headers: Map<String, String>, peer: AuthenticatedPeer) {
        val key = headers["sec-websocket-key"] ?: return write(output, ProtocolValidator.error(400, "missing_websocket_key"))
        val accept = Base64.getEncoder().encodeToString(MessageDigest.getInstance("SHA-1").digest((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").toByteArray()))
        output.write("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: $accept\r\nX-PurePaste-Protocol: 2\r\n\r\n".toByteArray())
        output.flush()
        val hello = runCatching { runBlocking { webSocketHello(peer) } }.getOrElse { return }
        sendFrame(output, 1, hello.toByteArray())
        while (running.get()) {
            val payload = readTextMessage(input, output) ?: break
            val response = runBlocking { webSocketHandler(payload, peer) } ?: continue
            sendFrame(output, 1, response.message.toByteArray())
            response.afterFlush?.let { runBlocking { it() } }
        }
    }

    private fun readTextMessage(input: BufferedInputStream, output: BufferedOutputStream): String? {
        val message = ByteArrayOutputStream()
        var expectingContinuation = false
        while (true) {
            val first = input.read(); val second = input.read()
            if (first < 0 || second < 0) return null
            val finalFrame = first and 0x80 != 0
            val opcode = first and 0x0f
            val masked = second and 0x80 != 0
            if (!masked) { sendClose(output, 1002, "mask_required"); return null }
            var length = (second and 0x7f).toLong()
            if (length == 126L) {
                val high = input.read(); val low = input.read(); if (high < 0 || low < 0) return null
                length = ((high shl 8) or low).toLong()
            } else if (length == 127L) {
                length = 0
                repeat(8) { val value = input.read(); if (value < 0) return null; length = (length shl 8) or value.toLong() }
            }
            if (length !in 0..MAX_WS_MESSAGE_BYTES.toLong() || message.size().toLong() + length > MAX_WS_MESSAGE_BYTES) {
                sendClose(output, 1009, "message_too_large"); return null
            }
            val mask = input.readNBytes(4); if (mask.size != 4) return null
            val payload = input.readNBytes(length.toInt()); if (payload.size != length.toInt()) return null
            payload.indices.forEach { payload[it] = (payload[it].toInt() xor mask[it % 4].toInt()).toByte() }
            when (opcode) {
                8 -> return null
                9 -> { if (!finalFrame || payload.size > 125) { sendClose(output, 1002, "invalid_control_frame"); return null }; sendFrame(output, 10, payload); continue }
                10 -> continue
                1 -> if (expectingContinuation) { sendClose(output, 1002, "unexpected_text_frame"); return null } else expectingContinuation = !finalFrame
                0 -> if (!expectingContinuation) { sendClose(output, 1002, "unexpected_continuation"); return null } else expectingContinuation = !finalFrame
                else -> { sendClose(output, 1003, "unsupported_frame"); return null }
            }
            message.write(payload)
            if (finalFrame) return message.toByteArray().decodeToString()
        }
    }

    private fun sendClose(output: BufferedOutputStream, code: Int, reason: String) {
        val payload = byteArrayOf((code ushr 8).toByte(), code.toByte()) + reason.toByteArray().take(123).toByteArray()
        sendFrame(output, 8, payload)
    }

    private fun sendFrame(output: BufferedOutputStream, opcode: Int, payload: ByteArray) {
        output.write(0x80 or opcode)
        when {
            payload.size < 126 -> output.write(payload.size)
            payload.size <= 65535 -> { output.write(126); output.write(payload.size ushr 8); output.write(payload.size) }
            else -> { output.write(127); repeat(4) { output.write(0) }; output.write(payload.size ushr 24); output.write(payload.size ushr 16); output.write(payload.size ushr 8); output.write(payload.size) }
        }
        output.write(payload)
        output.flush()
    }
}

data class WebSocketReply(val message: String, val afterFlush: (suspend () -> Unit)? = null)
