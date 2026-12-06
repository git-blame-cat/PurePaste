package com.purepaste.app.clipboard

import android.graphics.Bitmap
import com.purepaste.app.crypto.ProtocolCrypto
import java.nio.ByteBuffer
import java.util.ArrayDeque
import java.util.concurrent.atomic.AtomicLong

enum class LoopOrigin { SYNC, WRITEBACK }

data class ImageFingerprint(val hash: ByteArray, val gray: ByteArray) {
    init { require(hash.size == 32 && gray.size == 17 * 16) }
    fun hex(): String = ProtocolCrypto.hex(hash)
}

class ClipboardLoopGuard {
    private data class Candidate(
        val id: Long,
        val expiresAtMs: Long,
        val origin: LoopOrigin,
        val textHash: ByteArray?,
        val normalizedTextHash: ByteArray?,
        val image: ImageFingerprint?,
        val filesHash: String?,
        val filesSignature: String?,
    )
    private val candidates = ArrayDeque<Candidate>()
    private val generation = AtomicLong()

    @Synchronized fun registerText(text: String, origin: LoopOrigin, nowMs: Long = System.currentTimeMillis()): Long {
        purge(nowMs)
        val value = generation.incrementAndGet()
        val exact = ProtocolCrypto.sha256(text.toByteArray())
        val normalized = ProtocolCrypto.sha256(normalizeNewlines(text).toByteArray())
        candidates.addLast(Candidate(value, nowMs + 5_000, origin, exact, normalized, null, null, null))
        return value
    }

    @Synchronized fun registerImage(bitmap: Bitmap, origin: LoopOrigin, nowMs: Long = System.currentTimeMillis()): Long {
        purge(nowMs)
        val value = generation.incrementAndGet()
        candidates.addLast(Candidate(value, nowMs + 5_000, origin, null, null, fingerprint(bitmap), null, null))
        return value
    }

    @Synchronized fun registerFiles(contentHash: String, fileNamesSignature: String, origin: LoopOrigin, nowMs: Long = System.currentTimeMillis()): Long {
        purge(nowMs)
        val value = generation.incrementAndGet()
        candidates.addLast(Candidate(value, nowMs + 5_000, origin, null, null, null, contentHash.lowercase(), fileNamesSignature))
        return value
    }

    @Synchronized fun shouldSuppressText(text: String, nowMs: Long = System.currentTimeMillis()): Boolean {
        purge(nowMs)
        val digest = ProtocolCrypto.sha256(text.toByteArray())
        val normDigest = ProtocolCrypto.sha256(normalizeNewlines(text).toByteArray())
        return candidates.any { candidate ->
            candidate.expiresAtMs >= nowMs && (
                (candidate.textHash != null && ProtocolCrypto.constantTimeEquals(candidate.textHash, digest)) ||
                    (candidate.normalizedTextHash != null && ProtocolCrypto.constantTimeEquals(candidate.normalizedTextHash, normDigest))
                )
        }
    }

    @Synchronized fun shouldSuppressImage(bitmap: Bitmap, capturedAtMs: Long = System.currentTimeMillis()): Boolean {
        purge(System.currentTimeMillis())
        val actual = fingerprint(bitmap)
        return candidates.any { candidate ->
            val expected = candidate.image ?: return@any false
            candidate.expiresAtMs >= capturedAtMs &&
                hamming(expected.hash, actual.hash) <= 8 &&
                normalizedMae(expected.gray, actual.gray) <= 0.02
        }
    }

    @Synchronized fun shouldSuppressFiles(contentHash: String, fileNamesSignature: String, capturedAtMs: Long = System.currentTimeMillis()): Boolean {
        purge(System.currentTimeMillis())
        val lowerHash = contentHash.lowercase()
        return candidates.any { candidate ->
            candidate.expiresAtMs >= capturedAtMs &&
                (candidate.filesHash != null && candidate.filesHash == lowerHash ||
                    (!candidate.filesSignature.isNullOrBlank() && candidate.filesSignature == fileNamesSignature))
        }
    }

    @Synchronized fun revoke(generationId: Long) {
        candidates.removeIf { it.id == generationId }
    }

    @Synchronized fun revokeLatest() { if (candidates.isNotEmpty()) candidates.removeLast() }

    fun fingerprint(bitmap: Bitmap): ImageFingerprint {
        val scaled = Bitmap.createScaledBitmap(bitmap, 17, 16, true)
        val gray = ByteArray(17 * 16)
        for (row in 0 until 16) for (column in 0 until 17) {
            val pixel = scaled.getPixel(column, row)
            // 统一将透明通道预合成至白底（255），与 macOS / Windows DIB 灰度保持一致
            val a = pixel ushr 24 and 255
            val r = ((pixel ushr 16 and 255) * a + 255 * (255 - a)) / 255
            val g = ((pixel ushr 8 and 255) * a + 255 * (255 - a)) / 255
            val b = ((pixel and 255) * a + 255 * (255 - a)) / 255
            gray[row * 17 + column] = ((r * 299 + g * 587 + b * 114) / 1000).toByte()
        }
        if (scaled !== bitmap) scaled.recycle()
        val hash = ByteArray(32)
        for (row in 0 until 16) {
            var rowBits = 0
            for (column in 0 until 16) {
                if ((gray[row * 17 + column].toInt() and 255) > (gray[row * 17 + column + 1].toInt() and 255)) {
                    rowBits = rowBits or (1 shl (15 - column))
                }
            }
            hash[row * 2] = (rowBits ushr 8).toByte()
            hash[row * 2 + 1] = rowBits.toByte()
        }
        return ImageFingerprint(hash, gray)
    }

    private fun normalizeNewlines(text: String): String = text.replace("\r\n", "\n").replace("\r", "\n")
    private fun hamming(a: ByteArray, b: ByteArray): Int = a.indices.sumOf { ((a[it].toInt() xor b[it].toInt()) and 255).countOneBits() }
    private fun normalizedMae(a: ByteArray, b: ByteArray): Double = a.indices.sumOf { kotlin.math.abs((a[it].toInt() and 255) - (b[it].toInt() and 255)).toDouble() } / (a.size * 255.0)
    // 保留 10 秒流式读取宽限后再物理移除，实际命中严格受 expiresAtMs(5s) 与 capturedAtMs 约束
    private fun purge(nowMs: Long) { while (candidates.firstOrNull()?.let { it.expiresAtMs + 10_000L < nowMs } == true) candidates.removeFirst() }
}
