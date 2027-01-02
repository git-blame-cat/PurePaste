package com.purepaste.app

import android.app.Application
import android.content.Intent
import android.net.Uri
import android.util.Log
import com.purepaste.app.sync.PurePasteRuntime
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineExceptionHandler
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch

class PurePasteApplication : Application() {
    private val exceptionHandler = CoroutineExceptionHandler { _, error ->
        Log.e("PurePasteApp", "uncaught background coroutine error: ${error.message}", error)
    }
    val applicationScope = CoroutineScope(SupervisorJob() + Dispatchers.Default + exceptionHandler)
    val runtime: PurePasteRuntime by lazy(LazyThreadSafetyMode.SYNCHRONIZED) {
        PurePasteRuntime(applicationContext, applicationScope)
    }

    @Volatile private var startJob: Job? = null
    private val importFeedbackMutable = MutableStateFlow<String?>(null)
    val importFeedback = importFeedbackMutable.asStateFlow()

    fun ensureRuntimeStarted(): Job = synchronized(this) {
        startJob?.takeIf { it.isActive } ?: applicationScope.launch { runtime.start() }.also { startJob = it }
    }

    fun stopRuntime() {
        synchronized(this) {
            startJob?.cancel()
            startJob = null
        }
        runtime.stop()
    }

    fun markPausedByPlatformTimeout() {
        getSharedPreferences("purepaste_runtime", MODE_PRIVATE)
            .edit()
            .putLong("data_sync_timeout_at", System.currentTimeMillis())
            .apply()
    }

    fun isRecentlyTimedOut(): Boolean {
        val at = getSharedPreferences("purepaste_runtime", MODE_PRIVATE).getLong("data_sync_timeout_at", 0L)
        return at > 0L && (System.currentTimeMillis() - at) < 60_000L
    }

    fun resumeAfterPlatformTimeout() {
        val state = getSharedPreferences("purepaste_runtime", MODE_PRIVATE)
        if (state.getLong("data_sync_timeout_at", 0L) > 0L) {
            state.edit().remove("data_sync_timeout_at").apply()
            ensureRuntimeStarted()
        }
    }

    fun importShareIntent(intent: Intent?): Job? {
        if (intent?.action != Intent.ACTION_SEND && intent?.action != Intent.ACTION_SEND_MULTIPLE) return null
        val payload = runCatching {
            intent.getStringExtra(Intent.EXTRA_TEXT)?.takeIf(String::isNotBlank) to buildList {
                intent.clipData?.let { clip -> repeat(clip.itemCount) { i -> clip.getItemAt(i).uri?.let(::add) } }
                when (intent.action) {
                    Intent.ACTION_SEND -> intent.getParcelableExtra(Intent.EXTRA_STREAM, Uri::class.java)?.let(::add)
                    Intent.ACTION_SEND_MULTIPLE -> intent.getParcelableArrayListExtra(Intent.EXTRA_STREAM, Uri::class.java)?.let(::addAll)
                }
            }.distinct()
        }.getOrElse {
            reportImportFailure(it)
            return null
        }
        val (text, uris) = payload
        val sourcePkg = intent.getStringExtra("source_package")
            ?: intent.getParcelableExtra(Intent.EXTRA_REFERRER, Uri::class.java)?.host?.takeIf { it.contains('.') }
        return applicationScope.launch {
            try {
                ensureRuntimeStarted().join()
                text?.let { runtime.clipboard.importSharedText(it, sourcePkg) }
                if (uris.isNotEmpty()) runtime.clipboard.importSharedUris(uris, sourcePkg)
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: Throwable) {
                reportImportFailure(error)
            }
        }
    }

    fun reportImportFailure(error: Throwable) {
        Log.e("PurePasteApp", "share import failed: ${error.javaClass.simpleName}: ${error.message}", error)
        importFeedbackMutable.value = when (error.message) {
            "share_quota_exceeded" -> "导入失败：存储配额不足"
            "share_disk_space_low" -> "导入失败：手机可用存储空间不足"
            "share_uri_unreadable", "share_directory_unreadable" -> "导入失败：文件权限已失效或不可读取"
            "share_entry_limit" -> "导入失败：文件数量超过上限"
            else -> "导入失败：${error.message?.takeIf(String::isNotBlank)?.take(120) ?: "无法读取分享内容（${error.javaClass.simpleName}）"}"
        }
    }

    fun reportFeedback(message: String) { importFeedbackMutable.value = message }
    fun clearImportFeedback() { importFeedbackMutable.value = null }
}
