import Foundation
import Network

/// 局域网设备与路由单一真相源（严禁把数据库里的历史 lan_host/lan_port 误当在线态）。
@MainActor
final class PeerDirectory {
    private enum RouteSource {
        case mdns
        case inboundVerified(Date)
    }

    private struct RouteEntry {
        var device: NearbyLanDevice
        var source: RouteSource
    }

    private var entries: [String: RouteEntry] = [:]
    private var memberEntityCapable: [String: Bool] = [:]
    private(set) var lanPeers: [SyncPeer] = []
    private(set) var nearbyDevices: [NearbyLanDevice] = []

    func setMemberEntityCapable(_ capable: Bool, for peerId: String) {
        memberEntityCapable[peerId.lowercased()] = capable
    }

    func supportsMemberEntity(for peerId: String) -> Bool {
        memberEntityCapable[peerId.lowercased()] == true
    }

    var onlinePeerIds: Set<String> {
        Set(entries.keys)
    }

    var routedPeerIds: [String] {
        Array(entries.keys)
    }

    var allRoutes: [NearbyLanDevice] {
        entries.values.map(\.device)
    }

    func route(for peerId: String) -> NearbyLanDevice? {
        entries[peerId.lowercased()]?.device
    }

    /// 以最新 mDNS 扫描结果收敛在线路由表：下线设备立即逐出，仅保留近期经入站实测验证的直连路由。
    func applyBrowseResults(
        _ results: Set<NWBrowser.Result>,
        localDeviceId: String,
        activeSpaceId: String,
        activePeersById: [String: StoredSyncPeer]
    ) -> (newlyOnlinePeerIds: [String], changed: Bool) {
        let prevOnline = onlinePeerIds
        var foundById: [String: NearbyLanDevice] = [:]
        var mdnsSameSpaceIds = Set<String>()

        for r in results {
            guard case .bonjour(let txt) = r.metadata else { continue }
            guard txt["v"] == "\(ProtocolV3.protocolVersion)",
                  let did = txt["did"]?.lowercased(), did != localDeviceId,
                  let sid = txt["sid"]?.lowercased(),
                  let portStr = txt["port"], let port = Int(portStr), (1...65535).contains(port) else { continue }
            let name = txt["name"] ?? "PurePaste 设备"
            let plat = txt["plat"] ?? "unknown"
            let same = (sid == activeSpaceId)
            let paired = activePeersById[did]
            let dev = NearbyLanDevice(
                deviceId: did, deviceName: name, platform: plat, spaceId: sid,
                port: port, isSameSpace: same, endpoint: r.endpoint,
                tlsSPKIPin: paired?.tlsSPKISHA256
            )
            foundById[did] = dev
            if same, paired != nil {
                mdnsSameSpaceIds.insert(did)
                // 同端口下保留已解析直连 .hostPort，防止 Bonjour 周期回调把 .hostPort 覆回 .service 拆散 Keep-Alive 连接池
                var effectiveDev = dev
                if let existing = entries[did],
                   case .hostPort = existing.device.endpoint,
                   existing.device.port == port {
                    effectiveDev = NearbyLanDevice(
                        deviceId: did, deviceName: name, platform: plat, spaceId: sid,
                        port: port, isSameSpace: same, endpoint: existing.device.endpoint,
                        tlsSPKIPin: paired?.tlsSPKISHA256
                    )
                }
                entries[did] = RouteEntry(device: effectiveDev, source: .mdns)
            }
        }

        // 逐出已从 mDNS 消失的设备（允许近期 120s 内有经实测入站验证的跨子网/热点设备继续存活）
        let now = Date()
        for (pid, entry) in entries {
            if activePeersById[pid] == nil {
                entries.removeValue(forKey: pid)
                continue
            }
            if !mdnsSameSpaceIds.contains(pid) {
                switch entry.source {
                case .mdns:
                    entries.removeValue(forKey: pid)
                case .inboundVerified(let verifiedAt):
                    if now.timeIntervalSince(verifiedAt) > 120 {
                        entries.removeValue(forKey: pid)
                    }
                }
            }
        }

        nearbyDevices = foundById.values.sorted { $0.deviceName < $1.deviceName }
        rebuildLanPeers(activePeersById: activePeersById)

        let nextOnline = onlinePeerIds
        let newlyOnline = Array(nextOnline.subtracting(prevOnline))
        return (newlyOnline, nextOnline != prevOnline)
    }

