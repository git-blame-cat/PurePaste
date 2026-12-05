package com.purepaste.app.sync

import android.content.Context
import android.net.Uri
import com.purepaste.app.BuildConfig
import com.purepaste.app.clipboard.CapturedClipboardItem
import com.purepaste.app.clipboard.ClipboardCaptureController
import com.purepaste.app.clipboard.ClipboardLoopGuard
import com.purepaste.app.clipboard.ClipboardPolicy
import com.purepaste.app.clipboard.ClipboardPolicyStore
import com.purepaste.app.clipboard.ContentQuotaLeaseStore
import com.purepaste.app.crypto.KeystoreSecretStore
import com.purepaste.app.crypto.ProtocolCrypto
import com.purepaste.app.crypto.ProtocolTime
import com.purepaste.app.crypto.SecretPurpose
import com.purepaste.app.crypto.TlsIdentityStore
import com.purepaste.app.crypto.UuidV7
import com.purepaste.app.storage.ClipboardListItem
import com.purepaste.app.storage.ClipboardRepository
import com.purepaste.app.storage.AndroidHubAckRetryEntity
import com.purepaste.app.storage.AndroidContentResourceEntity
import com.purepaste.app.storage.PurePasteDatabase
import com.purepaste.app.storage.SyncBlobTransferEntity
import com.purepaste.app.storage.SyncStateEntity
import com.purepaste.app.storage.ThumbnailStore
import java.io.File
import java.nio.file.Files
import java.nio.file.StandardCopyOption
import java.net.Inet4Address
import java.net.NetworkInterface
import java.security.SecureRandom
import java.util.Collections
import java.util.TreeMap
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicReference
import java.util.concurrent.atomic.AtomicBoolean
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.serialization.encodeToString
import kotlinx.serialization.decodeFromString
import kotlinx.serialization.json.decodeFromJsonElement
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import okhttp3.OkHttpClient
import org.json.JSONArray
import org.json.JSONObject

private sealed interface HubInput {
    data class Boundary(val latest: Long, val minimum: Long) : HubInput
    data class BackfillPage(val page: HubBackfill) : HubInput
    data class RecordsCleared(val latest: Long, val minimum: Long) : HubInput
    data class Event(val sequence: Long, val record: EventRecord) : HubInput
    data class Ack(val ack: EventAck) : HubInput
    data object ResumeRequired : HubInput
    data object Reset : HubInput
}

private data class RouteLease(val generation: Long, val dialJob: Job? = null, val host: String? = null, val port: Int? = null)

enum class ClipboardPasteMode { NORMAL, PLAIN_TEXT, PATH }
data class KeyRotationResult(val keyEpoch: Long, val hubToken: String?)

/** Application/FGS 持有的 Android 底座；Activity 只观察和发起用户操作。 */
class PurePasteRuntime(private val context: Context, private val scope: CoroutineScope) {
    private val preferences = context.getSharedPreferences("purepaste_meta", Context.MODE_PRIVATE)
    private val uiPreferences = context.getSharedPreferences("purepaste_ui", Context.MODE_PRIVATE)
    val deviceId: String = preferences.getString("device_id", null)
        ?: UUID.randomUUID().toString().also { preferences.edit().putString("device_id", it).apply() }
    private val deviceName = android.os.Build.MODEL.take(80)
    val database = PurePasteDatabase.get(context)
    private val blobCiphertextRoot = File(context.noBackupFilesDir, "lan-blobs")
    private val blobStore = LanBlobStore(blobCiphertextRoot)
    val clipboardRepository = ClipboardRepository(
        database,
        context.filesDir,
        File(context.cacheDir, "thumbnails"),
        blobStore::removeBlob,
    )
    private val policyStore = ClipboardPolicyStore(context)
    private val loopGuard = ClipboardLoopGuard()
    private val secrets = KeystoreSecretStore(context)
    private val tlsIdentity = TlsIdentityStore(context)
    private val contentRoot = File(context.filesDir, "clipboard-content").apply { mkdirs() }
    private val quotaLeases = ContentQuotaLeaseStore(context, contentRoot) {
        uiPreferences.getInt("max_storage_mb", 0).takeIf { it > 0 }?.toLong()?.times(1024 * 1024) ?: 20L * 1024 * 1024 * 1024
    }
    private val syncRepository = SyncRepository(database, secrets, deviceId, contentRoot, quotaLeases)
    private val stateSnapshot = AtomicReference(SyncStateEntity(updatedAt = ProtocolTime.now()))
    private val startMutex = Mutex()
    private val rotationMutex = Mutex()
    private val routeLock = Any()
    private val routes = ConcurrentHashMap<String, RouteLease>()
    private val hubInputs = Channel<HubInput>(512)
    private val hubOverflow = AtomicBoolean(false)
    private val hubBackfillFollowUp = AtomicBoolean(false)
    private val hubBuffer = TreeMap<Long, EventRecord>()
    private val hubBackfillSafeSequences = java.util.TreeSet<Long>()
    private var hubConsumerJob: Job? = null
    private var hubBackfillJob: Job? = null
    private var hubBackfillRetryJob: Job? = null
    private var hubBackfillRetryAttempts = 0
    private var hubAckRetryJob: Job? = null
    private val thumbnailStore = ThumbnailStore(context.contentResolver, File(context.cacheDir, "thumbnails"), database.clipboardDao())
    private val blobEngine = BlobTransferEngine(
        database,
        blobStore,
        File(context.noBackupFilesDir, "blob-upload-ciphertext"),
    )
    private val blobHttp = OkHttpClient.Builder()
        .connectTimeout(15, TimeUnit.SECONDS).readTimeout(30, TimeUnit.SECONDS).writeTimeout(30, TimeUnit.SECONDS).build()
    private val pinnedLan = PinnedLanClient(tlsIdentity)
    private val iconDirectory = File(context.noBackupFilesDir, "app-icons-encrypted").apply { mkdirs() }
    private val appIcons = AppIconClient()
    private lateinit var lanAuthenticator: LanRequestAuthenticator
    private lateinit var hub: HubClient
    lateinit var hubManagement: HubManagementClient
        private set
    private lateinit var scheduler: SyncScheduler
    private lateinit var blobDispatcher: BlobDispatcher
    private lateinit var iconDispatcher: SourceIconDispatcher
    private val pairCommitStore = PairCommitStore(context)
    private val pairRequestGuards = PairRequestGuardStore(context)
    private lateinit var pairing: PairingEngine
    private lateinit var pairingOrchestrator: PairingOrchestrator
    private lateinit var keyRotation: KeyRotationEngine
    private lateinit var lanServer: LanTlsServer
    private lateinit var discovery: LanDiscovery
    private lateinit var networkMonitor: LanNetworkMonitor
    @Volatile private var started = false
    @Volatile private var lanEnabled = false
    @Volatile private var syncEnabled = true
    private val discoveredMutable = MutableStateFlow<List<DiscoveredPeer>>(emptyList())
    val discoveredPeers = discoveredMutable.asStateFlow()
    val transfers = database.syncDao().observeTransfers()
    val backfillProgress = database.syncDao().observeBackfillProgress()
    val syncState = database.syncDao().observeState()
    val pairedPeers = database.syncDao().observeActivePeers()
    val groups = clipboardRepository.observeGroups()
    val sourceApps = clipboardRepository.observeApps()

    val clipboard = ClipboardCaptureController(context, scope, deviceId, policyStore::load, loopGuard, quotaLeases) { captured ->
        persistCapture(captured)
    }
    private val inbound = InboundProcessor(syncRepository, clipboard, policyStore::load, deviceId) { blobId ->
        withContext(Dispatchers.IO) { blobStore.removeBlob(blobId) }
    }

