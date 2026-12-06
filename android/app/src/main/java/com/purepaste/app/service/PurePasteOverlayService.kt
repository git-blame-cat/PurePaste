package com.purepaste.app.service

import android.app.KeyguardManager
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.Service
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.ServiceInfo
import android.content.res.Configuration
import android.graphics.Color
import android.graphics.PixelFormat
import android.graphics.drawable.ColorDrawable
import android.graphics.drawable.GradientDrawable
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.PowerManager
import android.os.SystemClock
import android.provider.Settings
import android.util.Log
import android.view.Gravity
import android.view.MotionEvent
import android.view.View
import android.view.WindowManager
import android.view.inputmethod.InputMethodManager
import android.widget.TextView
import android.widget.Toast
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.darkColorScheme
import androidx.compose.material3.lightColorScheme
import androidx.compose.runtime.mutableStateOf
import androidx.compose.ui.graphics.Color as ComposeColor
import androidx.compose.ui.platform.ComposeView
import androidx.core.content.ContextCompat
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
import com.purepaste.app.R
import com.purepaste.app.platform.AndroidModeManager
import com.purepaste.app.platform.AndroidRunMode
import com.purepaste.app.platform.PurePastePreferences
import com.purepaste.app.root.RootInputMonitor
import com.purepaste.app.sync.ClipboardPasteMode
import com.purepaste.app.ui.OverlayClipboardPanel
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

/**
 * 原生悬浮面板与全局手势服务：
 * - 完整模式（Root）：启动 RootInputMonitor SPY 底角上滑唤起 + 左右底角防穿透感应区 + Root 自动粘贴；
 * - 基础模式（免 Root）：支持侧边轻触唤起入口 + 无障碍快捷粘贴/复制。
 */
class PurePasteOverlayService : Service(), LifecycleOwner, ViewModelStoreOwner, SavedStateRegistryOwner {
    companion object {
        const val ACTION_SHOW = "com.purepaste.app.action.SHOW_OVERLAY"
        const val ACTION_HIDE = "com.purepaste.app.action.HIDE_OVERLAY"
        const val EXTRA_FOREGROUND_REQUESTED = "com.purepaste.app.EXTRA_FOREGROUND_REQUESTED"
        private const val TAG = "PurePasteOverlayService"
        private const val LEGACY_CHANNEL_ID = "purepaste_overlay"
        private const val CHANNEL_ID = "purepaste_overlay_silent"
        private const val NOTIFICATION_ID = 1002
        private const val SUMMON_DEBOUNCE_MS = 240L

        @Volatile private var instance: PurePasteOverlayService? = null
        @Volatile private var gestureMonitorReady: Boolean = false
        @Volatile private var pendingPreviewUntil: Long = 0L

        fun isRunning(): Boolean = instance != null
        fun isGestureMonitorReady(): Boolean = gestureMonitorReady

        fun notifyConfigChanged(context: Context, restartMonitor: Boolean = true) {
            instance?.mainHandler?.post {
                instance?.applyConfigUpdate(restartMonitor = restartMonitor)
            }
        }

        /** 拖动触发区滑块或进入手势设置页时，实时点亮底角/侧边触发区可视化范围。 */
        fun previewTriggerZones(context: Context, durationMs: Long = 2_400L) {
            pendingPreviewUntil = SystemClock.uptimeMillis() + durationMs
            val svc = instance
            if (svc != null) {
                svc.mainHandler.post { svc.triggerZonePreview(durationMs) }
            } else {
                AndroidModeManager.ensureOverlayService(context)
            }
        }

        fun clearTriggerZonePreview() {
            pendingPreviewUntil = 0L
            instance?.mainHandler?.post {
                instance?.clearZonePreviewInternal()
            }
        }
    }

    private val lifecycleRegistry = LifecycleRegistry(this)
    private val savedController = SavedStateRegistryController.create(this)
    override val lifecycle: Lifecycle get() = lifecycleRegistry
    override val viewModelStore = ViewModelStore()
    override val savedStateRegistry: SavedStateRegistry get() = savedController.savedStateRegistry

    private val mainHandler = Handler(Looper.getMainLooper())
    private val serviceScope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    private lateinit var windowManager: WindowManager
    private lateinit var prefs: PurePastePreferences

