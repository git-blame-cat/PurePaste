package com.purepaste.app.sync

import android.content.Context
import android.net.ConnectivityManager
import android.net.Network
import android.net.Uri
import android.os.PowerManager
import android.util.Log
import com.purepaste.app.BuildConfig
import com.purepaste.app.clipboard.CapturedClipboardItem
import com.purepaste.app.clipboard.ClipboardCaptureController
import com.purepaste.app.clipboard.ClipboardLoopGuard
import com.purepaste.app.clipboard.ClipboardPolicy
import com.purepaste.app.clipboard.ClipboardPolicyStore
import com.purepaste.app.clipboard.ContentQuotaLeaseStore
import com.purepaste.app.clipboard.SourceIconFiles
import com.purepaste.app.crypto.KeystoreSecretStore
import com.purepaste.app.crypto.ProtocolCrypto
import com.purepaste.app.crypto.ProtocolTime
import com.purepaste.app.crypto.TlsIdentityStore
import com.purepaste.app.crypto.UuidV7
import com.purepaste.app.platform.AndroidModeManager
import com.purepaste.app.platform.PurePastePreferences
import com.purepaste.app.storage.ClipboardGroupEntity
import com.purepaste.app.storage.ClipboardItemEntity
import com.purepaste.app.storage.ClipboardListItem
import com.purepaste.app.storage.ClipboardRepository
import com.purepaste.app.storage.PurePasteDatabase
import com.purepaste.app.storage.SyncItemBlobDetail
import com.purepaste.app.storage.SyncStateEntity
import com.purepaste.app.storage.ThumbnailStore
import com.purepaste.app.storage.inImmediateTransaction
import java.io.File
import java.time.Instant
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicReference
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import org.json.JSONArray
import org.json.JSONObject

enum class ClipboardPasteMode { NORMAL, PLAIN_TEXT, PATH }
data class KeyRotationResult(val keyEpoch: Long, val hubToken: String?)
data class LocalContentInfo(
    val file: File? = null,
    val isZip: Boolean = false,
    val externalUri: Uri? = null,
    val isExternalTree: Boolean = false,
) {
    val isAvailable: Boolean
        get() = (file?.exists() == true) || externalUri != null
}

data class TransferBadgeSummary(
    val activeCount: Int = 0,
    val failedCount: Int = 0,
)

data class CloudRecordsPage(
    val records: List<DecryptedCloudRecord>,
    val total: Int,
    val hasMore: Boolean,
    val nextBeforeSeq: Long?,
    val hubStatus: HubSpaceStatus,
)

/** Application/FGS 持有的 Android Protocol Suite v3 运行时门面（核心能力拆至 HubSyncRunner / LanSyncRunner / 各专职 Coordinator）。 */
class PurePasteRuntime(private val context: Context, private val scope: CoroutineScope) {
    private val preferences = context.getSharedPreferences("purepaste_meta", Context.MODE_PRIVATE)
    private val uiPreferences = context.getSharedPreferences("purepaste_ui", Context.MODE_PRIVATE)
    private val appPrefs = PurePastePreferences.get(context)

    val deviceId: String = preferences.getString("device_id", null)
        ?: UUID.randomUUID().toString().also { preferences.edit().putString("device_id", it).apply() }

    val boundLanPort: Int
        get() = if (::lanServer.isInitialized) lanServer.boundPort else 0

    fun resolvedDeviceName(): String = appPrefs.resolvedDeviceName()

    val database = PurePasteDatabase.get(context)
    private val contentRoot = File(context.filesDir, "clipboard-content").apply { mkdirs() }
    private val cloudPreviewCacheDir = File(context.cacheDir, "cloud-preview").apply { mkdirs() }
    private val peerDirectory = PeerDirectory()
    val onlinePeerIds: StateFlow<Set<String>> = peerDirectory.onlinePeerIds
    val discoveredPeers: StateFlow<List<DiscoveredPeer>> = peerDirectory.discoveredPeers

    val clipboardRepository = ClipboardRepository(
        database,
        context.filesDir,
        File(context.cacheDir, "thumbnails"),
        peerDirectory.onlinePeerIds,
        scope = scope,
    )
    private val policyStore = ClipboardPolicyStore(context)
    private val loopGuard = ClipboardLoopGuard()
    private val secrets = KeystoreSecretStore(context)
    private val tlsIdentity = TlsIdentityStore(context)
    private val quotaLeases = ContentQuotaLeaseStore(context, contentRoot) {
        uiPreferences.getInt("max_storage_mb", 1000).takeIf { it > 0 }?.toLong()?.times(1024L * 1024L)
            ?: 20L * 1024L * 1024L * 1024L
    }
    private val blobEngine = BlobTransferEngine(context, database, context.filesDir)
    private val syncRepository = SyncRepository(
        db = database,
        secrets = secrets,
        tlsIdentity = tlsIdentity,
        deviceId = deviceId,
        filesRoot = context.filesDir,
        blobEngine = blobEngine,
        autoUploadLimitBytes = ::autoUploadLimitBytes,
        allowSensitiveSync = { !policyStore.load().preventSensitiveSync },
    )
    private val thumbnailStore = ThumbnailStore(context.contentResolver, File(context.cacheDir, "thumbnails"), database.clipboardDao())
    private val pinnedLan = PinnedLanClient(tlsIdentity)

    private val stateSnapshot = AtomicReference(SyncStateEntity(updatedAt = ProtocolTime.now()))
    private val startMutex = Mutex()
    private val captureMutex = Mutex()
    private val hubWake = Channel<Unit>(Channel.CONFLATED)
    private val lanWake = Channel<Unit>(Channel.CONFLATED)
    private val blobWake = Channel<Unit>(Channel.CONFLATED)

    private var hubLoopJob: Job? = null
    private var lanLoopJob: Job? = null
    private var blobLoopJob: Job? = null
    private var peerSweepJob: Job? = null

    private lateinit var lanAuthenticator: LanRequestAuthenticator
    private lateinit var hub: HubClient
    lateinit var hubManagement: HubManagementClient
        private set
    private lateinit var hubRunner: HubSyncRunner
    private lateinit var lanRunner: LanSyncRunner
    private val pairCommitStore = PairCommitStore(context)
    private val pairRequestGuards = PairRequestGuardStore(context)
    private lateinit var pairing: PairingEngine
    private lateinit var pairingOrchestrator: PairingOrchestrator
    private lateinit var keyRotation: KeyRotationEngine
    private lateinit var lanServer: LanTlsServer
    private lateinit var discovery: LanDiscovery
    private lateinit var networkMonitor: LanNetworkMonitor
    private lateinit var cleanupCoordinator: StorageCleanupCoordinator
    private lateinit var blobCoordinator: BlobDownloadCoordinator
    private lateinit var cloudCoordinator: CloudRecordsCoordinator
    private lateinit var spaceCoordinator: SpaceLifecycleCoordinator

    @Volatile private var started = false
    private var startupReconciled = false
    @Volatile private var lanEnabled = false
    @Volatile private var syncEnabled = true
    @Volatile private var hubEpochStale = false
    private val lastPeerRoutePersistMs = ConcurrentHashMap<String, Long>()

