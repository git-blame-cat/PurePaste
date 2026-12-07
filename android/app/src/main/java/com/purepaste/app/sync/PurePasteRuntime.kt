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
import com.purepaste.app.crypto.DerivedKeys
import com.purepaste.app.crypto.KeystoreSecretStore
import com.purepaste.app.crypto.ProtocolCrypto
import com.purepaste.app.crypto.ProtocolTime
import com.purepaste.app.crypto.SecretPurpose
import com.purepaste.app.crypto.TlsIdentityStore
import com.purepaste.app.crypto.UuidV7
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
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.delay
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
import kotlinx.serialization.decodeFromString
import org.json.JSONArray
import org.json.JSONObject
import java.io.ByteArrayOutputStream
import java.io.File
import java.net.Inet4Address
import java.net.NetworkInterface
import java.security.SecureRandom
import java.util.Collections
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicReference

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

/** Application/FGS 持有的 Android Protocol Suite v3 运行时底座（Hub/LAN 同步已拆至 HubSyncRunner / LanSyncRunner）。 */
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
    )
    private val policyStore = ClipboardPolicyStore(context)
    private val loopGuard = ClipboardLoopGuard()
    private val secrets = KeystoreSecretStore(context)
    private val tlsIdentity = TlsIdentityStore(context)
    private val quotaLeases = ContentQuotaLeaseStore(context, contentRoot) {
        uiPreferences.getInt("max_storage_mb", 0).takeIf { it > 0 }?.toLong()?.times(1024L * 1024L)
            ?: 20L * 1024L * 1024L * 1024L
    }
    private val blobEngine = BlobTransferEngine(context, database, context.filesDir)
    private val syncRepository = SyncRepository(
        db = database,
        secrets = secrets,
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
    private val rotationMutex = Mutex()
    private val blobPullMutex = Mutex()
    private val cleanupMutex = Mutex()
    private val cleanupScheduleLock = Any()
    private val hubWake = Channel<Unit>(Channel.CONFLATED)
    private val lanWake = Channel<Unit>(Channel.CONFLATED)
    private val blobWake = Channel<Unit>(Channel.CONFLATED)

    private var hubLoopJob: Job? = null
    private var lanLoopJob: Job? = null
    private var blobLoopJob: Job? = null
    private var cleanupJob: Job? = null
    private var cleanupDebounceJob: Job? = null
    private var peerSweepJob: Job? = null
    private val activeBlobJobs = ConcurrentHashMap<String, Job>()
    private var cachedStorageBytes: Long? = null
    private var pendingAddedBytes: Long = 0L
    private var pendingForceMeasure: Boolean = false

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

    @Volatile private var started = false
    @Volatile private var lanEnabled = false
    @Volatile private var syncEnabled = true
    @Volatile private var hubEpochStale = false
    private val probeOfflineRunning = java.util.concurrent.atomic.AtomicBoolean(false)
    private val leaveMutex = Mutex()
    private val optionalIconAttempts = ConcurrentHashMap<String, Int>()
    private val lastPeerRoutePersistMs = ConcurrentHashMap<String, Long>()

    private val hubConnectionStateMutable = MutableStateFlow(HubConnectionState.CONNECTING)
    val hubConnectionState: StateFlow<HubConnectionState> = hubConnectionStateMutable.asStateFlow()
    private val hubConnectedMutable = MutableStateFlow(false)
    val hubConnected: StateFlow<Boolean> = hubConnectedMutable.asStateFlow()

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

    private val hubServerVersionMutable = MutableStateFlow<String?>(null)
    val hubServerVersion: StateFlow<String?> = hubServerVersionMutable.asStateFlow()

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
    val pairedPeers = database.syncDao().observeActivePeers()
    val allPeers = database.syncDao().observeAllPeersWithStatus()
    val groups = clipboardRepository.observeGroups()
    val sourceApps = clipboardRepository.observeApps()

    val clipboard = ClipboardCaptureController(
        context, scope, deviceId, ::resolvedDeviceName, policyStore::load, loopGuard, quotaLeases,
    ) { captured ->
        persistCapture(captured)
    }

    init {
        hub = HubClient(
            scope = scope,
            onHello = { hello ->
                scope.launch(Dispatchers.IO) { runCatching { hubRunner.handleHubHello(hello) } }
            },
            onHubChanged = { change ->
                scope.launch(Dispatchers.IO) { runCatching { hubRunner.handleHubWsChange(change) } }
            },
            onSpaceReset = { res ->
                scope.launch(Dispatchers.IO) {
                    runCatching {
                        syncRepository.applyCloudSpaceReset(res.spaceResetGeneration, res.latestSeq, res.prunedThroughSeq)
                        wakeHub()
                    }
                }
            },
            onEpochCutover = { _ ->
                scope.launch(Dispatchers.IO) { enterHubEpochStaleState() }
            },
            onDeviceRevoked = {
                val revokedSpaceId = stateSnapshot.get().spaceId
                scope.launch(Dispatchers.IO) { runCatching { leaveAfterRemoval(revokedSpaceId) } }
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

        hubRunner = HubSyncRunner(
            database = database,
            syncRepository = syncRepository,
            blobEngine = blobEngine,
            hub = hub,
            hubManagement = hubManagement,
            deviceId = deviceId,
            deviceNameProvider = ::resolvedDeviceName,
            localSpkiProvider = { tlsIdentity.spkiSha256Base64Url() },
            hubConfigProvider = ::hubConfiguration,
            allowSensitiveProvider = { !policyStore.load().preventSensitiveSync },
            autoUploadLimitBytesProvider = ::autoUploadLimitBytes,
            autoDownloadLimitBytesProvider = ::autoDownloadLimitBytes,
            onRemoteItemMerged = ::onRemoteItemMerged,
            onLocalDeviceRevoked = { leaveAfterRemoval(stateSnapshot.get().spaceId) },
            onHubEpochStale = ::enterHubEpochStaleState,
            wakeHub = ::wakeHub,
            wakeLan = ::wakeLan,
            wakeBlobs = ::wakeBlobs,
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
            finalizeDownloadedItemIfReady = ::finalizeDownloadedItemIfReady,
            onRemoteItemMerged = ::onRemoteItemMerged,
            onLocalDeviceRevoked = { leaveAfterRemoval(stateSnapshot.get().spaceId) },
            wakeHub = ::wakeHub,
            wakeLan = ::wakeLan,
            wakeBlobs = ::wakeBlobs,
        )

        pairing = PairingEngine(
            deviceId, ::resolvedDeviceName, tlsIdentity.spkiSha256Base64Url(),
            pairCommitStore, pairRequestGuards, database, ::bootstrapPayload,
        )
        val applicant = PairingApplicantEngine(
            deviceId, ::resolvedDeviceName, tlsIdentity.spkiSha256Base64Url(), syncRepository,
        ) { url, pin ->
            preferences.edit().apply {
                if (url.isNullOrBlank()) remove("hub_url") else putString("hub_url", url.trim().trimEnd('/'))
                if (pin.isNullOrBlank()) remove("hub_tls_spki_pin") else putString("hub_tls_spki_pin", pin.trim())
            }.apply()
        }
        pairingOrchestrator = PairingOrchestrator(tlsIdentity, applicant, PairApplicantConfirmStore(context))
        keyRotation = KeyRotationEngine(
            database, syncRepository, secrets, File(context.noBackupFilesDir, "key-rotations"),
            isHubConfigured = { !preferences.getString("hub_url", null).isNullOrBlank() },
        ) { url, _, pin ->
            preferences.edit().apply {
                if (!url.isNullOrBlank()) putString("hub_url", url.trim().trimEnd('/'))
                if (!pin.isNullOrBlank()) putString("hub_tls_spki_pin", pin.trim())
            }.apply()
        }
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
                        if (cleanName.isNotEmpty()) {
                            database.syncDao().updatePeerDeviceName(peer.deviceId, cleanName)
                        }
                        refreshPeerRoute(peer.deviceId, peer.host, peer.port, fromMdns = true)
                    }
                }
            },
            onPeerLost = { lostDeviceId ->
                peerDirectory.onLostDiscoveredPeer(lostDeviceId)
            },
        )
        networkMonitor = LanNetworkMonitor(context) {
            scope.launch(Dispatchers.IO) {
                runCatching { discovery.refreshForNetworkChange() }
                wakeLan()
                wakeBlobs()
                runCatching { probeOfflinePairedPeers() }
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

    suspend fun start() = startMutex.withLock {
        if (started) return
        syncRepository.initialize()
        com.purepaste.app.platform.AndroidModeManager.setModeChangedListener { mode -> clipboard.applyMode(mode) }
        refreshActiveSnapshot()
        clipboard.start()
        configureRetentionSweep()
        syncEnabled = uiPreferences.getBoolean("sync_enabled", true)
        if (syncEnabled) {
            startSyncLoops()
            registerHubNetworkCallback()
            // 尽早发起云端 WebSocket 握手，不再等待全量磁盘扫描和 LAN 启动
            connectHubIfConfigured()
            setLanEnabled(uiPreferences.getBoolean("lan_enabled_ui", preferences.getBoolean("lan_enabled", true)))
            if (pairingOrchestrator.resumePending()) refreshAfterStateChange()
            runCatching { resumePendingRotation() }
            wakeAll()
        }
        // 全量磁盘统计与暂存清理移到后台异步执行，避免阻塞冷启动首帧与云端建连
        scope.launch(Dispatchers.IO) {
            runCatching {
                quotaLeases.reconcile(
                    emptySet(),
                    listOf(File(context.cacheDir, "share-import"), File(context.cacheDir, "clipboard-staging")),
                )
                pairCommitStore.cleanup()
                pairRequestGuards.cleanup()
                cleanupAccordingToPreferences(100, forceMeasure = true)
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
        cleanupJob?.cancel(); cleanupJob = null
        synchronized(cleanupScheduleLock) {
            cleanupDebounceJob?.cancel()
            cleanupDebounceJob = null
        }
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
                    if (syncEnabled && !hubEpochStale && hubConfiguration(stateSnapshot.get()) != null) {
                        val ok = runCatching { hubRunner.syncHubOnce() }
                            .onFailure { Log.w("PurePasteSync", "Hub sync failed: ${it.message}") }
                            .isSuccess
                        if (ok) {
                            backoffIdx = 0
                        } else if (!hubEpochStale) {
                            val waitSec = backoffs[minOf(backoffIdx++, backoffs.lastIndex)]
                            delay(waitSec * 1000L)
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
                        runCatching { resumePendingRotation() }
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
                        runCatching { processBlobQueues() }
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
        activeBlobJobs.values.forEach { it.cancel() }
        activeBlobJobs.clear()
    }

    private fun wakeHub() { hubWake.trySend(Unit) }
    private fun wakeLan() { lanWake.trySend(Unit) }
    private fun wakeBlobs() { blobWake.trySend(Unit) }
    private fun wakeAll() { wakeHub(); wakeLan(); wakeBlobs() }

    fun policy(): ClipboardPolicy = policyStore.load()

    /** 统计应用本地物理占用明细（与设置页和配额淘汰使用同一口径），并顺手刷新内存容量缓存。 */
    fun measureLocalStorageBreakdown(): Map<String, Long> {
        fun fileSize(file: File): Long = if (file.isFile) file.length() else 0L
        fun dirSize(dir: File): Long = if (!dir.exists()) 0L else dir.walkTopDown().filter(File::isFile).sumOf(File::length)
        val dbFile = context.getDatabasePath("purepaste.db")
        val dbBytes = fileSize(dbFile) + fileSize(File("${dbFile.path}-wal")) + fileSize(File("${dbFile.path}-shm"))
        val map = linkedMapOf(
            "数据库" to dbBytes,
            "图片与文件" to dirSize(File(context.filesDir, "clipboard-content")),
            "缩略图" to dirSize(File(context.cacheDir, "thumbnails")),
            "应用图标" to dirSize(File(context.filesDir, "app-icons")),
            "云端预览缓存" to dirSize(File(context.cacheDir, "cloud-preview")),
        )
        synchronized(cleanupScheduleLock) {
            cachedStorageBytes = map.values.sum()
            pendingAddedBytes = 0L
        }
        return map
    }

    /** 3 秒合并防抖：本地复制、远端同步落盘或修改配额时合并为一次后台检查。 */
    fun scheduleCleanup(addedBytes: Long = 0L, forceMeasure: Boolean = false) {
        synchronized(cleanupScheduleLock) {
            pendingAddedBytes += addedBytes.coerceAtLeast(0L)
            pendingForceMeasure = pendingForceMeasure || forceMeasure
            cleanupDebounceJob?.cancel()
            cleanupDebounceJob = scope.launch(Dispatchers.IO) {
                delay(3_000L)
                val shouldForce = synchronized(cleanupScheduleLock) {
                    val f = pendingForceMeasure
                    pendingForceMeasure = false
                    f
                }
                runCatching { cleanupAccordingToPreferences(100, forceMeasure = shouldForce) }
            }
        }
    }

    /** 存储策略变更后同步启停内置过期巡检，并触发一次带校准的防抖清理。 */
    fun onStoragePolicyChanged() {
        configureRetentionSweep()
        scheduleCleanup(forceMeasure = true)
    }

    private fun configureRetentionSweep() {
        cleanupJob?.cancel()
        cleanupJob = null
        // 仅在设置了非永久保留时长时启动 1 小时低频纯 SQL 过期检查；永久模式零空转
        if (uiPreferences.getString("retention_unit", "day") == "forever") return
        cleanupJob = scope.launch(Dispatchers.IO) {
            while (isActive) {
                delay(60L * 60L * 1000L)
                runCatching { cleanupAccordingToPreferences(100, forceMeasure = false) }
            }
        }
    }

    suspend fun cleanupAccordingToPreferences(limit: Int = 100, forceMeasure: Boolean = true): Int = cleanupMutex.withLock {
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
            if (excess > 0) removed += clipboardRepository.evictForQuota(minOf(remaining, excess), 24)
        }
        var measuredStorage = false
        val storageLimit = uiPreferences.getInt("max_storage_mb", 0).takeIf { it > 0 }?.toLong()?.times(1024 * 1024)
        if (storageLimit != null) {
            val triggerPct = uiPreferences.getInt(PurePastePreferences.STORAGE_TRIGGER_PERCENT, 90).coerceIn(50, 100)
            val targetPct = uiPreferences.getInt(PurePastePreferences.STORAGE_TARGET_PERCENT, 80).coerceIn(30, triggerPct)
            val triggerBytes = storageLimit * triggerPct / 100
            val targetBytes = storageLimit * targetPct / 100
            val shouldMeasure = synchronized(cleanupScheduleLock) {
                forceMeasure || cachedStorageBytes == null || (cachedStorageBytes!! + pendingAddedBytes) >= (triggerBytes * 85L / 100L)
            }
            if (shouldMeasure) {
                measuredStorage = true
                var currentBytes = measureLocalStorageBreakdown().values.sum()
                var budget = (limit - removed).coerceAtLeast(0)
                if (budget > 0 && currentBytes > triggerBytes) {
                    while (budget > 0 && currentBytes > targetBytes) {
                        val batch = clipboardRepository.evictForQuota(minOf(25, budget), 24)
                        if (batch == 0) break
                        removed += batch
                        budget -= batch
                        currentBytes = measureLocalStorageBreakdown().values.sum()
                    }
                }
            }
        }
        if (removed > 0 && !measuredStorage) {
            synchronized(cleanupScheduleLock) { cachedStorageBytes = null }
        }
        removed
    }

    suspend fun clearRegenerableCaches(): Int = withContext(Dispatchers.IO) {
        var deleted = 0
        listOf(
            File(context.cacheDir, "thumbnails"),
            cloudPreviewCacheDir,
        ).forEach { dir ->
            dir.listFiles()?.forEach { file ->
                if (file.deleteRecursively()) deleted++
            }
        }
        deleted
    }

    suspend fun reapplyPreferencesAfterReset() {
        val nextSync = uiPreferences.getBoolean("sync_enabled", true)
        setSyncEnabled(nextSync)
        if (nextSync) setLanEnabled(uiPreferences.getBoolean("lan_enabled_ui", true))
        runCatching { cleanupAccordingToPreferences(50) }
    }

    suspend fun updateSpaceName(raw: String): String {
        val effective = withContext(Dispatchers.IO) {
            val updated = syncRepository.updateSpaceName(raw)
            val refreshed = syncRepository.activeState()
            stateSnapshot.set(refreshed)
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

    suspend fun testHubConnection(url: String, token: String, spkiPin: String = ""): Result<String> = withContext(Dispatchers.IO) {
        runCatching {
            val normalized = url.trim().trimEnd('/')
            require(normalized.startsWith("https://")) { "Hub 地址必须以 https:// 开头" }
            val cleanPin = spkiPin.trim().takeIf(String::isNotEmpty)
            val health = hub.health(normalized, cleanPin)
            require(health.protocolVersion == 3) { "Hub 协议版本不兼容 (v${health.protocolVersion})" }
            val cleanVer = health.serverVersion.trim().takeIf(String::isNotEmpty)
            if (normalized.equals(configuredHubUrl().trimEnd('/'), ignoreCase = true)) {
                hubServerVersionMutable.value = cleanVer
            }
            val verLabel = cleanVer?.let { "服务端 v$it" } ?: "协议 v${health.protocolVersion}"
            val cleanToken = token.trim()
            val state = syncRepository.activeState()
            if (cleanToken.isNotBlank() && state.spaceId.isNotBlank() && state.keyEpoch >= 1L) {
                val probeCfg = HubConfig(normalized, cleanToken, deviceId, state.spaceId, state.keyEpoch, cleanPin)
                hubManagement.devices(overrideConfig = probeCfg)
                "连接成功（$verLabel，凭证鉴权通过）"
            } else {
                "连接成功（$verLabel，服务可达）"
            }
        }
    }

    /** 离开当前空间：始终重建全新的独立本地空间（space_id=UUIDv7, key_epoch=1），100% 保留本地剪贴板历史。 */
    suspend fun leaveCurrentSpace() = withContext(Dispatchers.IO) {
        val previous = syncRepository.activeState()
        hubEpochStale = false
        hubServerVersionMutable.value = null
        optionalIconAttempts.clear()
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
        val curSpaceId = stateSnapshot.get().spaceId
        if (expectedSpaceId != null && !curSpaceId.equals(expectedSpaceId, ignoreCase = true)) return@withLock
        // 先关闭同步开关停掉后台循环，再重建独立本地空间，杜绝状态撕裂
        setSyncEnabled(false)
        leaveCurrentSpace()
    }

    private fun enterHubEpochStaleState() {
        hubEpochStale = true
        hub.stop()
        if (lanEnabled) {
            discovery.refreshLease()
            wakeLan()
        }
    }

    /** 设置页二次确认的「清空云端空间数据」逃生阀。 */
    suspend fun resetCloudSpace(): Result<Long> = withContext(Dispatchers.IO) {
        runCatching {
            val state = syncRepository.activeState()
            require(state.spaceId.isNotBlank() && state.keyEpoch >= 1L) { "当前未加入同步空间" }
            require(hubConfiguration(state) != null) { "未配置 Go Hub" }
            val res = hubManagement.resetSpace(state.spaceId)
            syncRepository.applyCloudSpaceReset(res.spaceResetGeneration, res.latestSeq, res.prunedThroughSeq)
            wakeHub()
            res.spaceResetGeneration
        }
    }

    suspend fun fetchDecryptedCloudRecords(before: Long? = null, limit: Int = 30): Result<CloudRecordsPage> = withContext(Dispatchers.IO) {
        runCatching {
            val keys = syncRepository.currentKeys() ?: throw ProtocolFailure("key_unavailable")
            val resp = hubManagement.records(before = before, limit = limit)
            val hubStatus = resp.hubStatus ?: runCatching { hubManagement.devices().hubStatus }.getOrDefault(HubSpaceStatus())
            val decoded = mutableListOf<DecryptedCloudRecord>()
            for (rec in resp.records) {
                if (rec.deleted || rec.entityKind != "item") continue
                runCatching {
                    val env = ProtocolCrypto.decodeBase64Url(rec.envelope)
                    val (raw, flags) = ProtocolCrypto.open(env, keys.encKey) { f ->
                        ProtocolCrypto.itemSnapshotAad(keys.spaceId, keys.keyEpoch, rec.itemKey, rec.entityKind, rec.deleted, rec.protected, f)
                    }
                    val plain = ProtocolCrypto.restorePayload(raw, flags, MAX_SNAPSHOT_PLAINTEXT_BYTES)
                    val snap = ProtocolJson.codec.decodeFromString<ItemSnapshotPayload>(plain.decodeToString())
                    val body = snap.item ?: return@runCatching
                    if (!snap.isPresent) return@runCatching
                    val imgBlob = snap.blobs.firstOrNull { it.role == "image" }
                    val fileBlob = snap.blobs.firstOrNull { it.role == "file" }
                    val presentSet = rec.availableBlobIds.toSet()
                    decoded += DecryptedCloudRecord(
                        seq = rec.seq,
                        itemKey = rec.itemKey,
                        syncKey = snap.syncKey,
                        kind = body.kind,
                        subKind = body.subKind,
                        summary = body.summary.ifBlank { body.content.take(200) },
                        content = body.content,
                        contentDeviceName = body.contentDeviceName.ifBlank { "未知设备" },
                        platform = body.platform,
                        createdAt = body.createdAt,
                        sizeBytes = body.sizeBytes,
                        isSensitive = body.isSensitive,
                        isFavorite = body.isFavorite,
                        isPinned = body.isPinned,
                        note = body.note,
                        fileName = fileBlob?.fileName,
                        imageBlobId = imgBlob?.blobId,
                        imageBlobAvailable = imgBlob != null && imgBlob.blobId in presentSet,
                        imagePlaintextSha256 = imgBlob?.plaintextSha256,
                        imageChunkCount = imgBlob?.chunkCount ?: 0,
                    )
                }
            }
            CloudRecordsPage(decoded, resp.total, resp.hasMore, resp.nextBeforeSeq, hubStatus)
        }
    }

    suspend fun loadCloudRecordImage(record: DecryptedCloudRecord): File? = withContext(Dispatchers.IO) {
        val blobId = record.imageBlobId ?: return@withContext null
        database.syncDao().findLocalBlob(blobId)?.localPath?.let(::File)?.takeIf(File::isFile)?.let { return@withContext it }
        val cached = File(cloudPreviewCacheDir, "$blobId.img")
        if (cached.isFile && cached.length() > 0L) {
            cached.setLastModified(System.currentTimeMillis())
            return@withContext cached
        }
        if (!record.imageBlobAvailable || record.imageChunkCount <= 0) return@withContext null
        val keys = syncRepository.currentKeys() ?: return@withContext null
        runCatching {
            val out = ByteArrayOutputStream()
            for (idx in 0 until record.imageChunkCount) {
                val chunk = hub.getBlobChunk(blobId, idx)
                val (prepared, flags) = ProtocolCrypto.open(chunk.bytes, keys.encKey) { f ->
                    ProtocolCrypto.blobChunkAad(keys.spaceId, keys.keyEpoch, blobId, idx, record.imageChunkCount, f)
                }
                val plain = ProtocolCrypto.restorePayload(prepared, flags, BLOB_CHUNK_BYTES)
                out.write(plain)
            }
            val allPlain = out.toByteArray()
            record.imagePlaintextSha256?.let { expected ->
                require(ProtocolCrypto.sha256Hex(allPlain) == expected.lowercase()) { "cloud_preview_sha_mismatch" }
            }
            val tmp = File(cloudPreviewCacheDir, ".$blobId.tmp")
            tmp.writeBytes(allPlain)
            tmp.renameTo(cached)
            trimCloudPreviewCache(50L * 1024L * 1024L)
            cached
        }.getOrNull()
    }

    private fun trimCloudPreviewCache(maxBytes: Long) {
        val files = cloudPreviewCacheDir.listFiles()?.filter(File::isFile)?.sortedBy { it.lastModified() } ?: return
        var total = files.sumOf(File::length)
        for (f in files) {
            if (total <= maxBytes) break
            total -= f.length()
            f.delete()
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
            val refreshTime = uiPreferences.getBoolean(PurePastePreferences.UPDATE_ON_REUSE, false)
            if (syncRepository.recordReuse(id, refreshTime)) {
                wakeAll()
            }
        }
        return copied
    }

    suspend fun toggleFavorite(id: String) {
        syncRepository.toggleFavorite(id)
        wakeAll()
    }

    suspend fun togglePinned(id: String) {
        syncRepository.togglePinned(id)
        wakeAll()
    }

    suspend fun updateNote(id: String, note: String?) {
        syncRepository.updateNote(id, note, autoFavorite = uiPreferences.getBoolean(PurePastePreferences.AUTO_FAVORITE, false))
        wakeAll()
    }

    suspend fun assignGroup(id: String, groupId: String?) {
        syncRepository.assignGroup(id, groupId)
        wakeAll()
    }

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

    suspend fun deleteGroup(id: String) {
        syncRepository.deleteGroup(id)
        wakeAll()
    }

    fun pendingPairApprovals(): List<PairingEngine.ApprovalRequest> = pairing.pendingApprovals()
    val incomingPairApprovals: StateFlow<List<PairingEngine.ApprovalRequest>>
        get() = pairing.incomingApprovals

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
            ?: run {
                hubServerVersionMutable.value = null
                return@withContext null
            }
        val pin = preferences.getString("hub_tls_spki_pin", null)?.trim()?.takeIf(String::isNotEmpty)
        runCatching {
            val health = hub.health(url, pin)
            health.serverVersion.trim().takeIf(String::isNotEmpty)
        }.onSuccess { ver ->
            hubServerVersionMutable.value = ver
        }.getOrNull()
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
            scope.launch(Dispatchers.IO) { runCatching { probeOfflinePairedPeers() } }
            database.syncDao().activePeers().forEach { peer ->
                scope.launch(Dispatchers.IO) {
                    runCatching { lanRunner.syncPeerOnce(peer, allowFallbackDbHint = true) }
                }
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
                probeOfflinePairedPeers()
            }
        }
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
            state = createSpace(hubUrl = normalized, hubToken = cleanToken)
            preferences.edit().apply {
                if (cleanPin.isEmpty()) remove("hub_tls_spki_pin") else putString("hub_tls_spki_pin", cleanPin)
            }.apply()
            if (syncEnabled) { connectHubIfConfigured(); wakeAll() }
        } else {
            require(cleanToken.isNotBlank()) { "hub_token_required" }
            secrets.put(state.spaceId, state.keyEpoch, SecretPurpose.HUB_TOKEN, cleanToken.toByteArray())
            preferences.edit().putString("hub_url", normalized).apply {
                if (cleanPin.isEmpty()) remove("hub_tls_spki_pin") else putString("hub_tls_spki_pin", cleanPin)
            }.apply()
            // 仅重连 Hub 与触发云端同步，严禁触碰或重启 lanServer / discovery
            if (syncEnabled) { connectHubIfConfigured(); wakeHub(); wakeBlobs() }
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

    fun configuredHubUrl(): String = preferences.getString("hub_url", "").orEmpty()
    fun configuredHubSpkiPin(): String = preferences.getString("hub_tls_spki_pin", "").orEmpty()
    suspend fun configuredHubToken(): String {
        val state = runCatching { syncRepository.activeState() }.getOrNull() ?: return ""
        if (state.spaceId.isBlank() || state.keyEpoch < 1L) return ""
        return runCatching {
            secrets.get(state.spaceId, state.keyEpoch, SecretPurpose.HUB_TOKEN)?.decodeToString()
        }.getOrNull().orEmpty()
    }

    suspend fun pairingQrPayload(): String {
        var state = syncRepository.activeState()
        if (state.spaceId.isBlank() || state.keyEpoch < 1L) state = createSpace()
        if (!lanEnabled) setLanEnabled(true)
        val host = localIpv4() ?: throw ProtocolFailure("lan_address_unavailable")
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
            .put("port", lanServer.boundPort)
            .put("hub_url", configuredHubUrl().takeIf(String::isNotBlank))
            .put("hub_tls_spki_sha256", configuredHubSpkiPin().takeIf(String::isNotBlank))
        return "purepaste://pair?data=${ProtocolCrypto.base64Url(json.toString().toByteArray())}"
    }

    fun parsePairingQr(raw: String): PairingQrTarget {
        val trimmed = raw.trim()
        val jsonText = when {
            trimmed.startsWith("{") -> trimmed
            trimmed.startsWith("purepaste://", ignoreCase = true) -> {
                val uri = Uri.parse(trimmed)
                val encoded = uri.getQueryParameter("data") ?: throw ProtocolFailure("invalid_pairing_qr")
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

    /** 撤销成员设备：本地撤销 + 立刻下线 LAN 路由 + 同步通知 Go Hub 撤销。 */
    suspend fun removePeer(peerDeviceId: String) {
        syncRepository.revokePeer(peerDeviceId)
        peerDirectory.markOffline(peerDeviceId)
        val state = runCatching { syncRepository.activeState() }.getOrNull()
        if (state != null && hubConfiguration(state) != null) {
            scope.launch(Dispatchers.IO) { runCatching { hubManagement.revoke(peerDeviceId) } }
        }
        wakeAll()
    }

    suspend fun restorePeer(peerDeviceId: String) {
        syncRepository.restorePeer(peerDeviceId)
        wakeAll()
    }

    fun clearCompletedTransfers(): Int {
        val before = transfers.value.count { it.state == "completed" }
        blobEngine.clearCompleted()
        return before
    }

    suspend fun reconnectPeer(peerDeviceId: String) {
        val peer = database.syncDao().activePeer(peerDeviceId) ?: return
        discovery.refreshLease()
        scope.launch(Dispatchers.IO) {
            runCatching {
                if (!peerDirectory.isOnline(peer.deviceId)) {
                    probeOfflinePairedPeers(targetPeerId = peer.deviceId)
                }
                lanRunner.syncPeerOnce(peer, allowFallbackDbHint = true)
            }
        }
        wakeBlobs()
    }

    suspend fun requestRemoteFile(syncKey: String) {
        val si = database.syncDao().syncItem(syncKey) ?: return
        database.syncDao().upsertSyncItem(si.copy(needsBlobPull = true, updatedAt = ProtocolTime.now()))
        database.clipboardDao().updateRemoteFileState(syncKey, "available")
        val job = scope.launch(Dispatchers.IO) {
            runCatching { downloadItemBlobs(syncKey, forceDownload = true) }
                .onFailure {
                    if (it is kotlinx.coroutines.CancellationException) return@onFailure
                    Log.w("PurePasteBlob", "Manual download failed for $syncKey: ${it.message}")
                    database.clipboardDao().updateRemoteFileState(syncKey, "failed")
                }
        }
        activeBlobJobs[syncKey] = job
    }

    /** 判断远端文件体积是否超出自动下载阈值（超阈值时由 UI 弹 SAF 选择位置直下，不占用应用内部空间）。 */
    fun isOverAutoDownloadLimit(sizeBytes: Long?): Boolean {
        val size = sizeBytes ?: return false
        val limit = autoDownloadLimitBytes()
        return limit <= 0L || size > limit
    }

    suspend fun remotePrimaryBlobMeta(syncKey: String): com.purepaste.app.storage.SyncItemBlobDetail? =
        database.syncDao().blobsForItem(syncKey).firstOrNull { !it.optional }

    /** 落盘待回传的 LAN complete ACK（无目标行时自动补建），并立即复用 Keep-Alive 直发 /lan/v3/acks；失败则唤醒 lanLoop 兜底补发。 */
    private suspend fun recordAndSendLanCompleteAck(syncKey: String, peerId: String) {
        val targetId = "peer:$peerId"
        val now = ProtocolTime.now()
        val dao = database.syncDao()
        val existing = dao.target(syncKey, targetId)
        val curLocalSeq = dao.syncItem(syncKey)?.localSeq ?: 0L
        dao.upsertTarget(
            existing?.copy(
                confirmedContent = "complete",
                pushedLocalSeq = maxOf(existing.pushedLocalSeq, curLocalSeq),
                pendingCompleteAck = true,
                updatedAt = now,
            )
                ?: com.purepaste.app.storage.SyncItemTargetEntity(
                    syncKey = syncKey,
                    targetId = targetId,
                    confirmedContent = "complete",
                    pushedLocalSeq = curLocalSeq,
                    remoteSeq = 0L,
                    pendingCompleteAck = true,
                    lastError = null,
                    attempts = 0,
                    nextRetryAt = null,
                    updatedAt = now,
                ),
        )
        if (!lanRunner.sendCompleteAckNow(peerId, syncKey)) {
            wakeLan()
        }
    }

    /** 将超阈值大文件 SAF 外置保存结果原子落库为原生 local_state='external'（local_available 保持 0 绝不谎报可回传原始块）。 */
    private suspend fun markExternalSafSaved(syncKey: String, blobId: String, targetUri: Uri, lanPeerTargetId: String?) {
        runCatching {
            context.contentResolver.takePersistableUriPermission(targetUri, android.content.Intent.FLAG_GRANT_READ_URI_PERMISSION)
        }
        val now = ProtocolTime.now()
        database.inImmediateTransaction {
            val dao = database.syncDao()
            dao.syncItem(syncKey)?.let { si ->
                dao.upsertSyncItem(si.copy(needsBlobPull = false, localState = "external", updatedAt = now))
            }
            dao.setBlobExternalUri(syncKey, blobId, targetUri.toString(), now)
            database.clipboardDao().updateRemoteFileState(syncKey, null)
        }
        val peerId = lanPeerTargetId?.removePrefix("peer:")?.takeIf(String::isNotBlank)
        if (peerId != null) {
            recordAndSendLanCompleteAck(syncKey, peerId)
        }
    }

    /** 将超出阈值的远端大文件直接写入用户通过 SAF 选定的磁盘位置：单文件优先 ParcelFileDescriptor 并发直写（零临时文件、零占用应用空间），仅多文件 ZIP 解包或非随机写 Provider 回退临时文件并自动清理。 */
    suspend fun downloadRemoteFileToSaf(syncKey: String, targetUri: Uri, isTree: Boolean): Pair<Boolean, String> = withContext(Dispatchers.IO) {
        val state = syncRepository.activeState()
        val keys = syncRepository.currentKeys() ?: return@withContext false to "空间密钥不可用"
        val blob = database.syncDao().blobsForItem(syncKey).firstOrNull { !it.optional }
            ?: return@withContext false to "未找到远端附件信息"

        // 重试前先清掉历史遗留的 failed 态，避免下载过程中卡片仍闪红底
        if (database.clipboardDao().getBySyncKey(syncKey)?.remoteFileState == "failed") {
            database.clipboardDao().updateRemoteFileState(syncKey, "available")
        }

        // 1. 单文件优先直接打开目标文件描述符（rw）进行 FileChannel 顺序直写，真正 0 临时文件、0 占用应用空间
        if (!isTree && !blob.isZip) {
            val directPfd = runCatching { context.contentResolver.openFileDescriptor(targetUri, "rw") }.getOrNull()
            if (directPfd != null) {
                var succeeded = false
                try {
                    directPfd.use { pfd ->
                        java.io.FileOutputStream(pfd.fileDescriptor).channel.use { fc ->
                            val downloaded = downloadBlobFromBestSource(
                                syncKey = syncKey, blob = blob, state = state, keys = keys,
                                forceDownload = true, requireCompleteLanTarget = false,
                            ) { sourceKind, fetchChunk ->
                                blobEngine.downloadBlobDirectToChannel(blob, keys, sourceKind, fc, fetchChunk)
                            } ?: run {
                                database.clipboardDao().updateRemoteFileState(syncKey, "failed")
                                return@withContext false to "远端来源暂不可达，请确认对端在线或已上云"
                            }
                            succeeded = true
                            markExternalSafSaved(syncKey, blob.blobId, targetUri, downloaded.second?.let { "peer:$it" })
                            return@withContext true to "已直写保存到所选位置"
                        }
                    }
                } catch (_: kotlinx.coroutines.CancellationException) {
                    return@withContext false to "已取消下载"
                } catch (err: Throwable) {
                    database.clipboardDao().updateRemoteFileState(syncKey, "failed")
                    return@withContext false to "下载保存失败：${err.message.orEmpty()}"
                } finally {
                    if (!succeeded) {
                        runCatching { android.provider.DocumentsContract.deleteDocument(context.contentResolver, targetUri) }
                    }
                }
            }
        }

        // 2. 多文件 ZIP 目录导出或不支持 rw 随机写的虚拟 Provider：临时下载解包导出后立刻删除
        var stagedFile: File? = null
        try {
            val downloaded = downloadBlobFromBestSource(
                syncKey = syncKey, blob = blob, state = state, keys = keys,
                forceDownload = true, requireCompleteLanTarget = false,
            ) { sourceKind, fetchChunk ->
                blobEngine.downloadBlob(blob, keys, sourceKind, stageOnly = true, fetchChunk = fetchChunk)
            } ?: run {
                database.clipboardDao().updateRemoteFileState(syncKey, "failed")
                return@withContext false to "远端来源暂不可达，请确认对端在线或已上云"
            }
            stagedFile = downloaded.first
            val result = if (isTree || blob.isZip) {
                com.purepaste.app.platform.SafFileHelper.exportZipToTree(context, stagedFile, targetUri)
            } else {
                com.purepaste.app.platform.SafFileHelper.exportFileToUri(context, stagedFile, targetUri)
            }
            if (result.first) {
                markExternalSafSaved(syncKey, blob.blobId, targetUri, downloaded.second?.let { "peer:$it" })
            } else {
                database.clipboardDao().updateRemoteFileState(syncKey, "failed")
            }
            result
        } catch (_: kotlinx.coroutines.CancellationException) {
            false to "已取消下载"
        } catch (err: Throwable) {
            database.clipboardDao().updateRemoteFileState(syncKey, "failed")
            false to "下载保存失败：${err.message.orEmpty()}"
        } finally {
            stagedFile?.delete()
        }
    }

    fun cancelTransfer(transferId: String) {
        val target = transfers.value.firstOrNull { it.transferId == transferId } ?: return
        cancelActiveTransferForItem(target.syncKey)
    }

    fun cancelActiveTransferForItem(syncKey: String) {
        activeBlobJobs.remove(syncKey)?.cancel()
        blobEngine.cancelBySyncKey(syncKey)
        // 清零 needs_blob_pull，避免后台队列立刻复活重下
        scope.launch(Dispatchers.IO) {
            runCatching {
                database.syncDao().syncItem(syncKey)?.let { si ->
                    if (si.needsBlobPull) {
                        database.syncDao().upsertSyncItem(si.copy(needsBlobPull = false, updatedAt = ProtocolTime.now()))
                    }
                }
            }
        }
    }

    suspend fun retryTransfer(transferId: String) {
        val target = transfers.value.firstOrNull { it.transferId == transferId } ?: return
        if (target.direction == "download") {
            requestRemoteFile(target.syncKey)
        } else {
            syncSingleItemNow(target.syncKey, if (target.sourceKind == "hub") "hub" else "lan")
        }
    }

    suspend fun item(id: String) = clipboardRepository.item(id)
    suspend fun itemBySyncKey(syncKey: String) = database.clipboardDao().getBySyncKey(syncKey)

    /** 定位本地内容文件或外部 SAF URI：若外置文件已被用户在外部删除，自动降级为 external_missing 并恢复可重新下载态。 */
    suspend fun localContentInfo(syncKey: String): LocalContentInfo? {
        val primaryBlob = database.syncDao().blobsForItem(syncKey).firstOrNull { !it.optional }
        val localPath = primaryBlob?.localPath
        if (primaryBlob != null && primaryBlob.localAvailable && localPath != null && !localPath.startsWith("content://")) {
            if (primaryBlob.isZip) {
                val extracted = BlobTransferEngine.extractedDirForZipBlob(localPath)
                if (extracted.isDirectory) return LocalContentInfo(file = extracted, isZip = true)
            }
            val f = File(localPath)
            if (f.exists()) return LocalContentInfo(file = f, isZip = primaryBlob.isZip)
        }
        // 外置 SAF 存储（local_state='external'）：验证仍可读后直接返回，失效时自动降级为可重新下载
        val syncItem = database.syncDao().syncItem(syncKey)
        if (syncItem?.localState == "external" && localPath?.startsWith("content://") == true) {
            val uri = Uri.parse(localPath)
            val isTree = android.provider.DocumentsContract.isTreeUri(uri)
            if (com.purepaste.app.platform.SafFileHelper.isExternalUriReadable(context, uri, isTree)) {
                return LocalContentInfo(file = null, isZip = primaryBlob?.isZip == true, externalUri = uri, isExternalTree = isTree)
            }
            val now = ProtocolTime.now()
            database.inImmediateTransaction {
                val dao = database.syncDao()
                dao.syncItem(syncKey)?.let { si ->
                    dao.upsertSyncItem(si.copy(localState = "external_missing", needsBlobPull = false, updatedAt = now))
                }
                dao.markItemBlobsLocalUnavailable(syncKey, now)
                database.clipboardDao().updateRemoteFileState(syncKey, "available")
            }
            return null
        }
        val item = database.clipboardDao().getBySyncKey(syncKey) ?: return null
        if (item.kind == "image") {
            val imgFile = File(context.filesDir, item.content)
            if (imgFile.isFile) return LocalContentInfo(file = imgFile, isZip = false)
        }
        return null
    }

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
                    if (primaryBlob.isZip) {
                        return false to "多文件已解包保存，请在原设备点击云端图标上传"
                    }
                    val info = localContentInfo(syncKey)
                    if (info?.externalUri == null) {
                        return false to "外置文件已移除，请先重新下载后再上传云端"
                    }
                } else {
                    return false to "本地尚未下载该文件，请先下载或在原设备上传"
                }
            }
        }
        syncRepository.requestManualSync(syncKey, target)
        if (target == "hub") {
            wakeHub()
            wakeBlobs()
            return true to "已触发云端上传"
        } else {
            wakeLan()
            wakeBlobs()
            return true to "已触发局域网同步"
        }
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
                            val expired = peerDirectory.expiredInboundRoutes(120_000L)
                            for ((peerId, route) in expired) {
                                if (!interactive) {
                                    peerDirectory.markOffline(peerId)
                                    continue
                                }
                                val peer = runCatching { database.syncDao().activePeer(peerId) }.getOrNull()
                                if (peer == null) {
                                    peerDirectory.markOffline(peerId)
                                    continue
                                }
                                val alive = pinnedLan.probeHealth(route.host, route.port, peer.tlsSpkiSha256, timeoutMs = 2_000L)
                                if (alive) {
                                    peerDirectory.renewInboundRoute(peerId)
                                } else {
                                    peerDirectory.markOffline(peerId)
                                }
                            }
                            if (interactive) {
                                runCatching { probeOfflinePairedPeers() }
                            }
                        }
                    }
                    scope.launch(Dispatchers.IO) { runCatching { probeOfflinePairedPeers() } }
                    wakeLan()
                } else {
                    peerSweepJob?.cancel(); peerSweepJob = null
                    peerDirectory.clearAllOnline()
                    networkMonitor.stop(); discovery.stop(); lanServer.stop()
                }
            }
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

    /** Hub-First 密钥轮换：持久化计划 → 优先切换 Hub（失败即中止零脑裂）→ 提交本机新代次 → 下发在线 LAN 对端并将离线设备保留自动补发。 */
    suspend fun rotateKeys(newHubToken: String? = null): KeyRotationResult = rotationMutex.withLock {
        withContext(Dispatchers.IO) {
            val state = syncRepository.activeState()
            require(state.spaceId.isNotBlank() && state.keyEpoch >= 1L)
            val configuredHubUrl = preferences.getString("hub_url", null)?.takeIf(String::isNotBlank)
            val currentHubToken = secrets.get(state.spaceId, state.keyEpoch, SecretPurpose.HUB_TOKEN)?.decodeToString()
            val hubPin = configuredHubSpkiPin().takeIf(String::isNotBlank)
            val hubEnabled = configuredHubUrl != null && !currentHubToken.isNullOrBlank()
            val existing = keyRotation.activePlan()
            val plan = existing ?: run {
                val targetToken = if (hubEnabled) newHubToken?.trim()?.takeIf(String::isNotEmpty) ?: currentHubToken else null
                keyRotation.preparePlan(
                    state.spaceId, state.keyEpoch, state.keyEpoch + 1L, deviceId,
                    database.syncDao().activePeers().map { it.deviceId },
                    configuredHubUrl, targetToken, hubPin,
                )
            }
            require(plan.spaceId == state.spaceId && state.keyEpoch in setOf(plan.fromEpoch, plan.toEpoch)) { "key_epoch_conflict" }

            // 1. 若配置了 Hub，必须先完成 Hub Epoch Cutover（携带 rotation_id 防双主脑裂）；失败直接清理计划并抛错中止
            if (hubEnabled && state.keyEpoch == plan.fromEpoch) {
                try {
                    hub.cutoverEpoch(plan.fromEpoch, plan.toEpoch, plan.rotationId)
                } catch (err: Throwable) {
                    keyRotation.abortPlan()
                    throw err
                }
            }

            // 切代刷新前先快照当前在线对端路由，防止 refreshAfterStateChange() 清空 peerDirectory 导致 0 台在线对端收到即时推送
            val onlineRouteSnapshot = database.syncDao().activePeers().mapNotNull { p ->
                peerDirectory.endpointFor(p.deviceId)?.let { p.deviceId to it }
            }.toMap()

            // 2. 本机原子提交新 epoch（重算 item_key + blob_id，保留旧 epoch 密钥供离线对端补发）
            if (state.keyEpoch == plan.fromEpoch) {
                val newGroup = secrets.get(plan.spaceId, plan.toEpoch, SecretPurpose.GROUP_KEY) ?: throw ProtocolFailure("key_unavailable")
                val token = secrets.get(plan.spaceId, plan.toEpoch, SecretPurpose.HUB_TOKEN)?.decodeToString()
                keyRotation.commitLocal(plan.spaceId, plan.fromEpoch, plan.toEpoch, plan.rotationId, plan.requestBody, newGroup, plan.hubUrl, token, hubPin)
                keyRotation.markLocalCommitted()
                hubEpochStale = false
                refreshAfterStateChange()
            } else {
                keyRotation.markLocalCommitted()
            }

            // 3. 推送在线 LAN 对端，离线设备留在 activePlanFile 等待后续上线或 lanLoop 自动下发
            deliverRotationPlan(plan, onlineRouteSnapshot)
            KeyRotationResult(plan.toEpoch, secrets.get(plan.spaceId, plan.toEpoch, SecretPurpose.HUB_TOKEN)?.decodeToString())
        }
    }

    private suspend fun resumePendingRotation() {
        val plan = keyRotation.activePlan() ?: return
        rotationMutex.withLock {
            val state = syncRepository.activeState()
            if (state.spaceId != plan.spaceId) return
            // 若上次在 Hub cutover 完成后、commitLocal 前崩溃，按原 rotation_id 幂等续完本地提交
            if (state.keyEpoch == plan.fromEpoch && plan.phase == "distributing") {
                val newGroup = secrets.get(plan.spaceId, plan.toEpoch, SecretPurpose.GROUP_KEY) ?: return
                val token = secrets.get(plan.spaceId, plan.toEpoch, SecretPurpose.HUB_TOKEN)?.decodeToString()
                val hubPin = configuredHubSpkiPin().takeIf(String::isNotBlank)
                keyRotation.commitLocal(plan.spaceId, plan.fromEpoch, plan.toEpoch, plan.rotationId, plan.requestBody, newGroup, plan.hubUrl, token, hubPin)
                keyRotation.markLocalCommitted()
                hubEpochStale = false
                refreshAfterStateChange()
            } else if (state.keyEpoch != plan.toEpoch) {
                return
            }
            deliverRotationPlan(plan)
        }
    }

    private suspend fun deliverRotationPlan(plan: RotationPlan, routeHints: Map<String, Pair<String, Int>> = emptyMap()) {
        val oldKeys = secrets.derivedKeys(plan.spaceId, plan.fromEpoch) ?: return
        plan.peerStates.filterValues { it != "delivered" }.keys.forEach { peerId ->
            val peer = database.syncDao().activePeer(peerId)
            if (peer == null) { keyRotation.markPeerDelivered(peerId); return@forEach }
            val endpoint = peerDirectory.endpointFor(peerId) ?: routeHints[peerId] ?: return@forEach
            val (host, port) = endpoint
            runCatching {
                pinnedLan.request(
                    pinnedLan.client(host, peer.tlsSpkiSha256), "POST", "https://$host:$port/lan/v3/key-rotate",
                    deviceId, plan.spaceId, plan.fromEpoch, oldKeys, plan.requestBody, lanServer.boundPort,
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

    private suspend fun persistCapture(captured: CapturedClipboardItem) = captureMutex.withLock {
        val item = captured.entity
        val allowSensitive = !policyStore.load().preventSensitiveSync
        val saved = syncRepository.saveLocalCapture(
            item = item,
            sourceApp = captured.sourceApp,
            contentFile = captured.contentFile,
            isZip = captured.isZip,
            sourceIconFile = captured.sourceIconFile,
            allowAutoUpload = !item.isSensitive || allowSensitive,
        )
        captured.quotaLeaseId?.let(quotaLeases::release)
        if (saved.kind == "image") {
            val uri = captured.contentFile?.let(Uri::fromFile) ?: captured.sourceUri
            if (uri != null) runCatching { thumbnailStore.ensureImageThumbnail(saved, uri) }
        }
        scheduleCleanup(addedBytes = saved.sizeBytes)
        wakeAll()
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
                .put("server_time", ProtocolTime.now())
            return LanHttpResponse(200, health.toString().toByteArray(Charsets.UTF_8))
        }
        val authed = requireNotNull(peer)
        if (request.path == "/lan/v3/key-rotate") {
            val response = keyRotation.receive(request, authed)
            // 仅在首次真正切代（status=="committed"）时重启同步通道，幂等重放（already_committed）不中断在途传输
            val isFreshCommit = response.status in 200..299 &&
                runCatching { JSONObject(response.body.decodeToString()).optString("status") == "committed" }.getOrDefault(false)
            return if (isFreshCommit) {
                response.copy(afterFlush = {
                    hubEpochStale = false
                    refreshAfterStateChange()
                })
            } else {
                response
            }
        }
        if (request.path == "/lan/v3/sync" && request.method == "POST") {
            return lanRunner.handleLanSyncInbound(request, authed)
        }
        if (request.path == "/lan/v3/acks" && request.method == "POST") {
            return lanRunner.handleLanAcksInbound(request, authed)
        }
        if (request.path.startsWith("/lan/v3/blobs/") && (request.method == "GET" || request.method == "HEAD")) {
            return lanRunner.handleLanBlobRequest(request, authed)
        }
        return ProtocolValidator.error(404, "route_not_found")
    }

    private suspend fun processBlobQueues() = blobPullMutex.withLock {
        if (!hubEpochStale) {
            hubRunner.processHubBlobUploads()
        }
        val needPullItems = database.syncDao().itemsNeedingBlobPull(limit = 32)
        for (si in needPullItems) {
            runCatching { downloadItemBlobs(si.syncKey, forceDownload = false) }
        }
        // 装饰性可选来源图标独立后台尽力补图：每 blobId 最多尝试 2 次，绝不触发自动写回或修改主条目状态
        processOptionalIconDownloads()
    }

    private suspend fun processOptionalIconDownloads() {
        val state = syncRepository.activeState()
        val keys = syncRepository.currentKeys() ?: return
        val icons = database.syncDao().pendingOptionalIconDownloads(limit = 8)
        for (blob in icons) {
            val tries = optionalIconAttempts[blob.blobId] ?: 0
            if (tries >= 2) continue
            optionalIconAttempts[blob.blobId] = tries + 1
            var ok = false
            if (lanEnabled) {
                val completeTargets = database.syncDao().completeTargetIds(blob.syncKey).toSet()
                for (peer in database.syncDao().activePeers()) {
                    if ("peer:${peer.deviceId}" !in completeTargets) continue
                    val endpoint = peerDirectory.endpointFor(peer.deviceId) ?: continue
                    val (host, port) = endpoint
                    val client = pinnedLan.client(host, peer.tlsSpkiSha256)
                    val res = runCatching {
                        blobEngine.downloadBlob(blob, keys, "lan") { idx, onDelta ->
                            pinnedLan.request(
                                client, "GET", "https://$host:$port/lan/v3/blobs/${blob.blobId}/chunks/$idx",
                                deviceId, state.spaceId, state.keyEpoch, keys, lanPort = lanServer.boundPort,
                            ).use { resp ->
                                if (resp.code == 404) throw ProtocolFailure("blob_not_found")
                                if (!resp.isSuccessful) throw ProtocolFailure("lan_blob_get_${resp.code}")
                                val declaredLen = resp.header("X-Chunk-Length")?.toIntOrNull()
                                val stream = resp.body?.byteStream() ?: throw ProtocolFailure("empty_chunk")
                                val bytes = BlobTransferEngine.readStreamWithProgress(stream, declaredLen ?: -1, onDelta)
                                DownloadedBlobChunk(bytes, declaredLen ?: bytes.size, resp.header("X-Chunk-Sha256").orEmpty().lowercase())
                            }
                        }
                    }
                    if (res.isSuccess) { ok = true; break }
                }
            }
            if (!ok && !hubEpochStale && hubConfiguration(state) != null && blob.cloudAvailable) {
                val res = runCatching {
                    blobEngine.downloadBlob(blob, keys, "hub") { idx, onDelta ->
                        hub.getBlobChunk(blob.blobId, idx, onBytesRead = onDelta)
                    }
                }
                if (res.isSuccess) {
                    ok = true
                } else if ((res.exceptionOrNull() as? ProtocolFailure)?.code == "blob_not_found") {
                    database.syncDao().setBlobCloudAvailable(blob.blobId, false, ProtocolTime.now())
                }
            }
            if (ok) optionalIconAttempts.remove(blob.blobId)
        }
    }

    private suspend fun hasOtherAvailableCompleteSource(syncKey: String, blobId: String, excludeTargetId: String): Boolean {
        val targets = database.syncDao().completeTargetIds(syncKey)
        for (tid in targets) {
            if (tid == excludeTargetId) continue
            if (tid == "hub") {
                if (!hubEpochStale && database.syncDao().blobMeta(blobId)?.cloudAvailable == true) return true
            } else if (tid.startsWith("peer:")) {
                val pid = tid.removePrefix("peer:")
                if (peerDirectory.endpointFor(pid) != null) return true
            }
        }
        return false
    }

    /** 统一 LAN 分块拉取（含 SPKI 固定指纹、HMAC 鉴权与 64 KiB 字节级流式进度）。 */
    private fun fetchLanBlobChunk(
        host: String,
        port: Int,
        spki: String,
        state: SyncStateEntity,
        keys: DerivedKeys,
        syncKey: String,
        blobId: String,
        idx: Int,
        onDelta: (Int) -> Unit,
    ): DownloadedBlobChunk {
        val client = pinnedLan.client(host, spki)
        return pinnedLan.request(
            client, "GET", "https://$host:$port/lan/v3/blobs/$blobId/chunks/$idx",
            deviceId, state.spaceId, state.keyEpoch, keys, lanPort = lanServer.boundPort,
            onCallCreated = { call -> blobEngine.trackCall(syncKey, call) },
        ).use { resp ->
            if (resp.code == 404) throw ProtocolFailure("blob_not_found")
            if (!resp.isSuccessful) throw ProtocolFailure("lan_blob_get_${resp.code}")
            val declaredLen = resp.header("X-Chunk-Length")?.toIntOrNull()
            val stream = resp.body?.byteStream() ?: throw ProtocolFailure("empty_chunk")
            val bytes = BlobTransferEngine.readStreamWithProgress(stream, declaredLen ?: -1, onDelta)
            DownloadedBlobChunk(
                bytes = bytes,
                declaredLength = declaredLen ?: bytes.size,
                declaredSha256 = resp.header("X-Chunk-Sha256").orEmpty().lowercase(),
            )
        }
    }

    /** 统一 404 原子源降级自愈：供常规下载与 SAF 导出共用，避免不同下载入口行为漂移。 */
    private suspend fun handleBlobSource404(syncKey: String, blobId: String, sourceTargetId: String) {
        val ts = ProtocolTime.now()
        database.inImmediateTransaction {
            val dao = database.syncDao()
            if (sourceTargetId == "hub") {
                dao.setBlobCloudAvailable(blobId, false, ts)
                dao.downgradeCloudEvictedBlob(blobId, ts)
            }
            dao.target(syncKey, sourceTargetId)?.let { t ->
                dao.upsertTarget(t.copy(confirmedContent = "metadata", updatedAt = ts))
            }
            if (!hasOtherAvailableCompleteSource(syncKey, blobId, sourceTargetId)) {
                dao.syncItem(syncKey)?.let { si ->
                    dao.upsertSyncItem(si.copy(needsBlobPull = false, updatedAt = ts))
                }
                database.clipboardDao().updateRemoteFileState(syncKey, "failed")
            }
        }
    }

    /** 统一最佳来源下载调度：优先在线 LAN 对端 → 遇 404 原子降级 → 非取消失败回退 Hub（取消绝不回退）。 */
    private suspend fun <T> downloadBlobFromBestSource(
        syncKey: String,
        blob: SyncItemBlobDetail,
        state: SyncStateEntity,
        keys: DerivedKeys,
        forceDownload: Boolean,
        requireCompleteLanTarget: Boolean,
        execute: suspend (sourceKind: String, fetchChunk: suspend (Int, (Int) -> Unit) -> DownloadedBlobChunk) -> T,
    ): Pair<T, String?>? {
        if (lanEnabled) {
            val completeTargets = database.syncDao().completeTargetIds(syncKey).toSet()
            for (peer in database.syncDao().activePeers()) {
                val tid = "peer:${peer.deviceId}"
                if (requireCompleteLanTarget && tid !in completeTargets) continue
                if (!requireCompleteLanTarget && completeTargets.isNotEmpty() && tid !in completeTargets) continue
                val endpoint = peerDirectory.endpointFor(peer.deviceId) ?: continue
                val (host, port) = endpoint
                val res = runCatching {
                    execute("lan") { idx, onDelta ->
                        fetchLanBlobChunk(host, port, peer.tlsSpkiSha256, state, keys, syncKey, blob.blobId, idx, onDelta)
                    }
                }
                val err = res.exceptionOrNull()
                if (err is kotlinx.coroutines.CancellationException) throw err
                if (res.isSuccess) return res.getOrThrow() to peer.deviceId
                if ((err as? ProtocolFailure)?.code == "blob_not_found") {
                    handleBlobSource404(syncKey, blob.blobId, tid)
                }
            }
        }
        if (!hubEpochStale && hubConfiguration(state) != null && (blob.cloudAvailable || forceDownload)) {
            val res = runCatching {
                execute("hub") { idx, onDelta ->
                    hub.getBlobChunk(blob.blobId, idx, onCallCreated = { call -> blobEngine.trackCall(syncKey, call) }, onBytesRead = onDelta)
                }
            }
            val err = res.exceptionOrNull()
            if (err is kotlinx.coroutines.CancellationException) throw err
            if (res.isSuccess) return res.getOrThrow() to null
            if ((err as? ProtocolFailure)?.code == "blob_not_found") {
                handleBlobSource404(syncKey, blob.blobId, "hub")
            }
            if (forceDownload && err != null) throw err
        }
        return null
    }

    private suspend fun downloadItemBlobs(syncKey: String, forceDownload: Boolean) {
        val state = syncRepository.activeState()
        val keys = syncRepository.currentKeys() ?: return
        // 严格只下载主内容 Blob（optional == false），与 source_icon 彻底解耦
        val blobs = database.syncDao().blobsForItem(syncKey).filter { !it.optional }
        if (blobs.isEmpty()) return
        val autoDownLimit = autoDownloadLimitBytes()
        var downloadedPrimary = false

        for (blob in blobs) {
            if (blob.localAvailable) continue
            val eligibleAuto = (blob.role == "image" && blob.plaintextBytes <= INLINE_BLOB_LIMIT_BYTES) ||
                (autoDownLimit > 0L && blob.plaintextBytes <= autoDownLimit)
            if (!forceDownload && !eligibleAuto) continue

            val downloaded = downloadBlobFromBestSource(
                syncKey = syncKey, blob = blob, state = state, keys = keys,
                forceDownload = forceDownload, requireCompleteLanTarget = !forceDownload,
            ) { sourceKind, fetchChunk ->
                blobEngine.downloadBlob(blob, keys, sourceKind, fetchChunk = fetchChunk)
            }
            if (downloaded != null) {
                downloadedPrimary = true
                // LAN 下载成功后立即直发轻量 POST /lan/v3/acks，毫秒级点亮源端 Wi-Fi 绿标
                downloaded.second?.let { peerId -> recordAndSendLanCompleteAck(syncKey, peerId) }
            } else {
                val curState = database.clipboardDao().getBySyncKey(syncKey)?.remoteFileState
                if (curState != "failed") {
                    database.clipboardDao().updateRemoteFileState(syncKey, if (forceDownload) "failed" else "available")
                }
            }
        }
        if (downloadedPrimary) {
            finalizeDownloadedItemIfReady(syncKey, !forceDownload)
        }
    }

    private suspend fun finalizeDownloadedItemIfReady(syncKey: String, autoWriteIfEnabled: Boolean) {
        val reqBlobs = database.syncDao().blobsForItem(syncKey).filter { !it.optional }
        if (reqBlobs.isNotEmpty() && reqBlobs.any { !it.localAvailable }) return
        val item = database.clipboardDao().getBySyncKey(syncKey) ?: return
        val primary = reqBlobs.firstOrNull()
        val now = ProtocolTime.now()
        database.inImmediateTransaction {
            val dao = database.syncDao()
            dao.syncItem(syncKey)?.let { si ->
                dao.upsertSyncItem(si.copy(needsBlobPull = false, localState = "managed", updatedAt = now))
            }
            if (item.kind == "image" && primary?.localPath != null) {
                val rel = File(primary.localPath).relativeTo(context.filesDir).path
                database.clipboardDao().updateLocalContentReady(syncKey, rel, item.fileTypes)
            } else {
                database.clipboardDao().updateRemoteFileState(syncKey, null)
            }
        }
        val refreshed = database.clipboardDao().getBySyncKey(syncKey) ?: return
        val canAutoWrite = autoWriteIfEnabled && isFreshRemoteItem(refreshed) && policyStore.load().autoWriteClipboard
        if (refreshed.kind == "image") {
            val imgFile = File(context.filesDir, refreshed.content)
            if (imgFile.isFile) {
                runCatching { thumbnailStore.ensureImageThumbnail(refreshed, Uri.fromFile(imgFile)) }
                if (canAutoWrite) clipboard.writeImage(refreshed)
            }
        } else if (refreshed.kind == "files" && canAutoWrite) {
            localContentInfo(syncKey)?.file?.takeIf(File::exists)?.let { clipboard.writeFiles(refreshed, it) }
        }
        scheduleCleanup(forceMeasure = true)
    }

    private fun isFreshRemoteItem(item: ClipboardItemEntity): Boolean =
        !item.contentDeviceId.equals(deviceId, ignoreCase = true) &&
            runCatching {
                kotlin.math.abs(System.currentTimeMillis() - java.time.Instant.parse(item.updatedAt).toEpochMilli()) <= 60_000L
            }.getOrDefault(false)

    private suspend fun onRemoteItemMerged(outcome: RemoteMergeOutcome) {
        if (outcome.entityKind == "space" && outcome.changed) {
            runCatching { stateSnapshot.set(syncRepository.activeState()) }
            return
        }
        if (!outcome.contentChanged || !outcome.isPresent) return
        val item = outcome.item ?: return
        val canAutoWrite = isFreshRemoteItem(item) && policyStore.load().autoWriteClipboard
        if (item.kind == "text") {
            if (canAutoWrite && item.content.isNotEmpty()) {
                clipboard.writeText(item)
            }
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
        val cleanHost = LanSyncRunner.sanitizeIpv4Host(host) ?: return
        val prevEndpoint = peerDirectory.endpointFor(peerId)
        val nowMs = System.currentTimeMillis()
        // 热路径：已在线且路由未变、端口一致且距上次落盘不足 60s 时零 SQLite 读写直接续期
        if (prevEndpoint != null && prevEndpoint.first == cleanHost && (advertisedPort == null || advertisedPort == prevEndpoint.second)
            && (nowMs - (lastPeerRoutePersistMs[peerId] ?: 0L) < 60_000L)
        ) {
            peerDirectory.markOnline(peerId, cleanHost, prevEndpoint.second, fromMdns = fromMdns)
            return
        }
        val stored = database.syncDao().activePeer(peerId) ?: return
        val effectivePort = advertisedPort ?: stored.lanPort ?: return
        val routeChanged = prevEndpoint == null || prevEndpoint.first != cleanHost || prevEndpoint.second != effectivePort
        peerDirectory.markOnline(peerId, cleanHost, effectivePort, fromMdns = fromMdns)
        lastPeerRoutePersistMs[peerId] = nowMs
        database.syncDao().refreshPeerRoute(peerId, cleanHost, effectivePort, ProtocolTime.now())
        // 仅在首次上线或实测 IP/端口变更时唤醒出站 LAN，避免每次入站请求触发双向同步风暴
        if (routeChanged) {
            runCatching { resumePendingRotation() }
            wakeLan()
            wakeBlobs()
        }
    }

    private suspend fun connectHubIfConfigured() {
        val state = syncRepository.activeState()
        if (hubEpochStale) { hub.stop(); return }
        val config = hubConfiguration(state) ?: run {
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
                        "device_revoked" -> runCatching { leaveAfterRemoval(expectedSpaceId) }
                        "key_epoch_mismatch" -> enterHubEpochStaleState()
                    }
                }
        }
    }

    private fun hubConfiguration(state: SyncStateEntity): HubConfig? {
        if (state.spaceId.isBlank() || state.keyEpoch < 1L) return null
        val url = preferences.getString("hub_url", null)?.takeIf(String::isNotBlank) ?: return null
        val token = secrets.get(state.spaceId, state.keyEpoch, SecretPurpose.HUB_TOKEN)?.decodeToString()?.takeIf(String::isNotBlank) ?: return null
        val pin = preferences.getString("hub_tls_spki_pin", null)?.trim()?.takeIf(String::isNotEmpty)
        return HubConfig(url, token, deviceId, state.spaceId, state.keyEpoch, pin)
    }

    /** 对当前离线的已配对设备做确定性单播直连探测（默认 IPv4 网关 + 同子网历史 IP，2s 超时 + mTLS SPKI Pin + device_id 双重核验）。 */
    private suspend fun probeOfflinePairedPeers(targetPeerId: String? = null) {
        if (!syncEnabled || !lanEnabled) return
        if (targetPeerId == null && !probeOfflineRunning.compareAndSet(false, true)) return
        try {
            val offlinePeers = database.syncDao().activePeers().filter { peer ->
                !peerDirectory.isOnline(peer.deviceId) &&
                    (targetPeerId == null || peer.deviceId.equals(targetPeerId, ignoreCase = true))
            }
            if (offlinePeers.isEmpty()) return

            val subnets = LanInterfaceClassifier.activePhysicalIpv4Subnets()
            val gateways = LanInterfaceClassifier.defaultLanIpv4Gateways(context)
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
                    val (matched, respName) = pinnedLan.probeHealthIdentity(
                        host = host,
                        port = port,
                        spkiBase64Url = peer.tlsSpkiSha256,
                        expectedDeviceId = peer.deviceId,
                        timeoutMs = 2_000L,
                    )
                    if (matched) {
                        if (!respName.isNullOrBlank()) {
                            runCatching { database.syncDao().updatePeerDeviceName(peer.deviceId, respName) }
                        }
                        refreshPeerRoute(peer.deviceId, host, port, fromMdns = false)
                        break
                    }
                }
            }
        } finally {
            if (targetPeerId == null) probeOfflineRunning.set(false)
        }
    }

    private fun localIpv4(): String? = LanInterfaceClassifier.preferredLanIpv4()

    private suspend fun refreshActiveSnapshot() { stateSnapshot.set(syncRepository.activeState()) }

    private suspend fun refreshAfterStateChange() {
        stopSyncLoops()
        hubRunner.resetObservedRemovedCursor()
        peerDirectory.clearAllOnline()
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

    private suspend fun bootstrapPayload(): ByteArray {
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
        return json.toString().toByteArray(Charsets.UTF_8)
    }
}
