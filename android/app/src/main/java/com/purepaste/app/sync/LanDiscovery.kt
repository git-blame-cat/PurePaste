package com.purepaste.app.sync

import android.content.Context
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import android.net.wifi.WifiManager
import com.purepaste.app.sync.LanInterfaceClassifier.LocalIpv4Subnet
import java.net.Inet4Address
import java.net.InetAddress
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
    private val appContext = context.applicationContext
    private val nsd = context.getSystemService(NsdManager::class.java)
    private val wifi = context.getSystemService(WifiManager::class.java)
    private val executor: Executor = context.mainExecutor
    private val mainHandler = android.os.Handler(android.os.Looper.getMainLooper())
    private val releaseMulticastTask = Runnable { releaseMulticast() }
    private val callbacks = ConcurrentHashMap<String, NsdManager.ServiceInfoCallback>()
    private val serviceDeviceIds = ConcurrentHashMap<String, String>()
    private val lifecycleLock = Any()
    private var registration: NsdManager.RegistrationListener? = null
    @Volatile private var discovery: NsdManager.DiscoveryListener? = null
    private var multicast: WifiManager.MulticastLock? = null
    @Volatile private var registeredServiceName: String? = null
    @Volatile private var activePort: Int = 0
    private var subnets = emptyList<LocalIpv4Subnet>()
    @Volatile private var lastInterfaceFingerprint: String = ""

    fun start(port: Int) = synchronized(lifecycleLock) {
        if (registration != null) return
        activePort = port
        subnets = LanInterfaceClassifier.activePhysicalIpv4Subnets()
        lastInterfaceFingerprint = LanInterfaceClassifier.networkFingerprint(appContext, subnets)
        acquireMulticastLease()
        val desiredName = "PurePaste-${deviceId.take(8)}"
        registeredServiceName = desiredName
        val info = NsdServiceInfo().apply {
            serviceName = desiredName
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
            override fun onServiceRegistered(serviceInfo: NsdServiceInfo) {
                registeredServiceName = serviceInfo.serviceName
            }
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
                if (discovery !== this) return
                unregisterInfo(serviceInfo.serviceName)
                serviceDeviceIds.remove(serviceInfo.serviceName)?.let(onPeerLost)
                // 对端重启 LAN 时先发 goodbye 再立刻重广播，续期 15s 组播锁避免错过瞬时重发现
                acquireMulticastLease()
            }
            override fun onServiceFound(serviceInfo: NsdServiceInfo) {
                if (discovery !== this) return
                val selfName = registeredServiceName ?: desiredName
                if (serviceInfo.serviceName == selfName || callbacks.containsKey(serviceInfo.serviceName)) return
                registerInfo(serviceInfo)
            }
        }.also { nsd.discoverServices("_purepaste._tcp.", NsdManager.PROTOCOL_DNS_SD, it) }
    }

    /** 仅当物理 Wi-Fi / 热点网卡集合真正变化时重启 NsdManager，使 Android 15+ MdnsAdvertiser 立即覆盖新开启的热点或新 Wi-Fi。 */
    internal fun refreshForNetworkChange(
        onChanged: (List<LocalIpv4Subnet>, List<LocalIpv4Subnet>) -> Unit,
    ): Boolean = synchronized(lifecycleLock) {
        acquireMulticastLease()
        val port = activePort
        if (port !in 1..65535) return false
        val current = LanInterfaceClassifier.activePhysicalIpv4Subnets()
        val nextFp = LanInterfaceClassifier.networkFingerprint(appContext, current)
        val changed = nextFp != lastInterfaceFingerprint
        if (!changed && (registration != null || current.isEmpty())) return false
        stopLocked()
        if (changed) onChanged(subnets, current)
        lastInterfaceFingerprint = nextFp
        subnets = current
        if (current.isNotEmpty()) start(port)
        changed
    }

    fun refreshLease() {
        acquireMulticastLease()
    }

    fun stop() = synchronized(lifecycleLock) {
        activePort = 0
        lastInterfaceFingerprint = ""
        stopLocked()
    }

    private fun stopLocked() {
        discovery?.let { runCatching { nsd.stopServiceDiscovery(it) } }
        discovery = null
        callbacks.keys.toList().forEach(::unregisterInfo)
        serviceDeviceIds.clear()
        registration?.let { runCatching { nsd.unregisterService(it) } }
        registration = null
        registeredServiceName = null
        mainHandler.removeCallbacks(releaseMulticastTask)
        releaseMulticast()
    }

    private fun registerInfo(service: NsdServiceInfo) {
        val callback = object : NsdManager.ServiceInfoCallback {
            override fun onServiceInfoCallbackRegistrationFailed(errorCode: Int) {
                if (!callbacks.remove(service.serviceName, this)) return
                serviceDeviceIds.remove(service.serviceName)?.let(onPeerLost)
            }
            override fun onServiceUpdated(info: NsdServiceInfo) {
                if (callbacks[service.serviceName] !== this) return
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
                if (!callbacks.remove(service.serviceName, this)) return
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
        return LanInterfaceClassifier.activePhysicalIpv4Subnets().isNotEmpty()
    }
}
