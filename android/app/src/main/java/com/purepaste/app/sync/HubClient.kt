package com.purepaste.app.sync

import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.serialization.Serializable
import kotlinx.serialization.decodeFromString
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.intOrNull
import kotlinx.serialization.json.decodeFromJsonElement
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.longOrNull
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import okhttp3.Response
import okhttp3.WebSocket
import okhttp3.WebSocketListener
import java.util.concurrent.TimeUnit

data class HubConfig(val baseUrl: String, val token: String, val deviceId: String, val spaceId: String, val keyEpoch: Long)

class HubClient(
    private val scope: CoroutineScope,
    private val onEvent: (EventRecord, Long) -> Unit,
    private val onAck: (EventAck) -> Unit,
    private val onBoundary: (latest: Long, minimum: Long) -> Unit,
    private val onRecordsCleared: (latest: Long, minimum: Long) -> Unit,
    private val onResumeRequired: () -> Unit,
) {
    private val backoff = longArrayOf(2, 5, 15, 30, 60, 300)
    private val client = OkHttpClient.Builder()
        .pingInterval(20, TimeUnit.SECONDS).connectTimeout(15, TimeUnit.SECONDS)
        .readTimeout(0, TimeUnit.MILLISECONDS).writeTimeout(30, TimeUnit.SECONDS).build()
    private var config: HubConfig? = null
    private var socket: WebSocket? = null
    private var reconnect: Job? = null
    private var attempt = 0
    @Volatile private var stopped = true

    fun connect(config: HubConfig) {
        require(config.baseUrl.startsWith("https://")) { "hub_requires_https" }
        require(ProtocolValidation.uuidV4(config.deviceId) && ProtocolValidation.uuidV4or7(config.spaceId) && config.keyEpoch in 1..Int.MAX_VALUE)
        val changed = this.config != config
        this.config = config
        stopped = false
        if (changed) socket?.cancel()
        open()
    }

    fun networkChanged() {
        attempt = 0
        if (!stopped) { socket?.cancel(); scheduleReconnect(immediate = true) }
    }

    fun requestResume() {
        if (!stopped) { socket?.cancel(); scheduleReconnect(immediate = true) }
    }

    fun stop() {
        stopped = true
        reconnect?.cancel(); reconnect = null
        socket?.close(1000, "stop"); socket = null
    }

    suspend fun submit(record: EventRecord): List<EventAck> = withContext(Dispatchers.IO) {
        val cfg = requireConfig()
        val body = "{\"protocol_version\":2,\"events\":[${ProtocolJson.codec.encodeToString(record)}]}".toByteArray()
        require(body.size <= 8 * 1024 * 1024)
        execute(cfg, "/v2/events", "POST", body).use { response ->
            if (!response.isSuccessful) throw ProtocolFailure("hub_${response.code}")
            val result = ProtocolJson.codec.decodeFromString<EventSubmitResponse>(response.body?.string().orEmpty())
            require(result.protocolVersion == 2 && result.acks.size + result.rejected.size == 1)
            result.acks.forEach { it.requireMatches(record, "hub_ingest") }
            require(result.rejected.all { it.matches(record) })
            result.rejected.singleOrNull()?.let { throw ProtocolFailure(it.code) }
            result.acks
        }
    }

    suspend fun applyAck(ack: EventAck) = withContext(Dispatchers.IO) {
        ack.validate()
        val cfg = requireConfig()
        val body = "{\"protocol_version\":2,\"acks\":[${ProtocolJson.codec.encodeToString(ack)}]}".toByteArray()
        execute(cfg, "/v2/events/apply-acks", "POST", body).use { response ->
            if (!response.isSuccessful) throw ProtocolFailure("hub_${response.code}")
            val accepted = ProtocolJson.codec.decodeFromString<ApplyAckResponse>(response.body?.string().orEmpty())
            require(accepted.protocolVersion == 2 && accepted.accepted.size == 1)
            val returned = accepted.accepted.single()
            returned.validate()
            require(
                returned.eventId == ack.eventId && returned.senderDeviceId == ack.senderDeviceId &&
                    returned.senderSeq == ack.senderSeq && returned.syncKey == ack.syncKey &&
                    returned.sourceRevision == ack.sourceRevision && returned.route == "hub_apply" &&
                    returned.peerDeviceId == cfg.deviceId && returned.hubSeq == ack.hubSeq &&
                    returned.status in setOf("committed", "already_committed")
            ) { "ack_identity_mismatch" }
        }
    }

    suspend fun backfill(after: Long, limit: Int = 100): HubBackfill = withContext(Dispatchers.IO) {
        require(limit in 1..100)
        execute(requireConfig(), "/v2/events?after=$after&limit=$limit", "GET").use { response ->
            if (!response.isSuccessful) throw ProtocolFailure("hub_${response.code}")
            ProtocolJson.codec.decodeFromString<HubBackfill>(response.body?.string().orEmpty()).also {
                require(it.protocolVersion == 2 && it.latestSeq >= 0 && it.minAvailableSeq in 0..it.latestSeq && it.nextSeq >= after)
                require(it.trimmed == (after < it.minAvailableSeq) && it.events.size <= limit)
                var previous = maxOf(after, it.minAvailableSeq)
                it.events.forEach { event -> require(event.hubSeq > previous && event.hubSeq <= it.latestSeq); previous = event.hubSeq }
                val expectedNext = it.events.lastOrNull()?.hubSeq ?: after
                require(it.nextSeq == expectedNext)
                if (it.hasMore) require(it.events.isNotEmpty() && it.nextSeq < it.latestSeq)
            }
        }
    }

    suspend fun management(path: String, method: String, jsonBody: ByteArray? = null): Response = withContext(Dispatchers.IO) {
        execute(requireConfig(), path, method, jsonBody)
    }

    private fun open() {
        if (stopped) return
        val cfg = config ?: return
        reconnect?.cancel()
        val request = authorizedRequest(cfg, cfg.baseUrl.trimEnd('/').replaceFirst("https://", "wss://") + "/v2/ws").get().build()
        var receivedHello = false
        socket = client.newWebSocket(request, object : WebSocketListener() {
            override fun onMessage(webSocket: WebSocket, text: String) {
                if (text.toByteArray().size > MAX_WS_MESSAGE_BYTES) { webSocket.close(1009, "message_too_large"); return }
                val root = runCatching { ProtocolJson.codec.parseToJsonElement(text).jsonObject }.getOrNull() ?: run { webSocket.close(1002, "invalid_json"); return }
                if (root["protocol_version"]?.jsonPrimitive?.intOrNull != 2) { webSocket.close(1002, "unsupported_protocol_version"); return }
                val type = root["type"]?.jsonPrimitive?.content ?: return
                if (!receivedHello) {
                    if (type != "hello") { webSocket.close(1002, "hello_required"); return }
                    receivedHello = true
                    attempt = 0
                    if (root["crypto_profile"]?.jsonPrimitive?.intOrNull != 1) { webSocket.close(1002, "unsupported_crypto_profile"); return }
                    val latest = root["latest_seq"]?.jsonPrimitive?.longOrNull ?: 0
                    val minimum = root["min_available_seq"]?.jsonPrimitive?.longOrNull ?: 0
                    if (latest < 0 || minimum !in 0..latest) { webSocket.close(1002, "invalid_boundary"); return }
                    val serverTime = root["server_time"]?.jsonPrimitive?.content ?: run { webSocket.close(1002, "invalid_server_time"); return }
                    if (runCatching { com.purepaste.app.crypto.ProtocolTime.requireValid(serverTime) }.isFailure) { webSocket.close(1002, "invalid_server_time"); return }
                    onBoundary(latest, minimum)
                    return
                }
                when (type) {
                    "event" -> {
                        val sequence = root["hub_seq"]?.jsonPrimitive?.longOrNull
                            ?: run { webSocket.close(1002, "invalid_hub_seq"); return }
                        if (sequence < 1) { webSocket.close(1002, "invalid_hub_seq"); return }
                        val record = root["record"]?.let { value ->
                            runCatching { ProtocolJson.codec.decodeFromJsonElement<EventRecord>(value) }.getOrNull()
                        } ?: run { webSocket.close(1002, "invalid_event_record"); return }
                        if (runCatching { record.validateOuter() }.isFailure) { webSocket.close(1002, "invalid_event_record"); return }
                        onEvent(record, sequence)
                    }
                    "ack" -> {
                        val ack = root["ack"]?.let { value ->
                            runCatching { ProtocolJson.codec.decodeFromJsonElement<EventAck>(value) }.getOrNull()
                        } ?: run { webSocket.close(1002, "invalid_ack"); return }
                        if (runCatching { ack.validate() }.isFailure) { webSocket.close(1002, "invalid_ack"); return }
                        onAck(ack)
                    }
                    "resume_required" -> onResumeRequired()
                    "records_cleared" -> {
                        val latest = root["latest_seq"]?.jsonPrimitive?.longOrNull ?: return
                        val minimum = root["min_available_seq"]?.jsonPrimitive?.longOrNull ?: return
                        if (latest < 0 || minimum !in 0..latest) { webSocket.close(1002, "invalid_boundary"); return }
                        onRecordsCleared(latest, minimum)
                    }
                }
            }
            override fun onFailure(webSocket: WebSocket, t: Throwable, response: Response?) = scheduleReconnect()
            override fun onClosed(webSocket: WebSocket, code: Int, reason: String) { if (!stopped) scheduleReconnect() }
        })
    }

    @Synchronized private fun scheduleReconnect(immediate: Boolean = false) {
        if (stopped || reconnect?.isActive == true) return
        val seconds = if (immediate) 0 else backoff[minOf(attempt++, backoff.lastIndex)]
        reconnect = scope.launch { delay(seconds * 1000); open() }
    }

    private fun execute(cfg: HubConfig, path: String, method: String, body: ByteArray? = null): Response {
        require(path.startsWith("/v2/"))
        val requestBody = body?.toRequestBody("application/json".toMediaType())
        return client.newCall(authorizedRequest(cfg, cfg.baseUrl.trimEnd('/') + path).method(method, requestBody).build()).execute()
    }

    private fun authorizedRequest(cfg: HubConfig, url: String): Request.Builder = Request.Builder().url(url)
        .header("X-PurePaste-Protocol", "2").header("X-Device-Id", cfg.deviceId)
        .header("X-Space-Id", cfg.spaceId).header("X-Key-Epoch", cfg.keyEpoch.toString())
        .header("Authorization", "Bearer ${cfg.token}")

    private fun requireConfig(): HubConfig = config ?: throw IllegalStateException("hub_not_configured")
}

@Serializable
data class HubEvent(@kotlinx.serialization.SerialName("hub_seq") val hubSeq: Long, val record: EventRecord)

@Serializable
data class HubBackfill(
    @kotlinx.serialization.SerialName("protocol_version") val protocolVersion: Int,
    val events: List<HubEvent>,
    @kotlinx.serialization.SerialName("next_seq") val nextSeq: Long,
    @kotlinx.serialization.SerialName("has_more") val hasMore: Boolean,
    @kotlinx.serialization.SerialName("latest_seq") val latestSeq: Long,
    @kotlinx.serialization.SerialName("min_available_seq") val minAvailableSeq: Long,
    val trimmed: Boolean,
)

@Serializable
private data class ApplyAckResponse(
    @kotlinx.serialization.SerialName("protocol_version") val protocolVersion: Int,
    val accepted: List<EventAck>,
)
