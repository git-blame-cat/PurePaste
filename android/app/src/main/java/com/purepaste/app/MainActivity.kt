package com.purepaste.app

import android.content.Intent
import android.net.Uri
import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.dynamicDarkColorScheme
import androidx.compose.material3.dynamicLightColorScheme
import androidx.compose.runtime.remember
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import android.widget.Toast
import androidx.core.content.ContextCompat
import androidx.lifecycle.lifecycleScope
import com.purepaste.app.platform.PurePastePreferences
import com.purepaste.app.service.PurePasteKeepAliveService
import com.purepaste.app.service.PurePasteOverlayService
import com.purepaste.app.ui.PurePasteApp
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

class MainActivity : ComponentActivity() {
    private val runtime get() = (application as PurePasteApplication).runtime
    private lateinit var preferences: PurePastePreferences
    private val openDocuments = registerForActivityResult(ActivityResultContracts.OpenMultipleDocuments()) { uris -> importSaf(uris) }
    private val openTree = registerForActivityResult(ActivityResultContracts.OpenDocumentTree()) { uri -> uri?.let { importSaf(listOf(it), persist = true) } }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        enableEdgeToEdge()
        preferences = PurePastePreferences(this)
        (application as PurePasteApplication).ensureRuntimeStarted()
        startKeepAliveIfAllowed()
        if (preferences.boolean(PurePastePreferences.OVERLAY_GESTURE, true) && android.provider.Settings.canDrawOverlays(this)) showOverlay()
        (application as PurePasteApplication).importShareIntent(intent)
        setContent {
            val application = application as PurePasteApplication
            val importFeedback = application.importFeedback.collectAsState().value
            LaunchedEffect(importFeedback) {
                importFeedback?.let {
                    Toast.makeText(this@MainActivity, it, Toast.LENGTH_LONG).show()
                    application.clearImportFeedback()
                }
            }
            val scheme = if (isSystemInDarkTheme()) dynamicDarkColorScheme(this) else dynamicLightColorScheme(this)
            MaterialTheme(colorScheme = scheme) {
                PurePasteApp(
                    runtime = runtime,
                    preferences = remember { preferences },
                    onOpenFiles = { openDocuments.launch(arrayOf("*/*")) },
                    onOpenFolder = { openTree.launch(null) },
                    onShowOverlay = ::showOverlay,
                    onOverlayGestureChanged = { enabled -> if (enabled) showOverlay() else stopService(Intent(this, PurePasteOverlayService::class.java)) },
                    onKeepAliveChanged = { enabled ->
                        if (enabled) startKeepAliveIfAllowed()
                        else stopService(Intent(this, PurePasteKeepAliveService::class.java))
                    },
                )
            }
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        (application as PurePasteApplication).importShareIntent(intent)
    }

    override fun onResume() {
        super.onResume()
        val app = application as PurePasteApplication
        app.resumeAfterPlatformTimeout()
        app.ensureRuntimeStarted()
        startKeepAliveIfAllowed()
        if (::preferences.isInitialized && preferences.boolean(PurePastePreferences.OVERLAY_GESTURE, true) && android.provider.Settings.canDrawOverlays(this)) showOverlay()
    }

    private fun importSaf(uris: List<Uri>, persist: Boolean = false) {
        if (uris.isEmpty()) return
        lifecycleScope.launch {
            try {
                (application as PurePasteApplication).ensureRuntimeStarted().join()
                withContext(Dispatchers.IO) {
                    if (persist) uris.forEach { uri ->
                        runCatching { contentResolver.takePersistableUriPermission(uri, Intent.FLAG_GRANT_READ_URI_PERMISSION) }
                    }
                    runtime.clipboard.importSharedUris(uris)
                }
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: Throwable) {
                (application as PurePasteApplication).reportImportFailure(error)
            }
        }
    }

    private fun showOverlay() {
        if (!android.provider.Settings.canDrawOverlays(this)) {
            startActivity(Intent(android.provider.Settings.ACTION_MANAGE_OVERLAY_PERMISSION, Uri.parse("package:$packageName")))
            return
        }
        ContextCompat.startForegroundService(this, Intent(this, PurePasteOverlayService::class.java).setAction(PurePasteOverlayService.ACTION_SHOW))
    }

    private fun startKeepAliveIfAllowed() {
        if (!::preferences.isInitialized || !preferences.boolean(PurePastePreferences.BACKGROUND_KEEP_ALIVE, true)) return
        runCatching { ContextCompat.startForegroundService(this, Intent(this, PurePasteKeepAliveService::class.java)) }
            .onFailure { (application as PurePasteApplication).reportFeedback("后台同步暂时无法启动") }
    }
}
