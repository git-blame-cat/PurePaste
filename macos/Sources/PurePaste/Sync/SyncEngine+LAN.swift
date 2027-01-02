import CryptoKit
import Foundation
import Network

// MARK: - LAN v3 服务端、mDNS 发现与双向多页 HTTP/1.1 Keep-Alive mTLS 同步

extension SyncEngine {
    func startLAN() {
        stopLAN()
        let gen = lanGeneration
        let server = LANHTTPServer(
            deviceId: deviceId, deviceName: deviceName, spaceId: activeSpaceId, identity: identity,
            handler: { [weak self] req in
                guard let self else {
                    return .json(status: .serviceUnavailable, body: ProtocolV3.protocolError(code: "engine_stopped", message: "同步引擎已停止"))
                }
                return await self.handleLANRequest(req, serverGeneration: gen)
            },
            ready: { [weak self] port in
                Task { @MainActor in
                    guard let self, self.lanGeneration == gen else { return }
                    self.localLanPort = port
                    self.lanStatusText = "局域网在线 · TLS 端口 \(port) · Protocol v3"
                }
            },
            inbound: { [weak self] peerId in
                Task { @MainActor in
                    guard let self, self.lanGeneration == gen else { return }
                    if let peer = self.db.listSyncPeers(includeRevoked: false).first(where: { $0.deviceId == peerId }) {
                        self.peerDirectory.touchOnlinePeer(peer)
                        self.publishPeerDirectoryState()
                    }
                }
            },
            cancelOutboundDial: { _ in
                // 仅在实测路由 (host, port) 实际变化时取消旧拨号（见 handleLANRequest），绝不打断同路由健康在途同步与 Keep-Alive 连接池
            }
        )
        do {
            try server.start(preferredPort: SyncCrypto.stableLanPort(deviceId: deviceId))
            lanServer = server
        } catch {
            lanStatusText = "TLS 监听失败：\(error.localizedDescription)"
        }
        lanSubnets = Self.activeIPv4Subnets()
        startBrowser()
        probeOfflinePairedPeers()
        peerSweepTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(30))
                guard !Task.isCancelled, let self, self.lanGeneration == gen else { break }
                await self.renewOrPruneInboundRoutes(generation: gen)
                guard !Task.isCancelled, self.lanGeneration == gen else { break }
                self.probeOfflinePairedPeers()
            }
        }
    }

    func handleLANNetworkChanged(_ current: [LocalIPv4Subnet]) {
        let s = settingsProvider()
        guard s.syncEnabled, s.lanEnabled, browser != nil, current != lanSubnets else { return }
        let previous = lanSubnets
        lanSubnets = current
        cancelPeerProbes()

        // 仅移除已经离开的直连网段，保留其他网卡及经认证的跨网段连接。
        for route in peerDirectory.allRoutes {
            guard let endpoint = PeerDirectory.hostString(from: route.endpoint),
                  let host = endpoint.split(separator: "%").first.map(String.init),
                  Self.isIPv4InSubnets(host, subnets: previous),
                  !Self.isIPv4InSubnets(host, subnets: current) else { continue }
            lanClient.cancelOutstandingRequests(for: route.deviceId)
            peerDirectory.markPeerOffline(route.deviceId)
        }
        publishPeerDirectoryState()
        startBrowser()
        probeOfflinePairedPeers()
    }

    private func cancelPeerProbes() {
        for task in peerProbes.values { task.cancel() }
        peerProbes.removeAll()
    }

    func probeOfflinePairedPeers(targetPeerId: String? = nil) {
        let s = settingsProvider()
        guard s.syncEnabled, s.lanEnabled, !lanSubnets.isEmpty, peerProbes[targetPeerId] == nil else { return }
        peerProbes[targetPeerId] = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            await self.runPeerProbe(targetPeerId: targetPeerId)
            // 被取消的旧任务不能清除新网络刚启动的任务。
            if !Task.isCancelled { self.peerProbes[targetPeerId] = nil }
        }
    }

    private func runPeerProbe(targetPeerId: String?) async {
        let onlineIds = peerDirectory.onlinePeerIds
        let lowerTarget = targetPeerId?.lowercased()
        let offlinePeers = db.listSyncPeers(includeRevoked: false).filter { peer in
            !onlineIds.contains(peer.deviceId) && (lowerTarget == nil || peer.deviceId == lowerTarget)
        }
        guard !offlinePeers.isEmpty else { return }

        let subnets = lanSubnets
        let gateways = subnets.compactMap(\.gateway)
        let localIPs = Set(subnets.map(\.ip))

        let client = lanClient
        struct ProbeHit: Sendable {
            let peer: StoredSyncPeer
            let host: String
            let port: Int
            let deviceName: String?
        }

        let hits: [ProbeHit] = await withTaskGroup(of: ProbeHit?.self) { group in
            for peer in offlinePeers {
                var candidates: [(String, Int)] = []
                var seen = Set<String>()
                let stablePort = Int(SyncCrypto.stableLanPort(deviceId: peer.deviceId))
                let primaryPort = peer.lanPort.flatMap { (1...65535).contains($0) ? $0 : nil } ?? stablePort
                func addCandidate(_ host: String, _ port: Int) {
                    guard !host.isEmpty, !localIPs.contains(host), (1...65535).contains(port) else { return }
                    let key = "\(host):\(port)"
                    if seen.insert(key).inserted { candidates.append((host, port)) }
                }
                // 1. 优先探测默认 IPv4 网关（手机热点 / Windows 热点 / USB 共享 1-RTT 必中）
                for gw in gateways {
                    addCandidate(gw, primaryPort)
                    if stablePort != primaryPort { addCandidate(gw, stablePort) }
                }
                // 2. 再探测处于本机当前活跃子网内的历史 IP（解决企业/酒店 Wi-Fi 禁用 mDNS 组播）
                if let saved = peer.lanHost?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !saved.isEmpty,
                   Self.isIPv4InSubnets(saved, subnets: subnets) {
                    addCandidate(saved, primaryPort)
                }
                guard !candidates.isEmpty else { continue }

                group.addTask {
                    for (host, port) in candidates {
                        guard !Task.isCancelled,
                              let nwPort = NWEndpoint.Port(rawValue: UInt16(port)) else { continue }
                        do {
                            let resp = try await client.send(
                                endpoint: .hostPort(host: .init(host), port: nwPort),
                                peerId: peer.deviceId,
                                pinnedSPKI: peer.tlsSPKISHA256,
                                method: .GET,
                                pathAndQuery: "/lan/v3/health",
                                headers: [],
                                body: Data(),
                                timeoutSeconds: 2
                            )
                            guard resp.status == .ok,
                                  let json = try? JSONSerialization.jsonObject(with: resp.body) as? [String: Any],
                                  let respDid = (json["device_id"] as? String)?.lowercased(),
                                  respDid == peer.deviceId else { continue }
                            let respName = (json["device_name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                            return ProbeHit(peer: peer, host: host, port: port, deviceName: respName)
                        } catch is CancellationError {
                            return nil
                        } catch {
                            continue
                        }
                    }
                    return nil
                }
            }
            var found: [ProbeHit] = []
            for await hit in group {
                if let hit { found.append(hit) }
            }
            return found
        }

        guard !Task.isCancelled, !hits.isEmpty else { return }
        var anyPromoted = false
        for hit in hits {
            guard !peerDirectory.onlinePeerIds.contains(hit.peer.deviceId) else { continue }
            if let name = hit.deviceName, !name.isEmpty {
                applyPeerDeviceNameIfChanged(deviceId: hit.peer.deviceId, name: name)
            }
            let transition = peerDirectory.refreshVerifiedInboundRoute(
                peer: hit.peer,
                spaceId: activeSpaceId,
                host: NWEndpoint.Host(hit.host),
                advertisedLanPort: hit.port
            )
            if transition.newlyOnline || transition.endpointChanged {
                anyPromoted = true
                lastPeerRoutePersistAt[hit.peer.deviceId] = Date()
                try? db.refreshPeerRoute(deviceId: hit.peer.deviceId, host: hit.host, port: hit.port)
            }
        }
        if anyPromoted {
            publishPeerDirectoryState()
            scheduleLanPump()
        }
    }

    /// 针对接近或超过 120s TTL 的入站实测路由先发 1 次轻量 `/lan/v3/health`（2s 超时）续期；仅在真实不可达时置离线。
    private func renewOrPruneInboundRoutes(generation: UInt64) async {
        let candidates = peerDirectory.inboundRoutesNeedingRenewal(renewAfterSeconds: 90)
        var changed = false
        if !candidates.isEmpty {
            let activePeersById = Dictionary(uniqueKeysWithValues: db.listSyncPeers(includeRevoked: false).map { ($0.deviceId, $0) })
            for dev in candidates {
                guard !Task.isCancelled, lanGeneration == generation else { return }
                let pin = dev.tlsSPKIPin ?? activePeersById[dev.deviceId]?.tlsSPKISHA256
                do {
                    let resp = try await lanClient.send(
                        endpoint: dev.endpoint,
                        peerId: dev.deviceId,
                        pinnedSPKI: pin,
                        method: .GET,
                        pathAndQuery: "/lan/v3/health",
                        headers: [],
                        body: Data(),
                        timeoutSeconds: 2
                    )
                    guard lanGeneration == generation else { return }
                    guard peerDirectory.route(for: dev.deviceId)?.endpoint == dev.endpoint else { continue }
                    if resp.status == .ok {
                        peerDirectory.renewInboundRoute(dev.deviceId)
                    } else {
                        peerDirectory.markPeerOffline(dev.deviceId)
                        changed = true
                    }
                } catch is CancellationError {
                    continue
                } catch {
                    guard lanGeneration == generation else { return }
                    guard peerDirectory.route(for: dev.deviceId)?.endpoint == dev.endpoint else { continue }
                    peerDirectory.markPeerOffline(dev.deviceId)
                    changed = true
                }
            }
        }
        if peerDirectory.pruneExpiredInboundRoutes() {
            changed = true
        }
        if changed {
            publishPeerDirectoryState()
        }
    }

    func stopLAN() {
        lanGeneration &+= 1
        cancelPeerProbes()
        lanSubnets = []
        resolvingPeerIds.removeAll()
        peerSweepTask?.cancel(); peerSweepTask = nil
        browser?.cancel(); browser = nil
        lastBrowseResults = []
        lanScanning = false
        lanServer?.stop(); lanServer = nil
        for pid in peerDirectory.routedPeerIds { lanClient.cancelOutstandingRequests(for: pid) }
        peerDirectory.clearAll()
        publishPeerDirectoryState(notifyIfOnlineChanged: false)
    }

    func startBrowser() {
        browser?.cancel()
        lastBrowseResults = []
        resolvingPeerIds.removeAll()
        let params = NWParameters()
        params.includePeerToPeer = false
        let b = NWBrowser(for: .bonjourWithTXTRecord(type: "_purepaste._tcp", domain: "local."), using: params)
        lanScanning = true
        b.browseResultsChangedHandler = { [weak self, weak b] results, _ in
            Task { @MainActor in
                guard let self, let b, self.browser === b else { return }
                self.handleBrowseResults(results)
            }
        }
        b.start(queue: .global(qos: .utility))
        browser = b
    }

    func handleBrowseResults(_ results: Set<NWBrowser.Result>) {
        lastBrowseResults = results
        var activePeersById = Dictionary(uniqueKeysWithValues: db.listSyncPeers(includeRevoked: false).map { ($0.deviceId, $0) })
        // mDNS TXT 广播的设备名即最新权威名，发现同空间已配对设备改名后立即刷库
        var anyNameChanged = false
        for r in results {
            guard case .bonjour(let txt) = r.metadata,
                  txt["v"] == "\(ProtocolV3.protocolVersion)",
                  let did = txt["did"]?.lowercased(), did != deviceId,
                  txt["sid"]?.lowercased() == activeSpaceId,
                  let name = txt["name"],
                  let peer = activePeersById[did],
                  peer.deviceName != name else { continue }
            if db.updatePeerDeviceName(deviceId: did, deviceName: name) {
                anyNameChanged = true
            }
        }
        if anyNameChanged {
            activePeersById = Dictionary(uniqueKeysWithValues: db.listSyncPeers(includeRevoked: false).map { ($0.deviceId, $0) })
        }
        let (newlyOnline, _) = peerDirectory.applyBrowseResults(
            results, localDeviceId: deviceId, activeSpaceId: activeSpaceId, activePeersById: activePeersById
        )
        publishPeerDirectoryState()
        if anyNameChanged {
            onSyncStatusChanged?()
        }

        // 后台将仍为 `.service(...)` 的同空间已配对设备直解为 IPv4 `.hostPort`，持久化实测路由并唤醒同步泵
        guard let browser else { return }
        for dev in peerDirectory.unresolvedMDNSPeers() {
            guard !resolvingPeerIds.contains(dev.deviceId) else { continue }
            resolvingPeerIds.insert(dev.deviceId)
            Task { [weak self, weak browser] in
                let resolved = try? await LANServiceResolver.resolve(dev.endpoint, timeoutSeconds: 2.5)
                await MainActor.run {
                    guard let self, let browser, self.browser === browser else { return }
                    self.resolvingPeerIds.remove(dev.deviceId)
                    guard let resolved,
                          case .hostPort(let host, let nwPort) = resolved else { return }
                    let effectivePort = dev.port > 0 ? dev.port : Int(nwPort.rawValue)
                    let peersById = Dictionary(uniqueKeysWithValues: self.db.listSyncPeers(includeRevoked: false).map { ($0.deviceId, $0) })
                    if self.peerDirectory.promoteResolvedEndpoint(
                        peerId: dev.deviceId,
                        host: host,
                        port: effectivePort,
                        activePeersById: peersById
                    ) {
                        try? self.db.refreshPeerRoute(deviceId: dev.deviceId, host: "\(host)", port: effectivePort)
                        self.publishPeerDirectoryState()
                        self.scheduleSyncPump()
                    }
                }
            }
        }

        // 严格边沿触发：仅在有设备从离线跃迁为在线，或存在待补发配对 confirm 时唤醒同步泵
        if !newlyOnline.isEmpty || db.loadPendingPairConfirm() != nil {
            scheduleSyncPump()
        }
    }

    func handleLANRequest(_ req: LANHTTPRequest, serverGeneration: UInt64) async -> LANHTTPResponse {
        guard serverGeneration == lanGeneration else {
            return .json(status: .serviceUnavailable, body: ProtocolV3.protocolError(code: "engine_restarting", message: "服务正在重启"))
        }
        let rawURI = req.head.uri
        let path = rawURI.split(separator: "?", maxSplits: 1).first.map(String.init) ?? rawURI

        // 硬拒绝旧版 v1 / v2
        if path.hasPrefix("/v1") || path.hasPrefix("/v2") || path.hasPrefix("/lan/v1") || path.hasPrefix("/lan/v2") {
            return .json(status: .upgradeRequired, body: ProtocolV3.protocolError(code: "unsupported_protocol_version", message: "请将所有设备升级到 Protocol Suite v3"))
        }
        guard req.head.headers.first(name: "X-PurePaste-Protocol") == "\(ProtocolV3.protocolVersion)" else {
            return .json(status: .upgradeRequired, body: ProtocolV3.protocolError(code: "protocol_version_required", message: "缺少 X-PurePaste-Protocol: 3"))
        }

        // 1. GET /lan/v3/health
        if req.head.method == .GET && path == "/lan/v3/health" {
            let body = (try? JSONSerialization.data(withJSONObject: [
                "protocol_version": ProtocolV3.protocolVersion,
                "crypto_profile": ProtocolV3.cryptoProfile,
                "device_id": deviceId, "device_name": deviceName, "platform": "macos",
                "capabilities": [ProtocolV3.memberEntityCapability: true]
            ])) ?? Data()
            var resp = LANHTTPResponse.json(body: body)
            resp.headers.add(name: ProtocolV3.capabilitiesHeader, value: ProtocolV3.memberEntityCapability)
            return resp
        }

        // 2. 配对路由 /lan/v3/pair/*（强制携带实测 mTLS 客户端证书 SPKI 指纹）
        if req.head.method == .POST && path.hasPrefix("/lan/v3/pair/") {
            return await handleLANPairRequest(path: path, body: req.body, observedClientSPKI: req.tlsPeerPin)
        }

        // 以下路由均要求已配对成员 SPKI Pin + HMAC-SHA256 认证
        let allowPreviousEpochForRotateReplay = (req.head.method == .POST && path == "/lan/v3/key-rotate")
        guard let authPeer = verifyLANMemberAuth(req: req, allowPreviousEpoch: allowPreviousEpochForRotateReplay) else {
            // 跨子网/热点离线设备携带旧代次敲门：若已配对且本机持有匹配的待发轮换计划，仅刷新路由并异步补发 key-rotate，仍拒绝普通数据接口
            if let stalePeer = verifyPendingRotationKnockAuth(req: req) {
                if let portStr = req.head.headers.first(name: "X-Lan-Port"), let port = Int(portStr),
                   (1...65535).contains(port), let ep = req.remoteEndpoint, case .hostPort(let host, _) = ep {
                    _ = peerDirectory.refreshVerifiedInboundRoute(
                        peer: stalePeer, spaceId: activeSpaceId, host: host, advertisedLanPort: port
                    )
                    publishPeerDirectoryState()
                    try? db.refreshPeerRoute(deviceId: stalePeer.deviceId, host: "\(host)", port: port)
                }
                Task { @MainActor [weak self] in
                    await self?.deliverPendingRotationIfNeeded(peerId: stalePeer.deviceId)
                }
                return .json(status: .conflict, body: ProtocolV3.protocolError(code: "key_epoch_mismatch", message: "对端密钥代次已过期，正在补发新密钥"))
            }
            return .json(status: .forbidden, body: ProtocolV3.protocolError(code: "lan_auth_failed", message: "局域网成员证书指纹或签名认证失败"))
        }

        // 仅依据对端显式通告的 X-Lan-Port 监听端口更新实测路由（绝不把入站 TCP 临时源端口写库）
        if let portStr = req.head.headers.first(name: "X-Lan-Port"), let port = Int(portStr),
           (1...65535).contains(port) {
            var routeTransition: (newlyOnline: Bool, endpointChanged: Bool) = (false, false)
            let now = Date()
            let lastSaved = lastPeerRoutePersistAt[authPeer.deviceId]
            let persistIntervalDue = lastSaved == nil || now.timeIntervalSince(lastSaved!) >= 60
            if let ep = req.remoteEndpoint, case .hostPort(let host, _) = ep {
                routeTransition = peerDirectory.refreshVerifiedInboundRoute(
                    peer: authPeer, spaceId: activeSpaceId, host: host, advertisedLanPort: port
                )
                // 分块传输热路径中路由未变且距上次持久化不足 60s 时跳过 SQLite 写盘与 UI 广播
                if routeTransition.newlyOnline || routeTransition.endpointChanged {
                    publishPeerDirectoryState()
                }
                if routeTransition.newlyOnline || routeTransition.endpointChanged || persistIntervalDue {
                    lastPeerRoutePersistAt[authPeer.deviceId] = now
                    try? db.refreshPeerRoute(deviceId: authPeer.deviceId, host: "\(host)", port: port)
                }
            } else if persistIntervalDue {
                lastPeerRoutePersistAt[authPeer.deviceId] = now
                try? db.refreshPeerRoute(deviceId: authPeer.deviceId, host: nil, port: port)
            }
            // 仅当对端 IP/端口实际变化时取消旧地址在途拨号并清理旧连接池
            if routeTransition.endpointChanged {
                lanClient.cancelOutstandingRequests(for: authPeer.deviceId)
            }
            if routeTransition.newlyOnline || routeTransition.endpointChanged {
                let s = settingsProvider()
                let peerCapable = peerDirectory.supportsMemberEntity(for: authPeer.deviceId)
                if !db.pendingPushCandidates(targetId: "peer:\(authPeer.deviceId)", syncSensitive: s.syncSensitive, limit: 1, includeMembers: peerCapable).isEmpty {
                    scheduleSyncPump()
                }
                Task { @MainActor [weak self] in
                    await self?.deliverPendingRotationIfNeeded(peerId: authPeer.deviceId)
                }
            }
        }

        // 3. POST /lan/v3/key-rotate
        if req.head.method == .POST && path == "/lan/v3/key-rotate" {
            return await handleLANKeyRotate(body: req.body, senderId: authPeer.deviceId).authenticated(peerId: authPeer.deviceId)
        }

        // 4. POST /lan/v3/sync（1-RTT 双向交换 + 零 Base64 sync-bundle-v3）
        if req.head.method == .POST && path == "/lan/v3/sync" {
            return await handleLANSync(req: req, peer: authPeer).authenticated(peerId: authPeer.deviceId)
        }

        // 5. POST /lan/v3/acks
        if req.head.method == .POST && path == "/lan/v3/acks" {
            if let decoded = try? JSONDecoder.protocolV3.decode(LANAcksRequest.self, from: req.body) {
                let completedKeys = (try? db.recordTargetAcks(targetId: "peer:\(authPeer.deviceId)", acks: decoded.acks)) ?? []
                for sk in completedKeys {
                    await blobService.completeLanServe(syncKey: sk)
                }
                onSyncStatusChanged?()
                let respBody = (try? JSONSerialization.data(withJSONObject: ["protocol_version": 3, "accepted": decoded.acks.count])) ?? Data()
                return .json(body: respBody).authenticated(peerId: authPeer.deviceId)
            }
            return .json(status: .badRequest, body: ProtocolV3.protocolError(code: "invalid_json", message: "ACK 格式无效"))
        }

        // 6. HEAD / GET /lan/v3/blobs/{blob_id}(/chunks/{index})
        if path.hasPrefix("/lan/v3/blobs/") {
            return await handleLANBlobRequest(method: req.head.method, path: path, peerId: authPeer.deviceId).authenticated(peerId: authPeer.deviceId)
        }

        return .json(status: .notFound, body: ProtocolV3.protocolError(code: "endpoint_not_found", message: "未知 LAN v3 端点"))
    }

    func verifyLANMemberAuth(req: LANHTTPRequest, allowPreviousEpoch: Bool) -> StoredSyncPeer? {
        guard let peerPin = req.tlsPeerPin,
              let devId = req.head.headers.first(name: "X-Device-Id")?.lowercased(),
              let sid = req.head.headers.first(name: "X-Space-Id")?.lowercased(), sid == activeSpaceId,
              let epochStr = req.head.headers.first(name: "X-Key-Epoch"), let reqEpoch = Int(epochStr),
              let tsStr = req.head.headers.first(name: "X-Timestamp"), let ts = Int64(tsStr),
              abs(Int64(Date().timeIntervalSince1970) - ts) <= 30,
              let sig = req.head.headers.first(name: "X-Lan-Signature")?.lowercased() else {
            return nil
        }
        let authKey: SymmetricKey
        if reqEpoch == activeKeyEpoch {
            authKey = keys.lanAuthKey
        } else if allowPreviousEpoch, reqEpoch > 0, reqEpoch < activeKeyEpoch,
                  let oldGroupKey = SyncCrypto.loadGroupKey(spaceId: activeSpaceId, keyEpoch: reqEpoch),
                  let oldDerived = try? SyncCrypto.deriveKeys(groupKey: oldGroupKey, spaceId: activeSpaceId, keyEpoch: reqEpoch) {
            authKey = oldDerived.lanAuthKey
        } else {
            return nil
        }

        let expected = SyncCrypto.lanHmacSignature(
            method: req.head.method.rawValue, pathAndQuery: req.head.uri,
            timestamp: tsStr, deviceId: devId, spaceId: activeSpaceId,
            keyEpoch: reqEpoch, lanAuthKey: authKey
        )
        guard SyncCrypto.secureCompare(Data(expected.utf8), Data(sig.utf8)) else { return nil }
        guard !db.isDeviceActivelyRevoked(devId) else { return nil }

        var peer = db.listSyncPeers(includeRevoked: false).first(where: { $0.deviceId == devId })
        if peer == nil,
           reqEpoch == activeKeyEpoch,
           req.head.method == .POST,
           req.head.uri.split(separator: "?", maxSplits: 1).first == "/lan/v3/sync",
           let rawTicket = req.head.headers.first(name: ProtocolV3.memberTicketHeader)?.trimmingCharacters(in: .whitespacesAndNewlines),
           let ticketBytes = SyncCrypto.strictBase64UrlDecode(rawTicket),
           let ticket = try? JSONDecoder.protocolV3.decode(SignedMemberRecord.self, from: ticketBytes),
           ticket.deviceId.lowercased() == devId,
           SyncCrypto.secureCompare(Data(ticket.tlsSPKISHA256.utf8), Data(peerPin.utf8)),
           let admitted = db.verifyAndApplySignedMember(ticket, allowOverwriteDifferentPin: false) {
            peer = admitted
            _ = try? db.ensureLocalMemberAttestations(keys: keys)
            refreshCachedPairedPeers()
        }
        guard let peer,
              SyncCrypto.secureCompare(Data(peer.tlsSPKISHA256.utf8), Data(peerPin.utf8)) else {
            return nil
        }
        return peer
    }

    /// 校验离线旧代次对端的敲门请求（要求 SPKI Pin 匹配 + 旧代次 HMAC 合法 + 本机存在该对端待补发的轮换计划）。
    private func verifyPendingRotationKnockAuth(req: LANHTTPRequest) -> StoredSyncPeer? {
        guard let plan = db.loadPendingRotationPlan(),
              plan.spaceId == activeSpaceId,
              plan.toEpoch == activeKeyEpoch,
              let devId = req.head.headers.first(name: "X-Device-Id")?.lowercased(),
              plan.pendingPeerIds.contains(devId),
              let epochStr = req.head.headers.first(name: "X-Key-Epoch"),
              Int(epochStr) == plan.fromEpoch else {
            return nil
        }
        return verifyLANMemberAuth(req: req, allowPreviousEpoch: true)
    }

    func handleLANSync(req: LANHTTPRequest, peer: StoredSyncPeer) async -> LANHTTPResponse {
        let ct = req.head.headers.first(name: "Content-Type")
        let reqBody = req.body
        let parsedReq: (LANSyncRequest, [String: Data])
        do {
            parsedReq = try await Task.detached(priority: .userInitiated) {
                try SyncBundleCodec.decodePayload(LANSyncRequest.self, body: reqBody, contentType: ct, inlineBlobs: \.inlineBlobs)
            }.value
        } catch {
            return .json(status: .badRequest, body: ProtocolV3.protocolError(code: "invalid_sync_payload", message: "同步载荷解析失败"))
        }
        let (syncReq, inlineBlobs) = parsedReq

        let expectedSpaceId = activeSpaceId
        applyPeerDeviceNameIfChanged(deviceId: peer.deviceId, name: syncReq.senderDeviceName)
        let peerSupportsMemberEntity = ProtocolV3.hasCapability(
            req.head.headers.first(name: ProtocolV3.capabilitiesHeader), ProtocolV3.memberEntityCapability
        )
        peerDirectory.setMemberEntityCapable(peerSupportsMemberEntity, for: peer.deviceId)
        let db = self.db
        let keys = self.keys
        let devId = self.deviceId
        let s = settingsProvider()
        let autoDownBytes = Int64(s.autoDownloadMaxMB) * 1_024 * 1_024
        let peerId = peer.deviceId
        let syncSensitive = s.syncSensitive

        let dbResult = await Task.detached(priority: .userInitiated) { () -> (
            revokedSelf: Bool,
            preWriteLocalSeq: Int64,
            latestLocalSeq: Int64,
            outcome: InboundSyncApplyOutcome,
            pullItems: [WireSyncItem],
            nextBefore: Int64?,
            hasMore: Bool,
            pullInlineCandidates: [StoredSyncBlob],
            removedDevices: [RemovedDeviceRecord]
        ) in
            let preSeq = (try? db.activeSyncState().localSeqHighWater) ?? 0
            if !syncReq.removedDevices.isEmpty {
                if (try? db.mergeRemovedDevices(syncReq.removedDevices, localDeviceId: devId)) == true {
                    return (true, preSeq, preSeq, InboundSyncApplyOutcome(committedItems: [], acks: [], changedAny: false), [], nil, false, [], [])
                }
            }
            if !syncReq.acks.isEmpty {
                _ = try? db.recordTargetAcks(targetId: "peer:\(peerId)", acks: syncReq.acks)
            }
            let wireIn = syncReq.items.map { item in
                WireSyncItem(
                    seq: 0, itemKey: item.itemKey, entityKind: item.entityKind,
                    keyEpoch: item.keyEpoch, hubRev: 0, deleted: item.deleted, protected: item.protected,
                    blobIds: item.blobIds, requiredBlobIds: item.requiredBlobIds,
                    availableBlobIds: item.availableBlobIds ?? [], envelope: item.envelope,
                    envelopeSHA256: item.envelopeSHA256, updatedAt: Database.timestamp(Date())
                )
            }
            let applied = (try? db.applyInboundWireItems(
                wireIn, sourceTargetId: "peer:\(peerId)", keys: keys,
                inlineBlobPayloads: inlineBlobs, autoDownloadMaxBytes: autoDownBytes
            )) ?? InboundSyncApplyOutcome(committedItems: [], acks: [], changedAny: false)
            _ = try? db.preparePendingSnapshots(keys: keys, limit: 32)
            let (pullItems, nextBefore, hasMore, pullInline) = db.localPullItems(
                afterSeq: syncReq.pull.afterSeq, beforeSeq: syncReq.pull.beforeSeq,
                maxSeq: preSeq, syncSensitive: syncSensitive, limit: syncReq.pull.limit,
                includeMembers: peerSupportsMemberEntity
            )
            let latestSeq = (try? db.activeSyncState().localSeqHighWater) ?? preSeq
            return (false, preSeq, latestSeq, applied, pullItems, nextBefore, hasMore, pullInline, db.listRemovedPeers())
        }.value

        if dbResult.revokedSelf {
            Task { @MainActor in await self.leaveAfterRemoval(expectedSpaceId: expectedSpaceId) }
            return .json(status: .forbidden, body: ProtocolV3.protocolError(code: "device_revoked", message: "本机已被移除"))
        }
        let outcome = dbResult.outcome
        let (inlineDescs, inlineRaw) = await Self.buildInlineBundleBlobsOffMain(
            dbResult.pullInlineCandidates, blobService: blobService, keys: keys
        )
        let respObj = LANSyncResponse(
            spaceId: activeSpaceId, keyEpoch: activeKeyEpoch, peerDeviceId: deviceId,
            peerDeviceName: deviceName,
            preWriteLatestSeq: dbResult.preWriteLocalSeq, latestSeq: dbResult.latestLocalSeq,
            acks: outcome.acks, pullItems: dbResult.pullItems, inlineBlobs: inlineDescs,
            nextBeforeSeq: dbResult.nextBefore, hasMore: dbResult.hasMore, removedDevices: dbResult.removedDevices
        )
        let (respBody, isBundle) = await Self.encodeLANSyncResponseOffMain(respObj, inlineRaw: inlineRaw)

        let afterSend: @Sendable () -> Void = { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                if let newSpaceName = outcome.updatedSpaceName {
                    self.activeSpaceName = newSpaceName
                }
                if outcome.peersChanged {
                    self.handlePeersDiscoveredOrUpdated()
                }
                if let newest = outcome.committedItems.filter({ $0.remoteFileState == nil }).max(by: { $0.updatedAt < $1.updatedAt }) {
                    self.onCommittedRemoteItem?(newest)
                }
                if outcome.needRepushAny {
                    self.scheduleSyncPump()
                }
                if outcome.changedAny || !syncReq.acks.isEmpty {
                    self.onSyncStatusChanged?()
                }
                self.scheduleBlobPump()
            }
        }

        var response: LANHTTPResponse = isBundle
            ? .binary(contentType: ProtocolV3.syncBundleContentType, body: respBody, afterSend: afterSend)
            : .json(body: respBody, afterSend: afterSend)
        response.headers.add(name: ProtocolV3.capabilitiesHeader, value: ProtocolV3.memberEntityCapability)
        return response
    }

    nonisolated private static func encodeLANSyncResponseOffMain(
        _ respObj: LANSyncResponse,
        inlineRaw: [Data]
    ) async -> (Data, Bool) {
        let jsonBytes = (try? JSONEncoder.protocolV3.encode(respObj)) ?? Data()
        if !inlineRaw.isEmpty {
            return (SyncBundleCodec.encode(jsonBytes: jsonBytes, blobs: inlineRaw), true)
        }
        return (jsonBytes, false)
    }

    func handleLANBlobRequest(method: HTTPMethod, path: String, peerId: String) async -> LANHTTPResponse {
        let trimmed = String(path.dropFirst("/lan/v3/blobs/".count))
        let parts = trimmed.split(separator: "/").map(String.init)
        guard let blobId = parts.first, let blob = db.blobById(blobId) else {
            return .json(status: .notFound, body: ProtocolV3.protocolError(code: "blob_not_found", message: "本地无此附件"))
        }
        if method == .HEAD && parts.count == 1 {
            // HEAD 不读分块，显式核验磁盘常规文件仍存在，缺失时惰性置 local_available=0 并统一回 404
            guard Database.isLocalBlobReadable(blob) else {
                db.markBlobsLocalUnavailable([(blob.syncKey, blob.blobId)])
                return .json(status: .notFound, body: ProtocolV3.protocolError(code: "blob_not_found", message: "本地无此附件"))
            }
            return .binary(
                status: .ok, contentType: "application/octet-stream",
                headers: [
                    ("X-Blob-Status", "frozen"),
                    ("X-Chunk-Count", "\(blob.chunkCount)"),
                    ("X-Key-Epoch", "\(activeKeyEpoch)")
                ],
                body: Data()
            )
        }
        if method == .GET && parts.count == 3 && parts[1] == "chunks", let idx = Int(parts[2]) {
            do {
                let svc = self.blobService
                let derivedKeys = self.keys
                // 在后台并发线程池执行磁盘读取与 AES-GCM 加密，绝不阻塞 @MainActor 与单线程 Actor
                let (cipher, sha) = try await Task.detached(priority: .userInitiated) {
                    try svc.readEncryptedChunk(blob: blob, index: idx, keys: derivedKeys)
                }.value
                let chunkPlain = min(Int64(blob.chunkSize), max(0, blob.plaintextBytes - Int64(idx) * Int64(blob.chunkSize)))
                svc.beginLanChunkServe(blob: blob, chunkIndex: idx)
                let cipherTotal = max(1, Int64(cipher.count))
                // 仅按比例将已写密文字节映射为明文增量，同步直报 BlobTransferService（单一 120ms 节流，零多余 Task 排队）
                final class PlainRatioMapper: @unchecked Sendable {
                    private let lock = NSLock()
                    private var writtenCipher: Int64 = 0
                    private var accountedPlain: Int64 = 0
                    let plainTotal: Int64
                    let cipherTotal: Int64
                    init(plainTotal: Int64, cipherTotal: Int64) {
                        self.plainTotal = plainTotal
                        self.cipherTotal = cipherTotal
                    }
                    func advance(_ delta: Int) -> Int64 {
                        lock.withLock {
                            writtenCipher = min(cipherTotal, writtenCipher + Int64(delta))
                            let targetPlain = (writtenCipher * plainTotal) / cipherTotal
                            let step = max(0, targetPlain - accountedPlain)
                            accountedPlain += step
                            return step
                        }
                    }
                    func remainder() -> Int64 {
                        lock.withLock {
                            let rem = max(0, plainTotal - accountedPlain)
                            accountedPlain = plainTotal
                            return rem
                        }
                    }
                }
                let mapper = PlainRatioMapper(plainTotal: chunkPlain, cipherTotal: cipherTotal)
                return .binary(
                    status: .ok, contentType: "application/octet-stream",
                    headers: [
                        ("X-Chunk-Sha256", sha),
                        ("X-Chunk-Count", "\(blob.chunkCount)"),
                        ("X-Key-Epoch", "\(activeKeyEpoch)")
                    ],
                    body: cipher,
                    afterSend: {
                        svc.recordLanBytesWritten(blob: blob, chunkIndex: idx, plainDelta: mapper.remainder(), chunkFinished: true)
                    },
                    onBytesWritten: { delta in
                        let step = mapper.advance(delta)
                        if step > 0 {
                            svc.recordLanBytesWritten(blob: blob, chunkIndex: idx, plainDelta: step, chunkFinished: false)
                        }
                    }
                )
            } catch ProtocolV3Error.invalidRecord("local_blob_missing") {
                return .json(status: .notFound, body: ProtocolV3.protocolError(code: "blob_not_found", message: "本地无此附件"))
            } catch {
                return .json(status: .notFound, body: ProtocolV3.protocolError(code: "blob_read_failed", message: error.localizedDescription))
            }
        }
        return .json(status: .notFound, body: ProtocolV3.protocolError(code: "endpoint_not_found", message: "未知 Blob 端点"))
    }

    private struct LANSyncContext: Sendable {
        let db: Database
        let blobService: BlobTransferService
        let lanClient: LANHTTPClient
        let keys: DerivedKeys
        let spaceId: String
        let keyEpoch: Int
        let deviceId: String
        let deviceName: String
        let localLanPort: Int
        let syncSensitive: Bool
        let autoDownloadMaxBytes: Int64
    }

    private enum LANSyncPageResult: Sendable {
        case stop
        case revokedSelf
        case markOffline
        case conflictWaitingRotation
        case cancelled
        case pageDone(
            peerName: String?,
            updatedSpaceName: String?,
            newestCommitted: ClipboardItem?,
            peerSupportsMemberEntity: Bool,
            peersChanged: Bool,
            continueLoop: Bool
        )
    }

    /// 局域网双向排空：整页 DB 读、4 MiB 旁路小图加密、JSON/Bundle 编解码、TLS 传输与入库合并全程在 nonisolated 后台执行，零阻塞 @MainActor。
    func syncWithLANPeer(peerId: String) async {
        let lowerId = peerId.lowercased()
        let s = settingsProvider()
        let expectedSpaceId = activeSpaceId
        let ctx = LANSyncContext(
            db: db,
            blobService: blobService,
            lanClient: lanClient,
            keys: keys,
            spaceId: activeSpaceId,
            keyEpoch: activeKeyEpoch,
            deviceId: deviceId,
            deviceName: deviceName,
            localLanPort: Int(localLanPort),
            syncSensitive: s.syncSensitive,
            autoDownloadMaxBytes: Int64(s.autoDownloadMaxMB) * 1_024 * 1_024
        )
        var anyProgress = false

        for _ in 0..<15 {
            guard let route = peerDirectory.route(for: lowerId) else { break }
            let peerCapable = peerDirectory.supportsMemberEntity(for: lowerId)
            let result = await Self.executeLANSyncPageOffMain(peerId: lowerId, route: route, peerSupportsMemberEntity: peerCapable, ctx: ctx)
            switch result {
            case .stop, .conflictWaitingRotation, .cancelled:
                if anyProgress { scheduleBlobPump() }
                return
            case .revokedSelf:
                await leaveAfterRemoval(expectedSpaceId: expectedSpaceId)
                return
            case .markOffline:
                guard peerDirectory.route(for: lowerId)?.endpoint == route.endpoint else { return }
                peerDirectory.markPeerOffline(lowerId)
                publishPeerDirectoryState()
                onSyncStatusChanged?()
                return
            case .pageDone(let peerName, let newSpaceName, let newest, let respPeerCapable, let peersChanged, let continueLoop):
                peerDirectory.setMemberEntityCapable(respPeerCapable, for: lowerId)
                if let peerName {
                    applyPeerDeviceNameIfChanged(deviceId: lowerId, name: peerName)
                }
                if let newSpaceName {
                    activeSpaceName = newSpaceName
                }
                if peersChanged {
                    handlePeersDiscoveredOrUpdated()
                }
                if let newest {
                    onCommittedRemoteItem?(newest)
                }
                anyProgress = true
                onSyncStatusChanged?()
                if !continueLoop {
                    scheduleBlobPump()
                    return
                }
            }
        }
        if anyProgress {
            scheduleBlobPump()
        }
    }

    nonisolated private static func executeLANSyncPageOffMain(
        peerId lowerId: String,
        route: NearbyLanDevice,
        peerSupportsMemberEntity: Bool,
        ctx: LANSyncContext
    ) async -> LANSyncPageResult {
        guard let peer = ctx.db.listSyncPeers(includeRevoked: false).first(where: { $0.deviceId == lowerId }) else {
            return .stop
        }
        let targetId = "peer:\(lowerId)"
        let candidates = ctx.db.pendingPushCandidates(
            targetId: targetId, syncSensitive: ctx.syncSensitive, limit: 50, includeMembers: peerSupportsMemberEntity
        )
        var cursor = ctx.db.targetCursor(targetId: targetId)
        let pendingAcks = ctx.db.pendingCompleteAcks(targetId: targetId)
        let admissionTicket = (try? ctx.db.activeSyncState().admissionTicket) ?? nil

        let wireItems = candidates.map { c in
            WirePushItem(
                itemKey: c.itemKey, entityKind: c.entityKind, keyEpoch: c.keyEpoch,
                expectedHubRev: 0, deleted: c.deleted, protected: c.protected,
                blobIds: c.blobIds, requiredBlobIds: c.requiredBlobIds,
                availableBlobIds: c.availableBlobIds,
                envelope: SyncCrypto.base64UrlEncode(c.envelope), envelopeSHA256: c.envelopeSHA256
            )
        }
        let allInlineCandidates = candidates.flatMap(\.inlineCandidates)
        let (inlineDescs, inlineRaw) = await buildInlineBundleBlobsOffMain(
            allInlineCandidates, blobService: ctx.blobService, keys: ctx.keys
        )

        let reqObj = LANSyncRequest(
            spaceId: ctx.spaceId, keyEpoch: ctx.keyEpoch,
            senderDeviceId: ctx.deviceId, senderDeviceName: ctx.deviceName,
            senderPlatform: "macos", senderLanPort: ctx.localLanPort,
            items: wireItems, inlineBlobs: inlineDescs,
            pull: SyncPullWindow(afterSeq: cursor.syncedSeq, beforeSeq: cursor.catchupBefore, limit: 50),
            acks: pendingAcks, removedDevices: ctx.db.listRemovedPeers()
        )
        guard let jsonBytes = try? JSONEncoder.protocolV3.encode(reqObj) else { return .stop }
        let body: Data
        let contentType: String
        if !inlineRaw.isEmpty {
            body = SyncBundleCodec.encode(jsonBytes: jsonBytes, blobs: inlineRaw)
            contentType = ProtocolV3.syncBundleContentType
        } else {
            body = jsonBytes
            contentType = "application/json"
        }

        let path = "/lan/v3/sync"
        var headers = SyncCrypto.signedLANHeaders(
            method: "POST", pathAndQuery: path,
            deviceId: ctx.deviceId, spaceId: ctx.spaceId, keyEpoch: ctx.keyEpoch, lanAuthKey: ctx.keys.lanAuthKey,
            contentType: contentType, lanPort: ctx.localLanPort
        )
        headers.append((ProtocolV3.capabilitiesHeader, ProtocolV3.memberEntityCapability))
        if cursor.syncedSeq == 0, let ticket = admissionTicket, !ticket.isEmpty {
            headers.append((ProtocolV3.memberTicketHeader, SyncCrypto.base64UrlEncode(Data(ticket.utf8))))
        }
        do {
            let resp = try await ctx.lanClient.send(
                endpoint: route.endpoint, peerId: lowerId, pinnedSPKI: peer.tlsSPKISHA256,
                method: .POST, pathAndQuery: path,
                headers: headers,
                body: body, timeoutSeconds: 20
            )
            if resp.status == .forbidden {
                if let bodyStr = String(data: resp.body, encoding: .utf8), bodyStr.contains("device_revoked") {
                    return .revokedSelf
                }
                return .markOffline
            }
            if resp.status == .conflict {
                return .conflictWaitingRotation
            }
            guard resp.status == .ok else {
                Self.logger.warning("LAN sync with \(lowerId, privacy: .public) returned HTTP \(resp.status.code)")
                return .markOffline
            }

            let (syncResp, respInline) = try SyncBundleCodec.decodePayload(
                LANSyncResponse.self, body: resp.body,
                contentType: resp.headers.first(name: "Content-Type"),
                inlineBlobs: \.inlineBlobs
            )

            if !pendingAcks.isEmpty {
                ctx.db.clearPendingCompleteAcks(targetId: targetId, itemKeys: pendingAcks.map(\.itemKey))
            }
            let seqMap = Dictionary(uniqueKeysWithValues: candidates.map { ($0.itemKey, $0.localSeq) })
            _ = try? ctx.db.recordTargetAcks(targetId: targetId, acks: syncResp.acks, pushedSeqByItemKey: seqMap)
            if !syncResp.removedDevices.isEmpty {
                if (try? ctx.db.mergeRemovedDevices(syncResp.removedDevices, localDeviceId: ctx.deviceId)) == true {
                    return .revokedSelf
                }
            }
            var outcome: InboundSyncApplyOutcome?
            if !syncResp.pullItems.isEmpty {
                outcome = try? ctx.db.applyInboundWireItems(
                    syncResp.pullItems, sourceTargetId: targetId, keys: ctx.keys,
                    inlineBlobPayloads: respInline, autoDownloadMaxBytes: ctx.autoDownloadMaxBytes
                )
            }
            if outcome?.needRepushAny == true {
                _ = try? ctx.db.preparePendingSnapshots(keys: ctx.keys, limit: 32)
            }
            let rewound = cursor.applyPullResponse(
                preWriteLatestSeq: syncResp.preWriteLatestSeq, prunedThroughSeq: 0,
                hasMore: syncResp.hasMore, nextBeforeSeq: syncResp.nextBeforeSeq
            )
            ctx.db.saveTargetCursor(targetId: targetId, cursor: cursor)
            try? ctx.db.refreshPeerRoute(deviceId: lowerId, host: PeerDirectory.hostString(from: route.endpoint), port: route.port)

            let respPeerCapable = ProtocolV3.hasCapability(
                resp.headers.first(name: ProtocolV3.capabilitiesHeader), ProtocolV3.memberEntityCapability
            )
            let moreToPush = !ctx.db.pendingPushCandidates(
                targetId: targetId, syncSensitive: ctx.syncSensitive, limit: 1, includeMembers: respPeerCapable
            ).isEmpty
            let continueLoop = rewound || syncResp.hasMore || cursor.catchupBefore != nil || moreToPush
            let newest = outcome?.committedItems.filter({ $0.remoteFileState == nil }).max(by: { $0.updatedAt < $1.updatedAt })
            return .pageDone(
                peerName: syncResp.peerDeviceName,
                updatedSpaceName: outcome?.updatedSpaceName,
                newestCommitted: newest,
                peerSupportsMemberEntity: respPeerCapable,
                peersChanged: outcome?.peersChanged == true,
                continueLoop: continueLoop
            )
        } catch is CancellationError {
            return .cancelled
        } catch {
            Self.logger.warning("LAN sync with \(lowerId, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
            return .markOffline
        }
    }

    nonisolated private static func buildInlineBundleBlobsOffMain(
        _ candidates: [StoredSyncBlob],
        blobService: BlobTransferService,
        keys: DerivedKeys
    ) async -> ([LANInlineBlobDescriptor], [Data]) {
        var descs: [LANInlineBlobDescriptor] = []
        var payloads: [Data] = []
        var total = 0
        var seen = Set<String>()
        for blob in candidates {
            guard !seen.contains(blob.blobId) else { continue }
            guard let (cipher, sha) = try? blobService.readEncryptedChunk(blob: blob, index: 0, keys: keys) else { continue }
            guard total + cipher.count <= ProtocolV3.lanBundleMaxBlobBytes else { break }
            seen.insert(blob.blobId)
            total += cipher.count
            descs.append(.init(blobId: blob.blobId, chunkCount: 1, ciphertextBytes: cipher.count, chunkSHA256: sha))
            payloads.append(cipher)
        }
        return (descs, payloads)
    }

    func sendLANCompleteAck(peerId: String, itemKey: String) async {
        let lowerId = peerId.lowercased()
        guard let route = peerDirectory.route(for: lowerId),
              let peer = db.listSyncPeers(includeRevoked: false).first(where: { $0.deviceId == lowerId }) else { return }
        let body = (try? JSONEncoder.protocolV3.encode(LANAcksRequest(
            spaceId: activeSpaceId, keyEpoch: activeKeyEpoch,
            acks: [.init(itemKey: itemKey, confirmedContent: "complete")]
        ))) ?? Data()
        let path = "/lan/v3/acks"
        let headers = SyncCrypto.signedLANHeaders(
            method: "POST", pathAndQuery: path,
            deviceId: deviceId, spaceId: activeSpaceId, keyEpoch: activeKeyEpoch, lanAuthKey: keys.lanAuthKey,
            contentType: "application/json"
        )
        if let resp = try? await lanClient.send(
            endpoint: route.endpoint, peerId: lowerId, pinnedSPKI: peer.tlsSPKISHA256,
            method: .POST, pathAndQuery: path,
            headers: headers,
            body: body, timeoutSeconds: 10
        ), resp.status == .ok {
            db.clearPendingCompleteAcks(targetId: "peer:\(lowerId)", itemKeys: [itemKey])
        }
    }
}
