package com.purepaste.app.sync

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.os.Build
import android.os.Handler
import android.os.Looper
import androidx.core.content.ContextCompat

class LanNetworkMonitor(private val context: Context, private val onChanged: () -> Unit) {
    companion object {
        private const val WIFI_AP_STATE_CHANGED = "android.net.wifi.WIFI_AP_STATE_CHANGED"
        private const val TETHER_STATE_CHANGED = "android.net.conn.TETHER_STATE_CHANGED"
    }
    private val handler = Handler(Looper.getMainLooper())
    private val connectivity = context.getSystemService(ConnectivityManager::class.java)
    private var pending: Runnable? = null
    private var tetheringCallback: Any? = null
    private val receiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context?, intent: Intent?) {
            if (intent?.action != WIFI_AP_STATE_CHANGED && intent?.action != TETHER_STATE_CHANGED) return
            boundedRefresh()
        }
    }
    private val networkCallback = object : ConnectivityManager.NetworkCallback() {
        override fun onAvailable(network: Network) = onChanged()
        override fun onLost(network: Network) = onChanged()
        override fun onLinkPropertiesChanged(network: Network, linkProperties: android.net.LinkProperties) = onChanged()
    }

    fun start() {
        ContextCompat.registerReceiver(context, receiver, IntentFilter().apply {
            addAction(WIFI_AP_STATE_CHANGED); addAction(TETHER_STATE_CHANGED)
        }, ContextCompat.RECEIVER_EXPORTED)
        connectivity.registerNetworkCallback(
            NetworkRequest.Builder()
                .addTransportType(NetworkCapabilities.TRANSPORT_WIFI)
                .addTransportType(NetworkCapabilities.TRANSPORT_ETHERNET)
                .build(),
            networkCallback,
        )
        if (Build.VERSION.SDK_INT >= 36) tetheringCallback = TetheringMonitorApi36.register(context) { boundedRefresh() }
        boundedRefresh()
    }

    fun stop() {
        pending?.let(handler::removeCallbacks); pending = null
        runCatching { context.unregisterReceiver(receiver) }
        runCatching { connectivity.unregisterNetworkCallback(networkCallback) }
        if (Build.VERSION.SDK_INT >= 36) tetheringCallback?.let { TetheringMonitorApi36.unregister(context, it) }
        tetheringCallback = null
    }

    @Synchronized private fun boundedRefresh() {
        pending?.let(handler::removeCallbacks)
        onChanged()
        val at400 = Runnable {
            onChanged()
            val at1200 = Runnable { onChanged(); synchronized(this) { pending = null } }
            pending = at1200
            handler.postDelayed(at1200, 800)
        }
        pending = at400
        handler.postDelayed(at400, 400)
    }
}
