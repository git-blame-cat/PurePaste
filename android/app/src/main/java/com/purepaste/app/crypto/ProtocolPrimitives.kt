package com.purepaste.app.crypto

import android.util.Base64
import com.github.luben.zstd.Zstd
import com.github.luben.zstd.ZstdInputStream
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.File
import java.nio.ByteBuffer
import java.security.KeyFactory
import java.security.MessageDigest
import java.security.SecureRandom
import java.security.Signature
import java.security.interfaces.ECPublicKey
import java.security.spec.X509EncodedKeySpec
import java.time.Instant
import java.time.ZoneOffset
import java.time.format.DateTimeFormatter
import java.util.UUID
import javax.crypto.Cipher
import javax.crypto.Mac
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec

data class DerivedKeys(
    val encKey: ByteArray,
    val lanAuthKey: ByteArray,
    val blobIdKey: ByteArray,
    val itemKeySecret: ByteArray,
    val spaceId: String,
    val keyEpoch: Long,
)

data class FilesTreeManifestEntry(
    val isDir: Boolean,
    val relPath: String,
    val fileSha256: String,
)

enum class CompressionKind { TEXT, HTML, RTF, SINGLE_FILE, IMAGE, VIDEO, APK, ZIP, MULTI_FILE_ZIP, ALREADY_COMPRESSED }

object ProtocolCrypto {
    const val PROTOCOL_VERSION = 3
    const val CRYPTO_PROFILE = 1
    const val ENVELOPE_VERSION: Byte = 0x01
    const val FLAG_ZSTD: Byte = 0x01
    const val SYNC_KEY_UUIDV5_NAMESPACE = "6f8c2a1d-9b4e-4c7a-8d3f-2e5b1a9c0d4e"
    private val random = SecureRandom()

    fun generateGroupKey(): ByteArray = ByteArray(32).also(random::nextBytes)

    // --- 确定性 content_hash 与 UUIDv5 sync_key ---

    fun textContentHash(plainText: String): String = sha256Hex("text:$plainText".toByteArray(Charsets.UTF_8))

    fun textSyncKey(contentHash: String): String = uuidV5(SYNC_KEY_UUIDV5_NAMESPACE, "text:${contentHash.lowercase()}")

    fun imageSyncKey(contentHash: String): String = uuidV5(SYNC_KEY_UUIDV5_NAMESPACE, "image:${contentHash.lowercase()}")

    fun spaceSyncKey(spaceId: String): String = uuidV5(SYNC_KEY_UUIDV5_NAMESPACE, "space:${spaceId.lowercase()}")

    fun memberSyncKey(spaceId: String, targetDeviceId: String, approverDeviceId: String): String =
        uuidV5(SYNC_KEY_UUIDV5_NAMESPACE, "member:${spaceId.lowercase()}:${targetDeviceId.lowercase()}:${approverDeviceId.lowercase()}")

    fun memberAdmissionSigningInput(
        spaceId: String,
        keyEpoch: Long,
        targetDeviceId: String,
        targetTlsSpkiSha256: String,
        approverDeviceId: String,
        approverTlsSpkiSha256: String,
    ): ByteArray = listOf(
        "purepaste-member-admission-v3",
        "3",
        spaceId.lowercase(),
        keyEpoch.toString(),
        targetDeviceId.lowercase(),
        targetTlsSpkiSha256,
        approverDeviceId.lowercase(),
        approverTlsSpkiSha256,
    ).joinToString("\n").toByteArray(Charsets.UTF_8)

