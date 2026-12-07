package com.purepaste.app.sync

import com.purepaste.app.crypto.ProtocolCrypto
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.serialization.decodeFromString
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.decodeFromJsonElement
import kotlinx.serialization.json.intOrNull
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.longOrNull
import okhttp3.MediaType
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody
import okhttp3.RequestBody.Companion.toRequestBody
import okhttp3.Response
import okhttp3.WebSocket
import okhttp3.WebSocketListener
import okio.BufferedSink
import org.json.JSONArray
import org.json.JSONObject
import java.security.SecureRandom
import java.security.cert.CertificateException
import java.security.cert.X509Certificate
import java.util.concurrent.TimeUnit
import javax.net.ssl.SSLContext
import javax.net.ssl.X509TrustManager

data class HubConfig(
    val baseUrl: String,
    val token: String,
    val deviceId: String,
    val spaceId: String,
    val keyEpoch: Long,
    val tlsSpkiPin: String? = null,
)

data class HubWsChange(
    val cursorFromSeq: Long,
    val latestSeq: Long,
    val prunedThroughSeq: Long,
    val inlineItems: List<HubSyncPulledItem>,
    val latestRemovedAtMs: Long = 0L,
)

data class HubHelloInfo(
    val latestSeq: Long,
    val prunedThroughSeq: Long,
    val spaceResetGeneration: Long,
)

data class HubSpaceResetResult(
    val spaceResetGeneration: Long,
    val latestSeq: Long,
    val prunedThroughSeq: Long,
)

enum class HubConnectionState {
    CONNECTING,
    CONNECTED,
    DISCONNECTED,
}