    private val hubConnectionStateMutable = MutableStateFlow(HubConnectionState.CONNECTING)
    val hubConnectionState: StateFlow<HubConnectionState> = hubConnectionStateMutable.asStateFlow()
    private val hubConnectedMutable = MutableStateFlow(false)
    val hubConnected: StateFlow<Boolean> = hubConnectedMutable.asStateFlow()
    private val hubServerVersionMutable = MutableStateFlow<String?>(null)
    val hubServerVersion: StateFlow<String?> = hubServerVersionMutable.asStateFlow()

    private val connectivityManager = context.getSystemService(ConnectivityManager::class.java)
    @Volatile private var activeDefaultNetwork: Network? = null
    @Volatile private var hubNetworkRegistered = false
    private val hubNetworkCallback = object : ConnectivityManager.NetworkCallback() {
        override fun onAvailable(network: Network) {
            val prev = activeDefaultNetwork
            activeDefaultNetwork = network
            val switched = prev != null && prev != network
            scope.launch(Dispatchers.IO) {
                hub.onDefaultNetworkChanged(isSwitch = switched)
                if (switched || prev == null) wakeHub()
            }
        }

        override fun onLost(network: Network) {
            if (activeDefaultNetwork == network) {
                activeDefaultNetwork = null
                scope.launch(Dispatchers.IO) { hub.onDefaultNetworkLost() }
            }
        }
    }

    val transfers: StateFlow<List<LiveTransferState>> = blobEngine.transfers
    val transferBadge: Flow<TransferBadgeSummary> = transfers
        .map { list ->
            var active = 0
            var failed = 0
            for (t in list) {
                when (t.state) {
                    "running", "pending" -> active++
                    "failed" -> failed++
                }
            }
            TransferBadgeSummary(activeCount = active, failedCount = failed)
        }
        .distinctUntilChanged()

    /** 按单条卡片 syncKey 派生传输流并去重，确保大文件进度刷新仅重组当前传输中的卡片。 */
    fun observeTransfer(syncKey: String): Flow<LiveTransferState?> = transfers
        .map { list ->
            list.firstOrNull { it.syncKey == syncKey && (it.state == "running" || it.state == "pending" || it.state == "failed") }
        }
        .distinctUntilChanged()

    val syncState = database.syncDao().observeState()
    val pairedPeers = clipboardRepository.activePeersFlow
    val allPeers = database.syncDao().observeAllPeersWithStatus()
    val groups = clipboardRepository.observeGroups()
    val sourceApps = clipboardRepository.observeApps()

    val clipboard = ClipboardCaptureController(
        context, scope, deviceId, ::resolvedDeviceName, policyStore::load, loopGuard, quotaLeases,
        hasOnlineLanPeer = { peerDirectory.onlinePeerIds.value.isNotEmpty() },
        onShareDraftStarted = syncRepository::insertPendingShareDraft,
        onShareDraftAborted = syncRepository::removePendingShareDraft,
    ) { captured ->
        persistCapture(captured)
    }

    val incomingPairApprovals: StateFlow<List<PairingEngine.ApprovalRequest>>
        get() = pairing.incomingApprovals

    private val shareRelayMutex = Mutex()
    @Volatile private var shareRelaySweepJob: Job? = null

