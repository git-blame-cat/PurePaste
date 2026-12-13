package com.purepaste.app.sync

import android.content.Context
import android.util.AtomicFile
import com.purepaste.app.crypto.EncryptedAtomicStore
import com.purepaste.app.crypto.ProtocolCrypto
import com.purepaste.app.crypto.ProtocolTime
import com.purepaste.app.storage.PurePasteDatabase
import com.purepaste.app.storage.SyncPeerEntity
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import org.json.JSONObject
import java.io.File
import java.math.BigInteger
import java.security.AlgorithmParameters
import java.security.KeyFactory
import java.security.KeyPair
import java.security.KeyPairGenerator
import java.security.SecureRandom
import java.security.interfaces.ECPublicKey
import java.security.spec.ECGenParameterSpec
import java.security.spec.ECParameterSpec
import java.security.spec.ECPoint
import java.security.spec.ECPublicKeySpec
import java.time.Instant
import java.util.concurrent.ConcurrentHashMap
import javax.crypto.KeyAgreement

data class PairParty(
    val role: String, val requestId: String, val deviceId: String, val publicKey: ByteArray,
    val nonce: ByteArray, val tlsSpki: String, val keyPair: KeyPair? = null,
) {
    fun binding(): String = listOf("3", role, requestId, deviceId, ProtocolCrypto.base64Url(publicKey), ProtocolCrypto.base64Url(nonce), tlsSpki).joinToString("\n")
    fun commitment(): ByteArray = ProtocolCrypto.sha256("purepaste/pair-commit/v3".toByteArray() + byteArrayOf(0) + binding().toByteArray())
}

data class PairMaterial(val transcriptHash: ByteArray, val pairKey: ByteArray, val sas: String) {
    fun proof(role: String): ByteArray = ProtocolCrypto.hmacSha256(pairKey, "possess:$role:${ProtocolCrypto.hex(transcriptHash)}".toByteArray())
    fun confirm(accepted: Boolean, requestId: String): ByteArray = ProtocolCrypto.hmacSha256(pairKey, "confirm:$requestId:${ProtocolCrypto.hex(transcriptHash)}:$accepted".toByteArray())
}

object PairingCrypto {
    private val random = SecureRandom()
    fun createParty(role: String, requestId: String, deviceId: String, tlsSpki: String): PairParty {
        require(role == "applicant" || role == "approver")
        val generator = KeyPairGenerator.getInstance("EC")
        generator.initialize(ECGenParameterSpec("secp256r1"), random)
        val pair = generator.generateKeyPair()
        return PairParty(role, requestId, deviceId, encodePublic(pair.public as ECPublicKey), ByteArray(32).also(random::nextBytes), tlsSpki, pair)
    }

    fun derive(applicant: PairParty, approver: PairParty, local: PairParty): PairMaterial {
        require(applicant.role == "applicant" && approver.role == "approver" && applicant.requestId == approver.requestId)
        val localPair = requireNotNull(local.keyPair)
        val remote = if (local.role == "applicant") approver else applicant
        val transcript = ProtocolCrypto.sha256("purepaste/pair-transcript/v3".toByteArray() + byteArrayOf(0) + applicant.binding().toByteArray() + byteArrayOf(0) + approver.binding().toByteArray())
        val agreement = KeyAgreement.getInstance("ECDH")
        agreement.init(localPair.private)
        agreement.doPhase(decodePublic(remote.publicKey), true)
        val shared = agreement.generateSecret()
        val pairSalt = ProtocolCrypto.sha256(applicant.nonce + approver.nonce)
        val info = "purepaste/pair/v3:${applicant.requestId}:${ProtocolCrypto.hex(transcript)}".toByteArray()
        val pairKey = ProtocolCrypto.hkdfSha256(shared, pairSalt, info)
        val prefix = ProtocolCrypto.hmacSha256(pairKey, "sas:${ProtocolCrypto.hex(transcript)}".toByteArray())
        val number = ((prefix[0].toLong() and 255) shl 24) or ((prefix[1].toLong() and 255) shl 16) or ((prefix[2].toLong() and 255) shl 8) or (prefix[3].toLong() and 255)
        return PairMaterial(transcript, pairKey, "%06d".format(number % 1_000_000))
    }

    private fun encodePublic(key: ECPublicKey): ByteArray = byteArrayOf(4) + fixed32(key.w.affineX) + fixed32(key.w.affineY)
    private fun decodePublic(encoded: ByteArray): ECPublicKey {
        require(encoded.size == 65 && encoded[0].toInt() == 4)
        val parameters = AlgorithmParameters.getInstance("EC").apply { init(ECGenParameterSpec("secp256r1")) }.getParameterSpec(ECParameterSpec::class.java)
        val point = ECPoint(BigInteger(1, encoded.copyOfRange(1, 33)), BigInteger(1, encoded.copyOfRange(33, 65)))
        return KeyFactory.getInstance("EC").generatePublic(ECPublicKeySpec(point, parameters)) as ECPublicKey
    }
    private fun fixed32(value: BigInteger): ByteArray {
        val raw = value.toByteArray().let { if (it.size == 33 && it[0].toInt() == 0) it.copyOfRange(1, 33) else it }
        require(raw.size <= 32)
        return ByteArray(32 - raw.size) + raw
    }
}

