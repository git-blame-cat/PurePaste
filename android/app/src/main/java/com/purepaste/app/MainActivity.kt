package com.purepaste.app

import android.content.Intent
import android.net.Uri
import android.os.Bundle
import android.widget.Toast
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.darkColorScheme
import androidx.compose.material3.lightColorScheme
import androidx.compose.ui.graphics.Color
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.core.content.ContextCompat
import androidx.lifecycle.lifecycleScope
import com.purepaste.app.platform.AndroidModeManager
import com.purepaste.app.platform.PurePastePreferences
import com.purepaste.app.platform.SafFileHelper
import com.purepaste.app.service.PurePasteOverlayService
import com.purepaste.app.ui.PurePasteApp
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.io.File

class MainActivity : ComponentActivity() {
    private val app get() = application as PurePasteApplication
    private lateinit var preferences: PurePastePreferences

    private var pendingExportSource: File? = null
    private var pendingExportZip: File? = null
    private var pendingRemoteDownloadSyncKey: String? = null
    private val pendingRouteState = mutableStateOf<String?>(null)

    companion object {
        const val EXTRA_OPEN_ROUTE = "com.purepaste.app.extra.OPEN_ROUTE"
        const val ROUTE_SYNC = "sync"
        const val ROUTE_CLOUD = "cloud"
    }

    private val openDocuments = registerForActivityResult(ActivityResultContracts.OpenMultipleDocuments()) { uris ->
        importSaf(uris)
    }
    private val openImportTree = registerForActivityResult(ActivityResultContracts.OpenDocumentTree()) { uri ->
        uri?.let { importSaf(listOf(it), persist = true) }
    }
    private val createSaveDocument = registerForActivityResult(ActivityResultContracts.CreateDocument("*/*")) { targetUri ->
        val remoteSyncKey = pendingRemoteDownloadSyncKey.also { pendingRemoteDownloadSyncKey = null }
        val source = pendingExportSource.also { pendingExportSource = null }
        if (targetUri == null) return@registerForActivityResult
        if (remoteSyncKey != null) {
            Toast.makeText(this@MainActivity, "开始下载到所选位置…", Toast.LENGTH_SHORT).show()
            lifecycleScope.launch {
                val (_, msg) = app.runtime.downloadRemoteFileToSaf(remoteSyncKey, targetUri, isTree = false)
                Toast.makeText(this@MainActivity, msg, Toast.LENGTH_LONG).show()
            }
            return@registerForActivityResult
        }
        if (source == null) return@registerForActivityResult
        lifecycleScope.launch {
            val (_, msg) = SafFileHelper.exportFileToUri(this@MainActivity, source, targetUri)
            Toast.makeText(this@MainActivity, msg, Toast.LENGTH_SHORT).show()
        }
    }
    private val openExportTree = registerForActivityResult(ActivityResultContracts.OpenDocumentTree()) { treeUri ->
        val remoteSyncKey = pendingRemoteDownloadSyncKey.also { pendingRemoteDownloadSyncKey = null }
        val zipFile = pendingExportZip.also { pendingExportZip = null }
        if (treeUri == null) return@registerForActivityResult
        if (remoteSyncKey != null) {
            Toast.makeText(this@MainActivity, "开始下载并导出到所选文件夹…", Toast.LENGTH_SHORT).show()
            lifecycleScope.launch {
                val (_, msg) = app.runtime.downloadRemoteFileToSaf(remoteSyncKey, treeUri, isTree = true)
                Toast.makeText(this@MainActivity, msg, Toast.LENGTH_LONG).show()
            }
            return@registerForActivityResult
        }
        if (zipFile == null) return@registerForActivityResult
        lifecycleScope.launch {
            val (_, msg) = SafFileHelper.exportZipToTree(this@MainActivity, zipFile, treeUri)
            Toast.makeText(this@MainActivity, msg, Toast.LENGTH_SHORT).show()
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        enableEdgeToEdge()
        preferences = PurePastePreferences.get(this)
        AndroidModeManager.refreshStatus(this)
        app.ensureRuntimeStarted()
        AndroidModeManager.reconcileBackgroundServices(this)
        app.importShareIntent(intent)
        consumeRouteIntent(intent)

        setContent {
            val feedback = app.importFeedback.collectAsState().value
            LaunchedEffect(feedback) {
                feedback?.let {
                    Toast.makeText(this@MainActivity, it, Toast.LENGTH_LONG).show()
                    app.clearImportFeedback()
                }
            }
            val scheme = if (isSystemInDarkTheme()) {
                darkColorScheme(
                    primary = Color(0xFF0A84FF),
                    onPrimary = Color.White,
                    primaryContainer = Color(0xFF0A84FF).copy(alpha = 0.22f),
                    onPrimaryContainer = Color(0xFF7CC0FF),
                    secondary = Color(0xFF0A84FF),
                    secondaryContainer = Color(0xFF1F2B3D),
                    onSecondaryContainer = Color(0xFF8CC5FF),
                    background = Color(0xFF121212),
                    surface = Color(0xFF262626),
                    surfaceContainerLow = Color(0xFF1C1C1E),
                    surfaceContainer = Color(0xFF262626),
                    surfaceContainerHigh = Color(0xFF2C2C2E),
                    surfaceVariant = Color(0xFF2C2C2E),
                    onSurface = Color(0xFFF3F5F8),
                    onSurfaceVariant = Color(0xFF9AA3B2),
                    outline = Color(0xFF3A3A3C),
                    outlineVariant = Color(0xFF2C2C2E),
                )
            } else {
                lightColorScheme(
                    primary = Color(0xFF007AFF),
                    onPrimary = Color.White,
                    primaryContainer = Color(0xFFE6F2FF),
                    onPrimaryContainer = Color(0xFF005EC4),
                    secondary = Color(0xFF007AFF),
                    secondaryContainer = Color(0xFFE6F2FF),
                    onSecondaryContainer = Color(0xFF0062CC),
                    background = Color(0xFFF2F2F7),
                    surface = Color.White,
                    surfaceContainerLow = Color(0xFFF2F2F7),
                    surfaceContainer = Color.White,
                    surfaceContainerHigh = Color(0xFFE5E5EA),
                    surfaceVariant = Color(0xFFE5E5EA),
                    onSurface = Color(0xFF111827),
                    onSurfaceVariant = Color(0xFF6B7280),
                    outline = Color(0xFFD1D5DB),
                    outlineVariant = Color(0xFFE5E7EB),
                )
            }
            MaterialTheme(colorScheme = scheme) {
                PurePasteApp(
                    runtime = remember { app.runtime },
                    preferences = remember { preferences },
                    pendingRoute = pendingRouteState.value,
                    onConsumePendingRoute = { pendingRouteState.value = null },
                    onOpenFiles = { openDocuments.launch(arrayOf("*/*")) },
                    onOpenFolder = { openImportTree.launch(null) },
                    onSaveFile = { source, suggestedName ->
                        pendingExportSource = source
                        createSaveDocument.launch(suggestedName)
                    },
                    onExportZip = { zipFile ->
                        pendingExportZip = zipFile
                        openExportTree.launch(null)
                    },
                    onDownloadRemoteToSaf = { syncKey, suggestedName, isZip ->
                        pendingRemoteDownloadSyncKey = syncKey
                        if (isZip) openExportTree.launch(null) else createSaveDocument.launch(suggestedName)
                    },
                    onShowOverlayNow = ::showOverlayNow,
                    onKeepAliveChanged = {
                        AndroidModeManager.reconcileBackgroundServices(this)
                    },
                )
            }
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        app.importShareIntent(intent)
        consumeRouteIntent(intent)
    }

    private fun consumeRouteIntent(intent: Intent?) {
        val route = intent?.getStringExtra(EXTRA_OPEN_ROUTE)?.takeIf(String::isNotBlank) ?: return
        pendingRouteState.value = route
        intent.removeExtra(EXTRA_OPEN_ROUTE)
    }

    override fun onResume() {
        super.onResume()
        // 返回前台时立即重新认证全部系统权限、续期 mDNS 组播租约并同步悬浮/保活服务状态
        AndroidModeManager.refreshStatus(this)
        app.resumeAfterPlatformTimeout()
        app.ensureRuntimeStarted()
        app.runtime.onAppForegrounded()
        AndroidModeManager.reconcileBackgroundServices(this)
        lifecycleScope.launch(Dispatchers.IO) {
            runCatching { app.runtime.clipboard.requestSnapshotOnResume() }
        }
    }

    @Deprecated("Refresh permission snapshot after runtime permission dialog")
    override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<String>, grantResults: IntArray) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        AndroidModeManager.refreshStatus(this)
    }