    init {
        cleanupCoordinator = StorageCleanupCoordinator(
            context, scope, uiPreferences, clipboardRepository, cloudPreviewCacheDir,
            onRelayCleanup = ::cleanupShareRelayFiles,
        )

        hub = HubClient(
            scope = scope,
            onHello = { hello -> scope.launch(Dispatchers.IO) { runCatching { hubRunner.handleHubHello(hello) } } },
            onHubChanged = { change -> scope.launch(Dispatchers.IO) { runCatching { hubRunner.handleHubWsChange(change) } } },
            onSpaceReset = { res ->
                scope.launch(Dispatchers.IO) {
                    runCatching {
                        syncRepository.applyCloudSpaceReset(res.spaceResetGeneration, res.latestSeq, res.prunedThroughSeq)
                        wakeHub()
                    }
                }
            },
            onEpochCutover = { _ -> scope.launch(Dispatchers.IO) { enterHubEpochStaleState() } },
            onDeviceRevoked = {
                val revokedSpaceId = stateSnapshot.get().spaceId
                scope.launch(Dispatchers.IO) { runCatching { spaceCoordinator.leaveAfterRemoval(revokedSpaceId) } }
            },
        )
        scope.launch {
            hub.connectionState.collect { state ->
                hubConnectionStateMutable.value = state
                hubConnectedMutable.value = state == HubConnectionState.CONNECTED
            }
        }
        hubManagement = HubManagementClient(hub) { devices ->
            devices.forEach { d ->
                if (!d.deviceId.equals(deviceId, ignoreCase = true)) {
                    val clean = d.deviceName.trim().take(80)
                    if (clean.isNotEmpty()) {
                        runCatching { database.syncDao().updatePeerDeviceName(d.deviceId.lowercase(), clean) }
                    }
                }
            }
        }

        val applicant = PairingApplicantEngine(
            deviceId, ::resolvedDeviceName, { tlsIdentity.spkiSha256Base64Url() }, syncRepository,
        ) { url, pin ->
            preferences.edit().apply {
                if (url.isNullOrBlank()) remove("hub_url") else putString("hub_url", url.trim().trimEnd('/'))
                if (pin.isNullOrBlank()) remove("hub_tls_spki_pin") else putString("hub_tls_spki_pin", pin.trim())
            }.apply()
        }
        pairingOrchestrator = PairingOrchestrator(tlsIdentity, applicant, PairApplicantConfirmStore(context))
        keyRotation = KeyRotationEngine(
            database, syncRepository, secrets, File(context.noBackupFilesDir, "key-rotations"),
        ) { url, _, pin ->
            preferences.edit().apply {
                if (!url.isNullOrBlank()) putString("hub_url", url.trim().trimEnd('/'))
                if (!pin.isNullOrBlank()) putString("hub_tls_spki_pin", pin.trim())
            }.apply()
        }

        blobCoordinator = BlobDownloadCoordinator(
            context = context,
            scope = scope,
            database = database,
            syncRepository = syncRepository,
            blobEngine = blobEngine,
            hub = hub,
            hubRunnerProvider = { hubRunner },
            lanRunnerProvider = { lanRunner },
            pinnedLan = pinnedLan,
            peerDirectory = peerDirectory,
            thumbnailStore = thumbnailStore,
            clipboardProvider = { clipboard },
            policyProvider = policyStore::load,
            deviceId = deviceId,
            boundLanPortProvider = { boundLanPort },
            lanEnabledProvider = { lanEnabled },
            hubEpochStaleProvider = { hubEpochStale },
            hubConfigProvider = { spaceCoordinator.hubConfiguration(it) },
            autoDownloadLimitBytesProvider = ::autoDownloadLimitBytes,
            isFreshRemoteItem = ::isFreshRemoteItem,
            onSyncSingleItemNow = ::syncSingleItemNow,
            wakeLan = ::wakeLan,
            scheduleCleanup = { force -> cleanupCoordinator.scheduleCleanup(forceMeasure = force) },
        )

        spaceCoordinator = SpaceLifecycleCoordinator(
            context = context,
            preferences = preferences,
            database = database,
            syncRepository = syncRepository,
            secrets = secrets,
            tlsIdentity = tlsIdentity,
            pinnedLan = pinnedLan,
            peerDirectory = peerDirectory,
            hub = hub,
            pairingOrchestrator = pairingOrchestrator,
            keyRotation = keyRotation,
            deviceId = deviceId,
            resolvedDeviceName = ::resolvedDeviceName,
            boundLanPortProvider = { boundLanPort },
            lanEnabledProvider = { lanEnabled },
            syncEnabledProvider = { syncEnabled },
            currentSpaceIdProvider = { stateSnapshot.get().spaceId },
            setLanEnabled = ::setLanEnabled,
            setSyncEnabled = ::setSyncEnabled,
            clearHubEpochStale = { hubEpochStale = false },
            clearHubServerVersion = { hubServerVersionMutable.value = null },
            clearOptionalIconAttempts = blobCoordinator::clearOptionalIconAttempts,
            connectHubIfConfigured = ::connectHubIfConfigured,
            refreshAfterStateChange = ::refreshAfterStateChange,
            refreshPeerRoute = ::refreshPeerRoute,
            wakeHub = ::wakeHub,
            wakeBlobs = ::wakeBlobs,
            wakeAll = ::wakeAll,
        )

        cloudCoordinator = CloudRecordsCoordinator(
            database = database,
            syncRepository = syncRepository,
            hub = hub,
            hubManagement = hubManagement,
            deviceId = deviceId,
            cloudPreviewCacheDir = cloudPreviewCacheDir,
            configuredHubUrl = spaceCoordinator::configuredHubUrl,
            hubConfigProvider = spaceCoordinator::hubConfiguration,
            onServerVersionObserved = { hubServerVersionMutable.value = it },
            wakeHub = ::wakeHub,
        )

        hubRunner = HubSyncRunner(
            database = database,
            syncRepository = syncRepository,
            blobEngine = blobEngine,
            hub = hub,
            hubManagement = hubManagement,
            deviceId = deviceId,
            deviceNameProvider = ::resolvedDeviceName,
            localSpkiProvider = { tlsIdentity.spkiSha256Base64Url() },
            hubConfigProvider = spaceCoordinator::hubConfiguration,
            allowSensitiveProvider = { !policyStore.load().preventSensitiveSync },
            autoUploadLimitBytesProvider = ::autoUploadLimitBytes,
            autoDownloadLimitBytesProvider = ::autoDownloadLimitBytes,
            onRemoteItemMerged = ::onRemoteItemMerged,
            onLocalDeviceRevoked = { spaceCoordinator.leaveAfterRemoval(stateSnapshot.get().spaceId) },
            onHubEpochStale = ::enterHubEpochStaleState,
            wakeHub = ::wakeHub,
            wakeLan = ::wakeLan,
            wakeBlobs = ::wakeBlobs,
            onShareRelaySweep = ::scheduleShareRelayCleanup,
        )

        lanRunner = LanSyncRunner(
            database = database,
            syncRepository = syncRepository,
            blobEngine = blobEngine,
            secrets = secrets,
            pinnedLan = pinnedLan,
            peerDirectory = peerDirectory,
            deviceId = deviceId,
            deviceNameProvider = ::resolvedDeviceName,
            boundLanPortProvider = { lanServer.boundPort },
            allowSensitiveProvider = { !policyStore.load().preventSensitiveSync },
            autoDownloadLimitBytesProvider = ::autoDownloadLimitBytes,
            finalizeDownloadedItemIfReady = blobCoordinator::finalizeDownloadedItemIfReady,
            onRemoteItemMerged = ::onRemoteItemMerged,
            onLocalDeviceRevoked = { spaceCoordinator.leaveAfterRemoval(stateSnapshot.get().spaceId) },
            wakeHub = ::wakeHub,
            wakeLan = ::wakeLan,
            wakeBlobs = ::wakeBlobs,
            onShareRelaySweep = ::scheduleShareRelayCleanup,
        )

        pairing = PairingEngine(
            deviceId, ::resolvedDeviceName, { tlsIdentity.spkiSha256Base64Url() },
            pairCommitStore, pairRequestGuards, database, spaceCoordinator::bootstrapPayload,
            onPeerCommitted = {
                syncRepository.ensureLocalMemberAttestations()
                wakeAll()
            },
        )
        lanAuthenticator = LanRequestAuthenticator(
            database,
            secrets,
            keyRotation::isExactReplay,
            allowPendingRotationKnock = { sid, devId, reqEpoch, curEpoch ->
                val p = keyRotation.activePlan()
                p != null && p.spaceId.equals(sid, ignoreCase = true) &&
                    p.fromEpoch == reqEpoch && p.toEpoch == curEpoch &&
                    p.peerStates[devId] != "delivered"
            },
            admitPeerFromTicket = { ticket -> syncRepository.verifyAndApplySignedMember(ticket) },
        )
        lanServer = LanTlsServer(
            tlsIdentity, lanAuthenticator,
            onAuthenticatedInbound = { peer, host, advertisedPort -> refreshPeerRoute(peer.deviceId, host, advertisedPort, fromMdns = false) },
            handler = ::handleLanRequest,
        )
        discovery = LanDiscovery(
            context = context,
            deviceId = deviceId,
            deviceNameProvider = ::resolvedDeviceName,
            currentSpaceId = { stateSnapshot.get().spaceId },
            onPeer = { peer ->
                peerDirectory.onDiscoveredPeer(peer)
                scope.launch(Dispatchers.IO) {
                    if (peer.spaceId == stateSnapshot.get().spaceId && database.syncDao().activePeer(peer.deviceId) != null) {
                        val cleanName = peer.name.trim().take(80)
                        if (cleanName.isNotEmpty()) database.syncDao().updatePeerDeviceName(peer.deviceId, cleanName)
                        refreshPeerRoute(peer.deviceId, peer.host, peer.port, fromMdns = true)
                    }
                }
            },
            onPeerLost = { lostDeviceId -> peerDirectory.onLostDiscoveredPeer(lostDeviceId) },
        )
        networkMonitor = LanNetworkMonitor(context) {
            scope.launch(Dispatchers.IO) {
                val changed = runCatching {
                    discovery.refreshForNetworkChange { previous, current ->
                        fun leftNetwork(host: String) = previous.any { it.contains(host) } && current.none { it.contains(host) }
                        spaceCoordinator.cancelOfflineProbes()
                        pinnedLan.cancelRequestsTo(::leftNetwork)
                        peerDirectory.removeRoutesMatching(::leftNetwork)
                    }
                }.getOrDefault(false)
                wakeLan()
                wakeBlobs()
                if (changed) runCatching { spaceCoordinator.probeOfflinePairedPeers() }
                if (pairingOrchestrator.resumePending()) refreshAfterStateChange()
            }
        }
    }

    private fun autoUploadLimitBytes(): Long {
        val mb = uiPreferences.getInt(PurePastePreferences.AUTO_UPLOAD_MB, 10).coerceAtLeast(0)
        return if (mb == 0) 0L else mb.toLong() * 1024L * 1024L
    }

    private fun autoDownloadLimitBytes(): Long {
        val mb = uiPreferences.getInt(PurePastePreferences.AUTO_DOWNLOAD_MB, 100).coerceAtLeast(0)
        return if (mb == 0) 0L else mb.toLong() * 1024L * 1024L
    }