    private var leftIndicator: TextView? = null
    private var leftIndicatorParams: WindowManager.LayoutParams? = null
    private var rightIndicator: TextView? = null
    private var rightIndicatorParams: WindowManager.LayoutParams? = null
    private var fallbackHandle: View? = null
    private var outsideScrimView: View? = null
    private var panelView: ComposeView? = null
    private var panelParams: WindowManager.LayoutParams? = null
    private var rootInputMonitor: RootInputMonitor? = null
    private var activeSignature: String? = null
    private var monitorRestartAttempt = 0
    private var searchImeFocused = false
    private val backPressEpoch = mutableStateOf(0)
    private var foregroundActive = false
    private var lastSummonAt = 0L
    private var panelSessionSeq = 0L
    private var activePanelSessionId: Long? = null
    private val panelVisibleState = mutableStateOf(false)
    private var previewVisualUntil = 0L

    private val endPreviewRunnable = Runnable {
        previewVisualUntil = 0L
        refreshIndicatorsOnly()
    }

    private val debouncedMonitorRestart = Runnable {
        if (Settings.canDrawOverlays(this) &&
            prefs.boolean(PurePastePreferences.OVERLAY_GESTURE, false) &&
            isInteractiveAndUnlocked() &&
            AndroidModeManager.currentMode(this) == AndroidRunMode.FULL
        ) {
            startRootMonitor()
        }
    }

