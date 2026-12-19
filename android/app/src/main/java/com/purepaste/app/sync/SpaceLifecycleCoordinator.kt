package com.purepaste.app.sync

import android.content.Context
import android.content.SharedPreferences
import android.net.Uri
import com.purepaste.app.crypto.KeystoreSecretStore
import com.purepaste.app.crypto.ProtocolCrypto
import com.purepaste.app.crypto.ProtocolTime
import com.purepaste.app.crypto.SecretPurpose
import com.purepaste.app.crypto.TlsIdentityStore
import com.purepaste.app.crypto.UuidV7
import com.purepaste.app.storage.PurePasteDatabase
import com.purepaste.app.storage.SyncStateEntity
import com.purepaste.app.storage.SyncTargetCursorEntity
import java.io.File
import java.security.SecureRandom
import java.util.UUID
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.job
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import org.json.JSONArray
import org.json.JSONObject

/** 同步空间生命周期、配对二维码/Bootstrap、Hub-First 密钥轮换与离线对端单播探测协调器。 */
internal class SpaceLifecycleCoordinator(
    private val context: Context,
    private val preferences: SharedPreferences,
    private val database: PurePasteDatabase,
    private val syncRepository: SyncRepository,
    private val secrets: KeystoreSecretStore,
    private val tlsIdentity: TlsIdentityStore,
    private val pinnedLan: PinnedLanClient,
    private val peerDirectory: PeerDirectory,
    private val hub: HubClient,
    private val pairingOrchestrator: PairingOrchestrator,
    private val keyRotation: KeyRotationEngine,
    private val deviceId: String,
    private val resolvedDeviceName: () -> String,
    private val boundLanPortProvider: () -> Int,
    private val lanEnabledProvider: () -> Boolean,
    private val syncEnabledProvider: () -> Boolean,
    private val currentSpaceIdProvider: () -> String,
    private val setLanEnabled: (Boolean) -> Unit,
    private val setSyncEnabled: (Boolean) -> Unit,
    private val clearHubEpochStale: () -> Unit,
    private val clearHubServerVersion: () -> Unit,
    private val clearOptionalIconAttempts: () -> Unit,
    private val connectHubIfConfigured: suspend () -> Unit,
    private val refreshAfterStateChange: suspend () -> Unit,
    private val refreshPeerRoute: suspend (String, String, Int?, Boolean) -> Unit,
    private val wakeHub: () -> Unit,
    private val wakeBlobs: () -> Unit,
    private val wakeAll: () -> Unit,
) {
    private val rotationMutex = Mutex()
    private val leaveMutex = Mutex()
    private val probes = mutableMapOf<String?, Job>()

    fun configuredHubUrl(): String = preferences.getString("hub_url", "").orEmpty()
    fun configuredHubSpkiPin(): String = preferences.getString("hub_tls_spki_pin", "").orEmpty()

    suspend fun configuredHubToken(): String {
        val state = runCatching { syncRepository.activeState() }.getOrNull() ?: return ""
        if (state.spaceId.isBlank() || state.keyEpoch < 1L) return ""
        return runCatching {
            secrets.get(state.spaceId, state.keyEpoch, SecretPurpose.HUB_TOKEN)?.decodeToString()
        }.getOrNull().orEmpty()
    }

    fun hubConfiguration(state: SyncStateEntity): HubConfig? {
        if (state.spaceId.isBlank() || state.keyEpoch < 1L) return null
        val url = preferences.getString("hub_url", null)?.takeIf(String::isNotBlank) ?: return null
        val token = secrets.get(state.spaceId, state.keyEpoch, SecretPurpose.HUB_TOKEN)?.decodeToString()?.takeIf(String::isNotBlank) ?: return null
        val pin = preferences.getString("hub_tls_spki_pin", null)?.trim()?.takeIf(String::isNotEmpty)
        return HubConfig(url, token, deviceId, state.spaceId, state.keyEpoch, pin)
    }

    suspend fun createSpace(name: String = "我的空间", hubUrl: String? = null, hubToken: String? = null): SyncStateEntity {
        val groupKey = ByteArray(32).also(SecureRandom()::nextBytes)
        val spaceId = UUID.randomUUID().toString()
        syncRepository.switchSpace(spaceId, name.trim().take(80), 1L, groupKey, hubToken?.takeIf(String::isNotBlank))
        preferences.edit().apply {
            if (hubUrl.isNullOrBlank()) remove("hub_url") else putString("hub_url", hubUrl.trim().trimEnd('/'))
        }.apply()
        refreshAfterStateChange()
        return syncRepository.activeState()
    }

    suspend fun configureHub(url: String, token: String, spkiPin: String = "") {
        val normalized = url.trim().trimEnd('/')
        require(normalized.startsWith("https://")) { "Hub 地址必须以 https:// 开头" }
        val cleanPin = spkiPin.trim()
        if (cleanPin.isNotEmpty()) {
            val decoded = runCatching { ProtocolCrypto.decodeBase64Url(cleanPin) }.getOrNull()
            require(decoded != null && decoded.size == 32) { "Hub 证书指纹格式无效（需 32 字节 Base64URL SPKI 指纹）" }
        }
        val cleanToken = token.trim()
        var state = syncRepository.activeState()
        if (state.spaceId.isBlank() || state.keyEpoch < 1L) {
            createSpace(hubUrl = normalized, hubToken = cleanToken)
            preferences.edit().apply {
                if (cleanPin.isEmpty()) remove("hub_tls_spki_pin") else putString("hub_tls_spki_pin", cleanPin)
            }.apply()
            if (syncEnabledProvider()) { connectHubIfConfigured(); wakeAll() }
        } else {
            require(cleanToken.isNotBlank()) { "hub_token_required" }
            val previousUrl = configuredHubUrl().trimEnd('/')
            secrets.put(state.spaceId, state.keyEpoch, SecretPurpose.HUB_TOKEN, cleanToken.toByteArray())
            preferences.edit().putString("hub_url", normalized).apply {
                if (cleanPin.isEmpty()) remove("hub_tls_spki_pin") else putString("hub_tls_spki_pin", cleanPin)
            }.apply()
            if (!normalized.equals(previousUrl, ignoreCase = true)) {
                // 切换 Hub 地址时清空旧服务器游标，防止新旧序列号空间不一致导致漏拉取
                database.syncDao().upsertCursor(SyncTargetCursorEntity("hub", 0L, 0L, null, ProtocolTime.now()))
            }
            if (syncEnabledProvider()) { connectHubIfConfigured(); wakeHub(); wakeBlobs() }
        }
    }

    suspend fun disableHub() {
        preferences.edit().remove("hub_url").remove("hub_tls_spki_pin").apply()
        val state = runCatching { syncRepository.activeState() }.getOrNull()
        if (state != null && state.spaceId.isNotBlank() && state.keyEpoch >= 1L) {
            runCatching { secrets.remove(state.spaceId, state.keyEpoch, SecretPurpose.HUB_TOKEN) }
        }
        hub.stop()
    }

    /** 离开当前空间：始终重建全新的独立本地空间（space_id=UUIDv7, key_epoch=1），100% 保留本地剪贴板历史。 */
    suspend fun leaveCurrentSpace() = withContext(Dispatchers.IO) {
        val previous = syncRepository.activeState()
        clearHubEpochStale()
        clearHubServerVersion()
        clearOptionalIconAttempts()
        hub.stop()
        preferences.edit().remove("hub_url").remove("hub_tls_spki_pin").remove("hub_token_handoff_epoch").apply()
        if (previous.spaceId.isNotBlank() && previous.keyEpoch >= 1L) {
            for (ep in 1L..previous.keyEpoch) {
                SecretPurpose.entries.forEach { purpose ->
                    runCatching { secrets.remove(previous.spaceId, ep, purpose) }
                }
            }
        }
        val freshSpaceId = UuidV7.create()
        val freshGroupKey = ProtocolCrypto.generateGroupKey()
        syncRepository.switchSpace(freshSpaceId, "${resolvedDeviceName()} 的同步空间", 1L, freshGroupKey, null)
        runCatching { File(context.noBackupFilesDir, "key-rotations").deleteRecursively() }
        refreshAfterStateChange()
    }

    /** 本机被空间撤销后自动退出空间并关闭同步开关（串行防重入 + expectedSpaceId 守卫），完整保留本地历史。 */
    suspend fun leaveAfterRemoval(expectedSpaceId: String? = null) = leaveMutex.withLock {
        val curSpaceId = currentSpaceIdProvider()
        if (expectedSpaceId != null && !curSpaceId.equals(expectedSpaceId, ignoreCase = true)) return@withLock
        setSyncEnabled(false)
        leaveCurrentSpace()
    }

    suspend fun beginPairingWithDiscoveredPeer(peer: DiscoveredPeer, replaceExistingSpace: Boolean): PendingPairing =
        withContext(Dispatchers.IO) {
            val spki = pinnedLan.probePeerSpki(peer.host, peer.port)
            val target = PairingQrTarget(
                protocolVersion = 3,
                requestId = UUID.randomUUID().toString(),
                deviceId = peer.deviceId,
                tlsSpkiSha256 = spki,
                host = peer.host,
                port = peer.port,
            )
            pairingOrchestrator.begin(target, replaceExistingSpace)
        }

    suspend fun pairingQrPayload(): String {
        var state = syncRepository.activeState()
        if (state.spaceId.isBlank() || state.keyEpoch < 1L) state = createSpace()
        if (!lanEnabledProvider()) setLanEnabled(true)
        val host = LanInterfaceClassifier.preferredLanIpv4() ?: throw ProtocolFailure("lan_address_unavailable")
        val pin = tlsIdentity.spkiSha256Base64Url()
        val json = JSONObject()
            .put("protocol_version", 3)
            .put("request_id", UUID.randomUUID().toString())
            .put("device_id", deviceId)
            .put("target_device_id", deviceId)
            .put("device_name", resolvedDeviceName())
            .put("space_id", state.spaceId)
            .put("tls_spki_sha256", pin)
            .put("target_tls_spki_sha256", pin)
            .put("host", host)
            .put("port", boundLanPortProvider())
            .put("hub_url", configuredHubUrl().takeIf(String::isNotBlank))
            .put("hub_tls_spki_sha256", configuredHubSpkiPin().takeIf(String::isNotBlank))
        return "purepaste://pair?data=${ProtocolCrypto.base64Url(json.toString().toByteArray())}"
    }

    fun parsePairingQr(raw: String): PairingQrTarget {
        val trimmed = raw.trim()
        val jsonText = when {
            trimmed.startsWith("{") -> trimmed
            trimmed.startsWith("purepaste://", ignoreCase = true) -> {
                val encoded = Uri.parse(trimmed).getQueryParameter("data") ?: throw ProtocolFailure("invalid_pairing_qr")
                ProtocolCrypto.decodeBase64Url(encoded).decodeToString()
            }
            else -> runCatching { ProtocolCrypto.decodeBase64Url(trimmed).decodeToString() }
                .getOrElse { throw ProtocolFailure("invalid_pairing_qr") }
        }
        val json = JSONObject(jsonText)
        require(json.getInt("protocol_version") == 3) { "unsupported_protocol_version" }
        val targetDeviceId = json.optString("device_id").ifBlank { json.getString("target_device_id") }
        val targetSpki = json.optString("tls_spki_sha256").ifBlank { json.getString("target_tls_spki_sha256") }
        return PairingQrTarget(
            protocolVersion = 3,
            requestId = json.getString("request_id"),
            deviceId = targetDeviceId,
            tlsSpkiSha256 = targetSpki,
            host = json.getString("host"),
            port = json.getInt("port"),
            hubUrl = json.optString("hub_url").takeIf(String::isNotBlank),
        )
    }

    suspend fun bootstrapPayload(
        applicantDeviceId: String,
        applicantDeviceName: String,
        applicantPlatform: String,
        applicantSpki: String,
    ): ByteArray {
        val state = syncRepository.activeState()
        require(state.spaceId.isNotBlank() && state.keyEpoch >= 1L)
        val group = secrets.get(state.spaceId, state.keyEpoch, SecretPurpose.GROUP_KEY) ?: throw ProtocolFailure("key_unavailable")
        val token = secrets.get(state.spaceId, state.keyEpoch, SecretPurpose.HUB_TOKEN)?.decodeToString()
        val spki = tlsIdentity.spkiSha256Base64Url()
        val localName = resolvedDeviceName()
        val approver = JSONObject()
            .put("device_id", deviceId)
            .put("device_name", localName)
            .put("platform", "android")
            .put("tls_spki_sha256", spki)
        val json = JSONObject()
            .put("space_id", state.spaceId)
            .put("space_name", state.spaceName)
            .put("key_epoch", state.keyEpoch)
            .put("group_key", ProtocolCrypto.base64Url(group))
            .put("approver", approver)
            .put("device_id", deviceId)
            .put("device_name", localName)
            .put("platform", "android")
            .put("tls_spki_sha256", spki)
            .put("approver_device_id", deviceId)
            .put("approver_device_name", localName)
            .put("approver_platform", "android")
            .put("approver_tls_spki_sha256", spki)
        preferences.getString("hub_url", null)?.takeIf(String::isNotBlank)?.let { json.put("hub_url", it) }
        token?.takeIf(String::isNotBlank)?.let { json.put("hub_token", it) }
        configuredHubSpkiPin().takeIf(String::isNotBlank)?.let { json.put("hub_tls_spki_sha256", it) }

        val membersArr = JSONArray()
        for (peer in database.syncDao().activePeers()) {
            if (peer.deviceId.equals(applicantDeviceId, ignoreCase = true) ||
                peer.deviceId.equals(deviceId, ignoreCase = true)
            ) continue
            val record = syncRepository.buildSignedMemberRecord(
                spaceId = state.spaceId,
                keyEpoch = state.keyEpoch,
                targetDeviceId = peer.deviceId,
                targetDeviceName = peer.deviceName,
                targetPlatform = peer.platform,
                targetSpkiPin = peer.tlsSpkiSha256,
            )
            membersArr.put(JSONObject(ProtocolJson.codec.encodeToString(SignedMemberRecord.serializer(), record)))
        }
        if (membersArr.length() > 0) {
            json.put("members", membersArr)
        }
        val selfTicket = syncRepository.buildSignedMemberRecord(
            spaceId = state.spaceId,
            keyEpoch = state.keyEpoch,
            targetDeviceId = applicantDeviceId,
            targetDeviceName = applicantDeviceName,
            targetPlatform = applicantPlatform,
            targetSpkiPin = applicantSpki,
        )
        json.put("self_ticket", JSONObject(ProtocolJson.codec.encodeToString(SignedMemberRecord.serializer(), selfTicket)))

        val removedPeers = database.syncDao().listRemovedPeers().filterNot { rp ->
            rp.deviceId.equals(applicantDeviceId, ignoreCase = true) && rp.isActivelyRevoked
        }
        if (removedPeers.isNotEmpty()) {
            val removedArr = JSONArray()
            for (rp in removedPeers) {
                val obj = JSONObject()
                    .put("device_id", rp.deviceId)
                    .put("tls_spki_sha256", rp.tlsSpkiSha256)
                    .put("removed_at_ms", rp.removedAtMs)
                if (rp.restoredAtMs != null) obj.put("restored_at_ms", rp.restoredAtMs)
                removedArr.put(obj)
            }
            json.put("removed_devices", removedArr)
        }
        return json.toString().toByteArray(Charsets.UTF_8)
    }

    /** Hub-First 密钥轮换：持久化计划 → 优先切换 Hub（失败即中止零脑裂）→ 提交本机新代次 → 下发在线 LAN 对端并将离线设备保留自动补发。 */
    suspend fun rotateKeys(newHubToken: String? = null): KeyRotationResult = rotationMutex.withLock {
        withContext(Dispatchers.IO) {
            val state = syncRepository.activeState()
            require(state.spaceId.isNotBlank() && state.keyEpoch >= 1L)
            val configuredHubUrl = preferences.getString("hub_url", null)?.takeIf(String::isNotBlank)
            val currentHubToken = secrets.get(state.spaceId, state.keyEpoch, SecretPurpose.HUB_TOKEN)?.decodeToString()
            val hubPin = configuredHubSpkiPin().takeIf(String::isNotBlank)
            val hubEnabled = configuredHubUrl != null && !currentHubToken.isNullOrBlank()
            val plan = keyRotation.activePlan() ?: run {
                val targetToken = if (hubEnabled) newHubToken?.trim()?.takeIf(String::isNotEmpty) ?: currentHubToken else null
                keyRotation.preparePlan(
                    state.spaceId, state.keyEpoch, state.keyEpoch + 1L, deviceId,
                    database.syncDao().activePeers().map { it.deviceId },
                    configuredHubUrl, targetToken, hubPin,
                )
            }
            require(plan.spaceId == state.spaceId && state.keyEpoch in setOf(plan.fromEpoch, plan.toEpoch)) { "key_epoch_conflict" }

            if (hubEnabled && state.keyEpoch == plan.fromEpoch) {
                try {
                    hub.cutoverEpoch(plan.fromEpoch, plan.toEpoch, plan.rotationId)
                } catch (err: Throwable) {
                    keyRotation.abortPlan()
                    throw err
                }
            }

            val onlineRouteSnapshot = database.syncDao().activePeers().mapNotNull { p ->
                peerDirectory.endpointFor(p.deviceId)?.let { p.deviceId to it }
            }.toMap()

            if (state.keyEpoch == plan.fromEpoch) {
                commitPlanLocally(plan, hubPin)
            } else {
                keyRotation.markLocalCommitted()
            }

            deliverRotationPlan(plan, onlineRouteSnapshot)
            KeyRotationResult(plan.toEpoch, secrets.get(plan.spaceId, plan.toEpoch, SecretPurpose.HUB_TOKEN)?.decodeToString())
        }
    }

    suspend fun resumePendingRotation() {
        val plan = keyRotation.activePlan() ?: return
        rotationMutex.withLock {
            val state = syncRepository.activeState()
            if (state.spaceId != plan.spaceId) return
            if (state.keyEpoch == plan.fromEpoch && plan.phase == "distributing") {
                if (secrets.get(plan.spaceId, plan.toEpoch, SecretPurpose.GROUP_KEY) == null) return
                commitPlanLocally(plan, configuredHubSpkiPin().takeIf(String::isNotBlank))
            } else if (state.keyEpoch != plan.toEpoch) {
                return
            }
            deliverRotationPlan(plan)
        }
    }

    private suspend fun commitPlanLocally(plan: RotationPlan, hubPin: String?) {
        val newGroup = secrets.get(plan.spaceId, plan.toEpoch, SecretPurpose.GROUP_KEY) ?: throw ProtocolFailure("key_unavailable")
        val token = secrets.get(plan.spaceId, plan.toEpoch, SecretPurpose.HUB_TOKEN)?.decodeToString()
        keyRotation.commitLocal(plan.spaceId, plan.fromEpoch, plan.toEpoch, plan.rotationId, plan.requestBody, newGroup, plan.hubUrl, token, hubPin)
        keyRotation.markLocalCommitted()
        clearHubEpochStale()
        refreshAfterStateChange()
    }

    private suspend fun deliverRotationPlan(plan: RotationPlan, routeHints: Map<String, Pair<String, Int>> = emptyMap()) {
        val oldKeys = secrets.derivedKeys(plan.spaceId, plan.fromEpoch) ?: return
        plan.peerStates.filterValues { it != "delivered" }.keys.forEach { peerId ->
            val peer = database.syncDao().activePeer(peerId)
            if (peer == null) { keyRotation.markPeerDelivered(peerId); return@forEach }
            val (host, port) = peerDirectory.endpointFor(peerId) ?: routeHints[peerId] ?: return@forEach
            runCatching {
                pinnedLan.request(
                    pinnedLan.client(host, peer.tlsSpkiSha256), "POST", "https://$host:$port/lan/v3/key-rotate",
                    deviceId, plan.spaceId, plan.fromEpoch, oldKeys, plan.requestBody, boundLanPortProvider(),
                ).use { response ->
                    if (!response.isSuccessful) throw ProtocolFailure("key_rotate_${response.code}")
                    val json = JSONObject(response.body?.string().orEmpty())
                    require(json.getInt("protocol_version") == 3 && json.getLong("to_key_epoch") == plan.toEpoch)
                    require(json.getString("status") in setOf("committed", "already_committed"))
                }
                keyRotation.markPeerDelivered(peerId)
            }
        }
        keyRotation.finishIfDelivered()
    }

    fun cancelOfflineProbes() {
        val pending = synchronized(probes) { probes.values.toList().also { probes.clear() } }
        pending.forEach { it.cancel() }
    }

    suspend fun probeOfflinePairedPeers(targetPeerId: String? = null) {
        if (!syncEnabledProvider() || !lanEnabledProvider()) return
        // 独立子任务可被换网取消，不影响调用它的周期巡检和配对流程。
        coroutineScope {
            launch {
                val job = coroutineContext.job
                synchronized(probes) {
                    if (targetPeerId in probes) return@launch
                    probes[targetPeerId] = job
                }
                try {
                    probePeers(targetPeerId)
                } finally {
                    synchronized(probes) { probes.remove(targetPeerId, job) }
                }
            }
        }
    }

    private suspend fun probePeers(targetPeerId: String?) {
        val offlinePeers = database.syncDao().activePeers().filter { peer ->
            !peerDirectory.isOnline(peer.deviceId) &&
                (targetPeerId == null || peer.deviceId.equals(targetPeerId, ignoreCase = true))
        }
        if (offlinePeers.isEmpty()) return
        val subnets = LanInterfaceClassifier.activePhysicalIpv4Subnets()
        val gateways = LanInterfaceClassifier.defaultLanIpv4Gateways(context, subnets)
        val localIps = subnets.mapTo(mutableSetOf()) { it.ip }
        if (gateways.isEmpty() && subnets.isEmpty()) return
        for (peer in offlinePeers) {
            val candidates = LinkedHashSet<Pair<String, Int>>()
            val stablePort = ProtocolCrypto.stableLanPort(peer.deviceId)
            val primaryPort = peer.lanPort?.takeIf { it in 1..65535 } ?: stablePort
            for (gw in gateways) {
                if (gw !in localIps) {
                    candidates += gw to primaryPort
                    if (stablePort != primaryPort) candidates += gw to stablePort
                }
            }
            val savedHost = peer.lanHost?.trim().orEmpty()
            if (savedHost.isNotEmpty() && savedHost !in localIps && subnets.any { it.contains(savedHost) }) {
                candidates += savedHost to primaryPort
            }
            for ((host, port) in candidates) {
                currentCoroutineContext().ensureActive()
                val (matched, respName) = pinnedLan.probeHealthIdentity(
                    host = host,
                    port = port,
                    spkiBase64Url = peer.tlsSpkiSha256,
                    expectedDeviceId = peer.deviceId,
                    timeoutMs = 2_000L,
                )
                currentCoroutineContext().ensureActive()
                if (matched) {
                    if (!respName.isNullOrBlank()) {
                        runCatching { database.syncDao().updatePeerDeviceName(peer.deviceId, respName) }
                    }
                    refreshPeerRoute(peer.deviceId, host, port, false)
                    break
                }
            }
        }
    }
}
