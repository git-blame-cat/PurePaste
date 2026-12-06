package com.purepaste.app.service

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.Service
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.IBinder
import android.util.Log
import com.purepaste.app.PurePasteApplication
import com.purepaste.app.R

/** Android 15+ 兜底单前台服务保活（仅在未启用悬浮面板前台服务时启用，使用静音最小化渠道）。 */
class PurePasteKeepAliveService : Service() {
    companion object {
        private const val LEGACY_CHANNEL_ID = "purepaste_keep_alive"
        private const val CHANNEL_ID = "purepaste_keep_alive_silent"
        private const val NOTIFICATION_ID = 1001
    }

    override fun onCreate() {
        super.onCreate()
        val nm = getSystemService(NotificationManager::class.java)
        runCatching { nm.deleteNotificationChannel(LEGACY_CHANNEL_ID) }
        nm.createNotificationChannel(
            NotificationChannel(CHANNEL_ID, "PurePaste 后台同步（静音）", NotificationManager.IMPORTANCE_MIN).apply {
                setShowBadge(false)
                setSound(null, null)
                enableVibration(false)
                enableLights(false)
                lockscreenVisibility = Notification.VISIBILITY_SECRET
            },
        )
        val notification = Notification.Builder(this, CHANNEL_ID)
            .setContentTitle("PurePaste 后台运行中")
            .setContentText("关闭系统通知不影响保活，可彻底隐藏此条")
            .setSmallIcon(R.drawable.ic_notification)
            .setOngoing(true)
            .build()
        val started = runCatching {
            startForeground(NOTIFICATION_ID, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC)
            true
        }.getOrElse {
            Log.w("PurePasteKeepAlive", "startForeground rejected: ${it.message}")
            stopSelf()
            false
        }
        if (started) {
            (application as PurePasteApplication).ensureRuntimeStarted()
        }
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int = START_NOT_STICKY

    override fun onTimeout(startId: Int, fgsType: Int) {
        val app = application as PurePasteApplication
        app.markPausedByPlatformTimeout()
        app.stopRuntime()
        runCatching { stopForeground(STOP_FOREGROUND_REMOVE) }
        stopSelf()
    }

    override fun onBind(intent: Intent?): IBinder? = null
}
