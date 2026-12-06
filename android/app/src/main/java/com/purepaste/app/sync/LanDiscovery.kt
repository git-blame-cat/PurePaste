package com.purepaste.app.sync

import android.content.Context
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import android.net.wifi.WifiManager
import java.net.Inet4Address
import java.net.InetAddress
import java.net.NetworkInterface
import java.util.Collections
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executor

data class DiscoveredPeer(val deviceId: String, val name: String, val platform: String, val host: String, val port: Int, val spaceId: String)

class LanDiscovery(
    context: Context,
    private val deviceId: String,
    private val deviceNameProvider: () -> String,
    private val currentSpaceId: () -> String,
    private val onPeer: (DiscoveredPeer) -> Unit,
    private val onPeerLost: (String) -> Unit = {},
) {
    private val nsd = context.getSystemService(NsdManager::class.java)
    private val wifi = context.getSystemService(WifiManager::class.java)
    private val executor: Executor = context.mainExecutor
    private val mainHandler = android.os.Handler(android.os.Looper.getMainLooper())
    private val releaseMulticastTask = Runnable { releaseMulticast() }
    private val callbacks = ConcurrentHashMap<String, NsdManager.ServiceInfoCallback>()
    private val serviceDeviceIds = ConcurrentHashMap<String, String>()
    private var registration: NsdManager.RegistrationListener? = null
    private var discovery: NsdManager.DiscoveryListener? = null
    private var multicast: WifiManager.MulticastLock? = null

    fun start(port: Int) {
        if (registration != null) return
        acquireMulticastLease()
        val info = NsdServiceInfo().apply {
            serviceName = "PurePaste-${deviceId.take(8)}"
            serviceType = "_purepaste._tcp."
            setPort(port)
            setAttribute("v", "3")
            setAttribute("sid", currentSpaceId())
            setAttribute("did", deviceId)
            setAttribute("name", deviceNameProvider().take(80))
            setAttribute("plat", "android")
            setAttribute("port", port.toString())
        }
        registration = object : NsdManager.RegistrationListener {
            override fun onServiceRegistered(serviceInfo: NsdServiceInfo) = Unit
            override fun onRegistrationFailed(serviceInfo: NsdServiceInfo, errorCode: Int) { registration = null }
            override fun onServiceUnregistered(serviceInfo: NsdServiceInfo) = Unit
            override fun onUnregistrationFailed(serviceInfo: NsdServiceInfo, errorCode: Int) = Unit
        }.also { nsd.registerService(info, NsdManager.PROTOCOL_DNS_SD, it) }
        discovery = object : NsdManager.DiscoveryListener {
            override fun onDiscoveryStarted(serviceType: String) = Unit
            override fun onStartDiscoveryFailed(serviceType: String, errorCode: Int) = Unit
            override fun onStopDiscoveryFailed(serviceType: String, errorCode: Int) = Unit
            override fun onDiscoveryStopped(serviceType: String) = Unit
            override fun onServiceLost(serviceInfo: NsdServiceInfo) {
                unregisterInfo(serviceInfo.serviceName)
                serviceDeviceIds.remove(serviceInfo.serviceName)?.let(onPeerLost)
                // 对端重启 LAN 时先发 goodbye 再立刻重广播，续期 15s 组播锁避免错过瞬时重发现
                acquireMulticastLease()
            }
            override fun onServiceFound(serviceInfo: NsdServiceInfo) {
                if (serviceInfo.serviceName == info.serviceName || callbacks.containsKey(serviceInfo.serviceName)) return
                registerInfo(serviceInfo)
            }
        }.also { nsd.discoverServices("_purepaste._tcp.", NsdManager.PROTOCOL_DNS_SD, it) }
    }

    fun refreshLease() = acquireMulticastLease()

    fun stop() {
        discovery?.let { runCatching { nsd.stopServiceDiscovery(it) } }
        discovery = null
        callbacks.keys.toList().forEach(::unregisterInfo)
        serviceDeviceIds.clear()
        registration?.let { runCatching { nsd.unregisterService(it) } }
        registration = null
        mainHandler.removeCallbacks(releaseMulticastTask)
        releaseMulticast()
    }

    private fun registerInfo(service: NsdServiceInfo) {
        val callback = object : NsdManager.ServiceInfoCallback {
            override fun onServiceInfoCallbackRegistrationFailed(errorCode: Int) {
                callbacks.remove(service.serviceName)
                serviceDeviceIds.remove(service.serviceName)?.let(onPeerLost)
            }
            override fun onServiceUpdated(info: NsdServiceInfo) {
                val attributes = info.attributes.mapValues { it.value?.decodeToString().orEmpty() }
                if (attributes["v"] != "3") return
                val did = attributes["did"] ?: return
                if (did == deviceId) return
                val host = info.hostAddresses.filterIsInstance<Inet4Address>().firstOrNull { usableAddress(it.hostAddress.orEmpty()) }?.hostAddress ?: return
                val port = attributes["port"]?.toIntOrNull()?.takeIf { it == info.port } ?: info.port
                if (port !in 1..65535) return
                serviceDeviceIds[service.serviceName] = did
                onPeer(DiscoveredPeer(did, attributes["name"].orEmpty(), attributes["plat"].orEmpty(), host, port, attributes["sid"].orEmpty()))
            }
            override fun onServiceLost() {
                callbacks.remove(service.serviceName)
                serviceDeviceIds.remove(service.serviceName)?.let(onPeerLost)
                acquireMulticastLease()
            }
            override fun onServiceInfoCallbackUnregistered() = Unit
        }
        callbacks[service.serviceName] = callback
        runCatching { nsd.registerServiceInfoCallback(service, executor, callback) }.onFailure { callbacks.remove(service.serviceName) }
    }

    private fun unregisterInfo(name: String) {
        callbacks.remove(name)?.let { runCatching { nsd.unregisterServiceInfoCallback(it) } }
    }

    private fun acquireMulticastLease() {
        mainHandler.removeCallbacks(releaseMulticastTask)
        if (multicast == null) multicast = wifi.createMulticastLock("purepaste-mdns-v3").apply { setReferenceCounted(false) }
        if (multicast?.isHeld != true) runCatching { multicast?.acquire() }
        mainHandler.postDelayed(releaseMulticastTask, 15_000L)
    }

    private fun releaseMulticast() { if (multicast?.isHeld == true) runCatching { multicast?.release() } }

    private fun usableAddress(address: String): Boolean {
        val remote = runCatching { InetAddress.getByName(address) }.getOrNull() ?: return false
        if (remote.isLoopbackAddress || remote.isLinkLocalAddress || remote.isMulticastAddress || !remote.isSiteLocalAddress) return false
        return Collections.list(NetworkInterface.getNetworkInterfaces()).any { network ->
            val name = network.name.lowercase()
            network.isUp && !network.isLoopback && !network.isVirtual &&
                listOf("tun", "tap", "vpn", "docker", "veth", "virbr", "wg", "ppp").none(name::startsWith) &&
                Collections.list(network.inetAddresses).any { it is Inet4Address && it.isSiteLocalAddress }
        }
    }
}
