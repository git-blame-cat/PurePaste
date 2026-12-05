package com.purepaste.app

import android.app.Application
import android.content.Intent
import android.net.Uri
import com.purepaste.app.sync.PurePasteRuntime
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.launch

class PurePasteApplication : Application() {
    private val applicationJob = SupervisorJob()
    val applicationScope = CoroutineScope(applicationJob + Dispatchers.Default)
    val runtime: PurePasteRuntime by lazy(LazyThreadSafetyMode.SYNCHRONIZED) {
        PurePasteRuntime(applicationContext, applicationScope)
    }
    @Volatile private var startJob: Job? = null

    fun ensureRuntimeStarted(): Job = synchronized(this) {
        startJob?.takeIf { it.isActive } ?: applicationScope.launch { runtime.start() }.also { startJob = it }
    }

    fun stopRuntime() {
        synchronized(this) { startJob?.cancel(); startJob = null }
        runtime.stop()
    }

    /** 分享授权在 Activity 生命周期之外立即转为应用私有快照，底层配额租约负责进程异常后的占用保护。 */
    fun importShareIntent(intent: Intent?): Job? {
        if (intent?.action != Intent.ACTION_SEND && intent?.action != Intent.ACTION_SEND_MULTIPLE) return null
        val text = intent.getStringExtra(Intent.EXTRA_TEXT)?.takeIf(String::isNotBlank)
        val uris = buildList {
            intent.clipData?.let { clip -> repeat(clip.itemCount) { index -> clip.getItemAt(index).uri?.let(::add) } }
            intent.getParcelableExtra(Intent.EXTRA_STREAM, Uri::class.java)?.let(::add)
            intent.getParcelableArrayListExtra(Intent.EXTRA_STREAM, Uri::class.java)?.let(::addAll)
        }.distinct()
        return applicationScope.launch {
            ensureRuntimeStarted().join()
            text?.let { runtime.clipboard.importSharedText(it) }
            if (uris.isNotEmpty()) runtime.clipboard.importSharedUris(uris)
        }
    }
}