    init {
        hub = HubClient(
            scope = scope,
            onEvent = { record, sequence -> enqueueHubInput(HubInput.Event(sequence, record)) },
            onAck = { ack -> enqueueHubInput(HubInput.Ack(ack)) },
            onBoundary = { latest, minimum -> enqueueHubInput(HubInput.Boundary(latest, minimum)) },
            onRecordsCleared = { latest, minimum -> enqueueHubInput(HubInput.RecordsCleared(latest, minimum)) },
            onResumeRequired = { enqueueHubInput(HubInput.ResumeRequired) },
        )
        hubManagement = HubManagementClient(hub)
        scheduler = SyncScheduler(scope, syncRepository,
            deliverHub = { record ->
                val accepted = hub.submit(record)
                require(accepted.size == 1) { "invalid_hub_ack_count" }
                val ack = accepted.single()
                syncRepository.recordAck(record, ack, "hub_ingest", null)
            },
            deliverPeer = ::deliverPeer,
        )
        blobDispatcher = BlobDispatcher(scope, database, secrets, blobEngine, ::lanBlobTransports, ::blobRouteTransport, ::hubBlobTransport, ::onBlobDownloaded) {
            scheduler.wake()
        }
        iconDispatcher = SourceIconDispatcher(scope, database, File(context.filesDir, "app-icons"), ::publishAppIcon, ::fetchAppIcon)
        pairing = PairingEngine(deviceId, deviceName, tlsIdentity.spkiSha256Base64Url(), pairCommitStore, pairRequestGuards, database, ::bootstrapPayload)
        val applicant = PairingApplicantEngine(deviceId, deviceName, tlsIdentity.spkiSha256Base64Url(), syncRepository) { url ->
            preferences.edit().apply { if (url == null) remove("hub_url") else putString("hub_url", url) }.apply()
        }
        pairingOrchestrator = PairingOrchestrator(tlsIdentity, applicant, PairApplicantConfirmStore(context))
        keyRotation = KeyRotationEngine(
            database, secrets, File(context.noBackupFilesDir, "key-rotations"),
            isHubConfigured = { !preferences.getString("hub_url", null).isNullOrBlank() },
        ) { url, _ ->
            if (url != null) preferences.edit().putString("hub_url", url).apply()
        }
        lanAuthenticator = LanRequestAuthenticator(database, secrets, keyRotation::isExactReplay)
        lanServer = LanTlsServer(
            tlsIdentity, lanAuthenticator,
            onAuthenticatedInbound = { peer, host, advertisedPort -> refreshPeerRoute(peer.deviceId, host, advertisedPort) },
            handler = ::handleLanRequest,
            webSocketHello = ::lanWebSocketHello,
            webSocketHandler = ::handleLanWebSocket,
        )
        discovery = LanDiscovery(context, deviceId, deviceName, { stateSnapshot.get().spaceId }) { peer ->
            discoveredMutable.value = (discoveredMutable.value.filterNot { it.deviceId == peer.deviceId } + peer).sortedBy { it.name }
            scope.launch {
                if (peer.spaceId == stateSnapshot.get().spaceId && database.syncDao().activePeer(peer.deviceId) != null) {
                    refreshPeerRoute(peer.deviceId, peer.host, peer.port)
                }
            }
        }
        networkMonitor = LanNetworkMonitor(context) {
            discovery.refreshLease()
            hub.networkChanged()
            blobDispatcher.wake()
            scope.launch { if (pairingOrchestrator.resumePending()) refreshAfterStateChange() }
        }
    }

    private fun enqueueHubInput(input: HubInput) {
        if (hubInputs.trySend(input).isFailure) {
            hubOverflow.set(true)
            if (::hub.isInitialized) hub.requestResume()
        }
    }

    suspend fun start() = startMutex.withLock {
        if (started) return
        syncRepository.initialize()
        blobEngine.recoverLegacyCiphertext()
        quotaLeases.reconcile(
            database.syncDao().activeQuotaLeaseIds().toSet(),
            listOf(File(context.cacheDir, "share-import"), File(context.cacheDir, "clipboard-staging")),
        )
        refreshActiveSnapshot()
        database.syncDao().requeueLocalIcons(ProtocolTime.now())
        pairCommitStore.cleanup()
        pairRequestGuards.cleanup()
        startHubConsumer()
        scheduleHubAckRetries()
        clipboard.start()
        cleanupAccordingToPreferences(100)
        syncEnabled = uiPreferences.getBoolean("sync_enabled", true)
        if (syncEnabled) {
            scheduler.start()
            blobDispatcher.start()
            iconDispatcher.start()
            setLanEnabled(uiPreferences.getBoolean("lan_enabled_ui", preferences.getBoolean("lan_enabled", true)))
            connectHubIfConfigured()
        }
        if (syncEnabled) {
            if (pairingOrchestrator.resumePending()) refreshAfterStateChange()
            resumePendingRotation()
        }
        started = true
    }

    fun stop() {
        clipboard.stop()
        setLanEnabled(false)
        scheduler.stop()
        blobDispatcher.stop()
        iconDispatcher.stop()
        hub.stop()
        hubBackfillJob?.cancel(); hubBackfillJob = null
        hubBackfillRetryJob?.cancel(); hubBackfillRetryJob = null
        hubBackfillRetryAttempts = 0
        hubAckRetryJob?.cancel(); hubAckRetryJob = null
        hubConsumerJob?.cancel()
        hubConsumerJob = null
        synchronized(routeLock) { routes.values.forEach { it.dialJob?.cancel() }; routes.clear() }
        started = false
    }

    fun policy(): ClipboardPolicy = policyStore.load()

    suspend fun cleanupAccordingToPreferences(limit: Int = 100): Int {
        val unit = uiPreferences.getString("retention_unit", "day")
        var removed = 0
        if (unit != "forever") {
            val value = uiPreferences.getInt("retention_value", 30).coerceAtLeast(1).toLong()
            val hours = when (unit) { "hour" -> value; "week" -> value * 24 * 7; "month" -> value * 24 * 30; else -> value * 24 }
            removed += clipboardRepository.evictExpired(limit, hours)
        }
        val remaining = (limit - removed).coerceAtLeast(0)
        val maxCount = uiPreferences.getInt("max_count", 0)
        if (remaining > 0 && maxCount > 0) {
            val excess = (clipboardRepository.activeCount() - maxCount).coerceAtLeast(0)
            if (excess > 0) removed += clipboardRepository.evictExpired(minOf(remaining, excess), 24)
        }
        val storageLimit = uiPreferences.getInt("max_storage_mb", 0).takeIf { it > 0 }?.toLong()?.times(1024 * 1024)
        var budget = limit - removed
        while (storageLimit != null && budget > 0 && clipboardRepository.activeSizeBytes() > storageLimit) {
            val batch = clipboardRepository.evictExpired(minOf(25, budget), 24)
            if (batch == 0) break
            removed += batch; budget -= batch
        }
        return removed
    }

    fun setSyncEnabled(enabled: Boolean) {
        uiPreferences.edit().putBoolean("sync_enabled", enabled).apply()
        if (enabled == syncEnabled) return
        syncEnabled = enabled
        if (!started) return
        if (enabled) {
            scheduler.start(); blobDispatcher.start(); iconDispatcher.start()
            setLanEnabled(uiPreferences.getBoolean("lan_enabled_ui", true))
            scope.launch { connectHubIfConfigured() }
        } else {
            setLanEnabled(false); scheduler.stop(); blobDispatcher.stop(); iconDispatcher.stop(); hub.stop()
        }
    }

    suspend fun copyItem(id: String, mode: ClipboardPasteMode = ClipboardPasteMode.NORMAL): Boolean {
        val item = clipboardRepository.item(id) ?: return false
        val resource = if (item.kind == "files") clipboardRepository.resource(item.syncKey, item.sourceRevision)?.snapshotFile?.let(::File) else null
        return when (mode) {
            ClipboardPasteMode.NORMAL -> when (item.kind) {
                "image" -> clipboard.writeImage(item)
                "files" -> resource?.let { clipboard.writeFiles(item, it) } ?: false
                else -> clipboard.writeText(item)
            }
            ClipboardPasteMode.PLAIN_TEXT -> clipboard.writePlainText(item, if (item.kind == "text") item.content else item.summary.orEmpty())
            ClipboardPasteMode.PATH -> if (item.kind == "files") resource?.let { clipboard.writeFilePaths(item, it) } ?: false
                else clipboard.writePlainText(item)
        }
    }

    suspend fun toggleFavorite(id: String) {
        syncRepository.toggleFavorite(id)
        scheduler.wake()
    }

    suspend fun togglePinned(id: String) {
        syncRepository.togglePinned(id)
        scheduler.wake()
    }

    suspend fun updateNote(id: String, note: String?) {
        syncRepository.updateNote(id, note)
        scheduler.wake()
    }