    fun verifyMemberAdmission(
        spaceId: String,
        keyEpoch: Long,
        targetDeviceId: String,
        targetTlsSpkiSha256: String,
        approverDeviceId: String,
        expectedApproverPin: String,
        approverSpkiDerB64: String,
        signatureB64: String,
    ): Boolean {
        val normTarget = targetDeviceId.lowercase()
        val normApprover = approverDeviceId.lowercase()
        if (spaceId.isBlank() || keyEpoch < 1L || normTarget.isBlank() || normApprover.isBlank() || normTarget == normApprover) {
            return false
        }
        return runCatching {
            val spkiDer = decodeBase64Url(approverSpkiDerB64)
            val sigDer = decodeBase64Url(signatureB64)
            val expectedPinBytes = decodeBase64Url(expectedApproverPin)
            if (spkiDer.isEmpty() || sigDer.isEmpty() || expectedPinBytes.size != 32) return@runCatching false
            val actualPinBytes = sha256(spkiDer)
            if (!constantTimeEquals(actualPinBytes, expectedPinBytes)) return@runCatching false

            val pub = KeyFactory.getInstance("EC").generatePublic(X509EncodedKeySpec(spkiDer)) as? ECPublicKey
                ?: return@runCatching false
            if (pub.params.order.bitLength() != 256) return@runCatching false
            val msg = memberAdmissionSigningInput(
                spaceId = spaceId,
                keyEpoch = keyEpoch,
                targetDeviceId = normTarget,
                targetTlsSpkiSha256 = targetTlsSpkiSha256,
                approverDeviceId = normApprover,
                approverTlsSpkiSha256 = expectedApproverPin,
            )
            val verifier = Signature.getInstance("SHA256withECDSA")
            verifier.initVerify(pub)
            verifier.update(msg)
            verifier.verify(sigDer)
        }.getOrDefault(false)
    }

    fun filesTreeContentHash(entries: List<FilesTreeManifestEntry>): String {
        val sorted = entries.sortedWith { a, b -> compareUnsignedUtf8(a.relPath, b.relPath) }
        val sb = StringBuilder("files-tree-v3\n")
        for (e in sorted) {
            val kind = if (e.isDir) "D" else "F"
            val hash = if (e.isDir) "" else e.fileSha256.lowercase()
            sb.append(kind).append('\t').append(e.relPath).append('\t').append(hash).append('\n')
        }
        return sha256Hex(sb.toString().toByteArray(Charsets.UTF_8))
    }

    fun filesSyncKey(contentHash: String): String = uuidV5(SYNC_KEY_UUIDV5_NAMESPACE, "files:${contentHash.lowercase()}")

    fun uuidV5(namespaceUuid: String = SYNC_KEY_UUIDV5_NAMESPACE, name: String): String {
        val nsBytes = hexDecode(namespaceUuid.replace("-", "").lowercase())
        require(nsBytes.size == 16)
        val md = MessageDigest.getInstance("SHA-1")
        md.update(nsBytes)
        md.update(name.toByteArray(Charsets.UTF_8))
        val bytes = md.digest().copyOfRange(0, 16)
        bytes[6] = ((bytes[6].toInt() and 0x0f) or 0x50).toByte()
        bytes[8] = ((bytes[8].toInt() and 0x3f) or 0x80).toByte()
        val buf = ByteBuffer.wrap(bytes)
        return UUID(buf.long, buf.long).toString().lowercase()
    }

    // --- HKDF 派生、item_key、blob_id、确定性 Chunk Nonce ---

    fun deriveKeys(groupKey: ByteArray, spaceId: String, keyEpoch: Long): DerivedKeys {
        require(groupKey.size == 32)
        val normalizedSpace = spaceId.lowercase()
        require(normalizedSpace.isNotBlank() && keyEpoch >= 1)
        val salt = sha256("purepaste/kdf-salt/v1:$normalizedSpace".toByteArray(Charsets.UTF_8))
        val context = "$normalizedSpace:$keyEpoch"
        val prk = hmacSha256(salt, groupKey)
        return DerivedKeys(
            encKey = hkdfExpand(prk, "purepaste/enc/v1:$context".toByteArray(Charsets.UTF_8), 32),
            lanAuthKey = hkdfExpand(prk, "purepaste/lan-auth/v1:$context".toByteArray(Charsets.UTF_8), 32),
            blobIdKey = hkdfExpand(prk, "purepaste/blob-id/v1:$context".toByteArray(Charsets.UTF_8), 32),
            itemKeySecret = hkdfExpand(prk, "purepaste/item-key/v3:$context".toByteArray(Charsets.UTF_8), 32),
            spaceId = normalizedSpace,
            keyEpoch = keyEpoch,
        )
    }

