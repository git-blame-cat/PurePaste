package com.purepaste.app.clipboard

import java.io.File
import java.util.concurrent.CopyOnWriteArraySet
import kotlinx.coroutines.channels.awaitClose
import kotlinx.coroutines.flow.callbackFlow
import kotlinx.coroutines.flow.first

internal object SourceIconFiles {
    const val MAX_PIXELS = 256
    private val listeners = CopyOnWriteArraySet<(String) -> Unit>()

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