    suspend fun assignGroup(id: String, groupId: String?) {
        syncRepository.assignGroup(id, groupId)
        scheduler.wake()
    }

    suspend fun saveGroup(id: String?, name: String, icon: String, hidden: Boolean, sortOrder: Int): String {
        val normalized = name.trim()
        require(normalized.codePointCount(0, normalized.length) in 1..80)
        val groupId = id ?: UuidV7.create()
        val old = id?.let { database.clipboardDao().group(it) }
        val now = ProtocolTime.now()
        syncRepository.upsertGroup(com.purepaste.app.storage.ClipboardGroupEntity(
            groupId, normalized, icon.take(16).ifBlank { "标签" }, hidden, sortOrder,
            old?.createdAt ?: now, now,
        ))
        scheduler.wake()
        return groupId
    }

    suspend fun deleteGroup(id: String) {
        syncRepository.deleteGroup(id)
        scheduler.wake()
    }

    fun pendingPairApprovals(): List<PairingEngine.ApprovalRequest> = pairing.pendingApprovals()

    suspend fun createSpace(name: String = "我的空间", hubUrl: String? = null, hubToken: String? = null): SyncStateEntity {
        val groupKey = ByteArray(32).also(SecureRandom()::nextBytes)
        val spaceId = UUID.randomUUID().toString()
        syncRepository.switchSpace(spaceId, name.trim().take(80), 1, groupKey, hubToken?.takeIf(String::isNotBlank))
        preferences.edit().apply {
            if (hubUrl.isNullOrBlank()) remove("hub_url") else putString("hub_url", hubUrl.trim().trimEnd('/'))
        }.apply()
        refreshAfterStateChange()
        return syncRepository.activeState()
    }

    suspend fun configureHub(url: String, token: String) {
        val normalized = url.trim().trimEnd('/')
        require(normalized.startsWith("https://") || normalized.startsWith("http://")) { "hub_url_invalid" }
        var state = syncRepository.activeState()
        if (state.spaceId.isBlank()) state = createSpace(hubUrl = normalized, hubToken = token)
        else {
            require(token.isNotBlank()) { "hub_token_required" }
            secrets.put(state.spaceId, state.keyEpoch, SecretPurpose.HUB_TOKEN, token.toByteArray())
            preferences.edit().putString("hub_url", normalized).apply()
            if (syncEnabled) connectHubIfConfigured()
        }
    }

    suspend fun disableHub() {
        preferences.edit().remove("hub_url").apply()
        hub.stop()
    }

    fun configuredHubUrl(): String = preferences.getString("hub_url", "").orEmpty()

    suspend fun pairingQrPayload(): String {
        var state = syncRepository.activeState()
        if (state.spaceId.isBlank()) state = createSpace()
        if (!lanEnabled) setLanEnabled(true)
        val host = localIpv4() ?: throw ProtocolFailure("lan_address_unavailable")
        return JSONObject()
            .put("protocol_version", 2)
            .put("request_id", UUID.randomUUID().toString())
            .put("device_id", deviceId)
            .put("device_name", deviceName)
            .put("space_id", state.spaceId)
            .put("tls_spki_sha256", tlsIdentity.spkiSha256Base64Url())
            .put("host", host)
            .put("port", lanServer.boundPort)
            .put("hub_url", configuredHubUrl().takeIf(String::isNotBlank))
            .toString()
    }

    fun parsePairingQr(raw: String): PairingQrTarget {
        val json = JSONObject(raw)
        require(json.getInt("protocol_version") == 2) { "unsupported_protocol_version" }
        return PairingQrTarget(
            protocolVersion = 2,
            requestId = json.getString("request_id"),
            deviceId = json.getString("device_id"),
            tlsSpkiSha256 = json.getString("tls_spki_sha256"),
            host = json.getString("host"),
            port = json.getInt("port"),
            hubUrl = json.optString("hub_url").takeIf(String::isNotBlank),
        )
    }

    suspend fun removePeer(deviceId: String) {
        database.syncDao().revokePeer(deviceId, ProtocolTime.now())
    }

    suspend fun reconnectPeer(deviceId: String) {
        val peer = database.syncDao().activePeer(deviceId) ?: return
        val host = peer.lanHost
        if (host != null) refreshPeerRoute(deviceId, host, peer.lanPort) else discovery.refreshLease()
        scheduler.wake()
    }

    suspend fun requestRemoteFile(syncKey: String) {
        val state = syncRepository.activeState()
        val transfer = database.syncDao().latestTransfer(state.spaceId, state.keyEpoch, syncKey) ?: return
        if (transfer.state in setOf("failed", "paused")) retryTransfer(transfer.transferId)
        else blobDispatcher.wake()
    }

    suspend fun cancelTransfer(transferId: String) {
        database.syncDao().cancelTransfer(transferId, ProtocolTime.now())
        database.syncDao().clearTransferRetryForUser(transferId)
    }

    suspend fun retryTransfer(transferId: String) {
        database.syncDao().clearTransferRetryForUser(transferId)
        database.syncDao().retryTransfer(transferId, ProtocolTime.now())
        blobDispatcher.wake()
    }

    suspend fun item(id: String) = clipboardRepository.item(id)

    suspend fun contentResource(syncKey: String, sourceRevision: String) = clipboardRepository.resource(syncKey, sourceRevision)

    private fun localIpv4(): String? = Collections.list(NetworkInterface.getNetworkInterfaces()).asSequence()
        .filter { runCatching { it.isUp && !it.isLoopback && !it.isVirtual }.getOrDefault(false) }
        .filter { network -> listOf("tun", "tap", "vpn", "docker", "veth", "virbr", "wg", "ppp").none(network.name.lowercase()::startsWith) }
        .flatMap { Collections.list(it.inetAddresses).asSequence() }
        .filterIsInstance<Inet4Address>()
        .firstOrNull { it.isSiteLocalAddress && !it.isLinkLocalAddress }
        ?.hostAddress

    suspend fun requestSourceIcon(hash: String) = withContext(Dispatchers.IO) {
        if (!ProtocolValidation.lowerHex(hash, 32)) return@withContext
        val task = database.syncDao().iconTask(hash)
        val local = task?.localFile?.let(::File)
        if (task?.state == "completed" && local?.isFile == true && ProtocolCrypto.sha256Hex(local.readBytes()) == hash) return@withContext
        database.syncDao().upsertIconTask((task ?: com.purepaste.app.storage.AndroidSourceIconTaskEntity(hash, updatedAt = ProtocolTime.now())).copy(
            state = "pending", nextRetryAt = null, lastError = null, updatedAt = ProtocolTime.now(),
        ))
        iconDispatcher.wake()
    }

    suspend fun deleteItem(item: ClipboardListItem, isFavoriteGroup: Boolean): Boolean {
        val blobId = clipboardRepository.item(item.id)?.blobId
        val deleted = syncRepository.deleteItem(item, policyStore.load().deletePolicy, isFavoriteGroup)
        if (deleted) {
            blobId?.let { withContext(Dispatchers.IO) { blobStore.removeBlob(it) } }
            scheduler.wake()
        }
        return deleted
    }

    fun setLanEnabled(enabled: Boolean) {
        if (enabled == lanEnabled) return
        lanEnabled = enabled
        preferences.edit().putBoolean("lan_enabled", enabled).apply()
        if (enabled) {
            val port = lanServer.start(ProtocolCrypto.stableLanPort(deviceId))
            discovery.start(port)
            networkMonitor.start()
        } else {
            networkMonitor.stop(); discovery.stop(); lanServer.stop()
        }
    }

    fun approvePairing(requestId: String, approved: Boolean): String? = pairing.setLocalApproval(requestId, approved)

    suspend fun beginPairing(target: PairingQrTarget, replaceExistingSpace: Boolean): PendingPairing =
        pairingOrchestrator.begin(target, replaceExistingSpace)

    suspend fun confirmPairing(requestId: String, sasConfirmed: Boolean): Boolean {
        val committed = pairingOrchestrator.confirm(requestId, sasConfirmed)
        if (committed) refreshAfterStateChange()
        return committed
    }

