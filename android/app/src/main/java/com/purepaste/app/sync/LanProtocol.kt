package com.purepaste.app.sync

import com.purepaste.app.crypto.KeystoreSecretStore
import com.purepaste.app.crypto.ProtocolCrypto
import com.purepaste.app.crypto.SecretPurpose
import com.purepaste.app.storage.PurePasteDatabase
import org.json.JSONObject
import java.io.InputStream

data class LanHttpRequest(
    val method: String,
    val target: String,
    val headers: Map<String, String>,
    val body: ByteArray,
    val remoteHost: String,
    val peerSpkiSha256: String? = null,
) {
    fun header(name: String): String? = headers[name.lowercase()]
    val path: String get() = target.substringBefore('?')
}

data class LanHttpResponse(
    val status: Int,
    val body: ByteArray = ByteArray(0),
    val contentType: String = "application/json",
    val headers: Map<String, String> = emptyMap(),
    val streamProvider: (() -> Pair<InputStream, Long>)? = null,
    val onBytesWritten: ((Int) -> Unit)? = null,
    val onBodySent: (() -> Unit)? = null,
    val afterFlush: (suspend () -> Unit)? = null,
)

object ProtocolValidator {
    fun preflight(request: LanHttpRequest): LanHttpResponse? {
        if (request.path.startsWith("/v1") || request.path.startsWith("/v2") ||
            request.path.startsWith("/lan/v1") || request.path.startsWith("/lan/v2")
        ) {
            return error(426, "unsupported_protocol_version")
        }
        if (!request.path.startsWith("/v3/") && !request.path.startsWith("/lan/v3/")) {
            return error(404, "route_not_found")
        }
        return when (request.header("X-PurePaste-Protocol")) {
            null -> error(426, "protocol_version_required")
            "3" -> null
            else -> error(426, "unsupported_protocol_version")
        }
    }

    fun error(status: Int, code: String, message: String = messageFor(code)): LanHttpResponse {
        val body = JSONObject().put("protocol_version", 3).put(
            "error",
            JSONObject().put("code", code).put("message", message),
        ).toString().toByteArray(Charsets.UTF_8)
        return LanHttpResponse(status, body, headers = mapOf("X-PurePaste-Protocol" to "3"))
    }

    private fun messageFor(code: String): String = when (code) {
        "protocol_version_required" -> "需要 X-PurePaste-Protocol: 3"
        "unsupported_protocol_version" -> "仅支持协议套件 v3"
        "authentication_failed" -> "LAN 认证失败"
        "route_not_found" -> "请求路由不存在"
        "body_too_large" -> "请求正文超过上限"
        "truncated_body" -> "请求正文不完整"
        "unsupported_media_type" -> "请求媒体类型不受支持"
        else -> "请求处理失败"
    }
}

class LanRequestAuthenticator(
    private val db: PurePasteDatabase,
    private val secrets: KeystoreSecretStore,
    private val allowRetainedRotation: suspend (LanHttpRequest, Long) -> Boolean,
    private val allowPendingRotationKnock: (String, String, Long, Long) -> Boolean = { _, _, _, _ -> false },
    private val admitPeerFromTicket: suspend (SignedMemberRecord) -> com.purepaste.app.storage.SyncPeerEntity? = { null },
) {
    suspend fun authenticate(request: LanHttpRequest): AuthenticatedPeer {
        val deviceId = request.header("X-Device-Id") ?: throw ProtocolFailure("missing_device_id")
        val spaceId = request.header("X-Space-Id") ?: throw ProtocolFailure("missing_space_id")
        val epoch = request.header("X-Key-Epoch")?.toLongOrNull() ?: throw ProtocolFailure("invalid_key_epoch")
        val timestamp = request.header("X-Timestamp") ?: throw ProtocolFailure("missing_timestamp")
        val signature = request.header("X-Lan-Signature") ?: throw ProtocolFailure("missing_signature")
        if (!ProtocolValidation.canonicalUuid(deviceId) || !ProtocolValidation.canonicalUuid(spaceId) || epoch !in 1..Int.MAX_VALUE) {
            throw ProtocolFailure("invalid_auth_identity")
        }
        if (!ProtocolCrypto.verifyLanTimestamp(timestamp)) throw ProtocolFailure("timestamp_out_of_window")
        val state = db.syncDao().state() ?: throw ProtocolFailure("space_not_initialized")
        if (!spaceId.equals(state.spaceId, ignoreCase = true)) throw ProtocolFailure("epoch_mismatch")
        val isPendingKnock = epoch != state.keyEpoch && allowPendingRotationKnock(state.spaceId, deviceId.lowercase(), epoch, state.keyEpoch)
        if (epoch != state.keyEpoch && !allowRetainedRotation(request, state.keyEpoch) && !isPendingKnock) {
            throw ProtocolFailure("epoch_mismatch")
        }
        val presentedPin = request.peerSpkiSha256 ?: throw ProtocolFailure("client_certificate_required")
        val key = secrets.get(state.spaceId, epoch, SecretPurpose.DERIVED_LAN_AUTH) ?: throw ProtocolFailure("key_unavailable")
        val expected = ProtocolCrypto.lanSignature(request.method, request.target, timestamp, deviceId, state.spaceId, epoch, key)
        if (!ProtocolCrypto.constantTimeEquals(expected.toByteArray(), signature.lowercase().toByteArray())) {
            throw ProtocolFailure("invalid_signature")
        }
        var peer = db.syncDao().activePeer(deviceId)
        if (peer == null && epoch == state.keyEpoch && request.path == "/lan/v3/sync" && request.method == "POST") {
            val rawTicket = request.header(MEMBER_TICKET_HEADER)?.trim().orEmpty()
            if (rawTicket.isNotEmpty()) {
                peer = runCatching {
                    val ticketJson = ProtocolCrypto.decodeBase64Url(rawTicket).decodeToString()
                    val ticket = ProtocolJson.codec.decodeFromString(SignedMemberRecord.serializer(), ticketJson)
                    if (ticket.deviceId.equals(deviceId, ignoreCase = true) &&
                        ProtocolCrypto.constantTimeEquals(
                            ProtocolCrypto.decodeBase64Url(ticket.tlsSpkiSha256),
                            ProtocolCrypto.decodeBase64Url(presentedPin),
                        )
                    ) {
                        admitPeerFromTicket(ticket)
                    } else null
                }.getOrNull()
            }
        }
        if (peer == null) throw ProtocolFailure("peer_not_trusted")
        if (!ProtocolCrypto.constantTimeEquals(
                ProtocolCrypto.decodeBase64Url(peer.tlsSpkiSha256),
                ProtocolCrypto.decodeBase64Url(presentedPin),
            )
        ) {
            throw ProtocolFailure("client_certificate_mismatch")
        }
        return AuthenticatedPeer(deviceId, peer.tlsSpkiSha256, state.spaceId, epoch, isStaleEpochKnock = isPendingKnock && request.path != "/lan/v3/key-rotate")
    }
}

data class AuthenticatedPeer(
    val deviceId: String,
    val spkiSha256: String,
    val spaceId: String,
    val keyEpoch: Long,
    val isStaleEpochKnock: Boolean = false,
)