    private fun registerHubNetworkCallback() {
        if (hubNetworkRegistered) return
        val cm = connectivityManager ?: return
        runCatching {
            activeDefaultNetwork = cm.activeNetwork
            cm.registerDefaultNetworkCallback(hubNetworkCallback)
            hubNetworkRegistered = true
        }.onFailure { Log.w("PurePasteSync", "register default network callback failed: ${it.message}") }
    }

    private fun unregisterHubNetworkCallback() {
        if (!hubNetworkRegistered) return
        val cm = connectivityManager ?: return
        runCatching { cm.unregisterNetworkCallback(hubNetworkCallback) }
        hubNetworkRegistered = false
        activeDefaultNetwork = null
    }

    suspend fun start() = startMutex.withLock {
        if (started) return
        if (syncRepository.initialize()) {
            // 既有同步空间主密钥失效已无损切至独立空间，顺手清除失效云端地址避免误连
            preferences.edit().remove("hub_url").remove("hub_tls_spki_pin").remove("hub_token_handoff_epoch").apply()
        }
        runCatching { syncRepository.ensureLocalMemberAttestations() }
        // 仅进程首次冷启同步清扫上次崩溃遗留的孤儿草稿与暂存租约，既消除冷启动分享竞态，又避免 stop->start 误清进行中导入
        if (!startupReconciled) {
            startupReconciled = true
            runCatching {
                syncRepository.cleanupStalePendingDrafts()
                quotaLeases.reconcile(
                    emptySet(),
                    listOf(File(context.cacheDir, "share-import"), File(context.cacheDir, "clipboard-staging")),
                )
            }
        }
        AndroidModeManager.setModeChangedListener { mode -> clipboard.applyMode(mode) }
        refreshActiveSnapshot()
        clipboard.start()
        scope.launch(Dispatchers.IO) {
            SourceIconFiles.refreshAccents(database, context.filesDir, database.clipboardDao().appIconHashes())
        }
        cleanupCoordinator.configureRetentionSweep()
        syncEnabled = uiPreferences.getBoolean("sync_enabled", true)
        if (syncEnabled) {
            startSyncLoops()
            registerHubNetworkCallback()
            connectHubIfConfigured()
            setLanEnabled(uiPreferences.getBoolean("lan_enabled_ui", preferences.getBoolean("lan_enabled", true)))
            if (pairingOrchestrator.resumePending()) refreshAfterStateChange()
            runCatching { spaceCoordinator.resumePendingRotation() }
            wakeAll()
        }
        scope.launch(Dispatchers.IO) {
            runCatching {
                pairCommitStore.cleanup()
                pairRequestGuards.cleanup()
                cleanupCoordinator.cleanupAccordingToPreferences(100, forceMeasure = true)
            }
        }
        started = true
    }

    fun stop() {
        clipboard.stop()
        unregisterHubNetworkCallback()
        setLanEnabled(false)
        stopSyncLoops()
        hub.stop()
        cleanupCoordinator.stop()
        shareRelaySweepJob?.cancel(); shareRelaySweepJob = null
        LiveShareFdStore.closeAll()
        peerSweepJob?.cancel(); peerSweepJob = null
        peerDirectory.clearAllOnline()
        started = false
    }

    private fun startSyncLoops() {
        if (hubLoopJob?.isActive != true) {
            hubLoopJob = scope.launch(Dispatchers.IO) {
                var backoffIdx = 0
                val backoffs = longArrayOf(2, 5, 15, 30, 60, 300)
                while (isActive) {
                    if (syncEnabled && !hubEpochStale && spaceCoordinator.hubConfiguration(stateSnapshot.get()) != null) {
                        val ok = runCatching { hubRunner.syncHubOnce() }
                            .onFailure { Log.w("PurePasteSync", "Hub sync failed: ${it.message}") }
                            .isSuccess
                        if (ok) {
                            backoffIdx = 0
                        } else if (!hubEpochStale) {
                            delay(backoffs[minOf(backoffIdx++, backoffs.lastIndex)] * 1000L)
                        }
                    }
                    hubWake.receive()
                }
            }
        }
        if (lanLoopJob?.isActive != true) {
            lanLoopJob = scope.launch(Dispatchers.IO) {
                while (isActive) {
                    if (syncEnabled && lanEnabled) {
                        runCatching { spaceCoordinator.resumePendingRotation() }
                        runCatching { lanRunner.syncAllPeersOnce() }
                            .onFailure { Log.w("PurePasteLan", "LAN sync pass error: ${it.message}") }
                    }
                    lanWake.receive()
                }
            }
        }
        if (blobLoopJob?.isActive != true) {
            blobLoopJob = scope.launch(Dispatchers.IO) {
                while (isActive) {
                    if (syncEnabled) {
                        runCatching { blobCoordinator.processBlobQueues() }
                            .onFailure { Log.w("PurePasteBlob", "Blob queue error: ${it.message}") }
                    }
                    blobWake.receive()
                }
            }
        }
    }

    private fun stopSyncLoops() {
        hubLoopJob?.cancel(); hubLoopJob = null
        lanLoopJob?.cancel(); lanLoopJob = null
        blobLoopJob?.cancel(); blobLoopJob = null
        blobCoordinator.cancelAllJobs()
    }

    private fun wakeHub() { hubWake.trySend(Unit) }
    private fun wakeLan() { lanWake.trySend(Unit) }
    private fun wakeBlobs() { blobWake.trySend(Unit) }
    private fun wakeAll() { wakeHub(); wakeLan(); wakeBlobs() }

    fun policy(): ClipboardPolicy = policyStore.load()

    // --- 存储与清理委托 ---
    fun measureLocalStorageBreakdown(): Map<String, Long> = cleanupCoordinator.measureLocalStorageBreakdown()
    fun scheduleCleanup(addedBytes: Long = 0L, forceMeasure: Boolean = false) = cleanupCoordinator.scheduleCleanup(addedBytes, forceMeasure)
    fun onStoragePolicyChanged() = cleanupCoordinator.onStoragePolicyChanged()
    suspend fun cleanupAccordingToPreferences(limit: Int = 100, forceMeasure: Boolean = true): Int =
        cleanupCoordinator.cleanupAccordingToPreferences(limit, forceMeasure)
    suspend fun clearRegenerableCaches(): Int = cleanupCoordinator.clearRegenerableCaches()

    suspend fun reapplyPreferencesAfterReset() {
        val nextSync = uiPreferences.getBoolean("sync_enabled", true)
        setSyncEnabled(nextSync)
        if (nextSync) setLanEnabled(uiPreferences.getBoolean("lan_enabled_ui", true))
        runCatching { cleanupAccordingToPreferences(50) }
    }

    // --- 云端记录 / 连通性 / 清空空间委托 ---
    suspend fun testHubConnection(url: String, token: String, spkiPin: String = ""): Result<String> =
        cloudCoordinator.testHubConnection(url, token, spkiPin)
    suspend fun resetCloudSpace(): Result<Long> = cloudCoordinator.resetCloudSpace()
    suspend fun fetchDecryptedCloudRecords(before: Long? = null, limit: Int = 30): Result<CloudRecordsPage> =
        cloudCoordinator.fetchDecryptedCloudRecords(before, limit)
    suspend fun loadCloudRecordImage(record: DecryptedCloudRecord): File? = cloudCoordinator.loadCloudRecordImage(record)

