package com.purepaste.app.service

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.Service
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.IBinder
import com.purepaste.app.PurePasteApplication

/** Android 15+ 可选前台服务保活，确保同步与悬浮窗稳定运行。 */
class PurePasteKeepAliveService : Service() {
    override fun onCreate() {
        super.onCreate()
        val channelId = "purepaste_keep_alive"
        val nm = getSystemService(NotificationManager::class.java)
        nm.createNotificationChannel(
            NotificationChannel(channelId, "PurePaste 后台运行", NotificationManager.IMPORTANCE_LOW)
        )
        val notification = Notification.Builder(this, channelId)
            .setContentTitle("PurePaste 正在运行")
            .setContentText("剪贴板采集与同步正在运行")
            .setSmallIcon(android.R.drawable.ic_menu_edit)
            .build()
        startForeground(1001, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC or ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE)
        (application as PurePasteApplication).ensureRuntimeStarted()
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int = START_NOT_STICKY
    override fun onTimeout(startId: Int, fgsType: Int) {
        (application as PurePasteApplication).stopRuntime()
        stopForeground(STOP_FOREGROUND_REMOVE)
        stopSelf(startId)
    }
    override fun onDestroy() {
        (application as PurePasteApplication).stopRuntime()
        super.onDestroy()
    }
    override fun onBind(intent: Intent?): IBinder? = null
}
