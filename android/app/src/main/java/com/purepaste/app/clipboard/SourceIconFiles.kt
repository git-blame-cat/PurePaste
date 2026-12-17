package com.purepaste.app.clipboard

import android.graphics.Bitmap
import com.purepaste.app.crypto.ProtocolTime
import com.purepaste.app.storage.PurePasteDatabase
import com.purepaste.app.storage.inImmediateTransaction
import java.io.File
import java.util.concurrent.CopyOnWriteArraySet
import kotlinx.coroutines.channels.awaitClose
import kotlinx.coroutines.flow.callbackFlow
import kotlinx.coroutines.flow.first

internal object SourceIconFiles {
    const val MAX_PIXELS = 256
    private val listeners = CopyOnWriteArraySet<(String) -> Unit>()

    fun gradient(bitmap: Bitmap): Pair<String, String> {
        val size = IconPalette.SAMPLE_SIZE
        val sample = Bitmap.createScaledBitmap(bitmap, size, size, true)
        val pixels = IntArray(size * size)
        sample.getPixels(pixels, 0, size, 0, 0, size, size)
        if (sample !== bitmap) sample.recycle()
        return IconPalette.gradient(pixels)
    }

    // 先在后台采样，再按哈希批量更新，避免采样期间旧图标覆盖新图标。
    suspend fun refreshAccents(db: PurePasteDatabase, filesRoot: File, hashes: List<String>) {
        val updates = mutableMapOf<String, Pair<String, String>>()
        for (hash in hashes) {
            val file = File(filesRoot, "app-icons/$hash.png")
            if (!file.isFile) continue
            val bitmap = decodeDownsampled(file, MAX_PIXELS) ?: continue
            updates[hash] = gradient(bitmap)
            bitmap.recycle()
        }
        if (updates.isEmpty()) return
        val now = ProtocolTime.now()
        db.inImmediateTransaction {
            for ((hash, colors) in updates) {
                db.clipboardDao().updateAppAccent(hash, colors.first, colors.second, now)
            }
        }
    }

    fun published(file: File) {
        listeners.forEach { it(file.absolutePath) }
    }

    /** 只为缺失图标订阅，注册后复查以覆盖并发落盘。离开组合时自动取消。 */
    suspend fun awaitFile(file: File) {
        if (file.isFile) return
        val path = file.absolutePath
        callbackFlow<Unit> {
            val listener: (String) -> Unit = { if (it == path) trySend(Unit) }
            listeners.add(listener)
            if (file.isFile) trySend(Unit)
            awaitClose { listeners.remove(listener) }
        }.first()
    }
}