    // --- 空间 / 配对 / 轮换委托 ---
    suspend fun createSpace(name: String = "我的空间", hubUrl: String? = null, hubToken: String? = null): SyncStateEntity =
        spaceCoordinator.createSpace(name, hubUrl, hubToken)
    suspend fun configureHub(url: String, token: String, spkiPin: String = "") = spaceCoordinator.configureHub(url, token, spkiPin)
    suspend fun disableHub() = spaceCoordinator.disableHub()
    fun configuredHubUrl(): String = spaceCoordinator.configuredHubUrl()
    fun configuredHubSpkiPin(): String = spaceCoordinator.configuredHubSpkiPin()
    suspend fun configuredHubToken(): String = spaceCoordinator.configuredHubToken()
    suspend fun leaveCurrentSpace() = spaceCoordinator.leaveCurrentSpace()
    suspend fun pairingQrPayload(): String = spaceCoordinator.pairingQrPayload()
    fun parsePairingQr(raw: String): PairingQrTarget = spaceCoordinator.parsePairingQr(raw)
    suspend fun beginPairingWithDiscoveredPeer(peer: DiscoveredPeer, replaceExistingSpace: Boolean): PendingPairing =
        spaceCoordinator.beginPairingWithDiscoveredPeer(peer, replaceExistingSpace)
    fun approvePairing(requestId: String, approved: Boolean): String? = pairing.setLocalApproval(requestId, approved)
    suspend fun beginPairing(target: PairingQrTarget, replaceExistingSpace: Boolean): PendingPairing =
        pairingOrchestrator.begin(target, replaceExistingSpace)
    suspend fun confirmPairing(requestId: String, sasConfirmed: Boolean): Boolean {
        val committed = pairingOrchestrator.confirm(requestId, sasConfirmed)
        if (committed) refreshAfterStateChange()
        return committed
    }
    suspend fun rotateKeys(newHubToken: String? = null): KeyRotationResult = spaceCoordinator.rotateKeys(newHubToken)

    // --- Blob 传输与外置 SAF 委托 ---
    fun clearFinishedTransfers(): Int = blobCoordinator.clearFinishedTransfers()
    suspend fun requestRemoteFile(syncKey: String) = blobCoordinator.requestRemoteFile(syncKey)
    fun isOverAutoDownloadLimit(sizeBytes: Long?): Boolean = blobCoordinator.isOverAutoDownloadLimit(sizeBytes)
    suspend fun remotePrimaryBlobMeta(syncKey: String): SyncItemBlobDetail? = blobCoordinator.remotePrimaryBlobMeta(syncKey)
    suspend fun downloadRemoteFileToSaf(syncKey: String, targetUri: Uri, isTree: Boolean): Pair<Boolean, String> =
        blobCoordinator.downloadRemoteFileToSaf(syncKey, targetUri, isTree)
    fun cancelTransfer(transferId: String) = blobCoordinator.cancelTransfer(transferId)
    fun cancelActiveTransferForItem(syncKey: String) = blobCoordinator.cancelActiveTransferForItem(syncKey)
    suspend fun retryTransfer(transferId: String) = blobCoordinator.retryTransfer(transferId)
    suspend fun localContentInfo(syncKey: String): LocalContentInfo? = blobCoordinator.localContentInfo(syncKey)

    // --- 空间名 / 设备名 / 同步开关 / 剪贴板读写 ---
    suspend fun updateSpaceName(raw: String): String {
        val effective = withContext(Dispatchers.IO) {
            val updated = syncRepository.updateSpaceName(raw)
            stateSnapshot.set(syncRepository.activeState())
            updated
        }
        wakeAll()
        return effective
    }

    suspend fun updateDeviceName(raw: String) {
        val trimmed = raw.trim().take(80)
        appPrefs.putString(PurePastePreferences.CUSTOM_DEVICE_NAME, trimmed)
        val effective = resolvedDeviceName()
        if (lanEnabled && lanServer.boundPort > 0) {
            withContext(Dispatchers.IO) {
                runCatching {
                    discovery.stop()
                    discovery.start(lanServer.boundPort)
                }
            }
            wakeLan()
        }
        if (syncEnabled && hubConnected.value) {
            scope.launch(Dispatchers.IO) { runCatching { hubManagement.refreshCurrentDevice(effective, BuildConfig.VERSION_NAME) } }
        }
    }

    private fun enterHubEpochStaleState() {
        hubEpochStale = true
        hub.stop()
        if (lanEnabled) {
            discovery.refreshLease()
            wakeLan()
        }
    }

    fun setSyncEnabled(enabled: Boolean) {
        uiPreferences.edit().putBoolean("sync_enabled", enabled).apply()
        if (enabled == syncEnabled) return
        syncEnabled = enabled
        if (!started) return
        if (enabled) {
            startSyncLoops()
            registerHubNetworkCallback()
            scope.launch(Dispatchers.IO) { connectHubIfConfigured(); wakeAll() }
            setLanEnabled(uiPreferences.getBoolean("lan_enabled_ui", true))
        } else {
            unregisterHubNetworkCallback()
            setLanEnabled(false)
            stopSyncLoops()
            hub.stop()
        }
    }

    suspend fun copyItem(id: String, mode: ClipboardPasteMode = ClipboardPasteMode.NORMAL): Boolean {
        val item = clipboardRepository.item(id) ?: return false
        val info = if (item.kind == "files") localContentInfo(item.syncKey) else null
        val copied = when (mode) {
            ClipboardPasteMode.NORMAL -> when (item.kind) {
                "image" -> clipboard.writeImage(item)
                "files" -> info?.file?.let { clipboard.writeFiles(item, it) } ?: false
                else -> clipboard.writeText(item)
            }
            ClipboardPasteMode.PLAIN_TEXT -> clipboard.writePlainText(item, if (item.kind == "text") item.content else item.summary.orEmpty())
            ClipboardPasteMode.PATH -> if (item.kind == "files") info?.file?.let { clipboard.writeFilePaths(item, it) } ?: false
            else clipboard.writePlainText(item)
        }
        if (copied) {
            val refreshTime = uiPreferences.getBoolean(PurePastePreferences.UPDATE_ON_REUSE, true)
            if (syncRepository.recordReuse(id, refreshTime)) wakeAll()
        }
        return copied
    }

    suspend fun toggleFavorite(id: String) { syncRepository.toggleFavorite(id); wakeAll() }
    suspend fun togglePinned(id: String) { syncRepository.togglePinned(id); wakeAll() }
    suspend fun updateNote(id: String, note: String?) {
        syncRepository.updateNote(id, note, autoFavorite = uiPreferences.getBoolean(PurePastePreferences.AUTO_FAVORITE, false))
        wakeAll()
    }
    suspend fun assignGroup(id: String, groupId: String?) { syncRepository.assignGroup(id, groupId); wakeAll() }