class HubClient(
    private val scope: CoroutineScope,
    private val onHello: (HubHelloInfo) -> Unit,
    private val onHubChanged: (HubWsChange) -> Unit,
    private val onSpaceReset: (HubSpaceResetResult) -> Unit,
    private val onEpochCutover: (Long) -> Unit,
    private val onDeviceRevoked: () -> Unit = {},
) {
    companion object {
        fun pinnedHttpClient(base: OkHttpClient, tlsSpkiPin: String?): OkHttpClient {
            val cleanPin = tlsSpkiPin?.trim().orEmpty()
            if (cleanPin.isEmpty()) return base
            val expectedDigest = runCatching { ProtocolCrypto.decodeBase64Url(cleanPin) }.getOrNull()
            require(expectedDigest != null && expectedDigest.size == 32) { "Hub 证书指纹格式无效（需 32 字节 Base64URL SPKI 指纹）" }
            val pinningTrustManager = object : X509TrustManager {
                override fun getAcceptedIssuers(): Array<X509Certificate> = emptyArray()
                override fun checkClientTrusted(chain: Array<out X509Certificate>?, authType: String?) = Unit
                override fun checkServerTrusted(chain: Array<out X509Certificate>?, authType: String?) {
                    val leaf = chain?.firstOrNull() ?: throw CertificateException("hub_certificate_missing")
                    val actualDigest = ProtocolCrypto.sha256(leaf.publicKey.encoded)
                    if (!ProtocolCrypto.constantTimeEquals(actualDigest, expectedDigest)) {
                        throw CertificateException("hub_tls_spki_pin_mismatch")
                    }
                }
            }
            val sslFactory = SSLContext.getInstance("TLS").apply {
                init(null, arrayOf(pinningTrustManager), SecureRandom())
            }.socketFactory
            return base.newBuilder()
                .sslSocketFactory(sslFactory, pinningTrustManager)
                .hostnameVerifier { _, _ -> true }
                .build()
        }
    }

    private val backoff = longArrayOf(2, 5, 15, 30, 60, 300)
    private val baseClient = OkHttpClient.Builder()
        .pingInterval(20, TimeUnit.SECONDS)
        .connectTimeout(15, TimeUnit.SECONDS)
        .readTimeout(30, TimeUnit.SECONDS)
        .writeTimeout(30, TimeUnit.SECONDS)
        .build()
    private val wsBaseClient = OkHttpClient.Builder()
        .pingInterval(20, TimeUnit.SECONDS)
        .connectTimeout(15, TimeUnit.SECONDS)
        .readTimeout(0, TimeUnit.MILLISECONDS)
        .writeTimeout(30, TimeUnit.SECONDS)
        .build()

    @Volatile private var activePin: String = ""
    @Volatile private var httpClient: OkHttpClient = baseClient
    @Volatile private var wsClient: OkHttpClient = wsBaseClient
    @Volatile private var config: HubConfig? = null
    private var socket: WebSocket? = null
    private var reconnect: Job? = null
    private var attempt = 0
    @Volatile private var stopped = true
    private val connectionStateMutable = MutableStateFlow(HubConnectionState.CONNECTING)
    val connectionState: StateFlow<HubConnectionState> = connectionStateMutable.asStateFlow()
    private val connectedMutable = MutableStateFlow(false)
    val connected: StateFlow<Boolean> = connectedMutable.asStateFlow()

    private fun setConnectionState(next: HubConnectionState) {
        connectionStateMutable.value = next
        connectedMutable.value = next == HubConnectionState.CONNECTED
    }

    fun currentHttpClient(): OkHttpClient = httpClient
    fun currentConfig(): HubConfig? = config

    @Synchronized
    fun connect(newConfig: HubConfig) {
        require(newConfig.baseUrl.startsWith("https://")) { "hub_requires_https" }
        require(ProtocolValidation.canonicalUuid(newConfig.deviceId) && ProtocolValidation.canonicalUuid(newConfig.spaceId) && newConfig.keyEpoch >= 1)
        val normalizedPin = newConfig.tlsSpkiPin?.trim().orEmpty()
        if (normalizedPin != activePin) {
            httpClient = pinnedHttpClient(baseClient, normalizedPin.ifEmpty { null })
            wsClient = pinnedHttpClient(wsBaseClient, normalizedPin.ifEmpty { null })
            activePin = normalizedPin
        }
        val normalizedCfg = newConfig.copy(tlsSpkiPin = normalizedPin.ifEmpty { null })
        val changed = config != normalizedCfg
        config = normalizedCfg
        stopped = false
        if (!changed && socket != null && connectionStateMutable.value != HubConnectionState.DISCONNECTED) {
            return
        }
        if (changed) {
            val old = socket
            socket = null
            old?.cancel()
        }
        attempt = 0
        setConnectionState(HubConnectionState.CONNECTING)
        openWs()
    }

    /** 前台恢复时检查：已连接或正在握手保持不动，已断开或处于长退避休眠时立即清零退避重连。 */
    @Synchronized
    fun ensureConnectedOnForeground() {
        if (stopped || config == null) return
        if (socket != null && connectionStateMutable.value != HubConnectionState.DISCONNECTED) return
        attempt = 0
        setConnectionState(HubConnectionState.CONNECTING)
        scheduleReconnect(immediate = true)
    }

    /** 仅在系统默认网络真正切换或断网恢复时重连，避免初始回调或 Wi-Fi 续租误杀健康连接。 */
    @Synchronized
    fun onDefaultNetworkChanged(isSwitch: Boolean) {
        if (stopped || config == null) return
        if (!isSwitch && socket != null && connectionStateMutable.value != HubConnectionState.DISCONNECTED) {
            return
        }
        attempt = 0
        if (isSwitch) {
            val old = socket
            socket = null
            old?.cancel()
        }
        setConnectionState(HubConnectionState.CONNECTING)
        scheduleReconnect(immediate = true)
    }

    @Synchronized
    fun onDefaultNetworkLost() {
        if (stopped) return
        reconnect?.cancel(); reconnect = null
        val old = socket
        socket = null
        old?.cancel()
        setConnectionState(HubConnectionState.DISCONNECTED)
    }

    @Synchronized
    fun stop() {
        stopped = true
        setConnectionState(HubConnectionState.DISCONNECTED)
        reconnect?.cancel(); reconnect = null
        val old = socket
        socket = null
        old?.close(1000, "stop")
    }

    suspend fun health(overrideBaseUrl: String? = null, overridePin: String? = null): HubHealthResponse = withContext(Dispatchers.IO) {
        val url = (overrideBaseUrl ?: requireConfig().baseUrl).trimEnd('/') + "/v3/health"
        val cli = if (overrideBaseUrl != null) pinnedHttpClient(baseClient, overridePin) else httpClient
        val req = Request.Builder().url(url).header("X-PurePaste-Protocol", "3").get().build()
        cli.newCall(req).execute().use { resp ->
            if (resp.code == 426) throw ProtocolFailure("unsupported_protocol_version")
            if (!resp.isSuccessful) throw ProtocolFailure("hub_health_${resp.code}")
            val parsed = ProtocolJson.codec.decodeFromString<HubHealthResponse>(resp.body?.string().orEmpty())
            require(parsed.protocolVersion == 3) { "unsupported_protocol_version" }
            parsed
        }
    }

    suspend fun sync(request: HubSyncRequest): HubSyncResponse = withContext(Dispatchers.IO) {
        val cfg = requireConfig()
        val body = ProtocolJson.codec.encodeToString(request).toByteArray(Charsets.UTF_8)
        execute(cfg, "/v3/sync", "POST", body).use { resp ->
            if (resp.code == 426) throw ProtocolFailure("unsupported_protocol_version")
            val text = resp.body?.string().orEmpty()
            val headerCode = resp.header("X-PurePaste-Error").orEmpty()
            if (resp.code == 403 && (headerCode == "device_revoked" || text.contains("\"device_revoked\""))) {
                throw ProtocolFailure("device_revoked")
            }
            if (resp.code == 409 && (headerCode == "key_epoch_mismatch" || text.contains("\"key_epoch_mismatch\""))) {
                throw ProtocolFailure("key_epoch_mismatch")
            }
            if (resp.code == 401) throw ProtocolFailure(headerCode.ifBlank { "invalid_hub_token" })
            if (!resp.isSuccessful) throw ProtocolFailure("hub_sync_${resp.code}")
            val parsed = ProtocolJson.codec.decodeFromString<HubSyncResponse>(text)
            require(parsed.protocolVersion == 3) { "unsupported_protocol_version" }
            parsed
        }
    }

    suspend fun checkBlobs(blobIds: List<String>): Pair<Set<String>, Set<String>> = withContext(Dispatchers.IO) {
        if (blobIds.isEmpty()) return@withContext emptySet<String>() to emptySet()
        val cfg = requireConfig()
        val body = JSONObject().put("protocol_version", 3).put("blob_ids", JSONArray(blobIds)).toString().toByteArray(Charsets.UTF_8)
        execute(cfg, "/v3/blobs/check", "POST", body).use { resp ->
            if (!resp.isSuccessful) throw ProtocolFailure("hub_blob_check_${resp.code}")
            val obj = JSONObject(resp.body?.string().orEmpty())
            val present = obj.optJSONArray("available_blob_ids")?.let { arr -> (0 until arr.length()).map { arr.getString(it) }.toSet() } ?: emptySet()
            val missing = blobIds.toSet() - present
            present to missing
        }
    }

    suspend fun headBlob(blobId: String): Pair<Boolean, Set<Int>> = withContext(Dispatchers.IO) {
        val cfg = requireConfig()
        execute(cfg, "/v3/blobs/$blobId", "HEAD").use { resp ->
            when (resp.code) {
                200 -> true to emptySet()
                206 -> false to RangeCodec.decode(resp.header("X-Uploaded-Ranges"))
                404 -> false to emptySet()
                else -> throw ProtocolFailure("hub_blob_head_${resp.code}")
            }
        }
    }

    suspend fun putBlobChunk(
        blobId: String,
        index: Int,
        chunkCount: Int,
        bytes: ByteArray,
        sha256: String,
        onCallCreated: ((okhttp3.Call) -> Unit)? = null,
        onBytesWritten: ((Int) -> Unit)? = null,
    ) = withContext(Dispatchers.IO) {
        val cfg = requireConfig()
        val mediaType = "application/octet-stream".toMediaType()
        val body: RequestBody = if (onBytesWritten == null) {
            bytes.toRequestBody(mediaType)
        } else {
            object : RequestBody() {
                override fun contentType(): MediaType = mediaType
                override fun contentLength(): Long = bytes.size.toLong()
                override fun writeTo(sink: BufferedSink) {
                    var offset = 0
                    val step = 65536
                    while (offset < bytes.size) {
                        val len = minOf(step, bytes.size - offset)
                        sink.write(bytes, offset, len)
                        offset += len
                        onBytesWritten(len)
                    }
                }
            }
        }
        val req = authorizedRequest(cfg, cfg.baseUrl.trimEnd('/') + "/v3/blobs/$blobId/chunks/$index")
            .header("X-Chunk-Sha256", sha256)
            .header("X-Chunk-Length", bytes.size.toString())
            .header("X-Chunk-Count", chunkCount.toString())
            .put(body)
            .build()
        val call = httpClient.newCall(req)
        onCallCreated?.invoke(call)
        call.execute().use { resp ->
            if (resp.code == 409) {
                val text = runCatching { resp.body?.string().orEmpty() }.getOrDefault("")
                if (resp.header("X-PurePaste-Error") == "blob_frozen" || text.contains("\"blob_frozen\"")) {
                    // 并发上传已被其他设备冻结：幂等成功
                    return@use
                }
            }
            if (!resp.isSuccessful) throw ProtocolFailure("hub_blob_put_${resp.code}")
        }
    }

    suspend fun getBlobChunk(
        blobId: String,
        index: Int,
        onCallCreated: ((okhttp3.Call) -> Unit)? = null,
        onBytesRead: ((Int) -> Unit)? = null,
    ): DownloadedBlobChunk = withContext(Dispatchers.IO) {
        val cfg = requireConfig()
        val req = authorizedRequest(cfg, cfg.baseUrl.trimEnd('/') + "/v3/blobs/$blobId/chunks/$index").get().build()
        val call = httpClient.newCall(req)
        onCallCreated?.invoke(call)
        call.execute().use { resp ->
            if (resp.code == 404) throw ProtocolFailure("blob_not_found")
            if (!resp.isSuccessful) throw ProtocolFailure("hub_blob_get_${resp.code}")
            val declaredLenHeader = resp.header("X-Chunk-Length")?.toIntOrNull()
            val bodyStream = resp.body?.byteStream() ?: throw ProtocolFailure("empty_chunk")
            val bytes = BlobTransferEngine.readStreamWithProgress(bodyStream, declaredLenHeader ?: -1, onBytesRead)
            val declaredLen = declaredLenHeader ?: bytes.size
            val declaredSha = resp.header("X-Chunk-Sha256").orEmpty().lowercase()
            DownloadedBlobChunk(bytes, declaredLen, declaredSha)
        }
    }

    suspend fun completeBlob(blobId: String, chunks: List<BlobChunkManifest>, ciphertextBytes: Long): Long = withContext(Dispatchers.IO) {
        val cfg = requireConfig()
        val list = JSONArray()
        chunks.forEach { list.put(JSONObject().put("index", it.index).put("length", it.length).put("sha256", it.sha256)) }
        val body = JSONObject()
            .put("protocol_version", 3)
            .put("space_id", cfg.spaceId)
            .put("key_epoch", cfg.keyEpoch)
            .put("chunk_count", chunks.size)
            .put("ciphertext_total_bytes", ciphertextBytes)
            .put("chunks", list)
            .toString()
            .toByteArray(Charsets.UTF_8)
        execute(cfg, "/v3/blobs/$blobId/complete", "POST", body).use { resp ->
            val text = resp.body?.string().orEmpty()
            if (!resp.isSuccessful) throw ProtocolFailure("hub_blob_complete_${resp.code}")
            runCatching { JSONObject(text).optLong("latest_seq", 0L) }.getOrDefault(0L)
        }
    }

    suspend fun cutoverEpoch(fromEpoch: Long, toEpoch: Long, rotationId: String) = withContext(Dispatchers.IO) {
        val cfg = requireConfig()
        val body = JSONObject()
            .put("protocol_version", 3)
            .put("space_id", cfg.spaceId)
            .put("from_key_epoch", fromEpoch)
            .put("to_key_epoch", toEpoch)
            .put("rotation_id", rotationId.lowercase())
            .toString()
            .toByteArray(Charsets.UTF_8)
        execute(cfg, "/v3/space/cutover", "POST", body).use { resp ->
            val text = resp.body?.string().orEmpty()
            val headerCode = resp.header("X-PurePaste-Error").orEmpty()
            if (resp.code == 403 && (headerCode == "device_revoked" || text.contains("\"device_revoked\""))) {
                throw ProtocolFailure("device_revoked")
            }
            if (!resp.isSuccessful) throw ProtocolFailure(headerCode.ifBlank { "hub_cutover_${resp.code}" })
        }
    }

    suspend fun resetSpace(confirmSpaceId: String): HubSpaceResetResult = withContext(Dispatchers.IO) {
        val cfg = requireConfig()
        val body = JSONObject()
            .put("protocol_version", 3)
            .put("confirm_space_id", confirmSpaceId)
            .toString()
            .toByteArray(Charsets.UTF_8)
        execute(cfg, "/v3/space/reset", "POST", body).use { resp ->
            val text = resp.body?.string().orEmpty()
            if (resp.code == 403 && text.contains("device_revoked")) throw ProtocolFailure("device_revoked")
            if (!resp.isSuccessful) throw ProtocolFailure("hub_space_reset_${resp.code}")
            val obj = JSONObject(text)
            HubSpaceResetResult(
                spaceResetGeneration = obj.optLong("space_reset_generation", 1L),
                latestSeq = obj.optLong("latest_seq", 0L),
                prunedThroughSeq = obj.optLong("pruned_through_seq", 0L),
            )
        }
    }

    suspend fun management(path: String, method: String, jsonBody: ByteArray? = null, overrideConfig: HubConfig? = null): Response =
        withContext(Dispatchers.IO) {
            val cfg = overrideConfig ?: requireConfig()
            val cli = if (overrideConfig != null) pinnedHttpClient(baseClient, overrideConfig.tlsSpkiPin) else httpClient
            val reqBody = jsonBody?.toRequestBody("application/json".toMediaType())
            cli.newCall(authorizedRequest(cfg, cfg.baseUrl.trimEnd('/') + path).method(method, reqBody).build()).execute()
        }

    @Synchronized
    private fun openWs() {
        if (stopped) return
        val cfg = config ?: return
        reconnect?.cancel(); reconnect = null
        val previous = socket
        socket = null
        previous?.cancel()
        val wsUrl = cfg.baseUrl.trimEnd('/').replaceFirst("https://", "wss://") + "/v3/ws"
        val req = authorizedRequest(cfg, wsUrl).get().build()
        var receivedHello = false
        socket = wsClient.newWebSocket(req, object : WebSocketListener() {
            override fun onMessage(webSocket: WebSocket, text: String) {
                if (webSocket !== socket) return
                if (text.toByteArray().size > MAX_WS_MESSAGE_BYTES) {
                    webSocket.close(1009, "message_too_large")
                    return
                }
                val root = runCatching { ProtocolJson.codec.parseToJsonElement(text).jsonObject }.getOrNull() ?: run {
                    webSocket.close(1002, "invalid_json")
                    return
                }
                if (root["protocol_version"]?.jsonPrimitive?.intOrNull != 3) {
                    webSocket.close(1002, "unsupported_protocol_version")
                    return
                }
                val type = root["type"]?.jsonPrimitive?.content ?: return
                if (!receivedHello) {
                    if (type != "hello") {
                        webSocket.close(1002, "hello_required")
                        return
                    }
                    receivedHello = true
                    attempt = 0
                    setConnectionState(HubConnectionState.CONNECTED)
                    onHello(
                        HubHelloInfo(
                            latestSeq = root["latest_seq"]?.jsonPrimitive?.longOrNull ?: 0L,
                            prunedThroughSeq = root["pruned_through_seq"]?.jsonPrimitive?.longOrNull ?: 0L,
                            spaceResetGeneration = root["space_reset_generation"]?.jsonPrimitive?.longOrNull ?: 0L,
                        ),
                    )
                    return
                }
                when (type) {
                    "hub_changed" -> {
                        val cursorFrom = root["cursor_from_seq"]?.jsonPrimitive?.longOrNull ?: 0L
                        val latest = root["latest_seq"]?.jsonPrimitive?.longOrNull ?: 0L
                        val pruned = root["pruned_through_seq"]?.jsonPrimitive?.longOrNull ?: 0L
                        val latestRemovedAtMs = root["latest_removed_at_ms"]?.jsonPrimitive?.longOrNull ?: 0L
                        val inlineItems = root["items"]?.jsonArray?.mapNotNull { el ->
                            runCatching { ProtocolJson.codec.decodeFromJsonElement<HubSyncPulledItem>(el) }.getOrNull()
                        } ?: emptyList()
                        onHubChanged(HubWsChange(cursorFrom, latest, pruned, inlineItems, latestRemovedAtMs))
                    }
                    "space_reset" -> {
                        val gen = root["space_reset_generation"]?.jsonPrimitive?.longOrNull ?: 1L
                        val latest = root["latest_seq"]?.jsonPrimitive?.longOrNull ?: 0L
                        val pruned = root["pruned_through_seq"]?.jsonPrimitive?.longOrNull ?: 0L
                        onSpaceReset(HubSpaceResetResult(gen, latest, pruned))
                    }
                    "epoch_cutover" -> {
                        val toEpoch = root["key_epoch"]?.jsonPrimitive?.longOrNull
                            ?: root["to_key_epoch"]?.jsonPrimitive?.longOrNull ?: return
                        onEpochCutover(toEpoch)
                    }
                }
            }

            override fun onFailure(webSocket: WebSocket, t: Throwable, response: Response?) {
                synchronized(this@HubClient) {
                    if (webSocket !== socket) return
                    socket = null
                    setConnectionState(HubConnectionState.DISCONNECTED)
                }
                val headerCode = response?.header("X-PurePaste-Error").orEmpty()
                val body = runCatching { response?.body?.string().orEmpty() }.getOrDefault("")
                if (response?.code == 403 && (headerCode == "device_revoked" || body.contains("\"device_revoked\""))) {
                    stopped = true
                    onDeviceRevoked()
                    return
                }
                if (response?.code == 409 && (headerCode == "key_epoch_mismatch" || body.contains("\"key_epoch_mismatch\""))) {
                    stopped = true
                    onEpochCutover(0L)
                    return
                }
                if (response?.code == 401) {
                    // 凭证错误不自动退群，也不做无意义高频重连，等待用户更新配置
                    stopped = true
                    return
                }
                scheduleReconnect()
            }

            override fun onClosed(webSocket: WebSocket, code: Int, reason: String) {
                synchronized(this@HubClient) {
                    if (webSocket !== socket) return
                    socket = null
                    setConnectionState(HubConnectionState.DISCONNECTED)
                }
                if (reason == "epoch_cutover") {
                    stopped = true
                    return
                }
                if (!stopped) scheduleReconnect()
            }
        })
    }

    @Synchronized
    private fun scheduleReconnect(immediate: Boolean = false) {
        if (stopped) return
        if (immediate) {
            // 立即重连必须取消正在休眠的旧退避任务，避免卡死在长倒计时里
            reconnect?.cancel()
            reconnect = scope.launch { openWs() }
            return
        }
        if (reconnect?.isActive == true) return
        val seconds = backoff[minOf(attempt++, backoff.lastIndex)]
        reconnect = scope.launch { delay(seconds * 1000L); openWs() }
    }

    private fun execute(cfg: HubConfig, path: String, method: String, body: ByteArray? = null): Response {
        require(path.startsWith("/v3/"))
        val requestBody = body?.toRequestBody("application/json".toMediaType())
        return httpClient.newCall(authorizedRequest(cfg, cfg.baseUrl.trimEnd('/') + path).method(method, requestBody).build()).execute()
    }

    private fun authorizedRequest(cfg: HubConfig, url: String): Request.Builder = Request.Builder().url(url)
        .header("X-PurePaste-Protocol", "3")
        .header("X-Device-Id", cfg.deviceId)
        .header("X-Space-Id", cfg.spaceId)
        .header("X-Key-Epoch", cfg.keyEpoch.toString())
        .header("Authorization", "Bearer ${cfg.token}")

    private fun requireConfig(): HubConfig = config ?: throw IllegalStateException("hub_not_configured")
}