    /// 收到对端经 mTLS+HMAC 认证且携带 `X-Lan-Port` 监听端口的入站请求时，刷新其实测路由并标为在线。
    /// 返回 `(newlyOnline, endpointChanged)`，调用方仅在路由变更或离线恢复时取消旧拨号/触发同步泵，避免打断同路由健康连接。
    @discardableResult
    func refreshVerifiedInboundRoute(
        peer: StoredSyncPeer,
        spaceId: String,
        host: NWEndpoint.Host,
        advertisedLanPort: Int
    ) -> (newlyOnline: Bool, endpointChanged: Bool) {
        guard (1...65535).contains(advertisedLanPort),
              let nwPort = NWEndpoint.Port(rawValue: UInt16(advertisedLanPort)) else { return (false, false) }
        let hostText = "\(host)"
        let prev = entries[peer.deviceId]
        let newlyOnline = (prev == nil)
        let prevHost = prev.flatMap { Self.hostString(from: $0.device.endpoint) }
        let endpointChanged = !newlyOnline && prevHost != nil && (prevHost != hostText || prev?.device.port != advertisedLanPort)
        // 若此前已由 mDNS 发现则保留 .mdns 来源（退网立即可感知），同时升级为已解析直连 hostPort 加速复拨
        let nextSource: RouteSource
        if let prev, case .mdns = prev.source {
            nextSource = .mdns
        } else {
            nextSource = .inboundVerified(Date())
        }
        let dev = NearbyLanDevice(
            deviceId: peer.deviceId,
            deviceName: peer.deviceName,
            platform: peer.platform,
            spaceId: spaceId,
            port: advertisedLanPort,
            isSameSpace: true,
            endpoint: .hostPort(host: host, port: nwPort),
            tlsSPKIPin: peer.tlsSPKISHA256
        )
        entries[peer.deviceId] = RouteEntry(device: dev, source: nextSource)
        upsertOnlinePeerRow(
            deviceId: peer.deviceId, name: peer.deviceName, platform: peer.platform,
            host: hostText, port: advertisedLanPort
        )
        return (newlyOnline, endpointChanged)
    }

    /// 当已有有效 mDNS 或入站路由时刷新在线保活时间，不伪造未验证端口。
    func touchOnlinePeer(_ peer: StoredSyncPeer) {
        if var entry = entries[peer.deviceId] {
            if case .inboundVerified = entry.source {
                entry.source = .inboundVerified(Date())
                entries[peer.deviceId] = entry
            }
            upsertOnlinePeerRow(
                deviceId: peer.deviceId, name: peer.deviceName, platform: peer.platform,
                host: Self.hostString(from: entry.device.endpoint) ?? peer.lanHost,
                port: entry.device.port
            )
        }
    }

    /// 返回尚未从 `.service(...)` 解析为 `.hostPort(...)` 的同空间已配对设备，供后台异步直解并晋升。
    func unresolvedMDNSPeers() -> [NearbyLanDevice] {
        entries.values.compactMap { entry in
            guard case .service = entry.device.endpoint else { return nil }
            return entry.device
        }
    }

    /// 将 `.service(...)` 端点升级为已解析的直连 `.hostPort(...)`，保留 `.mdns` 退网感知来源并刷新在线展示列表。
    @discardableResult
    func promoteResolvedEndpoint(
        peerId: String,
        host: NWEndpoint.Host,
        port: Int,
        activePeersById: [String: StoredSyncPeer]
    ) -> Bool {
        let lower = peerId.lowercased()
        guard var entry = entries[lower],
              (1...65535).contains(port),
              let nwPort = NWEndpoint.Port(rawValue: UInt16(port)) else { return false }
        let hostText = "\(host)"
        if let prevHost = Self.hostString(from: entry.device.endpoint),
           prevHost == hostText, entry.device.port == port {
            return false
        }
        let dev = entry.device
        let upgraded = NearbyLanDevice(
            deviceId: dev.deviceId,
            deviceName: dev.deviceName,
            platform: dev.platform,
            spaceId: dev.spaceId,
            port: port,
            isSameSpace: dev.isSameSpace,
            endpoint: .hostPort(host: host, port: nwPort),
            tlsSPKIPin: activePeersById[lower]?.tlsSPKISHA256 ?? dev.tlsSPKIPin
        )
        entry.device = upgraded
        entries[lower] = entry
        if let idx = nearbyDevices.firstIndex(where: { $0.deviceId == lower }) {
            nearbyDevices[idx] = upgraded
        }
        rebuildLanPeers(activePeersById: activePeersById)
        return true
    }

    /// 返回接近或超过 TTL（默认 90s 起即进入探活续期窗口）的非 mDNS 入站实测路由，避免 120s 时误驱逐在线跨子网/热点设备。
    func inboundRoutesNeedingRenewal(renewAfterSeconds: TimeInterval = 90) -> [NearbyLanDevice] {
        let now = Date()
        return entries.values.compactMap { entry in
            guard case .inboundVerified(let verifiedAt) = entry.source,
                  now.timeIntervalSince(verifiedAt) >= renewAfterSeconds else { return nil }
            return entry.device
        }
    }