    private val screenReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context?, intent: Intent?) {
            when (intent?.action) {
                Intent.ACTION_SCREEN_OFF -> suspendSensors()
                Intent.ACTION_SCREEN_ON, Intent.ACTION_USER_PRESENT, Intent.ACTION_USER_UNLOCKED -> reconcileState(false)
            }
        }
    }

    override fun onCreate() {
        super.onCreate()
        instance = this
        prefs = PurePastePreferences.get(this)
        windowManager = getSystemService(WindowManager::class.java)
        savedController.performAttach()
        savedController.performRestore(null)
        lifecycleRegistry.currentState = Lifecycle.State.CREATED
        val filter = IntentFilter().apply {
            addAction(Intent.ACTION_SCREEN_OFF)
            addAction(Intent.ACTION_SCREEN_ON)
            addAction(Intent.ACTION_USER_PRESENT)
            addAction(Intent.ACTION_USER_UNLOCKED)
        }
        ContextCompat.registerReceiver(this, screenReceiver, filter, ContextCompat.RECEIVER_NOT_EXPORTED)
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.getBooleanExtra(EXTRA_FOREGROUND_REQUESTED, false) == true) {
            ensureForegroundNotification()
        }
        applyForegroundMode()
        when (intent?.action) {
            ACTION_HIDE -> hidePanel()
            ACTION_SHOW -> {
                reconcileState(false)
                showPanel()
            }
            else -> {
                reconcileState(false)
                val remaining = pendingPreviewUntil - SystemClock.uptimeMillis()
                if (remaining > 0L) triggerZonePreview(remaining)
            }
        }
        return START_STICKY
    }

    override fun onConfigurationChanged(newConfig: Configuration) {
        super.onConfigurationChanged(newConfig)
        hidePanel()
        reconcileState(forceMonitorRestart = true)
    }

    private fun applyForegroundMode() {
        if (prefs.boolean(PurePastePreferences.BACKGROUND_KEEP_ALIVE, true)) {
            if (!foregroundActive) ensureForegroundNotification()
        } else if (foregroundActive) {
            runCatching { stopForeground(STOP_FOREGROUND_REMOVE) }
            foregroundActive = false
        }
    }

    private fun ensureForegroundNotification() {
        val nm = getSystemService(NotificationManager::class.java)
        runCatching { nm.deleteNotificationChannel(LEGACY_CHANNEL_ID) }
        runCatching { nm.deleteNotificationChannel("purepaste_keep_alive") }
        nm.createNotificationChannel(
            NotificationChannel(CHANNEL_ID, "PurePaste 后台运行与手势（静音）", NotificationManager.IMPORTANCE_MIN).apply {
                setShowBadge(false)
                setSound(null, null)
                enableVibration(false)
                enableLights(false)
                lockscreenVisibility = Notification.VISIBILITY_SECRET
            },
        )
        val notification = Notification.Builder(this, CHANNEL_ID)
            .setSmallIcon(R.drawable.ic_notification)
            .setContentTitle("PurePaste 后台运行中")
            .setContentText("同步与悬浮手势就绪（关闭系统通知可彻底隐藏）")
            .setOngoing(true)
            .build()
        runCatching {
            startForeground(NOTIFICATION_ID, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE)
            foregroundActive = true
            // 悬浮服务已提供同进程前景保活且无 dataSync 6 小时限制，主动停掉冗余的 PurePasteKeepAliveService
            runCatching { stopService(Intent(this, PurePasteKeepAliveService::class.java)) }
            (application as PurePasteApplication).ensureRuntimeStarted()
        }.onFailure {
            Log.w(TAG, "overlay startForeground skipped: ${it.message}")
        }
    }

    private fun isInteractiveAndUnlocked(): Boolean {
        val pm = getSystemService(PowerManager::class.java)
        val km = getSystemService(KeyguardManager::class.java)
        return pm?.isInteractive == true && km?.isDeviceLocked != true
    }

    private fun reconcileState(forceMonitorRestart: Boolean) {
        applyForegroundMode()
        if (!Settings.canDrawOverlays(this) || !prefs.boolean(PurePastePreferences.OVERLAY_GESTURE, false) || !isInteractiveAndUnlocked()) {
            suspendSensors()
            return
        }
        val mode = AndroidModeManager.currentMode(this)
        if (mode == AndroidRunMode.FULL) {
            removeFallbackHandle()
            if (forceMonitorRestart) stopRootMonitor()
            startRootMonitor()
            updateCornerIndicators()
        } else {
            stopRootMonitor()
            removeCornerIndicators()
            updateFallbackHandle()
        }
    }

    private fun applyConfigUpdate(restartMonitor: Boolean) {
        applyForegroundMode()
        if (!Settings.canDrawOverlays(this) || !prefs.boolean(PurePastePreferences.OVERLAY_GESTURE, false) || !isInteractiveAndUnlocked()) {
            suspendSensors()
            return
        }
        refreshIndicatorsOnly()
        syncOpenPanelHeight()
        if (AndroidModeManager.currentMode(this) == AndroidRunMode.FULL) {
            if (restartMonitor) {
                mainHandler.removeCallbacks(debouncedMonitorRestart)
                mainHandler.postDelayed(debouncedMonitorRestart, 260L)
            } else if (rootInputMonitor == null) {
                startRootMonitor()
            }
        } else {
            stopRootMonitor()
        }
    }

    private fun triggerZonePreview(durationMs: Long) {
        if (!Settings.canDrawOverlays(this) || !prefs.boolean(PurePastePreferences.OVERLAY_GESTURE, false) || !isInteractiveAndUnlocked()) {
            return
        }
        previewVisualUntil = SystemClock.uptimeMillis() + durationMs
        mainHandler.removeCallbacks(endPreviewRunnable)
        mainHandler.postDelayed(endPreviewRunnable, durationMs)
        refreshIndicatorsOnly()
        if (AndroidModeManager.currentMode(this) == AndroidRunMode.FULL) {
            mainHandler.removeCallbacks(debouncedMonitorRestart)
            mainHandler.postDelayed(debouncedMonitorRestart, 260L)
        }
    }

    private fun clearZonePreviewInternal() {
        previewVisualUntil = 0L
        mainHandler.removeCallbacks(endPreviewRunnable)
        refreshIndicatorsOnly()
    }

    private fun refreshIndicatorsOnly() {
        if (!Settings.canDrawOverlays(this) || !prefs.boolean(PurePastePreferences.OVERLAY_GESTURE, false) || !isInteractiveAndUnlocked()) {
            removeCornerIndicators()
            removeFallbackHandle()
            return
        }
        if (AndroidModeManager.currentMode(this) == AndroidRunMode.FULL) {
            removeFallbackHandle()
            updateCornerIndicators()
        } else {
            removeCornerIndicators()
            updateFallbackHandle()
        }
    }

    private fun syncOpenPanelHeight() {
        val lp = panelParams ?: return
        val view = panelView ?: return
        val bounds = windowManager.currentWindowMetrics.bounds
        val heightPct = prefs.int(PurePastePreferences.OVERLAY_HEIGHT, 64).coerceIn(35, 90)
        val nextH = (bounds.height() * heightPct / 100f).toInt()
        if (nextH != lp.height) {
            lp.height = nextH
            runCatching { windowManager.updateViewLayout(view, lp) }
        }
    }

    private fun suspendSensors() {
        previewVisualUntil = 0L
        mainHandler.removeCallbacks(endPreviewRunnable)
        mainHandler.removeCallbacks(debouncedMonitorRestart)
        mainHandler.removeCallbacks(monitorRecoveryRunnable)
        hidePanel()
        stopRootMonitor()
        removeCornerIndicators()
        removeFallbackHandle()
    }

    private val monitorRecoveryRunnable = Runnable {
        if (Settings.canDrawOverlays(this) &&
            prefs.boolean(PurePastePreferences.OVERLAY_GESTURE, false) &&
            isInteractiveAndUnlocked() &&
            AndroidModeManager.currentMode(this) == AndroidRunMode.FULL &&
            rootInputMonitor == null
        ) {
            startRootMonitor()
        }
    }

    private fun startRootMonitor() {
        val bounds = windowManager.currentWindowMetrics.bounds
        val density = resources.displayMetrics.density
        val leftW = (prefs.int(PurePastePreferences.LEFT_TRIGGER_WIDTH, 109).coerceIn(0, 180) * density).toInt().coerceAtMost(bounds.width() / 2)
        val leftH = (prefs.int(PurePastePreferences.LEFT_TRIGGER_HEIGHT, 18).coerceIn(0, 96) * density).toInt()
        val rightW = (prefs.int(PurePastePreferences.RIGHT_TRIGGER_WIDTH, 106).coerceIn(0, 180) * density).toInt().coerceAtMost(bounds.width() / 2)
        val rightH = (prefs.int(PurePastePreferences.RIGHT_TRIGGER_HEIGHT, 18).coerceIn(0, 96) * density).toInt()
        val heightPct = prefs.int(PurePastePreferences.OVERLAY_HEIGHT, 64).coerceIn(35, 90)
        val panelTop = bounds.height() - (bounds.height() * heightPct / 100f).toInt()
        val sig = "${bounds.width()}:${bounds.height()}:$leftW:$leftH:$rightW:$rightH:$panelTop"
        if (activeSignature == sig && rootInputMonitor != null) return

        stopRootMonitor()
        lateinit var monitor: RootInputMonitor
        monitor = RootInputMonitor(
            context = this,
            onReady = { ready ->
                mainHandler.post {
                    if (rootInputMonitor === monitor) {
                        gestureMonitorReady = ready
                        AndroidModeManager.refreshStatus(this)
                        if (ready) {
                            monitorRestartAttempt = 0
                            mainHandler.removeCallbacks(monitorRecoveryRunnable)
                        } else if (Settings.canDrawOverlays(this) &&
                            prefs.boolean(PurePastePreferences.OVERLAY_GESTURE, false) &&
                            isInteractiveAndUnlocked() &&
                            AndroidModeManager.currentMode(this) == AndroidRunMode.FULL &&
                            monitorRestartAttempt < 4
                        ) {
                            val delayMs = (1_000L shl monitorRestartAttempt).coerceAtMost(15_000L)
                            monitorRestartAttempt += 1
                            rootInputMonitor?.stop()
                            rootInputMonitor = null
                            activeSignature = null
                            mainHandler.removeCallbacks(monitorRecoveryRunnable)
                            mainHandler.postDelayed(monitorRecoveryRunnable, delayMs)
                        }
                    }
                }
            },
            onSwipe = { mainHandler.post { showPanel() } },
            onBackSwipe = { sessionId -> mainHandler.post { if (sessionId == null || sessionId == activePanelSessionId) backPressEpoch.value += 1 } },
            onHomeSwipe = { sessionId -> mainHandler.post { if (sessionId == null || sessionId == activePanelSessionId) hidePanel() } },
        )
        rootInputMonitor = monitor
        activeSignature = sig
        monitor.setPanelSession(activePanelSessionId)
        monitor.start(
            displayId = 0,
            displayWidth = bounds.width(),
            displayHeight = bounds.height(),
            leftSensorWidth = leftW,
            leftSensorHeight = leftH,
            rightSensorWidth = rightW,
            rightSensorHeight = rightH,
            systemGestureHeight = (48 * density).toInt(),
            swipeThreshold = 8f,
            maxDurationMs = 1_200L,
            panelTop = panelTop,
            backEdgeWidth = (28 * density).toInt(),
            backThreshold = 52f * density,
        )
    }

    private fun stopRootMonitor() {
        gestureMonitorReady = false
        rootInputMonitor?.stop()
        rootInputMonitor = null
        activeSignature = null
        AndroidModeManager.refreshStatus(this)
    }

    private fun updateCornerIndicators() {
        if (!Settings.canDrawOverlays(this)) {
            removeCornerIndicators()
            return
        }
        val density = resources.displayMetrics.density
        val isPreview = SystemClock.uptimeMillis() < previewVisualUntil
        val showVisual = isPreview || !prefs.hideOverlayHandle(AndroidRunMode.FULL)
        val leftWDp = prefs.int(PurePastePreferences.LEFT_TRIGGER_WIDTH, 109).coerceIn(0, 180)
        val leftHDp = prefs.int(PurePastePreferences.LEFT_TRIGGER_HEIGHT, 18).coerceIn(0, 96)
        val rightWDp = prefs.int(PurePastePreferences.RIGHT_TRIGGER_WIDTH, 106).coerceIn(0, 180)
        val rightHDp = prefs.int(PurePastePreferences.RIGHT_TRIGGER_HEIGHT, 18).coerceIn(0, 96)
        val leftW = (leftWDp * density).toInt()
        val leftH = (leftHDp * density).toInt()
        val rightW = (rightWDp * density).toInt()
        val rightH = (rightHDp * density).toInt()

        val flags = WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or
            WindowManager.LayoutParams.FLAG_NOT_TOUCH_MODAL or
            WindowManager.LayoutParams.FLAG_LAYOUT_NO_LIMITS or
            WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN

        val leftLabel = if (isPreview) "↖ ${leftWDp}×${leftHDp}" else "↖ 上滑呼出"
        val rightLabel = if (isPreview) "${rightWDp}×${rightHDp} ↗" else "上滑呼出 ↗"

        if (leftW > 0 && leftH > 0) {
            val existing = leftIndicator
            val existingLp = leftIndicatorParams
            if (existing != null && existingLp != null) {
                styleCornerIndicator(existing, leftLabel, density, showVisual, leftHDp)
                if (existingLp.width != leftW || existingLp.height != leftH) {
                    existingLp.width = leftW
                    existingLp.height = leftH
                    runCatching { windowManager.updateViewLayout(existing, existingLp) }
                }
            } else {
                val view = buildCornerIndicator(leftLabel, density, showVisual, leftHDp)
                val lp = WindowManager.LayoutParams(leftW, leftH, WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY, flags, PixelFormat.TRANSLUCENT).apply {
                    gravity = Gravity.BOTTOM or Gravity.START
                    fitInsetsTypes = 0
                    fitInsetsSides = 0
                    layoutInDisplayCutoutMode = WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_SHORT_EDGES
                }
                runCatching {
                    windowManager.addView(view, lp)
                    leftIndicator = view
                    leftIndicatorParams = lp
                }
            }
        } else {
            leftIndicator?.let { runCatching { windowManager.removeView(it) } }
            leftIndicator = null
            leftIndicatorParams = null
        }

        if (rightW > 0 && rightH > 0) {
            val existing = rightIndicator
            val existingLp = rightIndicatorParams
            if (existing != null && existingLp != null) {
                styleCornerIndicator(existing, rightLabel, density, showVisual, rightHDp)
                if (existingLp.width != rightW || existingLp.height != rightH) {
                    existingLp.width = rightW
                    existingLp.height = rightH
                    runCatching { windowManager.updateViewLayout(existing, existingLp) }
                }
            } else {
                val view = buildCornerIndicator(rightLabel, density, showVisual, rightHDp)
                val lp = WindowManager.LayoutParams(rightW, rightH, WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY, flags, PixelFormat.TRANSLUCENT).apply {
                    gravity = Gravity.BOTTOM or Gravity.END
                    fitInsetsTypes = 0
                    fitInsetsSides = 0
                    layoutInDisplayCutoutMode = WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_SHORT_EDGES
                }
                runCatching {
                    windowManager.addView(view, lp)
                    rightIndicator = view
                    rightIndicatorParams = lp
                }
            }
        } else {
            rightIndicator?.let { runCatching { windowManager.removeView(it) } }
            rightIndicator = null
            rightIndicatorParams = null
        }
    }

    private fun buildCornerIndicator(label: String, density: Float, showVisual: Boolean, heightDp: Int): TextView =
        TextView(this).apply {
            setTextColor(Color.WHITE)
            gravity = Gravity.CENTER
            includeFontPadding = false
            setSingleLine(true)
            setOnTouchListener { _, _ -> true }
            styleCornerIndicator(this, label, density, showVisual, heightDp)
        }

    private fun styleCornerIndicator(view: TextView, label: String, density: Float, showVisual: Boolean, heightDp: Int) {
        view.text = if (showVisual && heightDp >= 14) label else ""
        view.textSize = if (heightDp < 20) 9.5f else 10.5f
        view.background = if (showVisual) GradientDrawable().apply {
            shape = GradientDrawable.RECTANGLE
            setColor(Color.parseColor("#B8007AFF"))
            val radius = (heightDp.coerceAtMost(28) * 0.55f).coerceAtLeast(8f) * density
            cornerRadii = floatArrayOf(radius, radius, radius, radius, 0f, 0f, 0f, 0f)
            setStroke((1.5f * density).toInt().coerceAtLeast(1), Color.parseColor("#E6FFFFFF"))
        } else {
            ColorDrawable(Color.TRANSPARENT)
        }
    }

    private fun removeCornerIndicators() {
        leftIndicator?.let { runCatching { windowManager.removeView(it) } }
        rightIndicator?.let { runCatching { windowManager.removeView(it) } }
        leftIndicator = null
        leftIndicatorParams = null
        rightIndicator = null
        rightIndicatorParams = null
    }

    private fun updateFallbackHandle() {
        removeFallbackHandle()
        if (!Settings.canDrawOverlays(this)) return
        val density = resources.displayMetrics.density
        val isPreview = SystemClock.uptimeMillis() < previewVisualUntil
        val hide = !isPreview && prefs.hideOverlayHandle(AndroidRunMode.BASIC)
        val width = (prefs.int(PurePastePreferences.TRIGGER_WIDTH, 18).coerceIn(10, 40) * density).toInt()
        val height = (prefs.int(PurePastePreferences.TRIGGER_HEIGHT, 110).coerceIn(48, 260) * density).toInt()
        val edgeLeft = prefs.string(PurePastePreferences.TRIGGER_EDGE, "right") == "left"
        val handle = View(this).apply {
            background = GradientDrawable().apply {
                shape = GradientDrawable.RECTANGLE
                cornerRadius = 999f
                setColor(if (hide) Color.TRANSPARENT else Color.parseColor("#B8007AFF"))
                if (!hide) setStroke((1.5f * density).toInt().coerceAtLeast(1), Color.parseColor("#E6FFFFFF"))
            }
            setOnClickListener { showPanel() }
        }
        val lp = WindowManager.LayoutParams(
            width, height, WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY,
            WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or WindowManager.LayoutParams.FLAG_NOT_TOUCH_MODAL or WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN,
            PixelFormat.TRANSLUCENT,
        ).apply { gravity = (if (edgeLeft) Gravity.START else Gravity.END) or Gravity.CENTER_VERTICAL }
        runCatching { windowManager.addView(handle, lp); fallbackHandle = handle }
    }

    private fun removeFallbackHandle() {
        fallbackHandle?.let { runCatching { windowManager.removeView(it) } }
        fallbackHandle = null
    }

    private fun showPanel() {
        val now = SystemClock.uptimeMillis()
        if (now - lastSummonAt < SUMMON_DEBOUNCE_MS) return
        lastSummonAt = now
        if (!Settings.canDrawOverlays(this)) return
        if (panelView != null) {
            panelVisibleState.value = true
            return
        }
        val sessionId = ++panelSessionSeq
        activePanelSessionId = sessionId
        searchImeFocused = false
        rootInputMonitor?.setPanelSession(sessionId)

        val bounds = windowManager.currentWindowMetrics.bounds
        val heightPct = prefs.int(PurePastePreferences.OVERLAY_HEIGHT, 64).coerceIn(35, 90)
        val panelH = (bounds.height() * heightPct / 100f).toInt()

        // 1. 面板外透明触控拦截层（对齐 EcoPaste：无暗幕，支持轻触关闭与左右侧边横滑关闭）
        val density = resources.displayMetrics.density
        val edgeWidthPx = 32f * density
        val dismissDeltaPx = 48f * density
        var downX = 0f
        var downY = 0f
        var edgeTracking = false
        val scrim = View(this).apply {
            setBackgroundColor(Color.TRANSPARENT)
            setOnTouchListener { _, ev ->
                when (ev.actionMasked) {
                    MotionEvent.ACTION_DOWN -> {
                        downX = ev.rawX
                        downY = ev.rawY
                        edgeTracking = downX <= edgeWidthPx || downX >= bounds.width() - edgeWidthPx
                        true
                    }
                    MotionEvent.ACTION_MOVE -> {
                        if (edgeTracking && kotlin.math.abs(ev.rawX - downX) > dismissDeltaPx &&
                            kotlin.math.abs(ev.rawX - downX) > kotlin.math.abs(ev.rawY - downY) * 1.2f
                        ) {
                            edgeTracking = false
                            hidePanel()
                        }
                        true
                    }
                    MotionEvent.ACTION_UP -> {
                        val moved = kotlin.math.hypot((ev.rawX - downX).toDouble(), (ev.rawY - downY).toDouble())
                        if (moved < 20f * density || edgeTracking) hidePanel()
                        true
                    }
                    else -> false
                }
            }
        }
        val scrimLp = WindowManager.LayoutParams(
            WindowManager.LayoutParams.MATCH_PARENT,
            WindowManager.LayoutParams.MATCH_PARENT,
            WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY,
            WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN or
                WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or
                WindowManager.LayoutParams.FLAG_NOT_TOUCH_MODAL,
            PixelFormat.TRANSLUCENT,
        )
        runCatching {
            windowManager.addView(scrim, scrimLp)
            outsideScrimView = scrim
        }

        // 2. 主体悬浮面板默认 FLAG_NOT_FOCUSABLE + ADJUST_NOTHING，绝不抢占宿主输入框焦点！
        val blurBehindSupported = Build.VERSION.SDK_INT >= 31 &&
            runCatching { windowManager.isCrossWindowBlurEnabled }.getOrDefault(false)
        val baseFlags = WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN or
            WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or
            WindowManager.LayoutParams.FLAG_NOT_TOUCH_MODAL or
            WindowManager.LayoutParams.FLAG_WATCH_OUTSIDE_TOUCH
        val lp = WindowManager.LayoutParams(
            WindowManager.LayoutParams.MATCH_PARENT,
            panelH,
            WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY,
            if (blurBehindSupported) baseFlags or WindowManager.LayoutParams.FLAG_BLUR_BEHIND else baseFlags,
            PixelFormat.TRANSLUCENT,
        ).apply {
            gravity = Gravity.BOTTOM
            softInputMode = WindowManager.LayoutParams.SOFT_INPUT_ADJUST_NOTHING
            if (blurBehindSupported) {
                blurBehindRadius = (24 * density).toInt()
            }
        }
        panelParams = lp
        panelVisibleState.value = true

        val compose = ComposeView(this).also { v ->
            v.setViewTreeLifecycleOwner(this)
            v.setViewTreeViewModelStoreOwner(this)
            v.setViewTreeSavedStateRegistryOwner(this)
            v.setOnTouchListener { _, event ->
                if (event.action == MotionEvent.ACTION_OUTSIDE) {
                    hidePanel()
                    true
                } else false
            }
            v.setContent {
                val colors = if (isSystemInDarkTheme()) {
                    darkColorScheme(
                        primary = ComposeColor(0xFF0A84FF),
                        onPrimary = ComposeColor.White,
                        background = ComposeColor(0xFF121212),
                        surface = ComposeColor(0xFF262626),
                        surfaceVariant = ComposeColor(0xFF2C2C2E),
                        onSurface = ComposeColor(0xFFF3F5F8),
                        onSurfaceVariant = ComposeColor(0xFF9AA3B2),
                    )
                } else {
                    lightColorScheme(
                        primary = ComposeColor(0xFF007AFF),
                        onPrimary = ComposeColor.White,
                        background = ComposeColor(0xFFF2F2F7),
                        surface = ComposeColor.White,
                        surfaceVariant = ComposeColor(0xFFE5E5EA),
                        onSurface = ComposeColor(0xFF111827),
                        onSurfaceVariant = ComposeColor(0xFF6B7280),
                    )
                }
                MaterialTheme(colorScheme = colors) {
                    OverlayClipboardPanel(
                        runtime = (application as PurePasteApplication).runtime,
                        preferences = prefs,
                        backPressEpoch = backPressEpoch.value,
                        blurBehindEnabled = blurBehindSupported,
                        onSearchFocusMode = ::setSearchFocusMode,
                        onResizeDeltaPx = { delta -> resizePanelByDelta(delta, commit = false) },
                        onResizeFinished = { resizePanelByDelta(0f, commit = true) },
                        onDismiss = ::hidePanel,
                        onPaste = ::pasteFromOverlay,
                    )
                }
            }
        }
        runCatching {
            windowManager.addView(compose, lp)
            panelView = compose
            lifecycleRegistry.currentState = Lifecycle.State.RESUMED
        }.onFailure {
            Log.e(TAG, "showPanel failed: ${it.message}", it)
            outsideScrimView?.let { s -> runCatching { windowManager.removeView(s) } }
            outsideScrimView = null
            activePanelSessionId = null
            rootInputMonitor?.setPanelSession(null)
        }
    }

    private fun setSearchFocusMode(focused: Boolean) {
        if (searchImeFocused == focused) return
        searchImeFocused = focused
        val lp = panelParams ?: return
        val view = panelView ?: return
        if (focused) {
            lp.flags = lp.flags and WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE.inv()
            lp.softInputMode = WindowManager.LayoutParams.SOFT_INPUT_ADJUST_RESIZE
            runCatching {
                windowManager.updateViewLayout(view, lp)
                view.requestFocus()
            }
            serviceScope.launch {
                val imm = getSystemService(InputMethodManager::class.java)
                repeat(12) {
                    if (!searchImeFocused || panelView !== view) return@launch
                    if (view.hasWindowFocus()) {
                        val target = view.findFocus() ?: view
                        target.requestFocus()
                        imm?.showSoftInput(target, InputMethodManager.SHOW_IMPLICIT)
                        return@launch
                    }
                    delay(40)
                }
            }
        } else {
            val imm = getSystemService(InputMethodManager::class.java)
            imm?.hideSoftInputFromWindow(view.windowToken, 0)
            lp.flags = lp.flags or WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE
            lp.softInputMode = WindowManager.LayoutParams.SOFT_INPUT_ADJUST_NOTHING
            runCatching { windowManager.updateViewLayout(view, lp) }
        }
    }

    private fun resizePanelByDelta(deltaYPx: Float, commit: Boolean) {
        val lp = panelParams ?: return
        val view = panelView ?: return
        val screenH = windowManager.currentWindowMetrics.bounds.height().coerceAtLeast(1)
        val nextH = if (deltaYPx != 0f) {
            (lp.height - deltaYPx).toInt().coerceIn((screenH * 0.35f).toInt(), (screenH * 0.90f).toInt())
        } else lp.height
        if (nextH != lp.height) {
            lp.height = nextH
            runCatching { windowManager.updateViewLayout(view, lp) }
        }
        if (commit) {
            val nextPct = ((lp.height * 100f) / screenH).toInt().coerceIn(35, 90)
            prefs.putInt(PurePastePreferences.OVERLAY_HEIGHT, nextPct)
            if (AndroidModeManager.currentMode(this) == AndroidRunMode.FULL) {
                mainHandler.removeCallbacks(debouncedMonitorRestart)
                mainHandler.postDelayed(debouncedMonitorRestart, 160L)
            }
        }
    }

    private fun hidePanel() {
        panelVisibleState.value = false
        searchImeFocused = false
        activePanelSessionId = null
        rootInputMonitor?.setPanelSession(null)
        panelView?.let {
            val imm = getSystemService(InputMethodManager::class.java)
            imm?.hideSoftInputFromWindow(it.windowToken, 0)
            runCatching { windowManager.removeView(it) }
        }
        outsideScrimView?.let { runCatching { windowManager.removeView(it) } }
        panelView = null
        panelParams = null
        outsideScrimView = null
        if (lifecycleRegistry.currentState.isAtLeast(Lifecycle.State.CREATED)) {
            lifecycleRegistry.currentState = Lifecycle.State.CREATED
        }
    }

    private fun pasteFromOverlay(itemId: String, mode: ClipboardPasteMode) {
        serviceScope.launch {
            val runtime = (application as PurePasteApplication).runtime
            if (!runtime.copyItem(itemId, mode)) {
                Toast.makeText(this@PurePasteOverlayService, "当前内容尚未就绪", Toast.LENGTH_SHORT).show()
                return@launch
            }
            hidePanel()
            delay(180)
            val pasted = AndroidModeManager.triggerRootAutoPaste(this@PurePasteOverlayService) ||
                PurePasteAccessibilityService.pasteIntoFocusedField()
            val message = if (pasted) when (mode) {
                ClipboardPasteMode.NORMAL -> "已自动粘贴"
                ClipboardPasteMode.PLAIN_TEXT -> "已按纯文本粘贴"
                ClipboardPasteMode.PATH -> "已粘贴路径"
            } else "已复制到剪贴板"
            Toast.makeText(this@PurePasteOverlayService, message, Toast.LENGTH_SHORT).show()
        }
    }

    override fun onDestroy() {
        serviceScope.cancel()
        runCatching { unregisterReceiver(screenReceiver) }
        suspendSensors()
        instance = null
        lifecycleRegistry.currentState = Lifecycle.State.DESTROYED
        viewModelStore.clear()
        super.onDestroy()
    }

    override fun onBind(intent: Intent?): IBinder? = null
}