data class PairCommit(
    val requestId: String, val transcriptHash: String, val applicantDeviceId: String, val applicantName: String,
    val applicantPlatform: String, val applicantSpki: String, val bootstrap: ByteArray, val trueProofHash: ByteArray,
    val falseProofHash: ByteArray, val expiresAt: String, val state: String, val failures: Int = 0,
    val applicantProofHash: ByteArray = ByteArray(0),
)

data class PairRequestGuard(
    val requestId: String,
    val requestHash: String,
    val sourceKey: String,
    val createdAtMillis: Long,
    val expiresAtMillis: Long,
    val failures: Int = 0,
    val state: String = "active",
    val blockedUntilMillis: Long = 0,
    val response: ByteArray? = null,
    val updatedAtMillis: Long = createdAtMillis,
)

/**
 * request_id admission and verification failures are crash durable.  It contains no key material;
 * source addresses are stored only as hashes and AtomicFile makes the 3-failure tombstone stable.
 */
class PairRequestGuardStore(context: Context) {
    private val directory = File(context.noBackupFilesDir, "pair-request-guards").apply { mkdirs() }

    @Synchronized fun admit(requestId: String, requestHash: String, remoteHost: String, expiresAtMillis: Long): PairRequestGuard {
        val now = System.currentTimeMillis()
        cleanup(now)
        val sourceKey = ProtocolCrypto.sha256Hex(remoteHost.toByteArray())
        read(requestId)?.let { existing ->
            if (existing.requestHash != requestHash || existing.sourceKey != sourceKey) throw ProtocolFailure("request_id_conflict")
            if (existing.failures >= 3 || existing.state == "blocked") throw ProtocolFailure("pair_verification_exhausted")
            if (existing.state != "active" || now > existing.expiresAtMillis) {
                write(existing.copy(state = "expired", updatedAtMillis = now))
                throw ProtocolFailure("pair_request_not_found")
            }
            return existing
        }
        val sameSource = directory.listFiles().orEmpty().mapNotNull { runCatching { readFile(it) }.getOrNull() }
            .filter { it.sourceKey == sourceKey }
        if (sameSource.any { it.blockedUntilMillis > now }) throw ProtocolFailure("rate_limited")
        val recent = sameSource.filter { now - it.createdAtMillis <= 120_000 }
        if (recent.size >= 5 || recent.maxOfOrNull { it.createdAtMillis }?.let { now - it < 5_000 } == true) {
            throw ProtocolFailure("rate_limited")
        }
        return PairRequestGuard(requestId, requestHash, sourceKey, now, expiresAtMillis).also(::write)
    }

    @Synchronized fun attachResponse(requestId: String, response: ByteArray) {
        val value = read(requestId) ?: throw ProtocolFailure("pair_request_not_found")
        write(value.copy(response = response, updatedAtMillis = System.currentTimeMillis()))
    }

    @Synchronized fun recordFailure(requestId: String): Int {
        val value = read(requestId) ?: return 0
        val now = System.currentTimeMillis(); val failures = minOf(3, value.failures + 1)
        write(value.copy(
            failures = failures,
            state = if (failures >= 3) "blocked" else value.state,
            blockedUntilMillis = if (failures >= 3) now + 120_000 else value.blockedUntilMillis,
            updatedAtMillis = now,
        ))
        return failures
    }

    @Synchronized fun finish(requestId: String, state: String) {
        require(state in setOf("committed", "aborted", "rejected", "expired"))
        read(requestId)?.let { write(it.copy(state = state, response = null, updatedAtMillis = System.currentTimeMillis())) }
    }

    @Synchronized fun response(requestId: String): ByteArray? = read(requestId)?.response

    @Synchronized fun isRejected(requestId: String): Boolean = read(requestId)?.state == "rejected"

    @Synchronized fun assertVerificationAllowed(requestId: String) {
        val value = read(requestId) ?: throw ProtocolFailure("pair_request_not_found")
        if (value.failures >= 3 || value.state == "blocked") throw ProtocolFailure("pair_verification_exhausted")
    }

    @Synchronized fun cleanup(now: Long = System.currentTimeMillis()) {
        val cutoff = now - 24 * 60 * 60 * 1000L
        directory.listFiles().orEmpty().forEach { file ->
            val value = runCatching { readFile(file) }.getOrNull()
            if (value == null || (value.updatedAtMillis < cutoff && value.blockedUntilMillis <= now)) file.delete()
        }
    }

