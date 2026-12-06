package com.purepaste.app.sync

import android.content.Context
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.AtomicFile
import com.purepaste.app.crypto.ProtocolCrypto
import com.purepaste.app.crypto.TlsIdentityStore
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.withContext
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import org.json.JSONObject
import java.io.File
import java.security.KeyStore
import java.util.concurrent.ConcurrentHashMap
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

data class PairingQrTarget(
    val protocolVersion: Int,
    val requestId: String,
    val deviceId: String,
    val tlsSpkiSha256: String,
    val host: String,
    val port: Int,
    val hubUrl: String? = null,
)
data class PendingPairing(val requestId: String, val sas: String)

data class PendingPairConfirm(
    val requestId: String, val host: String, val port: Int, val peerPin: String, val confirmation: ByteArray,
)

/** 申请端在本地空间已提交、远端 confirm 结果未知时的受保护重试记录。 */
class PairApplicantConfirmStore(context: Context) {
    private val directory = File(context.noBackupFilesDir, "pair-applicant-confirms").apply { mkdirs() }
    private val keyStore = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
    private val alias = "purepaste.pair.applicant.confirm.v2"

    @Synchronized fun write(value: PendingPairConfirm) {
        require(ProtocolValidation.canonicalUuid(value.requestId) && value.port in 1..65535)
        val plain = JSONObject().put("request_id", value.requestId).put("host", value.host).put("port", value.port)
            .put("peer_pin", value.peerPin).put("confirmation", ProtocolCrypto.base64Url(value.confirmation)).toString().toByteArray()
        val cipher = Cipher.getInstance("AES/GCM/NoPadding").apply { init(Cipher.ENCRYPT_MODE, key()) }
        cipher.updateAAD(value.requestId.toByteArray())
        val atomic = AtomicFile(file(value.requestId)); val stream = atomic.startWrite()
        try { stream.write(byteArrayOf(1) + cipher.iv + cipher.doFinal(plain)); stream.fd.sync(); atomic.finishWrite(stream) }
        catch (error: Throwable) { atomic.failWrite(stream); throw error }
    }

    @Synchronized fun all(): List<PendingPairConfirm> = directory.listFiles().orEmpty().mapNotNull { file ->
        runCatching {
            val requestId = file.name.removeSuffix(".bin")
            val payload = AtomicFile(file).readFully(); require(payload.size > 29 && payload[0].toInt() == 1)
            val cipher = Cipher.getInstance("AES/GCM/NoPadding").apply { init(Cipher.DECRYPT_MODE, key(), GCMParameterSpec(128, payload.copyOfRange(1, 13))) }
            cipher.updateAAD(requestId.toByteArray())
            val json = JSONObject(cipher.doFinal(payload, 13, payload.size - 13).decodeToString())
            PendingPairConfirm(requestId, json.getString("host"), json.getInt("port"), json.getString("peer_pin"), ProtocolCrypto.decodeBase64Url(json.getString("confirmation")))
        }.getOrNull()
    }

    @Synchronized fun delete(requestId: String) { file(requestId).delete() }
    private fun file(requestId: String) = File(directory, "$requestId.bin")
    private fun key(): SecretKey {
        (keyStore.getKey(alias, null) as? SecretKey)?.let { return it }
        val generator = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore")
        generator.init(KeyGenParameterSpec.Builder(alias, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
            .setKeySize(256).setBlockModes(KeyProperties.BLOCK_MODE_GCM).setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE).build())
        return generator.generateKey()
    }
}

