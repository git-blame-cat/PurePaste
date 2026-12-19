package com.purepaste.app.sync

import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import java.util.concurrent.ConcurrentHashMap

data class ActiveLanRoute(
    val generation: Long,
    val host: String,
    val port: Int,
    val fromMdns: Boolean = false,
    val verifiedAtMs: Long = System.currentTimeMillis(),
)

/**
 * 局域网在线设备与路由单一真相源：
 * - 严禁把数据库里历史缓存的 lan_host/lan_port 误当在线态；
 * - 仅由实时 mDNS 发现（事件驱动不按时间过期）或经 mTLS+HMAC 认证且携带 X-Lan-Port 的入站连接（120s 活跃 TTL）置为在线；
 * - mDNS 丢失、入站 TTL 过期、拨号失败或设备撤销时立即置离线，实时驱动卡片与设置页图标状态。
 */
class PeerDirectory {
    private val lock = Any()
    private val routes = ConcurrentHashMap<String, ActiveLanRoute>()
    private val memberEntityCapable = ConcurrentHashMap<String, Boolean>()

    fun setMemberEntityCapable(deviceId: String, capable: Boolean) {
        if (deviceId.isNotBlank()) memberEntityCapable[deviceId.lowercase()] = capable
    }

    fun supportsMemberEntity(deviceId: String): Boolean =
        deviceId.isNotBlank() && memberEntityCapable[deviceId.lowercase()] == true

    private val onlinePeerIdsMutable = MutableStateFlow<Set<String>>(emptySet())
    val onlinePeerIds: StateFlow<Set<String>> = onlinePeerIdsMutable.asStateFlow()

    private val discoveredMutable = MutableStateFlow<List<DiscoveredPeer>>(emptyList())
    val discoveredPeers: StateFlow<List<DiscoveredPeer>> = discoveredMutable.asStateFlow()

    fun onDiscoveredPeer(peer: DiscoveredPeer) {
        synchronized(lock) {
            discoveredMutable.value = (
                discoveredMutable.value.filterNot {
                    it.deviceId.equals(peer.deviceId, ignoreCase = true) ||
                        (it.host == peer.host && it.port == peer.port)
                } + peer
                ).sortedBy { it.name }
        }
    }

    fun onLostDiscoveredPeer(deviceId: String) {
        val lower = deviceId.lowercase()
        synchronized(lock) {
            discoveredMutable.value = discoveredMutable.value.filterNot { it.deviceId.equals(lower, ignoreCase = true) }
            if (routes.remove(lower) != null) {
                publishOnlineLocked()
            }
        }
    }

    fun removeRoutesMatching(leftNetwork: (String) -> Boolean) {
        synchronized(lock) {
            discoveredMutable.value = discoveredMutable.value.filterNot { leftNetwork(it.host) }
            routes.entries.removeIf { leftNetwork(it.value.host) }
            publishOnlineLocked()
        }
    }

    fun clearDiscovered() {
        synchronized(lock) {
            discoveredMutable.value = emptyList()
        }
    }

    fun markOnline(deviceId: String, host: String, port: Int, fromMdns: Boolean = false): Long? {
        val lower = deviceId.lowercase()
        synchronized(lock) {
            // 查询数据库期间可能已换网，旧的发现回调不能恢复已删除的地址。
            if (fromMdns && discoveredMutable.value.none {
                    it.deviceId.equals(deviceId, ignoreCase = true) && it.host == host && it.port == port
                }) return null
            val prev = routes[lower]
            val nextGen = (prev?.generation ?: 0L) + 1L
            val keepMdns = fromMdns || (prev?.fromMdns == true && prev.host == host && prev.port == port)
            routes[lower] = ActiveLanRoute(nextGen, host, port, keepMdns, System.currentTimeMillis())
            publishOnlineLocked()
            return nextGen
        }
    }

    fun markOffline(deviceId: String, expected: Pair<String, Int>? = null) {
        val lower = deviceId.lowercase()
        synchronized(lock) {
            if (expected != null && endpointFor(lower) != expected) return
            if (routes.remove(lower) != null) {
                publishOnlineLocked()
            }
        }
    }

    /** 列出超过 ttlMs 未续期的非 mDNS 入站路由（不立即删除），供上层亮屏时做轻量 /lan/v3/health 探活。 */
    fun expiredInboundRoutes(ttlMs: Long = 120_000L): List<Pair<String, ActiveLanRoute>> {
        val now = System.currentTimeMillis()
        synchronized(lock) {
            return routes.entries
                .filter { !it.value.fromMdns && now - it.value.verifiedAtMs > ttlMs }
                .map { it.key to it.value }
        }
    }

    /** 探活通过后刷新已有路由的 verifiedAtMs，避免在同 Wi-Fi 存活对端每 120s 误判离线。 */
    fun renewInboundRoute(deviceId: String): Boolean {
        val lower = deviceId.lowercase()
        synchronized(lock) {
            val prev = routes[lower] ?: return false
            routes[lower] = prev.copy(verifiedAtMs = System.currentTimeMillis())
            return true
        }
    }

    /** 主动清理超过 ttlMs 未续期的非 mDNS 入站路由；mDNS 路由按发现/丢失事件驱动不受此 TTL 限制。 */
    fun pruneExpiredInboundRoutes(ttlMs: Long = 120_000L): Boolean {
        val now = System.currentTimeMillis()
        synchronized(lock) {
            var changed = false
            val it = routes.entries.iterator()
            while (it.hasNext()) {
                val entry = it.next().value
                if (!entry.fromMdns && now - entry.verifiedAtMs > ttlMs) {
                    it.remove()
                    changed = true
                }
            }
            if (changed) publishOnlineLocked()
            return changed
        }
    }

    fun clearAllOnline() {
        synchronized(lock) {
            routes.clear()
            memberEntityCapable.clear()
            discoveredMutable.value = emptyList()
            publishOnlineLocked()
        }
    }

    fun endpointFor(deviceId: String): Pair<String, Int>? {
        val r = routes[deviceId.lowercase()] ?: return null
        return r.host to r.port
    }

    fun isOnline(deviceId: String): Boolean = routes.containsKey(deviceId.lowercase())

    private fun publishOnlineLocked() {
        onlinePeerIdsMutable.value = routes.keys.toSet()
    }
}