    suspend fun saveGroup(id: String?, name: String, icon: String, hidden: Boolean, sortOrder: Int): String {
        val normalized = name.trim()
        require(normalized.codePointCount(0, normalized.length) in 1..80)
        val groupId = id ?: UuidV7.create()
        val old = id?.let { database.clipboardDao().group(it) }
        val now = ProtocolTime.now()
        syncRepository.upsertGroup(
            ClipboardGroupEntity(
                groupId, normalized, icon.take(16).ifBlank { "标签" }, hidden, sortOrder,
                old?.createdAt ?: now, now,
            ),
        )
        wakeAll()
        return groupId
    }

    suspend fun deleteGroup(id: String) { syncRepository.deleteGroup(id); wakeAll() }
    suspend fun item(id: String) = clipboardRepository.item(id)
    suspend fun itemBySyncKey(syncKey: String) = database.clipboardDao().getBySyncKey(syncKey)

    suspend fun deleteItem(item: ClipboardListItem, isFavoriteGroup: Boolean): Boolean {
        val deleted = syncRepository.deleteItem(item, policyStore.load().deletePolicy, isFavoriteGroup)
        if (deleted) wakeAll()
        return deleted
    }

    suspend fun clearHistory(favoriteOnly: Boolean): Int {
        val count = syncRepository.clearItems(favoriteOnly)
        if (count > 0) wakeAll()
        return count
    }

    suspend fun syncSingleItemNow(syncKey: String, target: String): Pair<Boolean, String> {
        val si = database.syncDao().syncItem(syncKey)
        if (target == "hub" && si != null) {
            val primaryBlob = database.syncDao().blobsForItem(syncKey).firstOrNull { !it.optional }
            if (primaryBlob != null && !primaryBlob.localAvailable) {
                if (si.localState == "external") {
                    if (primaryBlob.isZip) return false to "多文件已解包保存，请在原设备点击云端图标上传"
                    if (localContentInfo(syncKey)?.externalUri == null) return false to "外置文件已移除，请先重新下载后再上传云端"
                } else {
                    return false to "本地尚未下载该文件，请先下载或在原设备上传"
                }
            }
        }
        syncRepository.requestManualSync(syncKey, target)
        return if (target == "hub") {
            wakeHub(); wakeBlobs(); true to "已触发云端上传"
        } else {
            wakeLan(); wakeBlobs(); true to "已触发局域网同步"
        }
    }

    // --- 前台 / 重连 / 对端管理 ---
    fun onAppForegrounded() {
        if (!started || !syncEnabled) return
        if (lanEnabled) {
            discovery.refreshLease()
            wakeLan()
        }
        if (!hubEpochStale && configuredHubUrl().isNotBlank()) {
            hub.ensureConnectedOnForeground()
            wakeHub()
        }
    }

    suspend fun refreshHubServerVersion(): String? = withContext(Dispatchers.IO) {
        val url = preferences.getString("hub_url", null)?.trim()?.trimEnd('/')?.takeIf(String::isNotEmpty)
            ?: run { hubServerVersionMutable.value = null; return@withContext null }
        val pin = preferences.getString("hub_tls_spki_pin", null)?.trim()?.takeIf(String::isNotEmpty)
        runCatching { hub.health(url, pin).serverVersion.trim().takeIf(String::isNotEmpty) }
            .onSuccess { hubServerVersionMutable.value = it }
            .getOrNull()
    }

    suspend fun reconnectHubOnly() = withContext(Dispatchers.IO) {
        if (!started || !syncEnabled) return@withContext
        hub.stop()
        connectHubIfConfigured()
        wakeHub()
    }

    suspend fun reconnectAll() = withContext(Dispatchers.IO) {
        if (!started || !syncEnabled) return@withContext
        if (lanEnabled) {
            discovery.refreshLease()
            scope.launch(Dispatchers.IO) { runCatching { spaceCoordinator.probeOfflinePairedPeers() } }
            database.syncDao().activePeers().forEach { peer ->
                scope.launch(Dispatchers.IO) { runCatching { lanRunner.syncPeerOnce(peer, allowFallbackDbHint = true) } }
            }
        }
        connectHubIfConfigured()
        wakeAll()
    }

    fun refreshLanDiscovery() {
        if (!lanEnabled) return
        peerDirectory.clearDiscovered()
        scope.launch(Dispatchers.IO) {
            runCatching {
                discovery.refreshLease()
                if (lanServer.boundPort > 0) {
                    discovery.stop()
                    discovery.start(lanServer.boundPort)
                }
                spaceCoordinator.probeOfflinePairedPeers()
            }
        }
    }

    suspend fun removePeer(peerDeviceId: String) {
        syncRepository.revokePeer(peerDeviceId)
        peerDirectory.markOffline(peerDeviceId)
        val state = runCatching { syncRepository.activeState() }.getOrNull()
        if (state != null && spaceCoordinator.hubConfiguration(state) != null) {
            scope.launch(Dispatchers.IO) { runCatching { hubManagement.revoke(peerDeviceId) } }
        }
        wakeAll()
    }

    suspend fun restorePeer(peerDeviceId: String) { syncRepository.restorePeer(peerDeviceId); wakeAll() }

    suspend fun reconnectPeer(peerDeviceId: String) {
        val peer = database.syncDao().activePeer(peerDeviceId) ?: return
        discovery.refreshLease()
        scope.launch(Dispatchers.IO) {
            runCatching {
                if (!peerDirectory.isOnline(peer.deviceId)) spaceCoordinator.probeOfflinePairedPeers(targetPeerId = peer.deviceId)
                lanRunner.syncPeerOnce(peer, allowFallbackDbHint = true)
            }
        }
        wakeBlobs()
    }

    fun setLanEnabled(enabled: Boolean) {
        if (enabled == lanEnabled) return
        lanEnabled = enabled
        preferences.edit().putBoolean("lan_enabled", enabled).apply()
        scope.launch(Dispatchers.IO) {
            runCatching {
                if (enabled) {
                    val port = lanServer.start(ProtocolCrypto.stableLanPort(deviceId))
                    discovery.start(port)
                    networkMonitor.start()
                    peerSweepJob?.cancel()
                    peerSweepJob = scope.launch(Dispatchers.IO) {
                        val powerManager = context.getSystemService(PowerManager::class.java)
                        while (isActive) {
                            delay(30_000L)
                            val interactive = powerManager?.isInteractive != false
                            for ((peerId, route) in peerDirectory.expiredInboundRoutes(120_000L)) {
                                if (!interactive) { peerDirectory.markOffline(peerId); continue }
                                val peer = runCatching { database.syncDao().activePeer(peerId) }.getOrNull()
                                if (peer == null) { peerDirectory.markOffline(peerId); continue }
                                val healthy = pinnedLan.probeHealth(route.host, route.port, peer.tlsSpkiSha256, timeoutMs = 2_000L)
                                if (peerDirectory.endpointFor(peerId) != (route.host to route.port)) continue
                                if (healthy) {
                                    peerDirectory.renewInboundRoute(peerId)
                                } else {
                                    peerDirectory.markOffline(peerId)
                                }
                            }
                            if (interactive) runCatching { spaceCoordinator.probeOfflinePairedPeers() }
                        }
                    }
                    scope.launch(Dispatchers.IO) { runCatching { spaceCoordinator.probeOfflinePairedPeers() } }
                    wakeLan()
                } else {
                    peerSweepJob?.cancel(); peerSweepJob = null
                    peerDirectory.clearAllOnline()
                    networkMonitor.stop(); discovery.stop(); lanServer.stop()
                    spaceCoordinator.cancelOfflineProbes()
                }
            }
        }
    }

