package com.purepaste.app.sync

import androidx.room.withTransaction
import com.purepaste.app.crypto.KeystoreSecretStore
import com.purepaste.app.crypto.ProtocolCrypto
import com.purepaste.app.crypto.ProtocolTime
import com.purepaste.app.crypto.SecretPurpose
import com.purepaste.app.storage.PurePasteDatabase
import org.json.JSONObject
import java.io.File
import android.util.AtomicFile

data class RotationPlan(
    val rotationId: String, val spaceId: String, val fromEpoch: Long, val toEpoch: Long,
    val requestBody: ByteArray, val hubUrl: String?, val peerStates: Map<String, String>, val phase: String,
)

class KeyRotationEngine(
    private val db: PurePasteDatabase,
    private val secrets: KeystoreSecretStore,
    private val idempotencyDir: File,
    private val isHubConfigured: () -> Boolean,
    private val updateHubConfiguration: (String?, String?) -> Unit,
) {
    init { idempotencyDir.mkdirs() }

    private val activePlanFile = File(idempotencyDir, "active-plan.json")

    fun isExactReplay(request: LanHttpRequest, currentEpoch: Long): Boolean = runCatching {
        if (request.path != "/lan/v2/key-rotate" || request.body.isEmpty()) return@runCatching false
        val json = JSONObject(request.body.decodeToString())
        val rotationId = json.getString("rotation_id")
        val from = json.getLong("from_key_epoch"); val to = json.getLong("to_key_epoch")
        if (from >= currentEpoch || to != currentEpoch) return@runCatching false
        val marker = readMarker(markerFile(rotationId)) ?: return@runCatching false
        markerMatches(marker, request.body, rotationId, from, to, json.getString("encrypted_payload")) &&
            marker.optString("state") in setOf("prepared", "committed")
    }.getOrDefault(false)

    suspend fun receive(request: LanHttpRequest, peer: AuthenticatedPeer): LanHttpResponse {
        require(request.path == "/lan/v2/key-rotate")
        val json = JSONObject(request.body.decodeToString())
        require(json.getInt("protocol_version") == 2 && json.getInt("crypto_profile") == 1)
        val spaceId = json.getString("space_id"); val from = json.getLong("from_key_epoch"); val to = json.getLong("to_key_epoch")
        val sender = json.getString("sender_device_id"); val rotationId = json.getString("rotation_id"); val created = json.getString("created_at")
        require(ProtocolValidation.uuidV4or7(spaceId) && ProtocolValidation.uuidV4(sender) && ProtocolValidation.uuidV7(rotationId))
        require(spaceId == peer.spaceId && from == peer.keyEpoch && sender == peer.deviceId && from >= 1 && to > from)
        ProtocolTime.requireValid(created)
        val requestHash = ProtocolCrypto.sha256Hex(request.body)
        val marker = markerFile(rotationId)
        val previous = readMarker(marker)
        val encryptedPayload = json.getString("encrypted_payload")
        if (previous != null && !markerMatches(previous, request.body, rotationId, from, to, encryptedPayload)) return ProtocolValidator.error(409, "key_epoch_conflict")
        if (previous?.optString("state") == "committed") return response("already_committed", to)
        val active = db.syncDao().state() ?: throw ProtocolFailure("space_not_initialized")
        if (active.spaceId != spaceId || active.keyEpoch !in setOf(from, to)) return ProtocolValidator.error(409, "key_epoch_conflict")
        if (active.keyEpoch == to && previous?.optString("state") != "prepared") return ProtocolValidator.error(409, "key_epoch_conflict")
        val oldKey = secrets.get(spaceId, from, SecretPurpose.DERIVED_ENC) ?: throw ProtocolFailure("key_unavailable")
        val envelope = ProtocolCrypto.decodeBase64Url(encryptedPayload)
        val (plain, flags) = ProtocolCrypto.open(envelope, oldKey) { ProtocolCrypto.keyRotateAad(spaceId, from, to, rotationId, sender, created) }
        require(flags.toInt() == 0)
        val payload = JSONObject(plain.decodeToString())
        require(payload.getString("space_id") == spaceId && payload.getLong("to_key_epoch") == to && payload.getString("rotated_by_device_id") == sender)
        val groupKey = ProtocolCrypto.decodeBase64Url(payload.getString("group_key")); require(groupKey.size == 32)
        val hubToken = if (payload.has("hub_token") && !payload.isNull("hub_token")) payload.getString("hub_token").also { require(it.isNotBlank()) } else null
        val hubUrl = if (payload.has("hub_url") && !payload.isNull("hub_url")) payload.getString("hub_url").also { require(it.isNotBlank()) } else null
        val oldHubToken = secrets.get(spaceId, from, SecretPurpose.HUB_TOKEN)?.decodeToString()
        if (isHubConfigured()) {
            if (oldHubToken.isNullOrBlank() || hubUrl.isNullOrBlank() || hubToken.isNullOrBlank() || hubToken == oldHubToken) {
                throw ProtocolFailure("hub_token_rotation_required")
            }
        }
        writeMarker(marker, markerValue(request.body, rotationId, from, to, encryptedPayload, "prepared"))
        val effectiveToken = hubToken ?: oldHubToken
        secrets.putEpochSecrets(spaceId, to, groupKey, effectiveToken)
        db.withTransaction {
            val state = db.syncDao().state() ?: throw ProtocolFailure("space_not_initialized")
            if (state.keyEpoch != to) {
                check(db.syncDao().rotateKeyEpoch(spaceId, from, to, ProtocolTime.now()) == 1) { "key_epoch_conflict" }
                db.syncDao().rotatePeerEpochs(from, to)
            }
        }
        updateHubConfiguration(hubUrl, hubToken)
        writeMarker(marker, markerValue(request.body, rotationId, from, to, encryptedPayload, "committed"))
        return response("committed", to)
    }

    /** 先把新 epoch 秘密写入 Keystore，再持久化只含旧 epoch 密文的可恢复计划。 */
    @Synchronized fun preparePlan(
        spaceId: String, from: Long, to: Long, sender: String, peers: List<String>, hubUrl: String?, hubToken: String?,
    ): RotationPlan {
        readPlan()?.let { return it }
        require(ProtocolValidation.uuidV4or7(spaceId) && ProtocolValidation.uuidV4(sender) && to > from)
        val rotationId = com.purepaste.app.crypto.UuidV7.create()
        val createdAt = ProtocolTime.now()
        val groupKey = ProtocolCrypto.generateGroupKey()
        val envelope = create(spaceId, from, to, sender, rotationId, createdAt, groupKey, hubUrl, hubToken)
        val body = JSONObject().put("protocol_version", 2).put("crypto_profile", 1).put("space_id", spaceId)
            .put("from_key_epoch", from).put("to_key_epoch", to).put("rotation_id", rotationId)
            .put("sender_device_id", sender).put("created_at", createdAt)
            .put("encrypted_payload", ProtocolCrypto.base64Url(envelope)).toString().toByteArray()
        secrets.putEpochSecrets(spaceId, to, groupKey, hubToken)
        return RotationPlan(rotationId, spaceId, from, to, body, hubUrl, peers.associateWith { "pending" }, "distributing")
            .also(::writePlan)
    }

    @Synchronized fun activePlan(): RotationPlan? = readPlan()

    @Synchronized fun markPeerDelivered(deviceId: String) {
        val plan = readPlan() ?: return
        if (plan.peerStates[deviceId] == "delivered") return
        writePlan(plan.copy(peerStates = plan.peerStates + (deviceId to "delivered")))
    }

    @Synchronized fun markLocalCommitted() {
        val plan = readPlan() ?: return
        writePlan(plan.copy(phase = "local_committed"))
        if (plan.peerStates.values.all { it == "delivered" }) activePlanFile.delete()
    }

    @Synchronized fun finishIfDelivered() {
        val plan = readPlan() ?: return
        if (plan.phase == "local_committed" && plan.peerStates.values.all { it == "delivered" }) activePlanFile.delete()
    }

    fun create(spaceId: String, from: Long, to: Long, sender: String, rotationId: String, created: String, newGroupKey: ByteArray, hubUrl: String?, hubToken: String?): ByteArray {
        val oldKey = secrets.get(spaceId, from, SecretPurpose.DERIVED_ENC) ?: throw ProtocolFailure("key_unavailable")
        val payload = JSONObject().put("space_id", spaceId).put("to_key_epoch", to).put("group_key", ProtocolCrypto.base64Url(newGroupKey))
            .put("rotated_by_device_id", sender)
        hubUrl?.let { require(it.isNotBlank()); payload.put("hub_url", it) }
        hubToken?.let { require(it.isNotBlank()); payload.put("hub_token", it) }
        val encoded = payload.toString().toByteArray()
        return ProtocolCrypto.seal(encoded, oldKey, ProtocolCrypto.keyRotateAad(spaceId, from, to, rotationId, sender, created))
    }

    suspend fun commitLocal(
        spaceId: String,
        from: Long,
        to: Long,
        rotationId: String,
        requestBody: ByteArray,
        newGroupKey: ByteArray,
        hubUrl: String?,
        hubToken: String?,
    ) {
        require(to > from && newGroupKey.size == 32)
        val marker = markerFile(rotationId)
        val requestHash = ProtocolCrypto.sha256Hex(requestBody)
        val previous = readMarker(marker)
        if (previous != null) {
            require(previous.getString("request_hash") == requestHash) { "key_epoch_conflict" }
            if (previous.optString("state") == "committed") return
        }
        writeMarker(marker, JSONObject().put("request_hash", requestHash).put("to_epoch", to).put("state", "prepared"))
        secrets.putEpochSecrets(spaceId, to, newGroupKey, hubToken)
        db.withTransaction {
            val state = db.syncDao().state() ?: throw ProtocolFailure("space_not_initialized")
            if (state.keyEpoch != to) {
                check(db.syncDao().rotateKeyEpoch(spaceId, from, to, ProtocolTime.now()) == 1) { "key_epoch_conflict" }
                db.syncDao().rotatePeerEpochs(from, to)
            }
        }
        updateHubConfiguration(hubUrl, hubToken)
        writeMarker(marker, JSONObject().put("request_hash", requestHash).put("to_epoch", to).put("state", "committed"))
    }

    private fun response(status: String, epoch: Long) = LanHttpResponse(200, "{\"protocol_version\":2,\"status\":\"$status\",\"to_key_epoch\":$epoch}".toByteArray())
    private fun markerFile(rotationId: String) = File(idempotencyDir, ProtocolCrypto.sha256Hex(rotationId.toByteArray()))
    private fun markerValue(body: ByteArray, rotationId: String, from: Long, to: Long, encryptedPayload: String, state: String) = JSONObject()
        .put("request_hash", ProtocolCrypto.sha256Hex(body)).put("rotation_id", rotationId).put("from_epoch", from).put("to_epoch", to)
        .put("ciphertext_sha256", ProtocolCrypto.sha256Hex(ProtocolCrypto.decodeBase64Url(encryptedPayload))).put("state", state)
    private fun markerMatches(marker: JSONObject, body: ByteArray, rotationId: String, from: Long, to: Long, encryptedPayload: String): Boolean =
        marker.optString("request_hash") == ProtocolCrypto.sha256Hex(body) && marker.optString("rotation_id") == rotationId &&
            marker.optLong("from_epoch", -1) == from && marker.optLong("to_epoch", -1) == to &&
            marker.optString("ciphertext_sha256") == ProtocolCrypto.sha256Hex(ProtocolCrypto.decodeBase64Url(encryptedPayload))
    private fun readMarker(file: File): JSONObject? = if (!file.exists()) null else JSONObject(AtomicFile(file).readFully().decodeToString())
    private fun writeMarker(file: File, value: JSONObject) {
        val atomic = AtomicFile(file); val stream = atomic.startWrite()
        try { stream.write(value.toString().toByteArray()); stream.fd.sync(); atomic.finishWrite(stream) }
        catch (error: Throwable) { atomic.failWrite(stream); throw error }
    }

    private fun readPlan(): RotationPlan? {
        if (!activePlanFile.isFile) return null
        val json = JSONObject(AtomicFile(activePlanFile).readFully().decodeToString())
        val peers = json.getJSONObject("peer_states").let { objectValue ->
            objectValue.keys().asSequence().associateWith { objectValue.getString(it) }
        }
        return RotationPlan(
            json.getString("rotation_id"), json.getString("space_id"), json.getLong("from_epoch"), json.getLong("to_epoch"),
            ProtocolCrypto.decodeBase64Url(json.getString("request_body")), json.optString("hub_url").takeIf(String::isNotBlank),
            peers, json.getString("phase"),
        )
    }

    private fun writePlan(plan: RotationPlan) {
        val peers = JSONObject().also { objectValue -> plan.peerStates.forEach { (deviceId, state) -> objectValue.put(deviceId, state) } }
        writeMarker(activePlanFile, JSONObject().put("rotation_id", plan.rotationId).put("space_id", plan.spaceId)
            .put("from_epoch", plan.fromEpoch).put("to_epoch", plan.toEpoch).put("request_body", ProtocolCrypto.base64Url(plan.requestBody))
            .put("hub_url", plan.hubUrl).put("peer_states", peers).put("phase", plan.phase))
    }
}