    fun itemKey(syncKey: String, itemKeySecret: ByteArray): String =
        base64Url(hmacSha256(itemKeySecret, syncKey.toByteArray(Charsets.UTF_8)))

    fun blobId(blobIdKey: ByteArray, plaintextSha256Hex: String): String {
        val digest = plaintextSha256Hex.lowercase()
        require(digest.matches(Regex("[0-9a-f]{64}")))
        return hmacSha256(blobIdKey, "blob-id:$digest".toByteArray(Charsets.UTF_8)).toHex()
    }

    fun deterministicChunkNonce(
        encKey: ByteArray,
        blobIdHex: String,
        spaceId: String,
        keyEpoch: Long,
        chunkIndex: Int,
        chunkCount: Int,
    ): ByteArray {
        val normalizedBlob = blobIdHex.lowercase()
        val salt = hexDecode(normalizedBlob)
        require(salt.size == 32)
        val info = "purepaste/blob-chunk-nonce/v3:${spaceId.lowercase()}:$keyEpoch:$normalizedBlob:$chunkIndex:$chunkCount"
        return hkdfSha256(encKey, salt, info.toByteArray(Charsets.UTF_8), 12)
    }

    // --- Protocol Suite v3 AAD ---

    fun itemSnapshotAad(
        spaceId: String,
        keyEpoch: Long,
        itemKey: String,
        entityKind: String,
        deleted: Boolean,
        protected: Boolean,
        flags: Byte,
    ): ByteArray = listOf(
        "purepaste-item-aad-v3",
        "3",
        "1",
        spaceId.lowercase(),
        keyEpoch.toString(),
        itemKey,
        entityKind,
        if (deleted) "1" else "0",
        if (protected) "1" else "0",
        "1",
        (flags.toInt() and 0xff).toString(),
    ).joinToString("\n").toByteArray(Charsets.UTF_8)

    fun blobChunkAad(
        spaceId: String,
        keyEpoch: Long,
        blobId: String,
        chunkIndex: Int,
        chunkCount: Int,
        flags: Byte,
    ): ByteArray = listOf(
        "purepaste-blob-aad-v3",
        "3",
        "1",
        spaceId.lowercase(),
        keyEpoch.toString(),
        blobId.lowercase(),
        chunkIndex.toString(),
        chunkCount.toString(),
        "1",
        (flags.toInt() and 0xff).toString(),
    ).joinToString("\n").toByteArray(Charsets.UTF_8)

    fun keyRotateAad(
        spaceId: String,
        fromEpoch: Long,
        toEpoch: Long,
        rotationId: String,
        senderDeviceId: String,
        createdAt: String,
        flags: Byte = 0,
    ): ByteArray = listOf(
        "purepaste-key-rotate-aad-v3",
        "3",
        "1",
        spaceId.lowercase(),
        fromEpoch.toString(),
        toEpoch.toString(),
        rotationId.lowercase(),
        senderDeviceId.lowercase(),
        createdAt,
        "1",
        (flags.toInt() and 0xff).toString(),
    ).joinToString("\n").toByteArray(Charsets.UTF_8)

    fun pairBootstrapAad(requestId: String, transcriptHashHex: String): ByteArray =
        "pair:3:$requestId:$transcriptHashHex:bootstrap".toByteArray(Charsets.UTF_8)

    // --- AES-256-GCM 封包 ---

