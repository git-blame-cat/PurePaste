package com.purepaste.app.crypto

import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.util.Base64
import java.security.MessageDigest
import java.security.SecureRandom
import javax.crypto.Cipher
import javax.crypto.Mac
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec

data class DerivedKeys(
    val encKey: ByteArray,
    val lanAuthKey: ByteArray,
    val lanSpaceIdHex: String,
)

/** 严格对齐 spec/sync-protocol.md 与 spec/test-vectors.json 的 Android 加密、dHash 与稳定端口模块。 */
object SyncCrypto {
    private val hkdfSalt = "purepaste-v1".toByteArray(Charsets.UTF_8)
    private val secureRandom = SecureRandom()

    fun generateGroupKey(): ByteArray = ByteArray(32).also { secureRandom.nextBytes(it) }

    fun deriveKeys(groupKey: ByteArray): DerivedKeys {
        require(groupKey.size == 32) { "groupKey must be 32 bytes" }
        val prk = hmacSha256(hkdfSalt, groupKey)
        val encKey = hkdfExpand(prk, "purepaste/enc/v1".toByteArray(), 32)
        val lanAuthKey = hkdfExpand(prk, "purepaste/lan-auth/v1".toByteArray(), 32)
        val spaceIdBytes = hkdfExpand(prk, "purepaste/lan-space/v1".toByteArray(), 16)
        return DerivedKeys(encKey, lanAuthKey, spaceIdBytes.toHex())
    }

    fun stableLanPort(deviceId: String): Int {
        val digest = sha256("purepaste-port:$deviceId".toByteArray())
        val prefix = ((digest[0].toInt() and 0xFF) shl 8) or (digest[1].toInt() and 0xFF)
        return 23000 + (prefix % 26001)
    }

    fun sealEnvelope(plaintext: ByteArray, encKey: ByteArray, aad: ByteArray, flags: Byte = 0x00): ByteArray {
        val nonce = ByteArray(12).also { secureRandom.nextBytes(it) }
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, SecretKeySpec(encKey, "AES"), GCMParameterSpec(128, nonce))
        cipher.updateAAD(aad)
        val cipherAndTag = cipher.doFinal(plaintext)
        return ByteArray(2 + nonce.size + cipherAndTag.size).apply {
            this[0] = 0x01
            this[1] = flags
            System.arraycopy(nonce, 0, this, 2, nonce.size)
            System.arraycopy(cipherAndTag, 0, this, 14, cipherAndTag.size)
        }
    }

    fun openEnvelope(envelope: ByteArray, encKey: ByteArray, aadBuilder: (Byte) -> ByteArray): Pair<ByteArray, Byte> {
        require(envelope.size >= 30 && envelope[0] == 0x01.toByte()) { "invalid envelope" }
        val flags = envelope[1]
        val nonce = envelope.copyOfRange(2, 14)
        val cipherAndTag = envelope.copyOfRange(14, envelope.size)
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.DECRYPT_MODE, SecretKeySpec(encKey, "AES"), GCMParameterSpec(128, nonce))
        cipher.updateAAD(aadBuilder(flags))
        return cipher.doFinal(cipherAndTag) to flags
    }

    fun lanHmacSignature(method: String, path: String, timestamp: String, lanAuthKey: ByteArray): String {
        return hmacSha256(lanAuthKey, "$method$path$timestamp".toByteArray()).toHex()
    }

    fun computeDHash(imageBytes: ByteArray): String? {
        val bmp = BitmapFactory.decodeByteArray(imageBytes, 0, imageBytes.size) ?: return null
        val scaled = Bitmap.createScaledBitmap(bmp, 9, 8, true)
        var hash = 0L
        var bit = 0
        for (row in 0 until 8) {
            for (col in 0 until 8) {
                val left = luma(scaled.getPixel(col, row))
                val right = luma(scaled.getPixel(col + 1, row))
                if (left > right) hash = hash or (1L shl bit)
                bit++
            }
        }
        return "%016x".format(hash)
    }

    fun hammingDistance(hexA: String, hexB: String): Int {
        val a = hexA.toULongOrNull(16) ?: return 64
        val b = hexB.toULongOrNull(16) ?: return 64
        return (a xor b).countOneBits()
    }

    fun sha256(data: ByteArray): ByteArray = MessageDigest.getInstance("SHA-256").digest(data)
    fun sha256Hex(data: ByteArray): String = sha256(data).toHex()
    fun base64UrlEncode(data: ByteArray): String = Base64.encodeToString(data, Base64.URL_SAFE or Base64.NO_WRAP or Base64.NO_PADDING)

    private fun luma(pixel: Int): Int {
        val r = (pixel shr 16) and 0xFF
        val g = (pixel shr 8) and 0xFF
        val b = pixel and 0xFF
        return (r * 299 + g * 587 + b * 114) / 1000
    }

    private fun hmacSha256(key: ByteArray, data: ByteArray): ByteArray {
        val mac = Mac.getInstance("HmacSHA256")
        mac.init(SecretKeySpec(key, "HmacSHA256"))
        return mac.doFinal(data)
    }

    private fun hkdfExpand(prk: ByteArray, info: ByteArray, length: Int): ByteArray {
        val out = ByteArray(length)
        var t = ByteArray(0)
        var offset = 0
        var counter: Byte = 1
        while (offset < length) {
            val input = ByteArray(t.size + info.size + 1)
            System.arraycopy(t, 0, input, 0, t.size)
            System.arraycopy(info, 0, input, t.size, info.size)
            input[input.size - 1] = counter++
            t = hmacSha256(prk, input)
            val copyLen = minOf(t.size, length - offset)
            System.arraycopy(t, 0, out, offset, copyLen)
            offset += copyLen
        }
        return out
    }

    private fun ByteArray.toHex(): String = joinToString("") { "%02x".format(it) }
}