    private fun importSaf(uris: List<Uri>, persist: Boolean = false) {
        if (uris.isEmpty()) return
        lifecycleScope.launch {
            try {
                app.ensureRuntimeStarted().join()
                withContext(Dispatchers.IO) {
                    if (persist) {
                        uris.forEach { uri ->
                            runCatching { contentResolver.takePersistableUriPermission(uri, Intent.FLAG_GRANT_READ_URI_PERMISSION) }
                        }
                    }
                    app.runtime.clipboard.importSharedUris(uris)
                }
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: Throwable) {
                app.reportImportFailure(error)
            }
        }
    }

    private fun showOverlayNow() {
        if (!android.provider.Settings.canDrawOverlays(this)) {
            AndroidModeManager.requestOverlayPermission(this)
            Toast.makeText(this, "请先授予悬浮窗权限", Toast.LENGTH_SHORT).show()
            return
        }
        val intent = Intent(this, PurePasteOverlayService::class.java)
            .setAction(PurePasteOverlayService.ACTION_SHOW)
            .putExtra(PurePasteOverlayService.EXTRA_FOREGROUND_REQUESTED, preferences.boolean(PurePastePreferences.BACKGROUND_KEEP_ALIVE, true))
        runCatching {
            if (preferences.boolean(PurePastePreferences.BACKGROUND_KEEP_ALIVE, true)) {
                ContextCompat.startForegroundService(this, intent)
            } else {
                startService(intent)
            }
        }.onFailure { Toast.makeText(this, "无法启动悬浮窗：${it.message}", Toast.LENGTH_SHORT).show() }
    }
}
