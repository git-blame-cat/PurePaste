package com.purepaste.app

import android.app.Application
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
}
