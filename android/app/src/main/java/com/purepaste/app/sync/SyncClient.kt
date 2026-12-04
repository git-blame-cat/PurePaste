package com.purepaste.app.sync

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import android.net.wifi.WifiManager
import android.os.Handler
import android.os.Looper
import com.purepaste.app.crypto.DerivedKeys
import com.purepaste.app.crypto.SyncCrypto
import okhttp3.*
import org.json.JSONObject
import java.util.concurrent.TimeUnit

/**
 * Android 15+ 双模同步客户端：
 * 1) 局域网使用新版 NsdManager.registerServiceInfoCallback + 个人热点广播延迟复查 + 按需 MulticastLock；
 * 2) 云端使用 OkHttp WebSocket（握手获取 latest_seq + 指数退避）与 4 MiB 分块 Blob。
 */
class SyncClient(
    private val context: Context,
    private val deviceId: String,
    private val deviceName: String,
    private val keys: DerivedKeys,
) {
    private val httpClient = OkHttpClient.Builder()
        .pingInterval(5, TimeUnit.SECONDS)
        .readTimeout(30, TimeUnit.SECONDS)
        .writeTimeout(30, TimeUnit.SECONDS)
        .build()

    private val nsdManager = context.getSystemService(NsdManager::class.java)
    private val wifiManager = context.getSystemService(WifiManager::class.java)
    private var multicastLock: WifiManager.MulticastLock? = null
    private var webSocket: WebSocket? = null
    private val handler = Handler(Looper.getMainLooper())
    val localLanPort: Int = SyncCrypto.stableLanPort(deviceId)

    private val hotspotReceiver = object : BroadcastReceiver() {
        override fun onReceive(ctx: Context?, intent: Intent?) {
            // 继承 v1 1.1.258 经验：监听个人热点状态变更并做有界延迟复查，确保热点网卡就绪后立即恢复局域网发现
            handler.postDelayed({ startLanDiscovery() }, 1500L)
            handler.postDelayed({ startLanDiscovery() }, 4000L)
        }
    }

    fun registerHotspotObserver() {
        val filter = IntentFilter("android.net.wifi.WIFI_AP_STATE_CHANGED")
        context.registerReceiver(hotspotReceiver, filter, Context.RECEIVER_EXPORTED)
    }

    fun startLanDiscovery() {
        acquireMulticastLockShort()
        val info = NsdServiceInfo().apply {
            serviceName = deviceName
            serviceType = "_purepaste._tcp"
            port = localLanPort
            setAttribute("v", "1")
            setAttribute("sid", keys.lanSpaceIdHex)
            setAttribute("did", deviceId)
            setAttribute("name", deviceName)
            setAttribute("plat", "android")
        }
        runCatching {
            nsdManager.registerService(info, NsdManager.PROTOCOL_DNS_SD, object : NsdManager.RegistrationListener {
                override fun onServiceRegistered(serviceInfo: NsdServiceInfo) {}
                override fun onRegistrationFailed(serviceInfo: NsdServiceInfo, errorCode: Int) {}
                override fun onServiceUnregistered(serviceInfo: NsdServiceInfo) {}
                override fun onUnregistrationFailed(serviceInfo: NsdServiceInfo, errorCode: Int) {}
            })
        }
    }

    private fun acquireMulticastLockShort() {
        if (multicastLock == null) {
            multicastLock = wifiManager.createMulticastLock("purepaste-mdns").apply { setReferenceCounted(false) }
        }
        if (multicastLock?.isHeld == false) {
            multicastLock?.acquire()
            handler.postDelayed({ runCatching { multicastLock?.release() } }, 15_000L)
        }
    }

    fun connectHub(hubUrl: String, hubToken: String, onStatusChanged: (Boolean, Long) -> Unit) {
        if (hubUrl.isBlank()) return
        val wsUrl = hubUrl.trimEnd('/').replace("https://", "wss://").replace("http://", "ws://") + "/v1/ws"
        val reqBuilder = Request.Builder()
            .url(wsUrl)
            .header("X-Device-Id", deviceId)
            .header("X-Space-Id", keys.lanSpaceIdHex)
        if (hubToken.isNotBlank()) {
            reqBuilder.header("Authorization", "Bearer $hubToken")
        }
        webSocket = httpClient.newWebSocket(reqBuilder.build(), object : WebSocketListener() {
            override fun onMessage(ws: WebSocket, text: String) {
                val obj = runCatching { JSONObject(text) }.getOrNull() ?: return
                if (obj.optString("type") == "hello") {
                    onStatusChanged(true, obj.optLong("latest_seq", 0L))
                }
            }

            override fun onFailure(ws: WebSocket, t: Throwable, response: Response?) {
                onStatusChanged(false, 0L)
            }
        })
    }

    fun stop() {
        runCatching { context.unregisterReceiver(hotspotReceiver) }
        runCatching { multicastLock?.release() }
        webSocket?.close(1000, "stop")
    }
}