    /** 同一 rotation plan 跨重启复用；在线 peer 先交付，离线 peer 保留 pending 并在路由恢复后续传。 */
    suspend fun rotateKeys(newHubToken: String? = null): KeyRotationResult = rotationMutex.withLock {
        withContext(Dispatchers.IO) {
            val state = syncRepository.activeState()
            require(state.spaceId.isNotBlank() && state.keyEpoch >= 1)
            val configuredHubUrl = preferences.getString("hub_url", null)?.takeIf(String::isNotBlank)
            val currentHubToken = secrets.get(state.spaceId, state.keyEpoch, SecretPurpose.HUB_TOKEN)?.decodeToString()
            val hubEnabled = configuredHubUrl != null && !currentHubToken.isNullOrBlank()
            val existing = keyRotation.activePlan()
            val plan = existing ?: run {
                val targetToken = if (hubEnabled) {
                    val candidate = newHubToken?.trim()?.takeIf(String::isNotEmpty)
                        ?: ProtocolCrypto.base64Url(ByteArray(32).also(SecureRandom()::nextBytes))
                    require(candidate != currentHubToken) { "hub_token_must_change" }
                    candidate
                } else null
                keyRotation.preparePlan(
                    state.spaceId, state.keyEpoch, state.keyEpoch + 1, deviceId,
                    database.syncDao().activePeers().map { it.deviceId },
                    configuredHubUrl, targetToken,
                )
            }
            require(plan.spaceId == state.spaceId && state.keyEpoch in setOf(plan.fromEpoch, plan.toEpoch)) { "key_epoch_conflict" }
            requireRotatedHubToken(plan)
            deliverRotationPlan(plan)
            if (state.keyEpoch == plan.fromEpoch) {
                val newGroup = secrets.get(plan.spaceId, plan.toEpoch, SecretPurpose.GROUP_KEY) ?: throw ProtocolFailure("key_unavailable")
                val token = secrets.get(plan.spaceId, plan.toEpoch, SecretPurpose.HUB_TOKEN)?.decodeToString()
                keyRotation.commitLocal(plan.spaceId, plan.fromEpoch, plan.toEpoch, plan.rotationId, plan.requestBody, newGroup, plan.hubUrl, token)
                keyRotation.markLocalCommitted()
                refreshAfterStateChange()
            } else keyRotation.markLocalCommitted()
            markHubTokenHandoff(plan)
            KeyRotationResult(
                plan.toEpoch,
                plan.hubUrl?.let { secrets.get(plan.spaceId, plan.toEpoch, SecretPurpose.HUB_TOKEN)?.decodeToString() },
            )
        }
    }

    private suspend fun resumePendingRotation() {
        val plan = keyRotation.activePlan() ?: return
        rotationMutex.withLock {
            val state = syncRepository.activeState()
            if (state.spaceId != plan.spaceId || state.keyEpoch !in setOf(plan.fromEpoch, plan.toEpoch)) throw ProtocolFailure("key_epoch_conflict")
            requireRotatedHubToken(plan)
            deliverRotationPlan(plan)
            if (state.keyEpoch == plan.fromEpoch) {
                val group = secrets.get(plan.spaceId, plan.toEpoch, SecretPurpose.GROUP_KEY) ?: throw ProtocolFailure("key_unavailable")
                val token = secrets.get(plan.spaceId, plan.toEpoch, SecretPurpose.HUB_TOKEN)?.decodeToString()
                keyRotation.commitLocal(plan.spaceId, plan.fromEpoch, plan.toEpoch, plan.rotationId, plan.requestBody, group, plan.hubUrl, token)
                keyRotation.markLocalCommitted()
                refreshAfterStateChange()
            } else keyRotation.markLocalCommitted()
            markHubTokenHandoff(plan)
        }
    }

    private fun markHubTokenHandoff(plan: RotationPlan) {
        if (!plan.hubUrl.isNullOrBlank()) preferences.edit().putLong("hub_token_handoff_epoch", plan.toEpoch).commit()
    }

    suspend fun pendingHubTokenHandoff(): String? {
        val state = syncRepository.activeState()
        val epoch = preferences.getLong("hub_token_handoff_epoch", 0)
        if (epoch != state.keyEpoch) return null
        return secrets.get(state.spaceId, epoch, SecretPurpose.HUB_TOKEN)?.decodeToString()?.takeIf(String::isNotBlank)
    }

    fun clearHubTokenHandoff() { preferences.edit().remove("hub_token_handoff_epoch").apply() }

    private fun requireRotatedHubToken(plan: RotationPlan) {
        if (plan.hubUrl.isNullOrBlank()) return
        val oldToken = secrets.get(plan.spaceId, plan.fromEpoch, SecretPurpose.HUB_TOKEN)?.decodeToString()
        val newToken = secrets.get(plan.spaceId, plan.toEpoch, SecretPurpose.HUB_TOKEN)?.decodeToString()
        require(!oldToken.isNullOrBlank() && !newToken.isNullOrBlank() && newToken != oldToken) {
            "hub_token_rotation_required"
        }
    }

    private suspend fun deliverRotationPlan(plan: RotationPlan) {
        val oldGroup = secrets.get(plan.spaceId, plan.fromEpoch, SecretPurpose.GROUP_KEY) ?: throw ProtocolFailure("key_unavailable")
        val oldKeys = ProtocolCrypto.deriveKeys(oldGroup, plan.spaceId, plan.fromEpoch)
        plan.peerStates.filterValues { it != "delivered" }.keys.forEach { peerId ->
            val peer = database.syncDao().activePeer(peerId)
            if (peer == null) { keyRotation.markPeerDelivered(peerId); return@forEach } // 已撤销 peer 不再获新密钥。
            val host = peer.lanHost ?: return@forEach
            val port = peer.lanPort ?: return@forEach
            runCatching {
                pinnedLan.request(pinnedLan.client(host, peer.tlsSpkiSha256), "POST", "https://$host:$port/lan/v2/key-rotate", deviceId, plan.spaceId, plan.fromEpoch, oldKeys, plan.requestBody, lanServer.boundPort).use { response ->
                    if (!response.isSuccessful) throw ProtocolFailure("key_rotate_${response.code}")
                    val json = JSONObject(response.body?.string().orEmpty())
                    require(json.getInt("protocol_version") == 2 && json.getLong("to_key_epoch") == plan.toEpoch)
                    require(json.getString("status") in setOf("committed", "already_committed"))
                }
                keyRotation.markPeerDelivered(peerId)
            }
        }
        keyRotation.finishIfDelivered()
    }

    private suspend fun persistCapture(captured: CapturedClipboardItem) {
        val item = captured.entity
        val allowSync = !item.isSensitive || !policyStore.load().preventSensitiveSync
        var blob: BlobWire? = null
        var transfer: SyncBlobTransferEntity? = null
        val leaseId = captured.quotaLeaseId ?: UuidV7.create()
        if (allowSync && captured.contentFile != null && captured.inlineContent == null) {
            val state = syncRepository.activeState()
            if (state.spaceId.isNotBlank() && state.keyEpoch >= 1) {
                val group = secrets.get(state.spaceId, state.keyEpoch, SecretPurpose.GROUP_KEY) ?: throw ProtocolFailure("key_unavailable")
                val keys = ProtocolCrypto.deriveKeys(group, state.spaceId, state.keyEpoch)
                val blobId = ProtocolCrypto.blobId(keys.blobIdKey, item.contentHash)
                val count = if (captured.contentFile.length() == 0L) 1 else ((captured.contentFile.length() + BLOB_CHUNK_BYTES - 1) / BLOB_CHUNK_BYTES).toInt()
                blob = BlobWire(blobId, item.contentHash, captured.contentFile.length(), BLOB_CHUNK_BYTES, count, captured.isZip)
                transfer = SyncBlobTransferEntity(
                    UuidV7.create(), state.spaceId, state.keyEpoch, item.syncKey, blobId, item.contentHash,
                    "upload", "lan", captured.contentFile.absolutePath, leaseId, captured.contentFile.length(), 0,
                    BLOB_CHUNK_BYTES, count, state = "pending", updatedAt = ProtocolTime.now(),
                )
            }
        }
        val contentOverride = captured.inlineContent?.takeIf { allowSync }?.let(ProtocolCrypto::base64Url)
        val resource = captured.contentFile?.let { file -> AndroidContentResourceEntity(
            resourceId = UuidV7.create(), syncKey = item.syncKey, sourceRevision = item.sourceRevision,
            snapshotFile = file.absolutePath, isZip = captured.isZip, quotaLeaseId = leaseId,
            reservedBytes = maxOf(captured.reservedBytes, file.length()), state = "published", updatedAt = ProtocolTime.now(),
        ) }
        syncRepository.createItem(item, allowSync, blob, contentOverride, transfer, captured.sourceApp, captured.sourceIconFile, resource)
        if (item.kind == "image") {
            val uri = captured.contentFile?.let(Uri::fromFile) ?: captured.sourceUri
            if (uri != null) runCatching { thumbnailStore.ensureImageThumbnail(item, uri) }
        }
        // DB 引用已提交；后续维护失败不得让导入层删除已被引用的快照。
        runCatching { cleanupAccordingToPreferences(25) }
        scheduler.wake()
        blobDispatcher.wake()
        iconDispatcher.wake()
    }