class PairingOrchestrator(
    private val identity: TlsIdentityStore,
    private val applicant: PairingApplicantEngine,
    private val confirms: PairApplicantConfirmStore,
) {
    private data class Connection(val target: PairingQrTarget, val client: OkHttpClient)
    private val pending = ConcurrentHashMap<String, Connection>()

    suspend fun begin(target: PairingQrTarget, replaceExistingSpace: Boolean): PendingPairing = withContext(Dispatchers.IO) {
        require(target.protocolVersion == 3 && target.port in 1..65535 && ProtocolValidation.canonicalUuid(target.requestId))
        require(ProtocolValidation.canonicalUuid(target.deviceId) && ProtocolCrypto.decodeBase64Url(target.tlsSpkiSha256).size == 32)
        require(target.host.isNotBlank() && target.host.none { it.isISOControl() || it == '/' || it == '\\' })
        val client = PinnedLanClient(identity).client(target.host, target.tlsSpkiSha256)
        val base = "https://${target.host}:${target.port}"
        val request = applicant.createRequest(target.requestId, replaceExistingSpace)
        val created = post(client, "$base/lan/v3/pair/request", request, expected = setOf(202))
        require(JSONObject(created.decodeToString()).getString("device_id") == target.deviceId) { "pair_target_mismatch" }
        applicant.acceptRequestResponse(target.requestId, created, target.tlsSpkiSha256)
        val revealed = post(client, "$base/lan/v3/pair/reveal", applicant.revealRequest(target.requestId), expected = setOf(200))
        val sas = applicant.acceptReveal(target.requestId, revealed)
        pending[target.requestId] = Connection(target, client)
        PendingPairing(target.requestId, sas)
    }

    suspend fun confirm(requestId: String, sasConfirmed: Boolean): Boolean = withContext(Dispatchers.IO) {
        val connection = pending[requestId] ?: throw ProtocolFailure("pair_request_not_found")
        val base = "https://${connection.target.host}:${connection.target.port}"
        val approveBody = applicant.approveRequest(requestId, sasConfirmed)
        if (!sasConfirmed) {
            runCatching { post(connection.client, "$base/lan/v3/pair/approve", approveBody, expected = setOf(200, 202, 403)) }
            pending.remove(requestId)
            return@withContext false
        }
        var approvedResponse: ByteArray? = null
        for (attempt in 0 until 60) {
            val response = post(connection.client, "$base/lan/v3/pair/approve", approveBody, expected = setOf(200, 202, 403))
            val status = JSONObject(response.decodeToString())
            val state = status.optString("state")
            if (state == "approved") {
                approvedResponse = response
                break
            }
            if (state != "pending") throw ProtocolFailure("pair_rejected")
            if (attempt < 59) delay(1_000)
        }
        val finalApprove = approvedResponse ?: throw ProtocolFailure("pair_approval_timeout")
        val confirmation = applicant.commitBootstrap(
            requestId = requestId,
            body = finalApprove,
            peerHost = connection.target.host,
            peerPort = connection.target.port,
        )
        confirms.write(PendingPairConfirm(requestId, connection.target.host, connection.target.port, connection.target.tlsSpkiSha256, confirmation))
        applicant.finish(requestId)
        val committed = post(connection.client, "$base/lan/v3/pair/confirm", confirmation, expected = setOf(200))
        val committedJson = JSONObject(committed.decodeToString())
        val finalState = committedJson.optString("status").ifBlank { committedJson.optString("state") }
        val final = finalState == "committed"
        if (final || finalState == "aborted") {
            confirms.delete(requestId); pending.remove(requestId)
        }
        final
    }

    /** 只在收到明确 200 最终状态后删除；网络未知结果跨进程保留同一 proof 重试。 */
    suspend fun resumePending(): Boolean = withContext(Dispatchers.IO) {
        var changed = false
        confirms.all().forEach { value ->
            val client = PinnedLanClient(identity).client(value.host, value.peerPin)
            val result = runCatching { post(client, "https://${value.host}:${value.port}/lan/v3/pair/confirm", value.confirmation, expected = setOf(200)) }
            val err = result.exceptionOrNull() as? ProtocolFailure
            if (err != null && err.code in setOf("pair_http_400", "pair_http_403", "pair_http_404", "pair_http_409")) {
                // 审批方明确返回终态错误（会话过期/已终止/不存在）时立刻清理，避免跨重启永久重放
                confirms.delete(value.requestId)
                return@forEach
            }
            val body = result.getOrNull() ?: return@forEach
            val json = runCatching { JSONObject(body.decodeToString()) }.getOrNull() ?: return@forEach
            val status = json.optString("status").ifBlank { json.optString("state") }
            if (status == "committed" || status == "aborted") { confirms.delete(value.requestId); changed = true }
        }
        changed
    }

    private fun post(client: OkHttpClient, url: String, body: ByteArray, expected: Set<Int>): ByteArray {
        val request = Request.Builder().url(url).header("X-PurePaste-Protocol", "3")
            .post(body.toRequestBody("application/json".toMediaType())).build()
        return client.newCall(request).execute().use { response ->
            val bytes = response.body?.bytes() ?: ByteArray(0)
            if (response.code !in expected) throw ProtocolFailure("pair_http_${response.code}")
            bytes
        }
    }
}