    fun seal(plaintext: ByteArray, encKey: ByteArray, aad: ByteArray, flags: Byte = 0, nonce: ByteArray? = null): ByteArray {
        require(encKey.size == 32)
        require((flags.toInt() and 0xfe) == 0)
        val actualNonce = nonce?.copyOf() ?: ByteArray(12).also(random::nextBytes)
        require(actualNonce.size == 12)
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, SecretKeySpec(encKey, "AES"), GCMParameterSpec(128, actualNonce))
        cipher.updateAAD(aad)
        val encrypted = cipher.doFinal(plaintext)
        return byteArrayOf(ENVELOPE_VERSION, flags) + actualNonce + encrypted
    }

    fun open(envelope: ByteArray, encKey: ByteArray, aadForFlags: (Byte) -> ByteArray): Pair<ByteArray, Byte> {
        require(envelope.size >= 30 && envelope[0] == ENVELOPE_VERSION) { "invalid_envelope" }
        val flags = envelope[1]
        require((flags.toInt() and 0xfe) == 0) { "unsupported_flags" }
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.DECRYPT_MODE, SecretKeySpec(encKey, "AES"), GCMParameterSpec(128, envelope.copyOfRange(2, 14)))
        cipher.updateAAD(aadForFlags(flags))
        return cipher.doFinal(envelope, 14, envelope.size - 14) to flags
    }

    fun preparePayload(data: ByteArray, kind: CompressionKind): Pair<ByteArray, Byte> {
        val compressible = kind == CompressionKind.TEXT || kind == CompressionKind.HTML || kind == CompressionKind.RTF || kind == CompressionKind.SINGLE_FILE
        if (data.size < 1024 || !compressible) return data to 0
        val compressed = Zstd.compress(data, 3)
        return if (!Zstd.isError(compressed.size.toLong()) && compressed.size < data.size) compressed to FLAG_ZSTD else data to 0
    }

    fun restorePayload(data: ByteArray, flags: Byte, maxBytes: Int = 1_048_576): ByteArray {
        if (flags.toInt() and FLAG_ZSTD.toInt() == 0) {
            require(data.size <= maxBytes) { "payload_too_large" }
            return data
        }
        require(maxBytes >= 0)
        val output = ByteArrayOutputStream(minOf(maxBytes, 64 * 1024))
        ZstdInputStream(ByteArrayInputStream(data)).use { input ->
            val buffer = ByteArray(64 * 1024)
            var total = 0
            while (true) {
                val count = input.read(buffer)
                if (count < 0) break
                total = Math.addExact(total, count)
                require(total <= maxBytes) { "payload_too_large" }
                output.write(buffer, 0, count)
            }
        }
        return output.toByteArray()
    }

    fun lanSignature(method: String, pathAndQuery: String, timestamp: String, deviceId: String, spaceId: String, keyEpoch: Long, lanAuthKey: ByteArray): String {
        require(timestamp.matches(Regex("0|[1-9][0-9]*")))
        return hmacSha256(
            lanAuthKey,
            listOf(method.uppercase(), pathAndQuery, timestamp, deviceId.lowercase(), spaceId.lowercase(), keyEpoch.toString()).joinToString("\n").toByteArray(Charsets.UTF_8),
        ).toHex()
    }

    fun verifyLanTimestamp(timestamp: String, nowSeconds: Long = Instant.now().epochSecond): Boolean {
        if (!timestamp.matches(Regex("[1-9][0-9]*"))) return false
        val value = timestamp.toLongOrNull() ?: return false
        return kotlin.math.abs(nowSeconds - value) <= 30
    }

    fun stableLanPort(deviceId: String): Int {
        val hash = sha256("purepaste-port:${deviceId.lowercase()}".toByteArray(Charsets.UTF_8))
        val prefix = ((hash[0].toInt() and 255) shl 8) or (hash[1].toInt() and 255)
        return 23000 + prefix % 26001
    }

    fun compareUnsignedUtf8(a: String, b: String): Int {
        val ba = a.toByteArray(Charsets.UTF_8)
        val bb = b.toByteArray(Charsets.UTF_8)
        val len = minOf(ba.size, bb.size)
        for (i in 0 until len) {
            val diff = (ba[i].toInt() and 0xff) - (bb[i].toInt() and 0xff)
            if (diff != 0) return diff
        }
        return ba.size - bb.size
    }

    fun sha256(data: ByteArray): ByteArray = MessageDigest.getInstance("SHA-256").digest(data)
    fun sha256Hex(data: ByteArray): String = sha256(data).toHex()
    fun sha256File(file: File): String {
        val digest = MessageDigest.getInstance("SHA-256")
        file.inputStream().use { input ->
            val buffer = ByteArray(128 * 1024)
            while (true) {
                val count = input.read(buffer)
                if (count < 0) break
                digest.update(buffer, 0, count)
            }
        }
        return digest.digest().toHex()
    }
    fun hmacSha256(key: ByteArray, data: ByteArray): ByteArray {
        val mac = Mac.getInstance("HmacSHA256")
        mac.init(SecretKeySpec(key, "HmacSHA256"))
        return mac.doFinal(data)
    }
    fun hkdfSha256(inputKeyMaterial: ByteArray, salt: ByteArray, info: ByteArray, length: Int = 32): ByteArray =
        hkdfExpand(hmacSha256(salt, inputKeyMaterial), info, length)
    fun constantTimeEquals(a: ByteArray, b: ByteArray): Boolean = MessageDigest.isEqual(a, b)
    fun base64Url(data: ByteArray): String = Base64.encodeToString(data, Base64.URL_SAFE or Base64.NO_WRAP or Base64.NO_PADDING)
    fun decodeBase64Url(value: String): ByteArray = Base64.decode(value, Base64.URL_SAFE or Base64.NO_WRAP or Base64.NO_PADDING)
    fun hex(data: ByteArray): String = data.toHex()
    fun hexDecode(hex: String): ByteArray {
        require(hex.length % 2 == 0)
        return ByteArray(hex.length / 2) { i ->
            hex.substring(i * 2, i * 2 + 2).toInt(16).toByte()
        }
    }

    private fun hkdfExpand(prk: ByteArray, info: ByteArray, length: Int): ByteArray {
        require(length in 1..(255 * 32))
        val result = ByteArray(length)
        var previous = ByteArray(0)
        var offset = 0
        var counter = 1
        while (offset < length) {
            previous = hmacSha256(prk, previous + info + byteArrayOf(counter.toByte()))
            val copied = minOf(previous.size, length - offset)
            previous.copyInto(result, offset, 0, copied)
            offset += copied
            counter++
        }
        return result
    }

    private fun ByteArray.toHex(): String = joinToString("") { "%02x".format(it) }
}

