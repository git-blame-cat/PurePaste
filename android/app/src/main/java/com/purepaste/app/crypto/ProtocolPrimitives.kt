package com.purepaste.app.crypto

import android.util.Base64
import io.airlift.compress.zstd.ZstdCompressor
import io.airlift.compress.zstd.ZstdInputStream
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.nio.ByteBuffer
import java.security.MessageDigest
import java.security.SecureRandom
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
)

data class EventIdentity(
    val spaceId: String,
    val keyEpoch: Long,
    val eventId: String,
    val syncKey: String,
    val opType: String,
    val senderDeviceId: String,
    val senderSeq: Long,
    val sourceRevision: String,
    val createdAt: String,
)

enum class CompressionKind { TEXT, HTML, RTF, SINGLE_FILE, IMAGE, VIDEO, APK, ZIP, MULTI_FILE_ZIP, ALREADY_COMPRESSED }

object ProtocolCrypto {
    const val PROTOCOL_VERSION = 2
    const val CRYPTO_PROFILE = 1
    const val ENVELOPE_VERSION: Byte = 0x01
    const val FLAG_ZSTD: Byte = 0x01
    private val random = SecureRandom()

    fun generateGroupKey(): ByteArray = ByteArray(32).also(random::nextBytes)

    fun deriveKeys(groupKey: ByteArray, spaceId: String, keyEpoch: Long): DerivedKeys {
        require(groupKey.size == 32)
        require(spaceId.isNotBlank() && keyEpoch >= 1)
        val salt = sha256("purepaste/kdf-salt/v1:$spaceId".toByteArray())
        val context = "$spaceId:$keyEpoch"
        val prk = hmacSha256(salt, groupKey)
        return DerivedKeys(
            hkdfExpand(prk, "purepaste/enc/v1:$context".toByteArray(), 32),
            hkdfExpand(prk, "purepaste/lan-auth/v1:$context".toByteArray(), 32),
            hkdfExpand(prk, "purepaste/blob-id/v1:$context".toByteArray(), 32),
        )
    }

    fun eventAad(identity: EventIdentity, flags: Byte): ByteArray = listOf(
        "purepaste-event-aad-v2", "2", "1", identity.spaceId, identity.keyEpoch.toString(),
        identity.eventId, identity.syncKey, identity.opType, identity.senderDeviceId,
        identity.senderSeq.toString(), identity.sourceRevision, identity.createdAt,
        (flags.toInt() and 0xff).toString(),
    ).joinToString("\n").toByteArray()

    fun blobAad(spaceId: String, keyEpoch: Long, blobId: String, chunkIndex: Int, chunkCount: Int, flags: Byte): ByteArray =
        listOf("purepaste-blob-aad-v2", "2", "1", spaceId, keyEpoch.toString(), blobId, chunkIndex.toString(), chunkCount.toString(), (flags.toInt() and 0xff).toString()).joinToString("\n").toByteArray()

    fun appIconAad(spaceId: String, keyEpoch: Long, iconHash: String, flags: Byte = 0): ByteArray =
        listOf("purepaste-app-icon-aad-v2", "2", "1", spaceId, keyEpoch.toString(), iconHash, (flags.toInt() and 0xff).toString()).joinToString("\n").toByteArray()

    fun keyRotateAad(spaceId: String, fromEpoch: Long, toEpoch: Long, rotationId: String, senderDeviceId: String, createdAt: String): ByteArray =
        listOf("purepaste-key-rotate-aad-v2", "2", "1", spaceId, fromEpoch.toString(), toEpoch.toString(), rotationId, senderDeviceId, createdAt, "0").joinToString("\n").toByteArray()

    fun pairBootstrapAad(requestId: String, transcriptHashHex: String): ByteArray =
        "pair:2:$requestId:$transcriptHashHex:bootstrap".toByteArray()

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