    // --- 内部事件总线 ---
    private suspend fun persistCapture(captured: CapturedClipboardItem) = captureMutex.withLock {
        val item = captured.entity
        val allowSensitive = !policyStore.load().preventSensitiveSync
        val saved = syncRepository.saveLocalCapture(
            item = item,
            sourceApp = captured.sourceApp,
            contentFile = captured.contentFile,
            externalUri = captured.externalUri,
            liveFdPath = captured.liveFdPath,
            isZip = captured.isZip,
            preComputedHash = captured.preComputedHash,
            placeholderDraftId = captured.placeholderDraftId,
            sourceIconFile = captured.sourceIconFile,
            allowAutoUpload = !item.isSensitive || allowSensitive,
        )
        captured.quotaLeaseId?.let(quotaLeases::release)
        if (saved.kind == "image") {
            val uri = captured.contentFile?.let(Uri::fromFile) ?: captured.sourceUri
            if (uri != null) runCatching { thumbnailStore.ensureImageThumbnail(saved, uri) }
        }
        // 外置零拷贝文件与独立 share-relay/ 分享中转文件不计入历史缓存配额
        if (captured.externalUri == null && !captured.isRelayFile) {
            scheduleCleanup(addedBytes = saved.sizeBytes)
        }
        wakeAll()
    }

    private fun scheduleShareRelayCleanup() {
        val existing = shareRelaySweepJob
        if (existing != null && existing.isActive) return
        shareRelaySweepJob = scope.launch(Dispatchers.IO) {
            delay(500L)
            runCatching { cleanupShareRelayFiles() }
        }
    }

    /**
     * 回收独立 share-relay/ 分享中转临时文件（绝不计入本地缓存配额）：
     * - 有在线局域网设备时优先级最高：仅当全部当前在线对端都确认 complete 才回收（绝不因云端完成提前删除）；
     * - 当前无在线局域网设备时：再判断云端 hub 是否已确认 complete；
     * - 超过 24 小时兜底自动回收，并清扫未被引用的孤立残留文件。
     */
    private suspend fun cleanupShareRelayFiles(): Int = shareRelayMutex.withLock {
        val relayRoot = File(context.filesDir, "share-relay")
        val relayPrefix = if (relayRoot.exists()) runCatching { relayRoot.canonicalPath + File.separator }.getOrNull() else null
        val dao = database.syncDao()
        val relayBlobs = if (relayPrefix != null) dao.listLocalPrimaryBlobsWithPrefix("$relayPrefix%") else emptyList()
        val liveFdBlobs = dao.listLocalPrimaryBlobsWithPrefix("${LiveShareFdStore.PREFIX}%")
        if (relayBlobs.isEmpty() && liveFdBlobs.isEmpty() && relayPrefix == null) return@withLock 0

        val referencedPaths = relayBlobs.mapNotNull { blob ->
            blob.localPath?.let { p -> runCatching { File(p).canonicalPath }.getOrNull() }
        }.toHashSet()

        val activePeerIds = dao.activePeers().mapTo(HashSet()) { it.deviceId.lowercase() }
        val onlineTargetIds = peerDirectory.onlinePeerIds.value.mapNotNull { id ->
            val low = id.lowercase()
            if (low in activePeerIds) "peer:$low" else null
        }
        val activeTransferKeys = blobEngine.transfers.value
            .filter { it.state == "running" || it.state == "pending" }
            .mapTo(HashSet()) { it.syncKey }

        val nowMs = System.currentTimeMillis()
        val relayTtlMs = 24L * 60L * 60L * 1000L
        val liveFdTtlMs = 30L * 60L * 1000L
        var reclaimed = 0

        suspend fun evaluateAndReclaim(syncKey: String, blobs: List<SyncItemBlobDetail>, isLiveFd: Boolean) {
            if (syncKey in activeTransferKeys) return
            val si = dao.syncItem(syncKey)
            val shouldReclaim = if (si == null || !si.isPresent) {
                true
            } else if (isLiveFd && blobs.any { b -> b.localPath == null || LiveShareFdStore.get(b.localPath) == null }) {
                // 进程重启后遗留的失效内存 fd:// 记录立刻清理
                true
            } else {
                val oldestCreated = if (isLiveFd) {
                    blobs.mapNotNull { b -> b.localPath?.let(LiveShareFdStore::createdAtMs) }.minOrNull() ?: 0L
                } else {
                    blobs.mapNotNull { b -> b.localPath?.let { File(it).lastModified().takeIf { lm -> lm > 0L } } }.minOrNull() ?: nowMs
                }
                val ttl = if (isLiveFd) liveFdTtlMs else relayTtlMs
                val expired = (nowMs - oldestCreated) >= ttl
                if (expired) {
                    true
                } else if (onlineTargetIds.isNotEmpty()) {
                    // 在线局域网设备优先级最高：只判断全部在线对端是否收齐
                    val targetsById = dao.targetsForItem(syncKey).associateBy { it.targetId }
                    onlineTargetIds.all { tid ->
                        val t = targetsById[tid]
                        t != null && t.confirmedContent == "complete" && t.pushedLocalSeq >= si.localSeq
                    }
                } else {
                    // 无在线局域网设备时再以云端 complete 为准
                    val hubTarget = dao.target(syncKey, "hub")
                    hubTarget != null && hubTarget.confirmedContent == "complete" && hubTarget.pushedLocalSeq >= si.localSeq
                }
            }
            if (!shouldReclaim) return

            val ts = ProtocolTime.now()
            blobs.forEach { b ->
                val p = b.localPath ?: return@forEach
                if (LiveShareFdStore.isLivePath(p)) {
                    LiveShareFdStore.close(p)
                } else if (relayPrefix != null) {
                    runCatching {
                        val f = File(p).canonicalFile
                        if (f.path.startsWith(relayPrefix)) {
                            if (f.isDirectory) f.deleteRecursively() else f.delete()
                        }
                    }
                }
            }
            database.inImmediateTransaction {
                dao.markPrimaryBlobsLocalUnavailable(syncKey, ts)
                if (si != null && si.isPresent) {
                    // 本机分享中转/零拷贝句柄回收后保持 remote_file_state=NULL，绝不误标为「远端文件 · 点击下载到本地」
                    dao.upsertSyncItem(si.copy(localState = "metadata", needsBlobPull = false, updatedAt = ts))
                }
            }
            reclaimed++
        }

        for ((syncKey, blobs) in relayBlobs.groupBy { it.syncKey }) {
            evaluateAndReclaim(syncKey, blobs, isLiveFd = false)
        }
        for ((syncKey, blobs) in liveFdBlobs.groupBy { it.syncKey }) {
            evaluateAndReclaim(syncKey, blobs, isLiveFd = true)
        }

        // 清扫超过 5 分钟且无数据库引用的残留中转文件（防崩溃遗留）
        if (relayPrefix != null) {
            val orphanGraceMs = 5L * 60L * 1000L
            relayRoot.listFiles().orEmpty().forEach { entry ->
                val canonical = runCatching { entry.canonicalPath }.getOrNull() ?: return@forEach
                if (canonical !in referencedPaths && (nowMs - entry.lastModified()) >= orphanGraceMs) {
                    runCatching { if (entry.isDirectory) entry.deleteRecursively() else entry.delete() }
                }
            }
        }
        reclaimed
    }