object ProtocolTime {
    private val formatter = DateTimeFormatter.ofPattern("yyyy-MM-dd'T'HH:mm:ss.SSS'Z'").withZone(ZoneOffset.UTC)
    fun now(): String = formatter.format(Instant.now())
    fun hoursAgo(hours: Long): String = formatter.format(Instant.now().minusSeconds(hours * 3600))
    fun plusSeconds(timestamp: String, seconds: Long): String = formatter.format(Instant.parse(timestamp).plusSeconds(seconds))
    fun epochMillis(timestamp: String): Long = runCatching { Instant.parse(timestamp).toEpochMilli() }.getOrDefault(System.currentTimeMillis())
    fun requireValid(value: String): String {
        require(value.length == 24 && formatter.format(Instant.parse(value)) == value) { "invalid_protocol_time" }
        return value
    }
}

object UuidV7 {
    private val random = SecureRandom()
    @Synchronized fun create(nowMillis: Long = System.currentTimeMillis()): String {
        require(nowMillis in 0..0x0000ffffffffffffL)
        val bytes = ByteArray(16).also(random::nextBytes)
        for (i in 0 until 6) bytes[i] = (nowMillis ushr (40 - i * 8)).toByte()
        bytes[6] = ((bytes[6].toInt() and 0x0f) or 0x70).toByte()
        bytes[8] = ((bytes[8].toInt() and 0x3f) or 0x80).toByte()
        val buffer = ByteBuffer.wrap(bytes)
        return UUID(buffer.long, buffer.long).toString().lowercase()
    }
}