    private fun file(requestId: String) = File(directory, "${ProtocolCrypto.sha256Hex(requestId.toByteArray())}.json")
    private fun read(requestId: String): PairRequestGuard? = file(requestId).takeIf(File::isFile)?.let(::readFile)
    private fun readFile(file: File): PairRequestGuard {
        val json = JSONObject(AtomicFile(file).readFully().decodeToString())
        return PairRequestGuard(
            requestId = json.getString("request_id"), requestHash = json.getString("request_hash"), sourceKey = json.getString("source_key"),
            createdAtMillis = json.getLong("created_at_ms"), expiresAtMillis = json.getLong("expires_at_ms"),
            failures = json.getInt("failures"), state = json.getString("state"), blockedUntilMillis = json.getLong("blocked_until_ms"),
            response = json.optString("response").takeIf(String::isNotBlank)?.let(ProtocolCrypto::decodeBase64Url),
            updatedAtMillis = json.getLong("updated_at_ms"),
        )
    }
    private fun write(value: PairRequestGuard) {
        val json = JSONObject().put("request_id", value.requestId).put("request_hash", value.requestHash).put("source_key", value.sourceKey)
            .put("created_at_ms", value.createdAtMillis).put("expires_at_ms", value.expiresAtMillis).put("failures", value.failures)
            .put("state", value.state).put("blocked_until_ms", value.blockedUntilMillis).put("updated_at_ms", value.updatedAtMillis)
        value.response?.let { json.put("response", ProtocolCrypto.base64Url(it)) }
        EncryptedAtomicStore.writeAtomic(file(value.requestId), json.toString().toByteArray())
    }
}

class PairCommitStore(context: Context) {
    private val store = EncryptedAtomicStore(
        directory = File(context.noBackupFilesDir, "pair-commits"),
        keyAlias = "purepaste.pair.commit.v2",
    )

    @Synchronized fun write(commit: PairCommit) {
        val json = JSONObject().put("request_id", commit.requestId).put("transcript_hash", commit.transcriptHash)
            .put("device_id", commit.applicantDeviceId).put("device_name", commit.applicantName).put("platform", commit.applicantPlatform)
            .put("spki", commit.applicantSpki).put("bootstrap", ProtocolCrypto.base64Url(commit.bootstrap))
            .put("true_hash", ProtocolCrypto.base64Url(commit.trueProofHash)).put("false_hash", ProtocolCrypto.base64Url(commit.falseProofHash))
            .put("expires_at", commit.expiresAt).put("state", commit.state).put("failures", commit.failures)
            .apply { if (commit.applicantProofHash.isNotEmpty()) put("applicant_proof_hash", ProtocolCrypto.base64Url(commit.applicantProofHash)) }
            .toString().toByteArray()
        store.write(file(commit.requestId), commit.requestId.toByteArray(), json)
    }

    @Synchronized fun read(requestId: String): PairCommit? {
        val plain = store.read(file(requestId), requestId.toByteArray()) ?: return null
        val json = JSONObject(plain.decodeToString())
        return PairCommit(requestId, json.getString("transcript_hash"), json.getString("device_id"), json.getString("device_name"),
            json.getString("platform"), json.getString("spki"), ProtocolCrypto.decodeBase64Url(json.getString("bootstrap")),
            ProtocolCrypto.decodeBase64Url(json.getString("true_hash")), ProtocolCrypto.decodeBase64Url(json.getString("false_hash")),
            json.getString("expires_at"), json.getString("state"), json.optInt("failures"),
            json.optString("applicant_proof_hash").takeIf(String::isNotBlank)?.let(ProtocolCrypto::decodeBase64Url) ?: ByteArray(0))
    }

    fun cleanup() {
        val cutoff = System.currentTimeMillis() - 24 * 60 * 60 * 1000L
        store.directory.listFiles()?.filter { it.lastModified() < cutoff }?.forEach(File::delete)
    }
    private fun file(requestId: String) = File(store.directory, "${ProtocolCrypto.sha256Hex(requestId.toByteArray())}.bin")
}