    private fun startHubConsumer() {
        if (hubConsumerJob?.isActive == true) return
        hubConsumerJob = scope.launch {
            var current = database.syncDao().state()?.hubAppliedSeq ?: 0L
            suspend fun drain() {
                while (true) {
                    val entry = hubBuffer.firstEntry() ?: break
                    val sequence = entry.key
                    if (sequence != current + 1 && sequence !in hubBackfillSafeSequences) {
                        requestHubBackfill(current, sequence, force = true)
                        break
                    }
                    val record = entry.value
                    try {
                        val committed = inbound.commit(record, "hub_apply", sequence)
                        try {
                            hub.applyAck(committed.ack)
                        } catch (error: Throwable) {
                            persistHubAckRetry(committed, sequence, error)
                            break
                        }
                        inbound.afterAckFlushed(committed)
                        check(database.syncDao().advanceHubApplied(sequence, ProtocolTime.now()) == 1)
                        blobDispatcher.wake()
                        iconDispatcher.wake()
                        hubBuffer.remove(sequence)
                        hubBackfillSafeSequences.remove(sequence)
                        current = sequence
                    } catch (cancelled: CancellationException) {
                        throw cancelled
                    } catch (_: Throwable) {
                        break
                    }
                }
            }
            for (input in hubInputs) {
                when (input) {
                    is HubInput.Boundary -> {
                        if (input.latest < 0 || input.minimum !in 0..input.latest) continue
                        if (current < input.minimum) {
                            database.syncDao().applyHubRetentionBoundary(input.latest, input.minimum, ProtocolTime.now())
                            current = database.syncDao().state()?.hubAppliedSeq ?: current
                            hubBuffer.headMap(current + 1).clear()
                        } else database.syncDao().observeHubBoundary(input.latest, input.minimum, ProtocolTime.now())
                        requestHubBackfill(current, input.latest)
                    }
                    is HubInput.BackfillPage -> {
                        val page = input.page
                        if (page.latestSeq < 0 || page.minAvailableSeq !in 0..page.latestSeq) continue
                        if (page.trimmed && current < page.minAvailableSeq) {
                            database.syncDao().applyHubRetentionBoundary(page.latestSeq, page.minAvailableSeq, ProtocolTime.now())
                            current = database.syncDao().state()?.hubAppliedSeq ?: current
                            hubBuffer.headMap(current + 1).clear()
                            hubBackfillSafeSequences.headSet(current + 1).clear()
                        } else database.syncDao().observeHubBoundary(page.latestSeq, page.minAvailableSeq, ProtocolTime.now())
                        page.events.sortedBy { it.hubSeq }.forEach { event ->
                            if (event.hubSeq > current) {
                                hubBuffer.putIfAbsent(event.hubSeq, event.record)
                                hubBackfillSafeSequences.add(event.hubSeq)
                            }
                        }
                    }
                    is HubInput.RecordsCleared -> {
                        if (input.latest < 0 || input.minimum !in 0..input.latest) continue
                        database.syncDao().applyHubRetentionBoundary(input.latest, input.minimum, ProtocolTime.now())
                        current = database.syncDao().state()?.hubAppliedSeq ?: current
                        hubBuffer.headMap(current + 1).clear()
                        hubBackfillSafeSequences.headSet(current + 1).clear()
                        requestHubBackfill(current, input.latest, force = true)
                    }
                    is HubInput.Event -> if (input.sequence > current) {
                        check(database.syncDao().observeHubEvent(input.sequence, ProtocolTime.now()) == 1)
                        if (hubBuffer.size >= 512 && !hubBuffer.containsKey(input.sequence)) {
                            requestHubBackfill(current, input.sequence, force = true)
                        } else {
                            hubBuffer.putIfAbsent(input.sequence, input.record)
                        }
                    }
                    is HubInput.Ack -> runCatching {
                        require(input.ack.route == "hub_ingest" || input.ack.route == "hub_apply")
                        val expected = syncRepository.recordForEvent(input.ack.eventId) ?: throw ProtocolFailure("ack_event_not_found")
                        syncRepository.recordAck(expected, input.ack, input.ack.route, input.ack.peerDeviceId)
                    }
                    HubInput.ResumeRequired -> {
                        val state = database.syncDao().state()
                        requestHubBackfill(current, state?.hubObservedLatestSeq ?: current, force = true)
                    }
                    HubInput.Reset -> { hubBuffer.clear(); hubBackfillSafeSequences.clear(); current = database.syncDao().state()?.hubAppliedSeq ?: 0L }
                }
                if (hubOverflow.getAndSet(false)) {
                    requestHubBackfill(current, database.syncDao().state()?.hubObservedLatestSeq ?: current, force = true)
                }
                drain()
            }
        }
    }

    private suspend fun persistHubAckRetry(value: CommittedInbound, hubSeq: Long, error: Throwable) {
        val dao = database.syncDao()
        val previous = dao.hubAckRetry(value.ack.eventId)
        val attempts = (previous?.attempts ?: 0) + 1
        val schedule = longArrayOf(2, 5, 15, 30, 60, 300)
        val now = ProtocolTime.now()
        dao.upsertHubAckRetry(AndroidHubAckRetryEntity(
            eventId = value.ack.eventId, hubSeq = hubSeq, ackJson = ProtocolJson.codec.encodeToString(value.ack),
            syncKey = value.ack.syncKey, contentChanged = value.commit.contentChanged, attempts = attempts,
            nextRetryAt = ProtocolTime.plusSeconds(now, schedule[minOf(attempts - 1, schedule.lastIndex)]),
            lastError = error.message?.take(512) ?: "hub_apply_ack_failed", updatedAt = now,
        ))
        scheduleHubAckRetries()
    }

    private suspend fun scheduleHubAckRetries() {
        hubAckRetryJob?.cancel()
        val next = database.syncDao().nextHubAckRetryAt() ?: return
        val waitMillis = (java.time.Instant.parse(next).toEpochMilli() - System.currentTimeMillis()).coerceAtLeast(0)
        hubAckRetryJob = scope.launch {
            delay(waitMillis)
            val retry = database.syncDao().dueHubAckRetry(ProtocolTime.now()) ?: return@launch
            val ack = ProtocolJson.codec.decodeFromJsonElement<EventAck>(ProtocolJson.codec.parseToJsonElement(retry.ackJson))
            runCatching { hub.applyAck(ack) }.onSuccess {
                database.syncDao().deleteHubAckRetry(retry.eventId)
                val state = database.syncDao().state()
                if (state != null && state.hubAppliedSeq < retry.hubSeq) {
                    check(database.syncDao().advanceHubApplied(retry.hubSeq, ProtocolTime.now()) == 1)
                }
                inbound.afterPersistedAck(retry.syncKey, retry.contentChanged)
                hubInputs.send(HubInput.Reset)
                hubInputs.send(HubInput.ResumeRequired)
            }.onFailure { error ->
                val attempts = retry.attempts + 1
                val schedule = longArrayOf(2, 5, 15, 30, 60, 300)
                val now = ProtocolTime.now()
                database.syncDao().upsertHubAckRetry(retry.copy(
                    attempts = attempts, nextRetryAt = ProtocolTime.plusSeconds(now, schedule[minOf(attempts - 1, schedule.lastIndex)]),
                    lastError = error.message?.take(512) ?: "hub_apply_ack_failed", updatedAt = now,
                ))
            }
            hubAckRetryJob = null
            scheduleHubAckRetries()
        }
    }