    /** 来源图标专用 envelope：version + flags + uint32_be(key_epoch) + nonce + ciphertext/tag。 */
    fun sealAppIcon(plaintext: ByteArray, encKey: ByteArray, spaceId: String, keyEpoch: Long, iconHash: String, nonce: ByteArray? = null): ByteArray {
        require(keyEpoch in 1..Int.MAX_VALUE && encKey.size == 32)
        val actualNonce = nonce?.copyOf() ?: ByteArray(12).also(random::nextBytes)
        require(actualNonce.size == 12)
        val header = ByteBuffer.allocate(6).put(ENVELOPE_VERSION).put(0).putInt(keyEpoch.toInt()).array()
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, SecretKeySpec(encKey, "AES"), GCMParameterSpec(128, actualNonce))
        cipher.updateAAD(appIconAad(spaceId, keyEpoch, iconHash))
        return header + actualNonce + cipher.doFinal(plaintext)
    }

    fun openAppIcon(envelope: ByteArray, encKey: ByteArray, spaceId: String, expectedEpoch: Long, iconHash: String): ByteArray {
        require(envelope.size >= 34 && envelope[0] == ENVELOPE_VERSION && envelope[1].toInt() == 0) { "invalid_icon_envelope" }
        val headerEpoch = ByteBuffer.wrap(envelope, 2, 4).int.toLong() and 0xffff_ffffL
        require(headerEpoch == expectedEpoch && headerEpoch in 1..Int.MAX_VALUE) { "key_epoch_mismatch" }
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.DECRYPT_MODE, SecretKeySpec(encKey, "AES"), GCMParameterSpec(128, envelope.copyOfRange(6, 18)))
        cipher.updateAAD(appIconAad(spaceId, headerEpoch, iconHash))
        return cipher.doFinal(envelope, 18, envelope.size - 18)
    }

    fun appIconEpoch(envelope: ByteArray): Long {
        require(envelope.size >= 34 && envelope[0] == ENVELOPE_VERSION && envelope[1].toInt() == 0) { "invalid_icon_envelope" }
        return (ByteBuffer.wrap(envelope, 2, 4).int.toLong() and 0xffff_ffffL).also {
            require(it in 1..Int.MAX_VALUE) { "invalid_key_epoch" }
        }
    }

    fun preparePayload(data: ByteArray, kind: CompressionKind): Pair<ByteArray, Byte> {
        val compressible = kind == CompressionKind.TEXT || kind == CompressionKind.HTML || kind == CompressionKind.RTF || kind == CompressionKind.SINGLE_FILE
        if (data.size <= 1024 || !compressible) return data to 0
        val compressor = ZstdCompressor()
        val output = ByteArray(compressor.maxCompressedLength(data.size))
        val size = compressor.compress(data, 0, data.size, output, 0, output.size)
        return if (size < data.size) output.copyOf(size) to FLAG_ZSTD else data to 0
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

    fun blobId(blobIdKey: ByteArray, plaintextSha256Hex: String): String {
        require(plaintextSha256Hex.matches(Regex("[0-9a-f]{64}")))
        return hmacSha256(blobIdKey, "blob-id:$plaintextSha256Hex".toByteArray()).toHex()
    }

    fun lanSignature(method: String, pathAndQuery: String, timestamp: String, deviceId: String, spaceId: String, keyEpoch: Long, lanAuthKey: ByteArray): String {
        require(timestamp.matches(Regex("0|[1-9][0-9]*")))
        return hmacSha256(lanAuthKey, listOf(method.uppercase(), pathAndQuery, timestamp, deviceId, spaceId, keyEpoch.toString()).joinToString("\n").toByteArray()).toHex()
    }

    fun verifyLanTimestamp(timestamp: String, nowSeconds: Long = Instant.now().epochSecond): Boolean {
        if (!timestamp.matches(Regex("[1-9][0-9]*"))) return false
        val value = timestamp.toLongOrNull() ?: return false
        return kotlin.math.abs(nowSeconds - value) <= 30
    }

    fun stableLanPort(deviceId: String): Int {
        val hash = sha256("purepaste-port:$deviceId".toByteArray())
        val prefix = ((hash[0].toInt() and 255) shl 8) or (hash[1].toInt() and 255)
        return 23000 + prefix % 26001
    }

    fun sha256(data: ByteArray): ByteArray = MessageDigest.getInstance("SHA-256").digest(data)
    fun sha256Hex(data: ByteArray): String = sha256(data).toHex()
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
        return UUID(buffer.long, buffer.long).toString()
    }
}