class PairingEngine(
    private val localDeviceId: String,
    private val localDeviceNameProvider: () -> String,
    private val localSpkiProvider: () -> String,
    private val commits: PairCommitStore,
    private val guards: PairRequestGuardStore,
    private val db: PurePasteDatabase,
    private val bootstrapProvider: suspend (String, String, String, String) -> ByteArray,
    private val onPeerCommitted: suspend () -> Unit = {},
) {
    data class ApprovalRequest(val requestId: String, val deviceName: String, val platform: String, val sas: String?)
    private data class Session(
        val applicant: PairParty, val approver: PairParty, val name: String, val platform: String,
        val created: Long, val expiresAt: String, val requestHash: String, var failures: Int = 0,
        var material: PairMaterial? = null, var locallyApproved: Boolean = false,
    )
    private val sessions = ConcurrentHashMap<String, Session>()
    private val _incomingApprovals = MutableStateFlow<List<ApprovalRequest>>(emptyList())
    val incomingApprovals: StateFlow<List<ApprovalRequest>> = _incomingApprovals.asStateFlow()
    private val mutex = Mutex()

    private fun publishApprovals() {
        val now = System.currentTimeMillis()
        sessions.entries.removeIf { now - it.value.created > 60_000 }
        _incomingApprovals.value = pendingApprovals()
    }

    suspend fun handle(request: LanHttpRequest): LanHttpResponse = mutex.withLock {
        try {
            when (request.path) {
                "/lan/v3/pair/request" -> create(request)
                "/lan/v3/pair/reveal" -> reveal(request)
                "/lan/v3/pair/approve" -> approve(request)
                "/lan/v3/pair/confirm" -> confirm(request)
                else -> ProtocolValidator.error(404, "route_not_found")
            }
        } catch (failure: ProtocolFailure) {
            val status = when (failure.code) {
                "request_id_conflict", "confirm_expired", "confirm_conflict" -> 409
                "rate_limited" -> 429
                "pair_verification_exhausted", "pair_rejected" -> 403
                "pair_request_not_found" -> 404
                else -> 400
            }
            ProtocolValidator.error(status, failure.code)
        }
    }

    @Synchronized
    fun setLocalApproval(requestId: String, approved: Boolean): String? {
        val session = sessions[requestId] ?: return null
        if (!approved) {
            sessions.remove(requestId)
            guards.finish(requestId, "rejected")
            publishApprovals()
            return null
        }
        session.locallyApproved = approved
        publishApprovals()
        return session.material?.sas
    }

    fun pendingApprovals(): List<ApprovalRequest> = sessions.values.map {
        ApprovalRequest(it.applicant.requestId, it.name, it.platform, it.material?.sas)
    }.sortedBy { it.deviceName }

    private fun create(request: LanHttpRequest): LanHttpResponse {
        val json = JSONObject(request.body.decodeToString())
        require(json.getInt("protocol_version") == 3)
        val requestId = json.getString("request_id")
        require(ProtocolValidation.canonicalUuid(requestId) && ProtocolValidation.canonicalUuid(json.getString("device_id")))
        require(json.getString("platform") in setOf("macos", "windows", "android"))
        require(json.getString("device_name").codePointCount(0, json.getString("device_name").length) in 1..80)
        val claimedPin = json.getString("tls_spki_sha256")
        require(ProtocolCrypto.decodeBase64Url(claimedPin).size == 32)
        val observedPin = request.peerSpkiSha256 ?: throw ProtocolFailure("client_certificate_required")
        require(ProtocolCrypto.constantTimeEquals(ProtocolCrypto.decodeBase64Url(claimedPin), ProtocolCrypto.decodeBase64Url(observedPin))) { "tls_pin_mismatch" }
        val requestHash = ProtocolCrypto.sha256Hex(request.body)
        val expiresAtMillis = System.currentTimeMillis() + 60_000
        val admission = guards.admit(requestId, requestHash, request.remoteHost, expiresAtMillis)
        val existing = sessions[requestId]
        if (existing != null && existing.requestHash == requestHash) return pairResponse(existing)
        if (existing != null) return ProtocolValidator.error(409, "request_id_conflict")
        admission.response?.let { return LanHttpResponse(202, it, headers = mapOf("X-PurePaste-Protocol" to "3")) }
        val publicKey: ByteArray
        val commitment: ByteArray
        try {
            publicKey = ProtocolCrypto.decodeBase64Url(json.getString("ephemeral_public_key")); require(publicKey.size == 65)
            commitment = ProtocolCrypto.decodeBase64Url(json.getString("nonce_commitment")); require(commitment.size == 32)
        } catch (error: Throwable) {
            guards.recordFailure(requestId)
            throw error
        }
        val applicant = PairParty("applicant", requestId, json.getString("device_id"), publicKey, ByteArray(32), claimedPin)
        val localSpki = localSpkiProvider()
        val approver = PairingCrypto.createParty("approver", requestId, localDeviceId, localSpki)
        val now = System.currentTimeMillis()
        sessions[requestId] = Session(applicant.copy(nonce = commitment), approver, json.getString("device_name"), json.getString("platform"), now, ProtocolTime.plusSeconds(ProtocolTime.now(), 60), requestHash)
        publishApprovals()
        return pairResponse(requireNotNull(sessions[requestId])).also { guards.attachResponse(requestId, it.body) }
    }

    private fun pairResponse(session: Session): LanHttpResponse = json(202, JSONObject().put("protocol_version", 3).put("request_id", session.applicant.requestId)
        .put("device_id", localDeviceId).put("device_name", localDeviceNameProvider().take(80)).put("platform", "android")
        .put("ephemeral_public_key", ProtocolCrypto.base64Url(session.approver.publicKey))
        .put("approver_nonce_commitment", ProtocolCrypto.base64Url(session.approver.commitment())).put("tls_spki_sha256", localSpkiProvider())
        .put("expires_at", session.expiresAt).put("poll_after_ms", 1000))

    private fun reveal(request: LanHttpRequest): LanHttpResponse {
        val json = JSONObject(request.body.decodeToString()); val id = json.getString("request_id")
        guards.assertVerificationAllowed(id)
        val session = requireSession(id)
        if (json.optInt("protocol_version") != 3) return fail(session, "unsupported_protocol_version")
        val nonce = runCatching { ProtocolCrypto.decodeBase64Url(json.getString("applicant_nonce")) }.getOrElse { return fail(session, "invalid_commitment") }
        if (nonce.size != 32) return fail(session, "invalid_commitment")
        val revealed = session.applicant.copy(nonce = nonce)
        if (!ProtocolCrypto.constantTimeEquals(revealed.commitment(), session.applicant.nonce)) return fail(session, "invalid_commitment")
        val material = PairingCrypto.derive(revealed, session.approver, session.approver); session.material = material
        sessions[id] = session.copy(applicant = revealed)
        publishApprovals()
        return json(200, JSONObject().put("protocol_version", 3).put("request_id", id).put("approver_nonce", ProtocolCrypto.base64Url(session.approver.nonce))
            .put("approver_proof", ProtocolCrypto.base64Url(material.proof("approver"))))
    }

    private suspend fun approve(request: LanHttpRequest): LanHttpResponse {
        val json = JSONObject(request.body.decodeToString()); val id = json.getString("request_id")
        guards.assertVerificationAllowed(id)
        if (guards.isRejected(id)) return ProtocolValidator.error(403, "pair_rejected")
        commits.read(id)?.let { persisted ->
            if (persisted.state == "aborted" || !json.optBoolean("sas_confirmed", false)) {
                return ProtocolValidator.error(403, "pair_rejected")
            }
            if (persisted.state in setOf("pending", "committing") && Instant.now().isAfter(Instant.parse(persisted.expiresAt))) {
                commits.write(persisted.copy(state = "aborted"))
                return ProtocolValidator.error(409, "confirm_expired")
            }
            val replayProof = runCatching { ProtocolCrypto.decodeBase64Url(json.getString("applicant_proof")) }.getOrNull()
            if (replayProof == null || replayProof.size != 32) return ProtocolValidator.error(403, "invalid_proof")
            if (persisted.applicantProofHash.isNotEmpty() && !ProtocolCrypto.constantTimeEquals(ProtocolCrypto.sha256(replayProof), persisted.applicantProofHash)) {
                return ProtocolValidator.error(403, "invalid_proof")
            }
            if (persisted.state == "pending" || persisted.state == "committing" || persisted.state == "committed") {
                return json(200, JSONObject().put("protocol_version", 3).put("request_id", id).put("state", "approved")
                    .put("transcript_hash", persisted.transcriptHash).put("encrypted_bootstrap", ProtocolCrypto.base64Url(persisted.bootstrap))
                    .put("commit_expires_at", persisted.expiresAt))
            }
        }
        val session = requireSession(id)
        val material = requireNotNull(session.material) { "pair_not_revealed" }
        if (json.optInt("protocol_version") != 3) return fail(session, "unsupported_protocol_version")
        val proof = runCatching { ProtocolCrypto.decodeBase64Url(json.getString("applicant_proof")) }.getOrElse { return fail(session, "invalid_proof") }
        if (proof.size != 32) return fail(session, "invalid_proof")
        if (!ProtocolCrypto.constantTimeEquals(proof, material.proof("applicant"))) return fail(session, "invalid_proof")
        if (!json.getBoolean("sas_confirmed")) {
            sessions.remove(id)
            guards.finish(id, "rejected")
            publishApprovals()
            return ProtocolValidator.error(403, "pair_rejected")
        }
        if (!session.locallyApproved) return json(202, JSONObject().put("protocol_version", 3).put("state", "pending"))
        val transcript = ProtocolCrypto.hex(material.transcriptHash)
        val bootstrap = ProtocolCrypto.seal(
            bootstrapProvider(session.applicant.deviceId, session.name, session.platform, session.applicant.tlsSpki),
            material.pairKey,
            ProtocolCrypto.pairBootstrapAad(id, transcript),
        )
        val trueHash = ProtocolCrypto.sha256(material.confirm(true, id)); val falseHash = ProtocolCrypto.sha256(material.confirm(false, id))
        val expires = ProtocolTime.plusSeconds(ProtocolTime.now(), 600)
        commits.write(PairCommit(id, transcript, session.applicant.deviceId, session.name, session.platform, session.applicant.tlsSpki, bootstrap, trueHash, falseHash, expires, "pending", 0, ProtocolCrypto.sha256(proof)))
        sessions.remove(id)
        publishApprovals()
        return json(200, JSONObject().put("protocol_version", 3).put("request_id", id).put("state", "approved").put("transcript_hash", transcript)
            .put("encrypted_bootstrap", ProtocolCrypto.base64Url(bootstrap)).put("commit_expires_at", expires))
    }

    private suspend fun confirm(request: LanHttpRequest): LanHttpResponse {
        val json = JSONObject(request.body.decodeToString()); val id = json.getString("request_id")
        guards.assertVerificationAllowed(id)
        val commit = commits.read(id) ?: return ProtocolValidator.error(404, "pair_request_not_found")
        if (json.optInt("protocol_version") != 3) return failCommit(commit, "unsupported_protocol_version")
        val accepted = runCatching { json.getBoolean("accepted") }.getOrElse { return failCommit(commit, "invalid_proof") }
        val proof = runCatching { ProtocolCrypto.decodeBase64Url(json.getString("confirm_proof")) }.getOrElse { return failCommit(commit, "invalid_proof") }
        if (proof.size != 32) return failCommit(commit, "invalid_proof")
        val proofHash = ProtocolCrypto.sha256(proof)
        val expected = if (accepted) commit.trueProofHash else commit.falseProofHash
        if (!ProtocolCrypto.constantTimeEquals(proofHash, expected)) return failCommit(commit, "invalid_proof")
        if (commit.state == "pending" && Instant.now().isAfter(Instant.parse(commit.expiresAt))) {
            commits.write(commit.copy(state = "aborted")); guards.finish(id, "expired"); return ProtocolValidator.error(409, "confirm_expired")
        }
        if (commit.state == "committing" && accepted) {
            val now = ProtocolTime.now()
            val nowMs = System.currentTimeMillis()
            if (db.syncDao().activePeer(commit.applicantDeviceId) == null) {
                db.syncDao().upsertPeer(SyncPeerEntity(commit.applicantDeviceId, commit.applicantName, commit.applicantPlatform, commit.applicantSpki, (db.syncDao().state()?.keyEpoch ?: 1)))
            }
            db.syncDao().restoreRemovedPeer(commit.applicantDeviceId.lowercase(), nowMs, now)
            commits.write(commit.copy(state = "committed"))
            guards.finish(id, "committed")
            runCatching { onPeerCommitted() }
            return json(200, JSONObject().put("protocol_version", 3).put("status", "committed").put("state", "committed"))
        }
        if (commit.state != "pending") return if ((commit.state == "committed") == accepted) json(200, JSONObject().put("protocol_version", 3).put("status", commit.state).put("state", commit.state)) else ProtocolValidator.error(409, "confirm_conflict")
        if (accepted) {
            val now = ProtocolTime.now()
            val nowMs = System.currentTimeMillis()
            commits.write(commit.copy(state = "committing"))
            db.syncDao().upsertPeer(SyncPeerEntity(commit.applicantDeviceId, commit.applicantName, commit.applicantPlatform, commit.applicantSpki, (db.syncDao().state()?.keyEpoch ?: 1)))
            db.syncDao().restoreRemovedPeer(commit.applicantDeviceId.lowercase(), nowMs, now)
            commits.write(commit.copy(state = "committed"))
            guards.finish(id, "committed")
            runCatching { onPeerCommitted() }
        } else { commits.write(commit.copy(state = "aborted")); guards.finish(id, "aborted") }
        val finalState = if (accepted) "committed" else "aborted"
        return json(200, JSONObject().put("protocol_version", 3).put("status", finalState).put("state", finalState))
    }

    private fun failCommit(commit: PairCommit, code: String): LanHttpResponse {
        val failures = maxOf(commit.failures + 1, guards.recordFailure(commit.requestId))
        commits.write(commit.copy(failures = failures, state = if (failures >= 3) "aborted" else commit.state))
        return ProtocolValidator.error(403, code)
    }

    private fun requireSession(id: String): Session {
        val session = sessions[id]
        if (session != null && System.currentTimeMillis() - session.created <= 60_000) return session
        sessions.remove(id); guards.finish(id, "expired")
        throw ProtocolFailure("pair_request_not_found")
    }
    private fun fail(session: Session, code: String): LanHttpResponse {
        session.failures = maxOf(session.failures + 1, guards.recordFailure(session.applicant.requestId))
        if (session.failures >= 3) sessions.remove(session.applicant.requestId)
        return ProtocolValidator.error(403, code)
    }
    private fun json(status: Int, value: JSONObject) = LanHttpResponse(status, value.toString().toByteArray(), headers = mapOf("X-PurePaste-Protocol" to "3"))
}