    private suspend fun handleLanRequest(request: LanHttpRequest, peer: AuthenticatedPeer?): LanHttpResponse {
        if (request.path.startsWith("/lan/v3/pair/")) return pairing.handle(request)
        if (request.path == "/lan/v3/health" || request.path == "/v3/health") {
            val health = JSONObject()
                .put("protocol_version", 3)
                .put("supported_protocol_versions", JSONArray().put(3))
                .put("crypto_profile", 1)
                .put("envelope_version", 1)
                .put("tls_min", "1.2")
                .put("device_id", deviceId)
                .put("device_name", resolvedDeviceName())
                .put("platform", "android")
                .put("lan_port", lanServer.boundPort)
                .put("capabilities", JSONObject().put(MEMBER_ENTITY_CAPABILITY, true))
                .put("server_time", ProtocolTime.now())
            return LanHttpResponse(
                status = 200,
                body = health.toString().toByteArray(Charsets.UTF_8),
                headers = mapOf(CAPABILITIES_HEADER to MEMBER_ENTITY_CAPABILITY),
            )
        }
        val authed = requireNotNull(peer)
        if (request.path == "/lan/v3/key-rotate") {
            val response = keyRotation.receive(request, authed)
            val isFreshCommit = response.status in 200..299 &&
                runCatching { JSONObject(response.body.decodeToString()).optString("status") == "committed" }.getOrDefault(false)
            return if (isFreshCommit) {
                response.copy(afterFlush = { hubEpochStale = false; refreshAfterStateChange() })
            } else response
        }
        if (request.path == "/lan/v3/sync" && request.method == "POST") return lanRunner.handleLanSyncInbound(request, authed)
        if (request.path == "/lan/v3/acks" && request.method == "POST") return lanRunner.handleLanAcksInbound(request, authed)
        if (request.path.startsWith("/lan/v3/blobs/") && (request.method == "GET" || request.method == "HEAD")) {
            return lanRunner.handleLanBlobRequest(request, authed)
        }
        return ProtocolValidator.error(404, "route_not_found")
    }

    private fun isFreshRemoteItem(item: ClipboardItemEntity): Boolean =
        !(item.updatedByDeviceId.ifBlank { item.contentDeviceId }).equals(deviceId, ignoreCase = true) &&
            runCatching { kotlin.math.abs(System.currentTimeMillis() - Instant.parse(item.updatedAt).toEpochMilli()) <= 60_000L }
                .getOrDefault(false)

    private suspend fun onRemoteItemMerged(outcome: RemoteMergeOutcome) {
        if (outcome.entityKind == "space" && outcome.changed) {
            runCatching { stateSnapshot.set(syncRepository.activeState()) }
            return
        }
        if (outcome.entityKind == "member") {
            if (outcome.changed) {
                val activeSpace = stateSnapshot.get().spaceId
                scope.launch(Dispatchers.IO) {
                    for (dp in peerDirectory.discoveredPeers.value) {
                        if (dp.spaceId.equals(activeSpace, ignoreCase = true) &&
                            database.syncDao().activePeer(dp.deviceId) != null
                        ) {
                            runCatching { refreshPeerRoute(dp.deviceId, dp.host, dp.port, fromMdns = true) }
                        }
                    }
                    runCatching { spaceCoordinator.probeOfflinePairedPeers() }
                }
                wakeLan()
            }
            return
        }
        if (!outcome.contentChanged || !outcome.isPresent) return
        val item = outcome.item ?: return
        val canAutoWrite = isFreshRemoteItem(item) && policyStore.load().autoWriteClipboard
        if (item.kind == "text") {
            if (canAutoWrite && item.content.isNotEmpty()) clipboard.writeText(item)
        } else if (item.kind == "image" && !outcome.needsBlobPull) {
            val file = File(context.filesDir, item.content)
            if (file.isFile) {
                runCatching { thumbnailStore.ensureImageThumbnail(item, Uri.fromFile(file)) }
                if (canAutoWrite) clipboard.writeImage(item)
            }
        }
        scheduleCleanup(addedBytes = item.sizeBytes)
    }

    private suspend fun refreshPeerRoute(peerId: String, host: String, advertisedPort: Int?, fromMdns: Boolean = false) {
        currentCoroutineContext().ensureActive()
        val cleanHost = LanInterfaceClassifier.normalizeIpv4Host(host) ?: return
        val prevEndpoint = peerDirectory.endpointFor(peerId)
        val nowMs = System.currentTimeMillis()
        if (prevEndpoint != null && prevEndpoint.first == cleanHost && (advertisedPort == null || advertisedPort == prevEndpoint.second) &&
            (nowMs - (lastPeerRoutePersistMs[peerId] ?: 0L) < 60_000L)
        ) {
            peerDirectory.markOnline(peerId, cleanHost, prevEndpoint.second, fromMdns = fromMdns)
            return
        }
        val stored = database.syncDao().activePeer(peerId) ?: return
        currentCoroutineContext().ensureActive()
        val effectivePort = advertisedPort ?: stored.lanPort ?: return
        val routeChanged = prevEndpoint == null || prevEndpoint.first != cleanHost || prevEndpoint.second != effectivePort
        peerDirectory.markOnline(peerId, cleanHost, effectivePort, fromMdns = fromMdns) ?: return
        lastPeerRoutePersistMs[peerId] = nowMs
        database.syncDao().refreshPeerRoute(peerId, cleanHost, effectivePort, ProtocolTime.now())
        if (routeChanged) {
            runCatching { spaceCoordinator.resumePendingRotation() }
            wakeLan()
            wakeBlobs()
        }
    }

    private suspend fun connectHubIfConfigured() {
        val state = syncRepository.activeState()
        if (hubEpochStale) { hub.stop(); return }
        val config = spaceCoordinator.hubConfiguration(state) ?: run {
            hub.stop()
            hubServerVersionMutable.value = null
            return
        }
        val expectedSpaceId = state.spaceId
        hub.connect(config)
        scope.launch(Dispatchers.IO) {
            refreshHubServerVersion()
            runCatching { hubManagement.refreshCurrentDevice(resolvedDeviceName(), BuildConfig.VERSION_NAME) }
                .onFailure { err ->
                    when ((err as? ProtocolFailure)?.code) {
                        "device_revoked" -> runCatching { spaceCoordinator.leaveAfterRemoval(expectedSpaceId) }
                        "key_epoch_mismatch" -> enterHubEpochStaleState()
                    }
                }
        }
    }

    private suspend fun refreshActiveSnapshot() { stateSnapshot.set(syncRepository.activeState()) }

    private suspend fun refreshAfterStateChange() {
        stopSyncLoops()
        hubRunner.resetObservedRemovedCursor()
        peerDirectory.clearAllOnline()
        runCatching { syncRepository.ensureLocalMemberAttestations() }
        refreshActiveSnapshot()
        if (lanEnabled && lanServer.boundPort > 0) {
            discovery.stop()
            discovery.start(lanServer.boundPort)
        }
        if (syncEnabled) {
            connectHubIfConfigured()
            startSyncLoops()
            wakeAll()
        }
    }
}