    /// 对通过 `/lan/v3/health` 探活的入站实测路由续期 `verifiedAt = Date()`。
    func renewInboundRoute(_ peerId: String) {
        let lower = peerId.lowercased()
        guard var entry = entries[lower], case .inboundVerified = entry.source else { return }
        entry.source = .inboundVerified(Date())
        entries[lower] = entry
        if let idx = lanPeers.firstIndex(where: { $0.deviceId == lower }) {
            let old = lanPeers[idx]
            lanPeers[idx] = SyncPeer(
                deviceId: old.deviceId, deviceName: old.deviceName, platform: old.platform,
                lanHost: old.lanHost, lanPort: old.lanPort, isOnline: true, lastSeenAt: Date()
            )
        }
    }

    /// 定时主动驱逐超过 120s TTL 的非 mDNS 入站路由（热点/跨子网直连），返回是否有在线集合变化。
    func pruneExpiredInboundRoutes(ttlSeconds: TimeInterval = 120) -> Bool {
        let now = Date()
        var expiredIds: [String] = []
        for (pid, entry) in entries {
            if case .inboundVerified(let verifiedAt) = entry.source,
               now.timeIntervalSince(verifiedAt) > ttlSeconds {
                expiredIds.append(pid)
            }
        }
        guard !expiredIds.isEmpty else { return false }
        for pid in expiredIds {
            entries.removeValue(forKey: pid)
            lanPeers.removeAll { $0.deviceId == pid }
        }
        return true
    }

    /// 同步刷新内存在线列表与已发现设备列表中的对端显示名。
    @discardableResult
    func updatePeerDeviceName(deviceId: String, name: String) -> Bool {
        let lower = deviceId.lowercased()
        let trimmed = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(80))
        guard !trimmed.isEmpty else { return false }
        var changed = false
        if var entry = entries[lower], entry.device.deviceName != trimmed {
            let old = entry.device
            entry.device = NearbyLanDevice(
                deviceId: old.deviceId, deviceName: trimmed, platform: old.platform,
                spaceId: old.spaceId, port: old.port, isSameSpace: old.isSameSpace,
                endpoint: old.endpoint, tlsSPKIPin: old.tlsSPKIPin
            )
            entries[lower] = entry
            changed = true
        }
        if let idx = lanPeers.firstIndex(where: { $0.deviceId == lower }), lanPeers[idx].deviceName != trimmed {
            let old = lanPeers[idx]
            lanPeers[idx] = SyncPeer(
                deviceId: old.deviceId, deviceName: trimmed, platform: old.platform,
                lanHost: old.lanHost, lanPort: old.lanPort, isOnline: old.isOnline, lastSeenAt: old.lastSeenAt
            )
            lanPeers.sort { $0.deviceName < $1.deviceName }
            changed = true
        }
        if let idx = nearbyDevices.firstIndex(where: { $0.deviceId == lower }), nearbyDevices[idx].deviceName != trimmed {
            let old = nearbyDevices[idx]
            nearbyDevices[idx] = NearbyLanDevice(
                deviceId: old.deviceId, deviceName: trimmed, platform: old.platform,
                spaceId: old.spaceId, port: old.port, isSameSpace: old.isSameSpace,
                endpoint: old.endpoint, tlsSPKIPin: old.tlsSPKIPin
            )
            nearbyDevices.sort { $0.deviceName < $1.deviceName }
            changed = true
        }
        return changed
    }

    /// LAN 拨号/请求失败或设备撤销时立即置离线，消除卡片图标虚绿。
    func markPeerOffline(_ peerId: String) {
        let lower = peerId.lowercased()
        entries.removeValue(forKey: lower)
        lanPeers.removeAll { $0.deviceId == lower }
    }

    func clearAll() {
        entries = [:]
        memberEntityCapable = [:]
        lanPeers = []
        nearbyDevices = []
    }

    private func rebuildLanPeers(activePeersById: [String: StoredSyncPeer]) {
        let now = Date()
        lanPeers = entries.values.compactMap { entry in
            let dev = entry.device
            let stored = activePeersById[dev.deviceId]
            return SyncPeer(
                deviceId: dev.deviceId,
                deviceName: stored?.deviceName ?? dev.deviceName,
                platform: stored?.platform ?? dev.platform,
                lanHost: Self.hostString(from: dev.endpoint) ?? stored?.lanHost,
                lanPort: dev.port,
                isOnline: true,
                lastSeenAt: now
            )
        }.sorted { $0.deviceName < $1.deviceName }
    }

    private func upsertOnlinePeerRow(deviceId: String, name: String, platform: String, host: String?, port: Int?) {
        let row = SyncPeer(
            deviceId: deviceId, deviceName: name, platform: platform,
            lanHost: host, lanPort: port, isOnline: true, lastSeenAt: Date()
        )
        if let idx = lanPeers.firstIndex(where: { $0.deviceId == deviceId }) {
            lanPeers[idx] = row
        } else {
            lanPeers.append(row)
        }
    }

    nonisolated static func hostString(from endpoint: NWEndpoint) -> String? {
        if case .hostPort(let host, _) = endpoint {
            return "\(host)"
        }
        return nil
    }
}