/** 申请端状态机；扫码层只负责提供目标 HTTPS 地址与预置 SPKI pin。 */
class PairingApplicantEngine(
    private val deviceId: String,
    private val deviceNameProvider: () -> String,
    private val localSpkiProvider: () -> String,
    private val syncRepository: SyncRepository,
    private val updateHubConfig: (String?, String?) -> Unit,
) {
    private data class Session(val local: PairParty, var remote: PairParty? = null, var material: PairMaterial? = null, var failures: Int = 0)
    private val sessions = ConcurrentHashMap<String, Session>()

    fun createRequest(requestId: String, replaceExistingSpace: Boolean): ByteArray {
        val localSpki = localSpkiProvider()
        val local = PairingCrypto.createParty("applicant", requestId, deviceId, localSpki)
        sessions[requestId] = Session(local)
        return JSONObject().put("protocol_version", 3).put("request_id", requestId).put("device_id", deviceId)
            .put("device_name", deviceNameProvider().take(80)).put("platform", "android").put("app_version", "3.0.0")
            .put("ephemeral_public_key", ProtocolCrypto.base64Url(local.publicKey))
            .put("nonce_commitment", ProtocolCrypto.base64Url(local.commitment())).put("tls_spki_sha256", localSpki)
            .put("replace_existing_space", replaceExistingSpace).toString().toByteArray()
    }

    fun acceptRequestResponse(requestId: String, body: ByteArray, qrPinnedSpki: String) {
        val session = requireNotNull(sessions[requestId])
        try {
            val json = JSONObject(body.decodeToString())
            require(json.getInt("protocol_version") == 3 && json.getString("request_id") == requestId)
            require(ProtocolValidation.canonicalUuid(json.getString("device_id")))
            require(json.getString("platform") in setOf("macos", "windows", "android"))
            require(json.getString("device_name").codePointCount(0, json.getString("device_name").length) in 1..80)
            val remoteSpki = json.getString("tls_spki_sha256")
            require(ProtocolCrypto.constantTimeEquals(ProtocolCrypto.decodeBase64Url(remoteSpki), ProtocolCrypto.decodeBase64Url(qrPinnedSpki)))
            ProtocolTime.requireValid(json.getString("expires_at")); require(Instant.now().isBefore(Instant.parse(json.getString("expires_at"))))
            require(json.getInt("poll_after_ms") == 1000)
            val commitment = ProtocolCrypto.decodeBase64Url(json.getString("approver_nonce_commitment")); require(commitment.size == 32)
            val publicKey = ProtocolCrypto.decodeBase64Url(json.getString("ephemeral_public_key")); require(publicKey.size == 65)
            session.remote = PairParty("approver", requestId, json.getString("device_id"), publicKey, commitment, remoteSpki)
        } catch (error: Throwable) { verificationFailed(requestId); throw error }
    }

    fun revealRequest(requestId: String): ByteArray {
        val session = requireNotNull(sessions[requestId]); requireNotNull(session.remote)
        return JSONObject().put("protocol_version", 3).put("request_id", requestId).put("applicant_nonce", ProtocolCrypto.base64Url(session.local.nonce)).toString().toByteArray()
    }

    fun acceptReveal(requestId: String, body: ByteArray): String {
        val session = requireNotNull(sessions[requestId]); val committedRemote = requireNotNull(session.remote)
        try {
            val json = JSONObject(body.decodeToString())
            require(json.getInt("protocol_version") == 3 && json.getString("request_id") == requestId)
            val nonce = ProtocolCrypto.decodeBase64Url(json.getString("approver_nonce")); require(nonce.size == 32)
            val remote = committedRemote.copy(nonce = nonce)
            require(ProtocolCrypto.constantTimeEquals(remote.commitment(), committedRemote.nonce)) { "invalid_commitment" }
            val material = PairingCrypto.derive(session.local, remote, session.local)
            val proof = ProtocolCrypto.decodeBase64Url(json.getString("approver_proof")); require(proof.size == 32)
            require(ProtocolCrypto.constantTimeEquals(proof, material.proof("approver"))) { "invalid_proof" }
            session.remote = remote; session.material = material
            return material.sas
        } catch (error: Throwable) { verificationFailed(requestId); throw error }
    }

    fun approveRequest(requestId: String, sasConfirmed: Boolean): ByteArray {
        val session = requireNotNull(sessions[requestId]); val material = requireNotNull(session.material)
        val body = JSONObject().put("protocol_version", 3).put("request_id", requestId).put("sas_confirmed", sasConfirmed)
            .put("applicant_proof", ProtocolCrypto.base64Url(material.proof("applicant"))).toString().toByteArray()
        if (!sasConfirmed) sessions.remove(requestId)
        return body
    }

    suspend fun commitBootstrap(
        requestId: String,
        body: ByteArray,
        peerHost: String? = null,
        peerPort: Int? = null,
    ): ByteArray {
        val session = requireNotNull(sessions[requestId]); val material = requireNotNull(session.material)
        val json = try { JSONObject(body.decodeToString()).also {
            require(it.getInt("protocol_version") == 3 && it.getString("request_id") == requestId && it.getString("state") == "approved")
            require(Instant.now().isBefore(Instant.parse(it.getString("commit_expires_at")))) { "confirm_expired" }
        } } catch (error: Throwable) { verificationFailed(requestId); throw error }
        val transcript = ProtocolCrypto.hex(material.transcriptHash)
        if (json.getString("transcript_hash") != transcript) { verificationFailed(requestId); throw ProtocolFailure("invalid_transcript") }
        val envelope = ProtocolCrypto.decodeBase64Url(json.getString("encrypted_bootstrap"))
        return try {
            val (plain, flags) = ProtocolCrypto.open(envelope, material.pairKey) { ProtocolCrypto.pairBootstrapAad(requestId, transcript) }; require(flags.toInt() == 0)
            val bootstrap = JSONObject(plain.decodeToString())
            val spaceId = bootstrap.getString("space_id"); val epoch = bootstrap.getLong("key_epoch")
            require(ProtocolValidation.canonicalUuid(spaceId) && epoch in 1..Int.MAX_VALUE)
            require(bootstrap.optString("space_name", "我的同步空间").codePointCount(0, bootstrap.optString("space_name", "我的同步空间").length) <= 80)
            val groupKey = ProtocolCrypto.decodeBase64Url(bootstrap.getString("group_key")); require(groupKey.size == 32)
            val hubToken = if (bootstrap.has("hub_token") && !bootstrap.isNull("hub_token")) bootstrap.getString("hub_token").takeIf(String::isNotBlank) else null
            val hubUrl = if (bootstrap.has("hub_url") && !bootstrap.isNull("hub_url")) bootstrap.getString("hub_url").takeIf(String::isNotBlank) else null
            val hubPin = if (bootstrap.has("hub_tls_spki_sha256") && !bootstrap.isNull("hub_tls_spki_sha256")) bootstrap.getString("hub_tls_spki_sha256").takeIf(String::isNotBlank) else null
            require(hubUrl == null || hubUrl.startsWith("https://"))
            val approverObj = bootstrap.optJSONObject("approver")
            val peerDeviceId = bootstrap.optString("approver_device_id").ifBlank {
                approverObj?.optString("device_id").orEmpty().ifBlank { bootstrap.getString("device_id") }
            }
            val peerDeviceName = bootstrap.optString("approver_device_name").ifBlank {
                approverObj?.optString("device_name").orEmpty().ifBlank { bootstrap.getString("device_name") }
            }
            val peerPlatform = bootstrap.optString("approver_platform").ifBlank {
                approverObj?.optString("platform").orEmpty().ifBlank { bootstrap.getString("platform") }
            }
            val peerPin = bootstrap.optString("approver_tls_spki_sha256").ifBlank {
                approverObj?.optString("tls_spki_sha256").orEmpty().ifBlank {
                    bootstrap.optString("tls_spki_sha256").ifBlank { bootstrap.getString("approver_tls_spki") }
                }
            }
            require(ProtocolValidation.canonicalUuid(peerDeviceId) && peerPlatform in setOf("macos", "windows", "android"))
            require(ProtocolCrypto.decodeBase64Url(peerPin).size == 32)
            val targetPeer = SyncPeerEntity(
                deviceId = peerDeviceId,
                deviceName = peerDeviceName.take(80),
                platform = peerPlatform,
                tlsSpkiSha256 = peerPin,
                authenticatedEpoch = epoch,
                lanHost = peerHost,
                lanPort = peerPort,
                lastSeenAt = ProtocolTime.now(),
            )
            val bootstrapMembers = mutableListOf<SignedMemberRecord>()
            bootstrap.optJSONArray("members")?.let { arr ->
                for (i in 0 until arr.length()) {
                    val elem = arr.optJSONObject(i) ?: continue
                    runCatching {
                        ProtocolJson.codec.decodeFromString(SignedMemberRecord.serializer(), elem.toString())
                    }.onSuccess { bootstrapMembers += it }
                }
            }
            val selfTicketJson = bootstrap.optJSONObject("self_ticket")?.let { obj ->
                runCatching {
                    val parsed = ProtocolJson.codec.decodeFromString(SignedMemberRecord.serializer(), obj.toString())
                    if (parsed.spaceId.equals(spaceId, ignoreCase = true) &&
                        parsed.keyEpoch == epoch &&
                        parsed.deviceId.equals(deviceId, ignoreCase = true) &&
                        parsed.approverDeviceId.equals(peerDeviceId, ignoreCase = true)
                    ) {
                        ProtocolJson.codec.encodeToString(SignedMemberRecord.serializer(), parsed)
                    } else {
                        null
                    }
                }.getOrNull()
            }
            val bootstrapRemoved = mutableListOf<HubRemovedPeerWire>()
            bootstrap.optJSONArray("removed_devices")?.let { arr ->
                for (i in 0 until arr.length()) {
                    val elem = arr.optJSONObject(i) ?: continue
                    val rDid = elem.optString("device_id", "")
                    val rSpki = elem.optString("tls_spki_sha256", "")
                    val rAt = elem.optLong("removed_at_ms", 0L)
                    val restored = if (elem.has("restored_at_ms") && !elem.isNull("restored_at_ms")) elem.optLong("restored_at_ms") else null
                    if (rDid.isNotBlank() && rSpki.isNotBlank() && rAt > 0L) {
                        bootstrapRemoved += HubRemovedPeerWire(rDid, rSpki, rAt, restored)
                    }
                }
            }
            syncRepository.switchSpace(
                spaceId = spaceId,
                spaceName = bootstrap.optString("space_name", "我的同步空间"),
                keyEpoch = epoch,
                groupKey = groupKey,
                hubToken = hubToken,
                initialPeer = targetPeer,
                bootstrapMembers = bootstrapMembers,
                selfTicketJson = selfTicketJson,
                removedDevices = bootstrapRemoved,
            )
            updateHubConfig(hubUrl, hubPin)
            JSONObject().put("protocol_version", 3).put("request_id", requestId).put("accepted", true)
                .put("confirm_proof", ProtocolCrypto.base64Url(material.confirm(true, requestId))).toString().toByteArray()
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (error: Throwable) {
            android.util.Log.w("PurePasteLan", "commitBootstrap failed: ${error.message}", error)
            JSONObject().put("protocol_version", 3).put("request_id", requestId).put("accepted", false).put("error", "local_commit_failed")
                .put("confirm_proof", ProtocolCrypto.base64Url(material.confirm(false, requestId))).toString().toByteArray()
        }
    }

    fun finish(requestId: String) { sessions.remove(requestId) }

    private fun verificationFailed(requestId: String) {
        val session = sessions[requestId] ?: return
        session.failures++
        if (session.failures >= 3) sessions.remove(requestId)
    }
}
