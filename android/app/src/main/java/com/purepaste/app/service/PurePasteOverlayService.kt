package com.purepaste.app.service

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.Service
import android.content.Intent
import android.content.pm.ServiceInfo
import android.graphics.PixelFormat
import android.os.IBinder
import android.provider.Settings
import android.view.Gravity
import android.view.WindowManager
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.dynamicDarkColorScheme
import androidx.compose.material3.dynamicLightColorScheme
import androidx.compose.runtime.*
import androidx.compose.ui.platform.ComposeView
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleOwner
import androidx.lifecycle.LifecycleRegistry
import androidx.lifecycle.ViewModelStore
import androidx.lifecycle.ViewModelStoreOwner
import androidx.lifecycle.setViewTreeLifecycleOwner
import androidx.lifecycle.setViewTreeViewModelStoreOwner
import androidx.savedstate.SavedStateRegistry
import androidx.savedstate.SavedStateRegistryController
import androidx.savedstate.SavedStateRegistryOwner
import androidx.savedstate.setViewTreeSavedStateRegistryOwner
import com.purepaste.app.PurePasteApplication
import com.purepaste.app.platform.PurePastePreferences
import com.purepaste.app.ui.OverlayClipboardPanel
import com.purepaste.app.sync.ClipboardPasteMode
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import android.widget.Toast

class PurePasteOverlayService : Service(), LifecycleOwner, ViewModelStoreOwner, SavedStateRegistryOwner {
    companion object { const val ACTION_SHOW = "com.purepaste.app.action.SHOW_OVERLAY"; const val ACTION_HIDE = "com.purepaste.app.action.HIDE_OVERLAY" }
    private val lifecycleRegistry = LifecycleRegistry(this)
    private val savedController = SavedStateRegistryController.create(this)
    override val lifecycle: Lifecycle get() = lifecycleRegistry
    override val viewModelStore = ViewModelStore()
    override val savedStateRegistry: SavedStateRegistry get() = savedController.savedStateRegistry
    private lateinit var windowManager: WindowManager
    private var view: ComposeView? = null
    private var params: WindowManager.LayoutParams? = null
    private var expandedMutable: MutableState<Boolean>? = null
    private val serviceScope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)

    override fun onCreate() {
        super.onCreate()
        savedController.performAttach(); savedController.performRestore(null); lifecycleRegistry.currentState = Lifecycle.State.CREATED
        val channel = "purepaste_overlay"
        getSystemService(NotificationManager::class.java).createNotificationChannel(NotificationChannel(channel, "PurePaste 悬浮面板", NotificationManager.IMPORTANCE_LOW))
        val notification = Notification.Builder(this, channel).setSmallIcon(android.R.drawable.ic_menu_edit).setContentTitle("PurePaste 悬浮面板已启用").setContentText("侧边手势入口正在等待").build()
        startForeground(1002, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE)
        windowManager = getSystemService(WindowManager::class.java)
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        when (intent?.action) { ACTION_HIDE -> hide(); else -> show() }
        return START_NOT_STICKY
    }

    private fun show() {
        if (!Settings.canDrawOverlays(this) || view != null) return
        val preferences = PurePastePreferences(this)
        val heightPercent = preferences.int(PurePastePreferences.OVERLAY_HEIGHT, 76).coerceIn(40, 95)
        val triggerWidth = preferences.int(PurePastePreferences.TRIGGER_WIDTH, 18).coerceIn(8, 48)
        val triggerHeight = preferences.int(PurePastePreferences.TRIGGER_HEIGHT, 120).coerceIn(48, 300)
        val density = resources.displayMetrics.density
        val expanded = mutableStateOf(false).also { expandedMutable = it }
        val layout = WindowManager.LayoutParams(
            (triggerWidth * density).toInt(), (triggerHeight * density).toInt(), WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY,
            WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or WindowManager.LayoutParams.FLAG_NOT_TOUCH_MODAL or WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN,
            PixelFormat.TRANSLUCENT,
        ).apply { gravity = (if (preferences.string(PurePastePreferences.TRIGGER_EDGE, "right") == "left") Gravity.START else Gravity.END) or Gravity.CENTER_VERTICAL }
        params = layout
        val compose = ComposeView(this).also { value ->
            value.setViewTreeLifecycleOwner(this); value.setViewTreeViewModelStoreOwner(this); value.setViewTreeSavedStateRegistryOwner(this)
            value.setContent {
                val colors = if (isSystemInDarkTheme()) dynamicDarkColorScheme(this) else dynamicLightColorScheme(this)
                MaterialTheme(colorScheme = colors) {
                    OverlayClipboardPanel(
                        (application as PurePasteApplication).runtime, preferences, expanded.value,
                        { setExpanded(it, heightPercent) }, ::hide, ::pasteFromOverlay,
                    )
                }
            }
        }
        view = compose; windowManager.addView(compose, layout); lifecycleRegistry.currentState = Lifecycle.State.RESUMED
    }

    private fun setExpanded(value: Boolean, heightPercent: Int) {
        expandedMutable?.value = value
        val layout = params ?: return
        if (value) {
            layout.width = (resources.displayMetrics.widthPixels * .94f).toInt(); layout.height = (resources.displayMetrics.heightPixels * heightPercent / 100f).toInt()
            layout.flags = layout.flags and WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE.inv()
        } else {
            val preferences = PurePastePreferences(this); val density = resources.displayMetrics.density
            layout.width = (preferences.int(PurePastePreferences.TRIGGER_WIDTH, 18) * density).toInt(); layout.height = (preferences.int(PurePastePreferences.TRIGGER_HEIGHT, 120) * density).toInt()
            layout.flags = layout.flags or WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE
        }
        view?.let { windowManager.updateViewLayout(it, layout) }
    }

    private fun pasteFromOverlay(itemId: String, mode: ClipboardPasteMode) {
        serviceScope.launch {
            val runtime = (application as PurePasteApplication).runtime
            if (!runtime.copyItem(itemId, mode)) {
                Toast.makeText(this@PurePasteOverlayService, "当前内容尚未就绪", Toast.LENGTH_SHORT).show()
                return@launch
            }
            val heightPercent = PurePastePreferences(this@PurePasteOverlayService)
                .int(PurePastePreferences.OVERLAY_HEIGHT, 76).coerceIn(40, 95)
            setExpanded(false, heightPercent)
            delay(220)
            val pasted = PurePasteAccessibilityService.pasteIntoFocusedField()
            val message = if (pasted) when (mode) {
                ClipboardPasteMode.NORMAL -> "已粘贴"
                ClipboardPasteMode.PLAIN_TEXT -> "已按纯文本粘贴"
                ClipboardPasteMode.PATH -> "已粘贴路径"
            } else "已复制；启用无障碍快捷粘贴后可自动粘贴"
            Toast.makeText(this@PurePasteOverlayService, message, Toast.LENGTH_SHORT).show()
        }
    }

    private fun hide() { view?.let { runCatching { windowManager.removeView(it) } }; view = null; lifecycleRegistry.currentState = Lifecycle.State.CREATED; stopSelf() }
    override fun onDestroy() { serviceScope.cancel(); hide(); lifecycleRegistry.currentState = Lifecycle.State.DESTROYED; viewModelStore.clear(); super.onDestroy() }
    override fun onBind(intent: Intent?): IBinder? = null
}
