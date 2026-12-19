package com.purepaste.app.sync

import android.content.Context
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import java.net.Inet4Address
import java.net.InetAddress
import java.net.NetworkInterface
import java.util.Collections

/** Android 物理局域网与热点 SoftAP 网卡识别工具（剔除蜂窝 rmnet、虚拟 nif / tun / VPN 等接口）。 */
internal object LanInterfaceClassifier {
    private val WLAN_REGEX = Regex("^wlan\\d+$")
    private val AP_REGEX = Regex("^ap\\d+$")
    private val ETH_REGEX = Regex("^eth\\d+$")

    fun isHotspotInterfaceName(name: String): Boolean {
        val lower = name.lowercase()
        return WLAN_REGEX.matches(lower) ||
            AP_REGEX.matches(lower) ||
            lower.startsWith("ap_br_wlan") ||
            lower.startsWith("softap") ||
            lower.startsWith("swlan") ||
            lower.startsWith("wifi-ap")
    }

    fun isPhysicalLanInterfaceName(name: String): Boolean {
        val lower = name.lowercase()
        return isHotspotInterfaceName(lower) || ETH_REGEX.matches(lower)
    }

    data class LocalIpv4Subnet(
        val interfaceName: String,
        val ip: String,
        val addressBytes: ByteArray,
        val prefixLength: Int,
        val networkInterface: NetworkInterface,
    ) {
        fun contains(candidateHost: String): Boolean {
            if (prefixLength <= 0 || prefixLength > 32) return false
            val candidate = runCatching { InetAddress.getByName(candidateHost) }.getOrNull() as? Inet4Address ?: return false
            val mask = if (prefixLength == 32) -1 else (-1 shl (32 - prefixLength))
            return (ipv4ToInt(addressBytes) and mask) == (ipv4ToInt(candidate.address) and mask)
        }

        private fun ipv4ToInt(b: ByteArray): Int =
            ((b[0].toInt() and 0xFF) shl 24) or
                ((b[1].toInt() and 0xFF) shl 16) or
                ((b[2].toInt() and 0xFF) shl 8) or
                (b[3].toInt() and 0xFF)
    }

    /** 枚举当前活跃的物理 Wi-Fi / 热点 / 有线 IPv4 子网（彻底排除 rmnet 蜂窝私网与 nif / tun 等虚拟网卡）。 */
    fun activePhysicalIpv4Subnets(): List<LocalIpv4Subnet> {
        val out = mutableListOf<LocalIpv4Subnet>()
        val ifaces = runCatching { Collections.list(NetworkInterface.getNetworkInterfaces()) }.getOrDefault(emptyList())
        for (iface in ifaces) {
            val up = runCatching { iface.isUp && !iface.isLoopback && !iface.isVirtual }.getOrDefault(false)
            if (!up || !isPhysicalLanInterfaceName(iface.name)) continue
            for (ia in iface.interfaceAddresses) {
                val addr = ia.address as? Inet4Address ?: continue
                if (addr.isLoopbackAddress || addr.isLinkLocalAddress || !addr.isSiteLocalAddress) continue
                val ip = addr.hostAddress ?: continue
                out += LocalIpv4Subnet(iface.name, ip, addr.address, ia.networkPrefixLength.toInt().coerceIn(1, 32), iface)
            }
        }
        return out
    }

    /** 优先返回物理 Wi-Fi / 热点 / 有线 IPv4，供配对二维码与本机展示使用，绝不误选 rmnet 蜂窝地址。 */
    fun preferredLanIpv4(): String? = activePhysicalIpv4Subnets().firstOrNull()?.ip

    /** 返回当前 Wi-Fi / 有线客户端网络的默认 IPv4 网关列表（供手机连别人热点时 1-RTT 直连探测）。 */
    fun defaultLanIpv4Gateways(context: Context, subnets: List<LocalIpv4Subnet>): List<String> {
        val cm = context.getSystemService(ConnectivityManager::class.java) ?: return emptyList()
        val result = linkedSetOf<String>()
        @Suppress("DEPRECATION")
        for (net in cm.allNetworks) {
            val caps = cm.getNetworkCapabilities(net) ?: continue
            if (!caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) &&
                !caps.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET)
            ) {
                continue
            }
            val lp = cm.getLinkProperties(net) ?: continue
            val active = subnets.filter { subnet ->
                subnet.interfaceName == lp.interfaceName && lp.linkAddresses.any { it.address.hostAddress == subnet.ip }
            }
            for (route in lp.routes) {
                if (!route.isDefaultRoute) continue
                val gw = route.gateway as? Inet4Address ?: continue
                if (gw.isLoopbackAddress || gw.isLinkLocalAddress || gw.isAnyLocalAddress) continue
                val host = gw.hostAddress ?: continue
                if (active.any { it.contains(host) }) result.add(host)
            }
        }
        return result.toList()
    }

    /** 规范化并校验点分十进制 IPv4 地址（剥离 ::ffff: 前缀与作用域后缀）。 */
    fun normalizeIpv4Host(raw: String?): String? {
        if (raw.isNullOrBlank()) return null
        val stripped = raw.trim().removePrefix("::ffff:").substringBefore('%')
        val parts = stripped.split('.')
        if (parts.size != 4) return null
        return if (parts.all { it.toIntOrNull() in 0..255 }) stripped else null
    }

    /** 物理局域网/热点接口快照指纹，用于按真实网卡变动精准重启 NsdManager，避免无意义的重复注销/注册。 */
    fun networkFingerprint(context: Context, subnets: List<LocalIpv4Subnet>): String {
        val ifaces = subnets.map { "${it.interfaceName}:${it.ip}/${it.prefixLength}" }.sorted().joinToString(",")
        val gws = defaultLanIpv4Gateways(context, subnets).sorted().joinToString(",")
        return "$ifaces|$gws"
    }
}