    private fun requestHubBackfill(after: Long, latest: Long, force: Boolean = false) {
        if (!force && latest <= after) return
        if (hubBackfillJob?.isActive == true) {
            hubBackfillFollowUp.set(true)
            return
        }
        hubBackfillRetryJob?.cancel()
        hubBackfillRetryJob = null
        hubBackfillJob = scope.launch {
            var completed = false
            try {
                var cursor = after
                while (true) {
                    val page = hub.backfill(cursor)
                    hubInputs.send(HubInput.BackfillPage(page))
                    if (!page.hasMore) {
                        completed = true
                        break
                    }
                    require(page.nextSeq > cursor) { "invalid_backfill_cursor" }
                    cursor = page.nextSeq
                }
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (_: Throwable) {
                scheduleHubBackfillRetry()
            } finally {
                hubBackfillJob = null
                if (completed) hubBackfillRetryAttempts = 0
                if (hubBackfillFollowUp.getAndSet(false)) hubInputs.send(HubInput.ResumeRequired)
            }
        }
    }

    private fun scheduleHubBackfillRetry() {
        if (hubBackfillRetryJob?.isActive == true) return
        val schedule = longArrayOf(2, 5, 15, 30)
        val delaySeconds = schedule[minOf(hubBackfillRetryAttempts, schedule.lastIndex)]
        hubBackfillRetryAttempts = (hubBackfillRetryAttempts + 1).coerceAtMost(schedule.size)
        hubBackfillRetryJob = scope.launch {
            delay(delaySeconds * 1_000L)
            hubBackfillRetryJob = null
            hubInputs.send(HubInput.ResumeRequired)
        }
    }

    private suspend fun handleLanRequest(request: LanHttpRequest, peer: AuthenticatedPeer?): LanHttpResponse {
        if (request.path.startsWith("/lan/v2/pair/")) return pairing.handle(request)
        if (request.path == "/v2/health") {
            val health = JSONObject()
                .put("protocol_version", 2)
                .put("supported_protocol_versions", JSONArray().put(2))
                .put("crypto_profile", 1)
                .put("envelope_version", 1)
                .put("tls_min", "1.2")
                .put("transports", JSONArray().put("https").put("wss"))
                .put("limits", JSONObject()
                    .put("event_plaintext_bytes", MAX_DECRYPTED_EVENT_BYTES)
                    .put("event_record_json_bytes", MAX_EVENT_JSON_BYTES)
                    .put("event_batch_json_bytes", 8 * 1024 * 1024)
                    .put("event_batch_count", 100)
                    .put("ws_read_limit_min_bytes", MAX_WS_MESSAGE_BYTES)
                    .put("blob_chunk_bytes", BLOB_CHUNK_BYTES))
                .put("capabilities", JSONObject()
                    .put("hub_apply_ack", true)
                    .put("frozen_blob_complete", true)
                    .put("pairing_commit_reveal", true))
                .put("server_time", ProtocolTime.now())
            return LanHttpResponse(200, health.toString().toByteArray())
        }
        if (request.path == "/lan/v2/key-rotate") {
            val response = keyRotation.receive(request, requireNotNull(peer))
            return response.copy(afterFlush = { refreshAfterStateChange() })
        }
        blobStore.handle(request, requireNotNull(peer))?.let { return it }
        if (request.path.startsWith("/v2/assets/app-icon/")) return handleIcon(request, requireNotNull(peer))
        return when (request.path) {
            "/v2/events", "/lan/v2/events" -> when (request.method) {
                "POST" -> handleEvents(request, requireNotNull(peer))
                "GET" -> handleLanBackfill(request, requireNotNull(peer))
                else -> ProtocolValidator.error(404, "route_not_found")
            }
            else -> ProtocolValidator.error(404, "route_not_found")
        }
    }

    private suspend fun handleEvents(request: LanHttpRequest, peer: AuthenticatedPeer): LanHttpResponse {
        val root = ProtocolJson.codec.parseToJsonElement(request.body.decodeToString()).jsonObject
        if (root["protocol_version"]?.toString() != "2") throw ProtocolFailure("unsupported_protocol_version")
        val events = root["events"]?.jsonArray ?: throw ProtocolFailure("invalid_event_record")
        require(events.size <= 100)
        val records = events.map { ProtocolJson.codec.decodeFromJsonElement<EventRecord>(it) }
        val committed = mutableListOf<CommittedInbound>()
        val rejected = mutableListOf<EventRejection>()
        records.forEach { record ->
            try {
                committed += inbound.commit(record, "peer_lan", authenticatedPeer = peer)
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: Throwable) {
                val rejectionCode = ((error as? ProtocolFailure)?.code ?: error.message)
                    ?.takeIf { it.matches(Regex("[a-z][a-z0-9_]{0,63}")) }
                    ?: "invalid_event_payload"
                rejected += EventRejection(
                    record.eventId, record.senderDeviceId, record.senderSeq,
                    rejectionCode,
                    "事件未提交",
                )
            }
        }
        val body = ProtocolJson.codec.encodeToString(EventSubmitResponse(2, committed.map { it.ack }, rejected)).toByteArray()
        return LanHttpResponse(200, body, afterFlush = {
            committed.forEach { inbound.afterAckFlushed(it) }
            blobDispatcher.wake()
            iconDispatcher.wake()
        })
    }

    private suspend fun handleLanBackfill(request: LanHttpRequest, peer: AuthenticatedPeer): LanHttpResponse {
        val values = request.target.substringAfter('?', "").split('&').filter(String::isNotBlank).associate { part ->
            part.substringBefore('=') to part.substringAfter('=', "")
        }
        val after = values["after"]?.toLongOrNull() ?: 0L
        val limit = values["limit"]?.toIntOrNull() ?: 100
        if (after < 0 || limit !in 1..100) throw ProtocolFailure("invalid_cursor")
        val page = syncRepository.localBackfill(after, limit)
        require(page.events.all { it.record.senderDeviceId == deviceId && it.record.spaceId == peer.spaceId && it.record.keyEpoch == peer.keyEpoch })
        return LanHttpResponse(200, ProtocolJson.codec.encodeToString(page).toByteArray())
    }

    private suspend fun lanWebSocketHello(peer: AuthenticatedPeer): String {
        val page = syncRepository.localBackfill(0, 1)
        require(peer.spaceId == stateSnapshot.get().spaceId && peer.keyEpoch == stateSnapshot.get().keyEpoch)
        return "{\"type\":\"hello\",\"protocol_version\":2,\"crypto_profile\":1,\"latest_seq\":${page.latestSeq},\"min_available_seq\":${page.minAvailableSeq},\"server_time\":\"${ProtocolTime.now()}\"}"
    }

    private suspend fun handleLanWebSocket(message: String, peer: AuthenticatedPeer): WebSocketReply? {
        val root = ProtocolJson.codec.parseToJsonElement(message).jsonObject
        require(root["protocol_version"]?.toString() == "2")
        return when (root["type"]?.toString()?.trim('"')) {
            "event" -> {
                val value = inbound.commit(ProtocolJson.codec.decodeFromJsonElement(requireNotNull(root["record"])), "peer_lan", authenticatedPeer = peer)
                WebSocketReply("{\"type\":\"ack\",\"protocol_version\":2,\"ack\":${ProtocolJson.codec.encodeToString(value.ack)}}") {
                    inbound.afterAckFlushed(value)
                    blobDispatcher.wake()
                    iconDispatcher.wake()
                }
            }
            "ack" -> {
                val ack = ProtocolJson.codec.decodeFromJsonElement<EventAck>(requireNotNull(root["ack"]))
                val expected = syncRepository.recordForEvent(ack.eventId) ?: throw ProtocolFailure("ack_event_not_found")
                ack.requireMatches(expected, "peer_lan", peer.deviceId)
                syncRepository.recordAck(expected, ack, "peer_lan", peer.deviceId)
                WebSocketReply("{\"type\":\"ack_received\",\"protocol_version\":2,\"event_id\":\"${ack.eventId}\"}")
            }
            else -> null
        }
    }

    private suspend fun handleIcon(request: LanHttpRequest, peer: AuthenticatedPeer): LanHttpResponse {
        val hash = request.path.substringAfterLast('/')
        require(hash.matches(Regex("[0-9a-f]{64}")))
        val file = iconEnvelopeFile(peer.spaceId, peer.keyEpoch, hash)
        return when (request.method) {
            "PUT" -> {
                val contentType = request.header("Content-Type")?.substringBefore(';')?.trim()?.lowercase()
                if (contentType != "application/octet-stream") return ProtocolValidator.error(415, "unsupported_media_type")
                require(request.body.size in 34..131_072)
                if (ProtocolCrypto.appIconEpoch(request.body) != peer.keyEpoch) throw ProtocolFailure("key_epoch_mismatch")
                val key = secrets.get(peer.spaceId, peer.keyEpoch, SecretPurpose.DERIVED_ENC) ?: throw ProtocolFailure("key_unavailable")
                appIcons.decrypt(request.body, hash, peer.spaceId, peer.keyEpoch, key)
                val status = if (file.isFile) "already_committed" else {
                    val temporary = File(iconDirectory, ".$hash.${System.nanoTime()}.tmp")
                    temporary.writeBytes(request.body)
                    try {
                        Files.move(temporary.toPath(), file.toPath(), StandardCopyOption.ATOMIC_MOVE)
                        "committed"
                    } catch (_: java.nio.file.FileAlreadyExistsException) {
                        "already_committed"
                    } finally { temporary.delete() }
                }
                LanHttpResponse(200, "{\"protocol_version\":2,\"status\":\"$status\"}".toByteArray())
            }
            "GET" -> if (file.isFile) LanHttpResponse(
                200, file.readBytes(), "application/octet-stream", mapOf("X-Key-Epoch" to peer.keyEpoch.toString()),
            ) else ProtocolValidator.error(404, "icon_not_found")
            else -> ProtocolValidator.error(404, "route_not_found")
        }
    }

    suspend fun publishAppIcon(png: ByteArray): String = withContext(Dispatchers.IO) {
        val state = syncRepository.activeState()
        val key = secrets.get(state.spaceId, state.keyEpoch, SecretPurpose.DERIVED_ENC) ?: throw ProtocolFailure("key_unavailable")
        val (hash, envelope) = appIcons.encrypt(png, state.spaceId, state.keyEpoch, key)
        val local = iconEnvelopeFile(state.spaceId, state.keyEpoch, hash)
        if (!local.isFile) {
            val temporary = File(iconDirectory, ".$hash.${System.nanoTime()}.tmp")
            temporary.writeBytes(envelope)
            Files.move(temporary.toPath(), local.toPath(), StandardCopyOption.ATOMIC_MOVE, StandardCopyOption.REPLACE_EXISTING)
        }
        val group = secrets.get(state.spaceId, state.keyEpoch, SecretPurpose.GROUP_KEY) ?: throw ProtocolFailure("key_unavailable")
        val keys = ProtocolCrypto.deriveKeys(group, state.spaceId, state.keyEpoch)
        database.syncDao().activePeers().forEach { peer ->
            val host = peer.lanHost ?: return@forEach
            val port = peer.lanPort ?: return@forEach
            runCatching {
                pinnedLan.request(pinnedLan.client(host, peer.tlsSpkiSha256), "PUT", "https://$host:$port/v2/assets/app-icon/$hash", deviceId, state.spaceId, state.keyEpoch, keys, envelope, lanServer.boundPort, contentType = "application/octet-stream").use {
                    if (!it.isSuccessful) throw ProtocolFailure("icon_put_${it.code}")
                }
            }
        }
        hubConfiguration(state)?.let { appIcons.put(blobHttp, it.baseUrl, hash, envelope, hubHeaders(it)) }
        hash
    }

    suspend fun fetchAppIcon(hash: String): ByteArray = withContext(Dispatchers.IO) {
        require(hash.matches(Regex("[0-9a-f]{64}")))
        val state = syncRepository.activeState()
        val key = secrets.get(state.spaceId, state.keyEpoch, SecretPurpose.DERIVED_ENC) ?: throw ProtocolFailure("key_unavailable")
        val local = iconEnvelopeFile(state.spaceId, state.keyEpoch, hash)
        if (local.isFile) {
            runCatching { appIcons.decrypt(local.readBytes(), hash, state.spaceId, state.keyEpoch, key) }
                .onSuccess { return@withContext it }
            local.delete()
        }
        val envelope = fetchEncryptedIconFromRoutes(hash, state)
        val plain = appIcons.decrypt(envelope, hash, state.spaceId, state.keyEpoch, key)
        val temporary = File(iconDirectory, ".$hash.${System.nanoTime()}.tmp")
        try {
            temporary.writeBytes(envelope)
            Files.move(temporary.toPath(), local.toPath(), StandardCopyOption.ATOMIC_MOVE, StandardCopyOption.REPLACE_EXISTING)
        } finally { temporary.delete() }
        plain
    }

    private suspend fun fetchEncryptedIconFromRoutes(hash: String, state: SyncStateEntity): ByteArray {
        val group = secrets.get(state.spaceId, state.keyEpoch, SecretPurpose.GROUP_KEY) ?: throw ProtocolFailure("key_unavailable")
        val keys = ProtocolCrypto.deriveKeys(group, state.spaceId, state.keyEpoch)
        for (peer in database.syncDao().activePeers()) {
            val host = peer.lanHost ?: continue; val port = peer.lanPort ?: continue
            val bytes = runCatching {
                pinnedLan.request(pinnedLan.client(host, peer.tlsSpkiSha256), "GET", "https://$host:$port/v2/assets/app-icon/$hash", deviceId, state.spaceId, state.keyEpoch, keys, lanPort = lanServer.boundPort).use {
                    if (!it.isSuccessful) throw ProtocolFailure("icon_get_${it.code}")
                    require(it.header("X-Key-Epoch") == state.keyEpoch.toString()) { "key_epoch_mismatch" }
                    require(it.body?.contentType()?.let { type -> type.type == "application" && type.subtype == "octet-stream" } == true) { "invalid_content_type" }
                    (it.body?.bytes() ?: throw ProtocolFailure("empty_icon")).also { bytes -> require(bytes.size in 34..131_072) }
                }
            }.getOrNull()
            if (bytes != null) return bytes
        }
        val config = hubConfiguration(state) ?: throw ProtocolFailure("icon_route_unavailable")
        return appIcons.get(blobHttp, config.baseUrl, hash, hubHeaders(config))
    }

    private suspend fun deliverPeer(peerId: String, record: EventRecord): Unit = withContext(Dispatchers.IO) {
        val peer = database.syncDao().activePeer(peerId) ?: throw ProtocolFailure("peer_not_found")
        val currentJob = currentCoroutineContext()[Job] ?: throw ProtocolFailure("delivery_job_missing")
        val endpoint = synchronized(routeLock) {
            val current = routes[peerId] ?: RouteLease(0, host = peer.lanHost, port = peer.lanPort)
            val host = current.host ?: throw ProtocolFailure("peer_route_unavailable")
            val port = current.port ?: throw ProtocolFailure("peer_route_unavailable")
            routes[peerId] = current.copy(dialJob = currentJob)
            Triple(current.generation, host, port)
        }
        val generation = endpoint.first
        val host = endpoint.second
        val port = endpoint.third
        try {
            val group = secrets.get(record.spaceId, record.keyEpoch, SecretPurpose.GROUP_KEY) ?: throw ProtocolFailure("key_unavailable")
            val keys = ProtocolCrypto.deriveKeys(group, record.spaceId, record.keyEpoch)
            val body = "{\"protocol_version\":2,\"events\":[${ProtocolJson.codec.encodeToString(record)}]}".toByteArray()
            pinnedLan.request(pinnedLan.client(host, peer.tlsSpkiSha256), "POST", "https://$host:$port/v2/events", deviceId, record.spaceId, record.keyEpoch, keys, body, lanServer.boundPort).use { response ->
                if (!response.isSuccessful) throw ProtocolFailure("peer_${response.code}")
                if (synchronized(routeLock) { routes[peerId]?.generation } != generation) throw ProtocolFailure("peer_route_changed")
                val result = ProtocolJson.codec.decodeFromString<EventSubmitResponse>(response.body?.string().orEmpty())
                require(result.protocolVersion == 2 && result.acks.size + result.rejected.size == 1)
                result.rejected.singleOrNull()?.let { rejected -> require(rejected.matches(record)); throw ProtocolFailure(rejected.code) }
                val ack = result.acks.singleOrNull() ?: throw ProtocolFailure("missing_peer_ack")
                ack.requireMatches(record, "peer_lan", peerId)
                syncRepository.recordAck(record, ack, "peer_lan", peerId)
            }
        } finally {
            synchronized(routeLock) {
                val lease = routes[peerId]
                if (lease?.generation == generation && lease.dialJob === currentJob) routes[peerId] = lease.copy(dialJob = null)
            }
        }
    }

    private suspend fun refreshPeerRoute(peerId: String, host: String, advertisedPort: Int?) {
        val stored = database.syncDao().activePeer(peerId) ?: return
        val port = advertisedPort ?: stored.lanPort ?: return
        synchronized(routeLock) {
            val old = routes[peerId] ?: RouteLease(0)
            old.dialJob?.cancel(CancellationException("peer_route_refreshed"))
            routes[peerId] = RouteLease(old.generation + 1, host = host, port = port)
        }
        database.syncDao().refreshPeerRoute(peerId, host, port, ProtocolTime.now())
        syncRepository.addPeerBackfillRoute(peerId)
        runCatching { resumePendingRotation() }
        scheduler.wake(); blobDispatcher.wake()
    }

    private suspend fun lanBlobTransports(spaceId: String, keyEpoch: Long): List<BlobTransport> {
        val group = secrets.get(spaceId, keyEpoch, SecretPurpose.GROUP_KEY) ?: return emptyList()
        val keys = ProtocolCrypto.deriveKeys(group, spaceId, keyEpoch)
        return database.syncDao().activePeers().mapNotNull { peer ->
            val endpoint = synchronized(routeLock) { routes[peer.deviceId]?.let { it.host to it.port } }
            val host = endpoint?.first ?: peer.lanHost ?: return@mapNotNull null
            val port = endpoint?.second ?: peer.lanPort ?: return@mapNotNull null
            SignedLanBlobTransport(pinnedLan, pinnedLan.client(host, peer.tlsSpkiSha256), "https://$host:$port", deviceId, spaceId, keyEpoch, keys, lanServer.boundPort)
        }
    }

    private suspend fun hubBlobTransport(spaceId: String, keyEpoch: Long): BlobTransport? {
        val state = syncRepository.activeState()
        if (state.spaceId != spaceId || state.keyEpoch != keyEpoch) return null
        val config = hubConfiguration(state) ?: return null
        return HttpBlobTransport(blobHttp, config.baseUrl, { hubHeaders(config) }, spaceId, keyEpoch)
    }

    private suspend fun blobRouteTransport(targetScope: String, spaceId: String, keyEpoch: Long): BlobTransport? {
        if (targetScope == "hub") return hubBlobTransport(spaceId, keyEpoch)
        val peerId = targetScope.removePrefix("peer:").takeIf { targetScope.startsWith("peer:") } ?: return null
        val peer = database.syncDao().activePeer(peerId) ?: return null
        val endpoint = synchronized(routeLock) { routes[peerId]?.let { it.host to it.port } }
        val host = endpoint?.first ?: peer.lanHost ?: return null
        val port = endpoint?.second ?: peer.lanPort ?: return null
        val group = secrets.get(spaceId, keyEpoch, SecretPurpose.GROUP_KEY) ?: return null
        return SignedLanBlobTransport(
            pinnedLan, pinnedLan.client(host, peer.tlsSpkiSha256), "https://$host:$port", deviceId, spaceId, keyEpoch,
            ProtocolCrypto.deriveKeys(group, spaceId, keyEpoch), lanServer.boundPort,
        )
    }

    private suspend fun onBlobDownloaded(syncKey: String) {
        val item = clipboardRepository.item(syncKey) ?: return
        val resource = clipboardRepository.resource(item.syncKey, item.sourceRevision)
        var publishedResource: File? = null
        if (resource != null) {
            var published = File(resource.snapshotFile)
            if (resource.isZip) {
                val destination = File(contentRoot, "published/${item.syncKey}-${item.sourceRevision}")
                destination.parentFile?.mkdirs()
                if (!destination.isDirectory) SafeZip.extract(published, destination)
                if (destination.isDirectory) published.delete()
                published = destination
            }
            require(published.exists()) { "content_publish_missing" }
            database.syncDao().publishContentResource(resource.resourceId, published.absolutePath, "published", ProtocolTime.now())
            quotaLeases.release(resource.quotaLeaseId)
            publishedResource = published
        }
        if (item.kind == "image") {
            val file = File(context.filesDir, item.content)
            if (file.isFile) {
                runCatching { thumbnailStore.ensureImageThumbnail(item, Uri.fromFile(file)) }
                if (policyStore.load().autoWriteClipboard) clipboard.writeImage(item)
            }
        } else if (item.kind == "files" && policyStore.load().autoWriteClipboard) {
            publishedResource?.let { clipboard.writeFiles(item, it) }
        }
    }

    private suspend fun connectHubIfConfigured() {
        val state = syncRepository.activeState()
        val config = hubConfiguration(state) ?: run { hub.stop(); return }
        database.syncDao().addHubBlobRoutes(state.spaceId, ProtocolTime.now())
        hub.connect(config)
        blobDispatcher.wake()
        scope.launch { runCatching { hubManagement.refreshCurrentDevice(deviceName, BuildConfig.VERSION_NAME) } }
    }

    private fun hubConfiguration(state: SyncStateEntity): HubConfig? {
        if (state.spaceId.isBlank() || state.keyEpoch < 1) return null
        val url = preferences.getString("hub_url", null)?.takeIf(String::isNotBlank) ?: return null
        val token = secrets.get(state.spaceId, state.keyEpoch, SecretPurpose.HUB_TOKEN)?.decodeToString()?.takeIf(String::isNotBlank) ?: return null
        return HubConfig(url, token, deviceId, state.spaceId, state.keyEpoch)
    }

    private fun hubHeaders(config: HubConfig) = mapOf(
        "X-PurePaste-Protocol" to "2", "X-Device-Id" to deviceId,
        "X-Space-Id" to config.spaceId, "X-Key-Epoch" to config.keyEpoch.toString(),
        "Authorization" to "Bearer ${config.token}",
    )

    private suspend fun refreshActiveSnapshot() { stateSnapshot.set(syncRepository.activeState()) }

    private suspend fun refreshAfterStateChange() {
        scheduler.stop()
        blobDispatcher.stop()
        iconDispatcher.stop()
        hubBackfillJob?.cancel()
        synchronized(routeLock) { routes.values.forEach { it.dialJob?.cancel() }; routes.clear() }
        refreshActiveSnapshot()
        database.syncDao().requeueLocalIcons(ProtocolTime.now())
        hubInputs.send(HubInput.Reset)
        if (lanEnabled) { discovery.stop(); discovery.start(lanServer.boundPort) }
        if (syncEnabled) {
            connectHubIfConfigured()
            scheduler.start(); blobDispatcher.start(); iconDispatcher.start()
            scheduler.wake(); blobDispatcher.wake(); iconDispatcher.wake()
        }
    }

    private fun iconEnvelopeFile(spaceId: String, keyEpoch: Long, hash: String): File =
        File(iconDirectory, "$spaceId-$keyEpoch-$hash.bin")

    private suspend fun bootstrapPayload(): ByteArray {
        val state = syncRepository.activeState()
        require(state.spaceId.isNotBlank() && state.keyEpoch >= 1)
        val group = secrets.get(state.spaceId, state.keyEpoch, SecretPurpose.GROUP_KEY) ?: throw ProtocolFailure("key_unavailable")
        val token = secrets.get(state.spaceId, state.keyEpoch, SecretPurpose.HUB_TOKEN)?.decodeToString()
        val json = JSONObject().put("space_id", state.spaceId).put("space_name", state.spaceName).put("key_epoch", state.keyEpoch)
            .put("group_key", ProtocolCrypto.base64Url(group)).put("device_id", deviceId).put("device_name", deviceName).put("platform", "android")
            .put("tls_spki_sha256", tlsIdentity.spkiSha256Base64Url())
        preferences.getString("hub_url", null)?.takeIf(String::isNotBlank)?.let { json.put("hub_url", it) }
        token?.takeIf(String::isNotBlank)?.let { json.put("hub_token", it) }
        return json.toString().toByteArray()
    }
}
