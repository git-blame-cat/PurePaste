package com.purepaste.app.ui

import android.content.Intent
import android.net.Uri
import android.widget.Toast
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyRow
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.pager.HorizontalPager
import androidx.compose.foundation.pager.rememberPagerState
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.purepaste.app.MainActivity
import com.purepaste.app.platform.AndroidModeManager
import com.purepaste.app.platform.PurePastePreferences
import com.purepaste.app.platform.ResolvedFileEntry
import com.purepaste.app.platform.SafFileHelper
import com.purepaste.app.storage.ClipboardGroupEntity
import com.purepaste.app.storage.ClipboardItemEntity
import com.purepaste.app.storage.ClipboardListItem
import com.purepaste.app.storage.ClipboardQuery
import com.purepaste.app.storage.DeletePolicy
import com.purepaste.app.sync.ClipboardPasteMode
import com.purepaste.app.sync.DecryptedCloudRecord
import com.purepaste.app.sync.DiscoveredPeer
import com.purepaste.app.sync.HubDeviceItem
import com.purepaste.app.sync.HubSpaceStatus
import com.purepaste.app.sync.LiveTransferState
import com.purepaste.app.sync.PendingPairing
import com.purepaste.app.sync.PurePasteRuntime
import com.purepaste.app.update.AndroidRelease
import com.purepaste.app.update.AndroidUpdateClient
import com.purepaste.app.update.UpdateCheckResult
import kotlinx.coroutines.launch
import java.io.File

private enum class AppPage { HOME, PERMISSIONS, SETTINGS }

private data class BuiltinTab(val category: String?, val label: String, val icon: ImageVector)

private val BUILTIN_TABS = listOf(
    BuiltinTab(null, "全部", LucideIcons.History),
    BuiltinTab("favorite", "收藏", LucideIcons.StarFilled),
    BuiltinTab("text", "文本", LucideIcons.FileText),
    BuiltinTab("image", "图片", LucideIcons.Image),
    BuiltinTab("files", "文件", LucideIcons.Folder),
)

/**
 * PurePaste Android 根视图：
 * - 主界面 1:1 对齐 EcoPaste HeaderMobileView + HorizontalPager + 16:9 移动卡片 + AndroidFileDetailsDrawer；
 * - 合并局域网/云端同步抽屉 + Safari 风格传输中心 + 统一 MobileSheetHeader；
 * - 独立运行模式权限认证页 + 双层 Material 3 设置页（支持从更新/同步入口直达指定子页）。
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun PurePasteApp(
    runtime: PurePasteRuntime,
    preferences: PurePastePreferences,
    pendingRoute: String? = null,
    onConsumePendingRoute: () -> Unit = {},
    onOpenFiles: () -> Unit,
    onOpenFolder: () -> Unit,
    onSaveFile: (File, String) -> Unit,
    onExportZip: (File) -> Unit,
    onDownloadRemoteToSaf: (syncKey: String, suggestedName: String, isZip: Boolean) -> Unit = { _, _, _ -> },
    onShowOverlayNow: () -> Unit,
    onKeepAliveChanged: (Boolean) -> Unit,
) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    val dark = isSystemInDarkTheme()
    val colors = PurePasteColors.current(dark)
    val prefGen by preferences.generation.collectAsState()
    val permStatus by AndroidModeManager.snapshot.collectAsState()
    val incomingApprovals by runtime.incomingPairApprovals.collectAsState()
    val peers by runtime.database.syncDao().observeActivePeers().collectAsState(initial = emptyList())

    // 标准页面返回栈：HOME -> SETTINGS -> PERMISSIONS 返回时精确退回 SETTINGS
    val backStack = remember { mutableStateListOf(AppPage.HOME) }
    val currentPage = backStack.lastOrNull() ?: AppPage.HOME
    var settingsInitialDetail by remember { mutableStateOf<SettingsDetail?>(null) }
    var syncSheetTab by remember { mutableStateOf<String?>(null) } // "lan" or "hub"
    var showScannerSheet by remember { mutableStateOf(false) }
    var outgoingPairing by remember { mutableStateOf<Pair<String, PendingPairing>?>(null) }
    var pairingBusy by remember { mutableStateOf(false) }
    var spaceConflictConfirm by remember { mutableStateOf<Pair<String, () -> Unit>?>(null) }

    fun pushPage(page: AppPage) {
        if (backStack.lastOrNull() != page) backStack.add(page)
    }

    fun popPage() {
        if (backStack.size > 1) {
            val popped = backStack.removeAt(backStack.lastIndex)
            if (popped == AppPage.SETTINGS) settingsInitialDetail = null
        }
    }

    fun openSettings(detail: SettingsDetail? = null) {
        settingsInitialDetail = detail
        pushPage(AppPage.SETTINGS)
    }

    LaunchedEffect(pendingRoute) {
        when (pendingRoute) {
            MainActivity.ROUTE_SYNC -> {
                onConsumePendingRoute()
                openSettings(SettingsDetail.SYNC)
            }
            MainActivity.ROUTE_CLOUD -> {
                onConsumePendingRoute()
                backStack.clear()
                backStack.add(AppPage.HOME)
                syncSheetTab = "hub"
            }
        }
    }

    fun executePairWithDiscovered(peer: DiscoveredPeer) {
        if (pairingBusy) return
        pairingBusy = true
        scope.launch {
            runCatching {
                runtime.beginPairingWithDiscoveredPeer(peer, replaceExistingSpace = true)
            }.onSuccess { pending ->
                outgoingPairing = peer.name.ifBlank { peer.host } to pending
            }.onFailure { err ->
                Toast.makeText(context, "发起配对失败：${err.message}", Toast.LENGTH_LONG).show()
            }
            pairingBusy = false
        }
    }

    fun executePairWithPayload(raw: String) {
        if (pairingBusy) return
        pairingBusy = true
        scope.launch {
            runCatching {
                val target = runtime.parsePairingQr(raw)
                val pending = runtime.beginPairing(target, replaceExistingSpace = true)
                target.host to pending
            }.onSuccess { pair ->
                outgoingPairing = pair
            }.onFailure { err ->
                Toast.makeText(context, "解析或发起配对失败：${err.message}", Toast.LENGTH_LONG).show()
            }
            pairingBusy = false
        }
    }

    fun launchPairWithDiscovered(peer: DiscoveredPeer) {
        if (pairingBusy) return
        if (peers.isNotEmpty()) {
            spaceConflictConfirm = (peer.name.ifBlank { peer.host }) to { executePairWithDiscovered(peer) }
        } else {
            executePairWithDiscovered(peer)
        }
    }

    fun launchPairWithPayload(raw: String) {
        if (pairingBusy) return
        if (peers.isNotEmpty()) {
            spaceConflictConfirm = "目标设备" to { executePairWithPayload(raw) }
        } else {
            executePairWithPayload(raw)
        }
    }

    // 已有已配对设备时加入新空间前的空间冲突确认弹窗
    spaceConflictConfirm?.let { (targetLabel, proceed) ->
        AlertDialog(
            onDismissRequest = { spaceConflictConfirm = null },
            title = { Text("确认加入新同步空间？", fontWeight = FontWeight.Bold, fontSize = 16.sp) },
            text = {
                Text(
                    text = "当前设备已与 ${peers.size} 台设备配对。与「$targetLabel」配对将退出当前同步空间并清除旧配对列表，但本机已保存的剪贴板历史会完整保留。",
                    fontSize = 13.sp,
                )
            },
            confirmButton = {
                Button(
                    onClick = {
                        spaceConflictConfirm = null
                        proceed()
                    },
                    shape = CircleShape,
                    colors = ButtonDefaults.buttonColors(containerColor = colors.primary),
                ) { Text("继续配对") }
            },
            dismissButton = {
                TextButton(onClick = { spaceConflictConfirm = null }) { Text("取消") }
            },
        )
    }

    // 全局入站配对审批弹窗
    incomingApprovals.firstOrNull()?.let { req ->
        val formattedSas = formatSasCode(req.sas)
        AlertDialog(
            onDismissRequest = {},
            icon = {
                Box(
                    modifier = Modifier.size(44.dp).clip(CircleShape).background(colors.primary.copy(alpha = 0.12f)),
                    contentAlignment = Alignment.Center,
                ) {
                    Icon(LucideIcons.MonitorSmartphone, null, tint = colors.primary, modifier = Modifier.size(24.dp))
                }
            },
            title = { Text("收到局域网配对请求", fontWeight = FontWeight.Bold, fontSize = 17.sp) },
            text = {
                Column(horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(10.dp), modifier = Modifier.fillMaxWidth()) {
                    Text(
                        text = "${req.deviceName} (${platformDisplayName(req.platform)}) 请求加入你的同步空间，请核对两端 6 位比对码一致：",
                        fontSize = 13.sp,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                        textAlign = TextAlign.Center,
                    )
                    Surface(
                        shape = RoundedCornerShape(14.dp),
                        color = colors.primary.copy(alpha = 0.10f),
                        modifier = Modifier.fillMaxWidth(),
                    ) {
                        Text(
                            text = formattedSas,
                            fontFamily = FontFamily.Monospace,
                            fontSize = 28.sp,
                            fontWeight = FontWeight.Bold,
                            letterSpacing = 3.sp,
                            color = colors.primary,
                            textAlign = TextAlign.Center,
                            modifier = Modifier.padding(vertical = 14.dp),
                        )
                    }
                }
            },
            confirmButton = {
                Button(
                    onClick = {
                        runtime.approvePairing(req.requestId, true)
                        Toast.makeText(context, "已同意 ${req.deviceName} 加入同步空间", Toast.LENGTH_SHORT).show()
                    },
                    enabled = req.sas != null,
                    shape = CircleShape,
                    colors = ButtonDefaults.buttonColors(containerColor = colors.primary),
                ) { Text("确认同意") }
            },
            dismissButton = {
                TextButton(onClick = { runtime.approvePairing(req.requestId, false) }) {
                    Text("拒绝", color = colors.danger)
                }
            },
        )
    }

    // 全局出站配对 SAS 确认弹窗
    outgoingPairing?.let { (targetName, pending) ->
        var confirming by remember(pending.requestId) { mutableStateOf(false) }
        val formattedSas = formatSasCode(pending.sas)
        AlertDialog(
            onDismissRequest = { if (!confirming) outgoingPairing = null },
            icon = {
                Box(
                    modifier = Modifier.size(44.dp).clip(CircleShape).background(colors.success.copy(alpha = 0.12f)),
                    contentAlignment = Alignment.Center,
                ) {
                    Icon(LucideIcons.ShieldCheck, null, tint = colors.success, modifier = Modifier.size(24.dp))
                }
            },
            title = { Text("核对 6 位比对码", fontWeight = FontWeight.Bold, fontSize = 17.sp) },
            text = {
                Column(horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(10.dp), modifier = Modifier.fillMaxWidth()) {
                    Text(
                        text = "请确认「$targetName」屏幕上显示相同的 6 位比对码，并在两台设备上点击确认：",
                        fontSize = 13.sp,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                        textAlign = TextAlign.Center,
                    )
                    Surface(
                        shape = RoundedCornerShape(14.dp),
                        color = colors.primary.copy(alpha = 0.10f),
                        modifier = Modifier.fillMaxWidth(),
                    ) {
                        Text(
                            text = formattedSas,
                            fontFamily = FontFamily.Monospace,
                            fontSize = 28.sp,
                            fontWeight = FontWeight.Bold,
                            letterSpacing = 3.sp,
                            color = colors.primary,
                            textAlign = TextAlign.Center,
                            modifier = Modifier.padding(vertical = 14.dp),
                        )
                    }
                    if (confirming) {
                        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                            CircularProgressIndicator(modifier = Modifier.size(16.dp), strokeWidth = 2.dp)
                            Text("正在等待对端同意并建立加密通道…", fontSize = 12.sp, color = MaterialTheme.colorScheme.onSurfaceVariant)
                        }
                    }
                }
            },
            confirmButton = {
                Button(
                    onClick = {
                        confirming = true
                        scope.launch {
                            runCatching { runtime.confirmPairing(pending.requestId, true) }
                                .onSuccess { committed ->
                                    outgoingPairing = null
                                    Toast.makeText(
                                        context,
                                        if (committed) "配对成功！局域网加密同步已就绪" else "配对未完成，请重试",
                                        Toast.LENGTH_LONG,
                                    ).show()
                                }
                                .onFailure { err ->
                                    confirming = false
                                    Toast.makeText(context, "确认配对失败：${err.message}", Toast.LENGTH_LONG).show()
                                }
                        }
                    },
                    enabled = !confirming,
                    shape = CircleShape,
                    colors = ButtonDefaults.buttonColors(containerColor = colors.primary),
                ) { Text("比对一致，确认配对") }
            },
            dismissButton = {
                TextButton(
                    onClick = {
                        scope.launch { runCatching { runtime.confirmPairing(pending.requestId, false) } }
                        outgoingPairing = null
                    },
                    enabled = !confirming,
                ) { Text("取消") }
            },
        )
    }

    if (currentPage == AppPage.PERMISSIONS) {
        BackHandler { popPage() }
        AndroidPermissionsScreen(onClose = ::popPage)
        return
    }

    if (currentPage == AppPage.SETTINGS) {
        MobileSettingsScreen(
            runtime = runtime,
            preferences = preferences,
            initialDetail = settingsInitialDetail,
            onOpenPermissions = { pushPage(AppPage.PERMISSIONS) },
            onOpenScanner = { showScannerSheet = true },
            onPairDiscoveredPeer = ::launchPairWithDiscovered,
            onPairWithPayload = ::launchPairWithPayload,
            pairingBusy = pairingBusy,
            onShowOverlayNow = onShowOverlayNow,
            onKeepAliveChanged = onKeepAliveChanged,
            onBack = ::popPage,
        )
        if (showScannerSheet) {
            ModalBottomSheet(onDismissRequest = { showScannerSheet = false }) {
                PairingScanner(
                    onScanned = { raw ->
                        showScannerSheet = false
                        launchPairWithPayload(raw)
                    },
                    onClose = { showScannerSheet = false },
                )
            }
        }
        return
    }

    // --- 主页状态 ---
    var keyword by remember { mutableStateOf("") }
    var activeGroupId by remember { mutableStateOf<String?>(null) }
    var activeAppId by remember { mutableStateOf<String?>(null) }
    var sortMode by remember(prefGen) { mutableStateOf(preferences.string(PurePastePreferences.DEFAULT_SORT, "recent")) }
    val redactSecrets = remember(prefGen) { preferences.boolean(PurePastePreferences.REDACT_SECRETS, true) }
    val fileLimit = remember(prefGen) { preferences.int(PurePastePreferences.FILE_CARD_LIMIT, 3).coerceIn(1, 5) }

    val pagerState = rememberPagerState(initialPage = 0, pageCount = { BUILTIN_TABS.size })
    val categoryRowState = rememberLazyListState()
    val groups by runtime.clipboardRepository.observeGroups().collectAsState(initial = emptyList())
    val visibleGroups = remember(groups) { groups.filter { !it.isHidden } }
    val apps by runtime.clipboardRepository.observeApps().collectAsState(initial = emptyList())
    val onlinePeerIds by runtime.onlinePeerIds.collectAsState()
    val discoveredPeers by runtime.discoveredPeers.collectAsState()
    val transfers by runtime.transfers.collectAsState()
    val syncState by runtime.database.syncDao().observeState().collectAsState(initial = null)
    val hubConnected by runtime.hubConnected.collectAsState()
    val syncOn = remember(prefGen) { preferences.boolean("sync_enabled", true) }
    val lanEnabledPref = remember(prefGen) { syncOn && preferences.boolean(PurePastePreferences.LAN_ENABLED, true) }
    val hubConfigured = remember(prefGen) { syncOn && runtime.configuredHubUrl().isNotBlank() }
    val deleteConfirmEnabled = remember(prefGen) { preferences.boolean(PurePastePreferences.DELETE_CONFIRM, true) }
    val deleteFavConfirm = remember(prefGen) { preferences.boolean(PurePastePreferences.DELETE_FAVORITE_CONFIRM, true) }
    val deletePinConfirm = remember(prefGen) { preferences.boolean(PurePastePreferences.DELETE_PINNED_CONFIRM, true) }
    val deletePolicy = remember(prefGen) { runtime.policy().deletePolicy }

    LaunchedEffect(pagerState.currentPage, activeGroupId, visibleGroups) {
        val targetIndex = if (activeGroupId != null) {
            val gIdx = visibleGroups.indexOfFirst { it.id == activeGroupId }
            if (gIdx >= 0) BUILTIN_TABS.size + gIdx else 0
        } else {
            pagerState.currentPage
        }
        categoryRowState.animateScrollToItem(targetIndex)
    }

    var showMoreMenu by remember { mutableStateOf(false) }
    var showSortSheet by remember { mutableStateOf(false) }
    var showAppFilterSheet by remember { mutableStateOf(false) }
    var showGroupManagerSheet by remember { mutableStateOf(false) }
    var showTransferSheet by remember { mutableStateOf(false) }
    var showClearConfirm by remember { mutableStateOf(false) }
    var deleteConfirmTarget by remember { mutableStateOf<ClipboardListItem?>(null) }
    var availableRelease by remember { mutableStateOf<AndroidRelease?>(null) }

    var actionTarget by remember { mutableStateOf<ClipboardListItem?>(null) }
    var previewTarget by remember { mutableStateOf<ClipboardItemEntity?>(null) }
    var fileDetailsTarget by remember { mutableStateOf<ClipboardItemEntity?>(null) }
    var noteTarget by remember { mutableStateOf<ClipboardListItem?>(null) }
    var noteDraft by remember { mutableStateOf("") }
    var assignGroupTarget by remember { mutableStateOf<ClipboardListItem?>(null) }

    LaunchedEffect(Unit) {
        val updater = AndroidUpdateClient(context)
        if (updater.shouldAutoCheck(preferences)) {
            val url = preferences.resolvedUpdateManifestUrl()
            if (url.startsWith("https://")) {
                val res = runCatching {
                    updater.checkResult(
                        manifestUrl = url,
                        acceptPrerelease = preferences.boolean(PurePastePreferences.UPDATE_BETA, false),
                        skippedVersion = preferences.string(PurePastePreferences.SKIPPED_VERSION, ""),
                        preferences = preferences,
                    )
                }.getOrNull()
                if (res is UpdateCheckResult.Available) availableRelease = res.release
            }
        }
    }

    val pageBg = colors.pageBg
    val surfaceBg = colors.surfaceBg
    val hairline = colors.hairline

    fun isFavoriteTabActive(): Boolean = activeGroupId == null && BUILTIN_TABS[pagerState.currentPage].category == "favorite"

    fun requestDeleteItem(item: ClipboardListItem) {
        val isFav = isFavoriteTabActive()
        if (!deletePolicy.canDelete(item, isFav)) {
            Toast.makeText(context, "该条目受删除保护（收藏/置顶保护），可在设置中调整", Toast.LENGTH_SHORT).show()
            return
        }
        val needsConfirm = deleteConfirmEnabled || (item.isFavorite && deleteFavConfirm) || (item.isPinned && deletePinConfirm)
        if (needsConfirm) {
            deleteConfirmTarget = item
        } else {
            scope.launch {
                val deleted = runtime.deleteItem(item, isFav)
                if (!deleted) Toast.makeText(context, "受删除保护限制，无法删除此条目", Toast.LENGTH_SHORT).show()
            }
        }
    }

    suspend fun triggerRemoteFileDownload(item: ClipboardListItem) {
        // 超过自动下载阈值的大文件：直接弹窗让用户选择保存位置（SAF），零占用应用内部空间
        if (item.kind == "files" && runtime.isOverAutoDownloadLimit(item.sizeBytes)) {
            val meta = runtime.remotePrimaryBlobMeta(item.syncKey)
            val names = parseFileSummaryNames(item.summary.orEmpty())
            val isZip = meta?.isZip == true || names.size > 1
            val suggested = meta?.fileName?.takeIf { it.isNotBlank() }
                ?: names.firstOrNull()
                ?: "PurePaste-${item.id.take(8)}"
            onDownloadRemoteToSaf(item.syncKey, suggested, isZip)
            return
        }
        runtime.requestRemoteFile(item.syncKey)
        Toast.makeText(context, "已加入下载队列", Toast.LENGTH_SHORT).show()
    }

    fun handleSaveOrDownload(item: ClipboardListItem) {
        scope.launch {
            if (item.remoteFileState == "available" || item.remoteFileState == "failed") {
                triggerRemoteFileDownload(item)
                return@launch
            }
            val entity = runtime.item(item.id) ?: return@launch
            if (entity.kind == "image") {
                val file = File(context.filesDir, entity.content)
                if (file.isFile) onSaveFile(file, "PurePaste-${entity.id.take(8)}.png")
                else Toast.makeText(context, "图片文件不可用", Toast.LENGTH_SHORT).show()
            } else if (entity.kind == "files") {
                val info = runtime.localContentInfo(entity.syncKey)
                val file = info?.file
                val extUri = info?.externalUri
                val names = parseFileSummaryNames(entity.content)
                val isMulti = info?.isZip == true || file?.isDirectory == true || info?.isExternalTree == true || names.size > 1
                when {
                    extUri != null -> {
                        // 外置已保存条目点击下载按钮时允许重新另存到其他位置
                        triggerRemoteFileDownload(item)
                    }
                    file == null || (!file.isFile && !file.isDirectory) -> {
                        triggerRemoteFileDownload(item)
                    }
                    isMulti -> fileDetailsTarget = entity
                    else -> {
                        val suggested = names.firstOrNull() ?: file.name
                        onSaveFile(file, suggested)
                    }
                }
            }
        }
    }

    fun handleOpenItem(item: ClipboardListItem) {
        scope.launch {
            val entity = runtime.item(item.id) ?: return@launch
            when {
                entity.subKind == "url" -> {
                    val raw = entity.content.trim()
                    val url = if (raw.startsWith("http://", true) || raw.startsWith("https://", true)) raw else "https://$raw"
                    runCatching { context.startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(url))) }
                }
                entity.subKind == "email" -> {
                    runCatching { context.startActivity(Intent(Intent.ACTION_SENDTO, Uri.parse("mailto:${entity.content.trim()}"))) }
                }
                entity.kind == "image" -> {
                    if (item.isRemoteBlobUnready) {
                        runtime.requestRemoteFile(entity.syncKey)
                        Toast.makeText(context, "远端图片尚未下载，已开始拉取", Toast.LENGTH_SHORT).show()
                    } else {
                        val file = File(context.filesDir, entity.content)
                        if (file.isFile) {
                            val (_, msg) = SafFileHelper.openLocalFile(context, file, "PurePaste-${entity.id.take(8)}.png")
                            Toast.makeText(context, msg, Toast.LENGTH_SHORT).show()
                        } else {
                            previewTarget = entity
                        }
                    }
                }
                entity.kind == "files" -> {
                    if (item.isRemoteBlobUnready) {
                        triggerRemoteFileDownload(item)
                        return@launch
                    }
                    val info = runtime.localContentInfo(entity.syncKey)
                    val file = info?.file
                    val extUri = info?.externalUri
                    val names = parseFileSummaryNames(entity.content)
                    val isMulti = info?.isZip == true || file?.isDirectory == true || info?.isExternalTree == true || names.size > 1
                    when {
                        extUri != null && info.isExternalTree -> fileDetailsTarget = entity
                        extUri != null -> {
                            val name = names.firstOrNull() ?: entity.summary.orEmpty().ifBlank { "file" }
                            val (_, msg) = SafFileHelper.openExternalUri(context, extUri, name, isTree = false)
                            Toast.makeText(context, msg, Toast.LENGTH_SHORT).show()
                        }
                        file == null || (!file.isFile && !file.isDirectory) -> {
                            triggerRemoteFileDownload(item)
                        }
                        isMulti -> fileDetailsTarget = entity
                        else -> {
                            val name = names.firstOrNull() ?: file.name
                            val (_, msg) = SafFileHelper.openLocalFile(context, file, name)
                            Toast.makeText(context, msg, Toast.LENGTH_SHORT).show()
                        }
                    }
                }
                else -> previewTarget = entity
            }
        }
    }

    fun handleShareItem(item: ClipboardListItem) {
        scope.launch {
            val entity = runtime.item(item.id) ?: return@launch
            when (entity.kind) {
                "text" -> {
                    val (ok, msg) = SafFileHelper.shareText(context, entity.content)
                    if (!ok) Toast.makeText(context, msg, Toast.LENGTH_SHORT).show()
                }
                "image" -> {
                    if (item.isRemoteBlobUnready) {
                        runtime.requestRemoteFile(entity.syncKey)
                        Toast.makeText(context, "远端图片尚未下载，已开始拉取", Toast.LENGTH_SHORT).show()
                        return@launch
                    }
                    val file = File(context.filesDir, entity.content)
                    val ext = file.extension.ifBlank { "png" }
                    val (ok, msg) = SafFileHelper.shareLocalFile(context, file, "PurePaste-${entity.id.take(8)}.$ext")
                    if (!ok) Toast.makeText(context, msg, Toast.LENGTH_SHORT).show()
                }
                "files" -> {
                    if (item.isRemoteBlobUnready) {
                        triggerRemoteFileDownload(item)
                        return@launch
                    }
                    val info = runtime.localContentInfo(entity.syncKey)
                    val extUri = info?.externalUri
                    if (extUri != null) {
                        val fallbackName = parseFileSummaryNames(entity.content).firstOrNull() ?: entity.summary.orEmpty().ifBlank { "file" }
                        val (ok, msg) = SafFileHelper.shareExternalUri(context, extUri, fallbackName, isTree = info.isExternalTree)
                        if (!ok) Toast.makeText(context, msg, Toast.LENGTH_SHORT).show()
                        return@launch
                    }
                    val file = info?.file
                    if (file == null || !file.exists()) {
                        triggerRemoteFileDownload(item)
                        return@launch
                    }
                    val names = parseFileSummaryNames(entity.content)
                    val fallbackName = names.firstOrNull() ?: file.name
                    val (ok, msg) = SafFileHelper.shareZipOrDirectory(context, file, fallbackName)
                    if (!ok) Toast.makeText(context, msg, Toast.LENGTH_SHORT).show()
                }
            }
        }
    }

    val cardCallbacks = remember(sortMode, activeGroupId, prefGen, pagerState.currentPage) {
        CardActionCallbacks(
            onTap = { item ->
                // 对齐 EcoPaste ListItemRow：点击文本复制，点击图片/单文件直接打开，点击多文件展开 AndroidFileDetailsDrawer
                if (item.kind == "image" || item.kind == "files") {
                    handleOpenItem(item)
                } else {
                    scope.launch {
                        val mode = if (preferences.boolean(PurePastePreferences.COPY_PLAIN, false)) ClipboardPasteMode.PLAIN_TEXT else ClipboardPasteMode.NORMAL
                        val ok = runtime.copyItem(item.id, mode)
                        Toast.makeText(context, if (ok) "已复制到剪贴板" else "内容未就绪，长按可查看", Toast.LENGTH_SHORT).show()
                    }
                }
            },
            onLongPress = { actionTarget = it },
            onFavorite = { scope.launch { runtime.toggleFavorite(it.id) } },
            onCopy = {
                scope.launch {
                    val mode = if (it.kind == "text" && preferences.boolean(PurePastePreferences.COPY_PLAIN, false)) ClipboardPasteMode.PLAIN_TEXT else ClipboardPasteMode.NORMAL
                    val ok = runtime.copyItem(it.id, mode)
                    Toast.makeText(context, if (ok) "已复制" else "内容尚未下载", Toast.LENGTH_SHORT).show()
                }
            },
            onSaveOrDownload = ::handleSaveOrDownload,
            onDelete = ::requestDeleteItem,
            onRetrySync = { scope.launch { runtime.requestRemoteFile(it.syncKey) } },
            onSyncChannel = { item, channel, action ->
                scope.launch {
                    if (action == com.purepaste.app.storage.SyncChannelAction.DOWNLOAD) {
                        triggerRemoteFileDownload(item)
                    } else {
                        val (_, msg) = runtime.syncSingleItemNow(item.syncKey, channel)
                        Toast.makeText(context, msg, Toast.LENGTH_SHORT).show()
                    }
                }
            },
            onCancelTransfer = { item ->
                scope.launch { runtime.cancelActiveTransferForItem(item.syncKey) }
            },
        )
    }

    Column(
        modifier = Modifier
            .fillMaxSize()
            .background(pageBg)
            .statusBarsPadding()
            .navigationBarsPadding(),
    ) {
        // 1. 顶部栏（对齐 EcoPaste HeaderMobileView.tsx：统一 12dp 边距）
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .padding(start = 12.dp, end = 6.dp, top = 8.dp, bottom = 6.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            PurePasteBrandMark(size = 32.dp)
            Spacer(Modifier.width(8.dp))
            Text(
                text = "PurePaste",
                fontSize = 18.sp,
                fontWeight = FontWeight.SemiBold,
                letterSpacing = (-0.2).sp,
                modifier = Modifier.weight(1f),
            )

            // LAN 状态图标（与悬浮窗严格统一语义：在线显绿、发现未配对设备显蓝与蓝点）
            val lanOnline = onlinePeerIds.isNotEmpty()
            val pairedIds = remember(peers) { peers.map { it.deviceId }.toSet() }
            val hasUnpaired = discoveredPeers.any { it.deviceId !in pairedIds }
            IconButton(onClick = { syncSheetTab = "lan" }, modifier = Modifier.size(38.dp)) {
                Box(contentAlignment = Alignment.Center) {
                    Icon(
                        imageVector = if (!lanEnabledPref) LucideIcons.WifiOff else LucideIcons.Wifi,
                        contentDescription = "局域网同步",
                        tint = when {
                            !lanEnabledPref -> MaterialTheme.colorScheme.onSurfaceVariant.copy(alpha = 0.42f)
                            lanOnline -> colors.success
                            hasUnpaired -> colors.primary
                            else -> MaterialTheme.colorScheme.onSurfaceVariant
                        },
                        modifier = Modifier.size(16.dp),
                    )
                    if (lanEnabledPref && hasUnpaired) {
                        Box(
                            modifier = Modifier
                                .align(Alignment.TopEnd)
                                .offset(x = 3.dp, y = (-1).dp)
                                .size(5.dp)
                                .clip(CircleShape)
                                .background(colors.primary),
                        )
                    }
                }
            }
            // Cloud 状态图标（已配置在线显绿，离线/异常显橙色与提示点）
            IconButton(onClick = { syncSheetTab = "hub" }, modifier = Modifier.size(38.dp)) {
                Box(contentAlignment = Alignment.Center) {
                    Icon(
                        imageVector = if (hubConfigured) LucideIcons.Cloud else LucideIcons.CloudOff,
                        contentDescription = "云端同步状态",
                        tint = when {
                            !hubConfigured -> MaterialTheme.colorScheme.onSurfaceVariant.copy(alpha = 0.42f)
                            hubConnected -> colors.success
                            else -> colors.warning
                        },
                        modifier = Modifier.size(16.dp),
                    )
                    if (hubConfigured && !hubConnected) {
                        Box(
                            modifier = Modifier
                                .align(Alignment.TopEnd)
                                .offset(x = 3.dp, y = (-1).dp)
                                .size(5.dp)
                                .clip(CircleShape)
                                .background(colors.warning),
                        )
                    }
                }
            }
            // 传输中心图标（失败显红点，进行中显蓝点）
            val activeTransfers = transfers.count { it.state in setOf("pending", "running") }
            val failedTransfers = transfers.count { it.state == "failed" }
            IconButton(onClick = { showTransferSheet = true }, modifier = Modifier.size(38.dp)) {
                Box(contentAlignment = Alignment.Center) {
                    Icon(
                        LucideIcons.ArrowUpDown,
                        contentDescription = "传输中心",
                        tint = when {
                            failedTransfers > 0 -> colors.danger
                            activeTransfers > 0 -> colors.primary
                            else -> MaterialTheme.colorScheme.onSurfaceVariant
                        },
                        modifier = Modifier.size(16.dp),
                    )
                    if (failedTransfers > 0 || activeTransfers > 0) {
                        Box(
                            modifier = Modifier
                                .align(Alignment.TopEnd)
                                .offset(x = 3.dp, y = (-1).dp)
                                .size(5.dp)
                                .clip(CircleShape)
                                .background(if (failedTransfers > 0) colors.danger else colors.primary),
                        )
                    }
                }
            }
            // ⋮ 更多菜单
            Box {
                IconButton(onClick = { showMoreMenu = true }, modifier = Modifier.size(38.dp)) {
                    Icon(LucideIcons.MoreVertical, contentDescription = "更多", tint = MaterialTheme.colorScheme.onSurfaceVariant, modifier = Modifier.size(16.dp))
                }
                DropdownMenu(expanded = showMoreMenu, onDismissRequest = { showMoreMenu = false }) {
                    DropdownMenuItem(
                        leadingIcon = { Icon(LucideIcons.ShieldCheck, null, tint = colors.primary) },
                        text = { Text("运行模式与权限") },
                        onClick = { showMoreMenu = false; pushPage(AppPage.PERMISSIONS) },
                    )
                    DropdownMenuItem(
                        leadingIcon = { Icon(LucideIcons.Settings, null) },
                        text = { Text("偏好设置") },
                        onClick = { showMoreMenu = false; openSettings(null) },
                    )
                    HorizontalDivider()
                    DropdownMenuItem(
                        leadingIcon = { Icon(LucideIcons.Layers, null) },
                        text = { Text("立即唤起悬浮面板") },
                        onClick = { showMoreMenu = false; onShowOverlayNow() },
                    )
                    DropdownMenuItem(
                        leadingIcon = { Icon(LucideIcons.Upload, null) },
                        text = { Text("导入文件") },
                        onClick = { showMoreMenu = false; onOpenFiles() },
                    )
                    DropdownMenuItem(
                        leadingIcon = { Icon(LucideIcons.FolderPlus, null) },
                        text = { Text("导入文件夹") },
                        onClick = { showMoreMenu = false; onOpenFolder() },
                    )
                    HorizontalDivider()
                    DropdownMenuItem(
                        leadingIcon = { Icon(LucideIcons.ListFilter, null) },
                        text = { Text("排序方式") },
                        onClick = { showMoreMenu = false; showSortSheet = true },
                    )
                    DropdownMenuItem(
                        leadingIcon = { Icon(LucideIcons.LayoutGrid, null) },
                        text = { Text("按来源应用筛选") },
                        onClick = { showMoreMenu = false; showAppFilterSheet = true },
                    )
                    DropdownMenuItem(
                        leadingIcon = { Icon(LucideIcons.Bookmark, null) },
                        text = { Text("管理自定义分组") },
                        onClick = { showMoreMenu = false; showGroupManagerSheet = true },
                    )
                    HorizontalDivider()
                    DropdownMenuItem(
                        leadingIcon = { Icon(LucideIcons.Eraser, null, tint = colors.danger) },
                        text = { Text("清空历史记录...", color = colors.danger) },
                        onClick = { showMoreMenu = false; showClearConfirm = true },
                    )
                }
            }
        }

        // 未完成运行模式配置时的简洁引导横幅
        if (!permStatus.modeSelected) {
            Surface(
                shape = RoundedCornerShape(14.dp),
                color = colors.primary.copy(alpha = if (dark) 0.22f else 0.10f),
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(horizontal = 12.dp, vertical = 4.dp)
                    .clickable { pushPage(AppPage.PERMISSIONS) },
            ) {
                Row(
                    modifier = Modifier.padding(horizontal = 12.dp, vertical = 10.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(10.dp),
                ) {
                    Icon(LucideIcons.Zap, null, tint = colors.primary, modifier = Modifier.size(20.dp))
                    Column(modifier = Modifier.weight(1f)) {
                        Text("选择运行模式（完整模式 Root / 基础模式）", fontSize = 13.sp, fontWeight = FontWeight.SemiBold, color = colors.primary)
                        Text("完成权限认证后即可后台自动监听剪贴板与手势呼出", fontSize = 11.5.sp, color = MaterialTheme.colorScheme.onSurfaceVariant)
                    }
                    Text("去配置 ›", fontSize = 12.sp, fontWeight = FontWeight.Bold, color = colors.primary)
                }
            }
        }

        // 2. 搜索胶囊框（统一 12dp 边距，无硬描边纯白底）
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .padding(horizontal = 12.dp, vertical = 3.dp)
                .height(38.dp)
                .clip(RoundedCornerShape(12.dp))
                .background(surfaceBg)
                .padding(horizontal = 12.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Icon(LucideIcons.Search, null, tint = MaterialTheme.colorScheme.onSurfaceVariant.copy(alpha = 0.72f), modifier = Modifier.size(17.dp))
            Spacer(Modifier.width(8.dp))
            Box(modifier = Modifier.weight(1f)) {
                if (keyword.isEmpty()) {
                    Text("搜索剪贴板历史…", fontSize = 13.5.sp, color = MaterialTheme.colorScheme.onSurfaceVariant.copy(alpha = 0.72f))
                }
                BasicTextField(
                    value = keyword,
                    onValueChange = { keyword = it },
                    singleLine = true,
                    textStyle = TextStyle(fontSize = 13.5.sp, color = MaterialTheme.colorScheme.onSurface),
                    cursorBrush = SolidColor(Color(0xFF007AFF)),
                    modifier = Modifier.fillMaxWidth(),
                )
            }
            if (keyword.isNotEmpty()) {
                Icon(
                    LucideIcons.CircleX,
                    contentDescription = "清空",
                    tint = MaterialTheme.colorScheme.onSurfaceVariant.copy(alpha = 0.7f),
                    modifier = Modifier.size(16.dp).clickable { keyword = "" },
                )
            }
        }

        // 3. 横向分类胶囊滑块（统一 12dp 边距，无边框纯白/纯蓝，自定义分组显示彩色圆点）
        LazyRow(
            state = categoryRowState,
            contentPadding = PaddingValues(horizontal = 12.dp, vertical = 6.dp),
            horizontalArrangement = Arrangement.spacedBy(5.dp),
        ) {
            items(BUILTIN_TABS.indices.toList()) { idx ->
                val tab = BUILTIN_TABS[idx]
                val selected = activeGroupId == null && pagerState.currentPage == idx
                CategoryPillChip(
                    label = tab.label,
                    icon = tab.icon,
                    dotColor = null,
                    selected = selected,
                    surfaceBg = surfaceBg,
                    onClick = {
                        activeGroupId = null
                        scope.launch { pagerState.animateScrollToPage(idx) }
                    },
                )
            }
            items(visibleGroups, key = { it.id }) { group ->
                val selected = activeGroupId == group.id
                CategoryPillChip(
                    label = group.name,
                    icon = null,
                    dotColor = parseHexColor(group.icon) ?: Color(0xFF007AFF),
                    selected = selected,
                    surfaceBg = surfaceBg,
                    onClick = { activeGroupId = if (selected) null else group.id },
                )
            }
        }

        // 仅当有额外筛选条件时展示精简可消除徽章
        if (activeAppId != null || sortMode != "recent") {
            Row(
                modifier = Modifier.fillMaxWidth().padding(horizontal = 12.dp, vertical = 2.dp),
                horizontalArrangement = Arrangement.spacedBy(6.dp),
            ) {
                if (sortMode != "recent") {
                    AssistChip(
                        onClick = { sortMode = "recent" },
                        label = { Text(if (sortMode == "created") "按创建时间 ×" else "按使用次数 ×", fontSize = 11.sp) },
                    )
                }
                activeAppId?.let { appId ->
                    val appName = apps.firstOrNull { it.id == appId }?.name ?: appId
                    AssistChip(
                        onClick = { activeAppId = null },
                        label = { Text("应用：$appName ×", fontSize = 11.sp, maxLines = 1, overflow = TextOverflow.Ellipsis) },
                    )
                }
            }
        }

        // 4. 内容列表（自定义分组或 HorizontalPager 丝滑左右滑动）
        if (activeGroupId != null) {
            ClipboardCardListPage(
                runtime = runtime,
                query = ClipboardQuery(keyword = keyword, groupId = activeGroupId, sourceAppId = activeAppId, sort = sortMode),
                redactSecrets = redactSecrets,
                fileLimit = fileLimit,
                deletePolicy = deletePolicy,
                isFavoriteTab = false,
                callbacks = cardCallbacks,
                onImportFiles = onOpenFiles,
                onOpenLan = { syncSheetTab = "lan" },
            )
        } else {
            HorizontalPager(
                state = pagerState,
                modifier = Modifier.weight(1f).fillMaxWidth(),
            ) { pageIndex ->
                val tab = BUILTIN_TABS[pageIndex]
                ClipboardCardListPage(
                    runtime = runtime,
                    query = ClipboardQuery(keyword = keyword, category = tab.category ?: "all", sourceAppId = activeAppId, sort = sortMode),
                    redactSecrets = redactSecrets,
                    fileLimit = fileLimit,
                    deletePolicy = deletePolicy,
                    isFavoriteTab = tab.category == "favorite",
                    callbacks = cardCallbacks,
                    onImportFiles = onOpenFiles,
                    onOpenLan = { syncSheetTab = "lan" },
                )
            }
        }
    }

    // --- 统一圆角底部弹窗 ---

    // 长按操作菜单
    actionTarget?.let { target ->
        ModalBottomSheet(onDismissRequest = { actionTarget = null }) {
            Column(modifier = Modifier.fillMaxWidth().verticalScroll(rememberScrollState()).padding(horizontal = 16.dp, vertical = 4.dp)) {
                MobileSheetHeader(
                    icon = LucideIcons.HandPointer,
                    iconBg = Color(0xFF007AFF),
                    title = itemTypeLabel(target.kind, target.subKind),
                    subtitle = "${formatCardTime(target.createdAt)} · 使用 ${target.useCount} 次",
                    onClose = { actionTarget = null },
                )
                Spacer(Modifier.height(6.dp))
                SheetActionItem(LucideIcons.Eye, "查看完整内容") {
                    actionTarget = null
                    scope.launch { previewTarget = runtime.item(target.id) }
                }
                SheetActionItem(LucideIcons.Copy, "复制（默认）") {
                    actionTarget = null
                    scope.launch {
                        val ok = runtime.copyItem(target.id, ClipboardPasteMode.NORMAL)
                        Toast.makeText(context, if (ok) "已复制" else "内容未就绪", Toast.LENGTH_SHORT).show()
                    }
                }
                SheetActionItem(LucideIcons.Share2, "分享给其他应用") {
                    actionTarget = null
                    handleShareItem(target)
                }
                if (target.kind == "text") {
                    SheetActionItem(LucideIcons.FileText, "复制为纯文本") {
                        actionTarget = null
                        scope.launch {
                            runtime.copyItem(target.id, ClipboardPasteMode.PLAIN_TEXT)
                            Toast.makeText(context, "已复制纯文本", Toast.LENGTH_SHORT).show()
                        }
                    }
                }
                if (target.kind == "files") {
                    SheetActionItem(LucideIcons.FolderOpen, "查看文件列表与操作") {
                        actionTarget = null
                        scope.launch { fileDetailsTarget = runtime.item(target.id) }
                    }
                    SheetActionItem(LucideIcons.Link, "复制文件路径") {
                        actionTarget = null
                        scope.launch {
                            runtime.copyItem(target.id, ClipboardPasteMode.PATH)
                            Toast.makeText(context, "已复制路径", Toast.LENGTH_SHORT).show()
                        }
                    }
                    SheetActionItem(LucideIcons.ExternalLink, "打开文件 / 安装 APK") {
                        actionTarget = null; handleOpenItem(target)
                    }
                }
                if (target.subKind == "url" || target.subKind == "email") {
                    SheetActionItem(LucideIcons.ExternalLink, if (target.subKind == "url") "在浏览器打开链接" else "发送邮件") {
                        actionTarget = null; handleOpenItem(target)
                    }
                }
                if (target.kind == "image" || target.kind == "files") {
                    SheetActionItem(LucideIcons.Download, "另存到本机（SAF）") {
                        actionTarget = null; handleSaveOrDownload(target)
                    }
                }
                SheetActionItem(LucideIcons.Pin, if (target.isPinned) "取消置顶" else "置顶") {
                    actionTarget = null; scope.launch { runtime.togglePinned(target.id) }
                }
                SheetActionItem(LucideIcons.NotebookPen, "添加 / 编辑备注") {
                    actionTarget = null; noteDraft = target.note.orEmpty(); noteTarget = target
                }
                SheetActionItem(LucideIcons.Bookmark, "移入自定义分组") {
                    actionTarget = null; assignGroupTarget = target
                }
                SheetActionItem(LucideIcons.Trash2, "删除条目", Color(0xFFFF3B30)) {
                    actionTarget = null
                    requestDeleteItem(target)
                }
                Spacer(Modifier.height(16.dp))
            }
        }
    }

    // 多文件详情抽屉（1:1 对齐 EcoPaste AndroidFileDetailsDrawer.tsx）
    fileDetailsTarget?.let { entity ->
        AndroidFileDetailsDrawer(
            entity = entity,
            runtime = runtime,
            surfaceBg = surfaceBg,
            hairline = hairline,
            onSaveFile = onSaveFile,
            onExportZip = onExportZip,
            onDismiss = { fileDetailsTarget = null },
        )
    }

    // 删除确认弹窗（敏感内容强制脱敏）
    deleteConfirmTarget?.let { target ->
        val previewText = if (target.isSensitive && redactSecrets) {
            "••••••••（敏感内容已隐藏）"
        } else {
            target.summary.orEmpty().take(80)
        }
        AlertDialog(
            onDismissRequest = { deleteConfirmTarget = null },
            title = { Text("确认删除记录？") },
            text = { Text(previewText, maxLines = 2, overflow = TextOverflow.Ellipsis) },
            confirmButton = {
                TextButton(onClick = {
                    deleteConfirmTarget = null
                    scope.launch {
                        val ok = runtime.deleteItem(target, isFavoriteTabActive())
                        if (!ok) Toast.makeText(context, "受删除保护限制，无法删除此条目", Toast.LENGTH_SHORT).show()
                    }
                }) { Text("删除", color = Color(0xFFFF3B30)) }
            },
            dismissButton = { TextButton(onClick = { deleteConfirmTarget = null }) { Text("取消") } },
        )
    }

    // 清空历史确认弹窗
    if (showClearConfirm) {
        val favOnly = isFavoriteTabActive()
        AlertDialog(
            onDismissRequest = { showClearConfirm = false },
            title = { Text(if (favOnly) "确认清空收藏历史？" else "确认清空普通历史？") },
            text = { Text(if (favOnly) "仅清除未置顶的收藏记录。" else "收藏与置顶项会自动保留。") },
            confirmButton = {
                TextButton(onClick = {
                    showClearConfirm = false
                    scope.launch {
                        runtime.clearHistory(favOnly)
                        Toast.makeText(context, "已清空历史记录", Toast.LENGTH_SHORT).show()
                    }
                }) { Text("清空", color = Color(0xFFFF3B30)) }
            },
            dismissButton = { TextButton(onClick = { showClearConfirm = false }) { Text("取消") } },
        )
    }

    // 启动发现新版本提醒弹窗（支持直达「更新与关于」及「跳过此版本」）
    availableRelease?.let { rel ->
        AlertDialog(
            onDismissRequest = { availableRelease = null },
            title = { Text("发现新版本 ${rel.versionName}") },
            text = { Text(rel.notes.ifBlank { "包含体验与同步稳定性改进，可前往「更新与关于」下载安装。" }) },
            confirmButton = {
                TextButton(onClick = {
                    availableRelease = null
                    openSettings(SettingsDetail.ABOUT)
                }) { Text("前往更新") }
            },
            dismissButton = {
                Row(horizontalArrangement = Arrangement.spacedBy(4.dp)) {
                    TextButton(onClick = {
                        preferences.putString(PurePastePreferences.SKIPPED_VERSION, rel.versionName)
                        availableRelease = null
                        Toast.makeText(context, "已跳过 ${rel.versionName}", Toast.LENGTH_SHORT).show()
                    }) { Text("跳过此版") }
                    TextButton(onClick = { availableRelease = null }) { Text("稍后") }
                }
            },
        )
    }

    // 完整内容与预览抽屉
    previewTarget?.let { entity ->
        ModalBottomSheet(onDismissRequest = { previewTarget = null }) {
            var previewRevealed by remember(entity.id) { mutableStateOf(false) }
            var showRawHtml by remember(entity.id) { mutableStateOf(false) }
            val originLabel = if (entity.contentDeviceId.equals(runtime.deviceId, ignoreCase = true)) "本机" else entity.contentDeviceName
            Column(modifier = Modifier.fillMaxWidth().verticalScroll(rememberScrollState()).padding(horizontal = 18.dp, vertical = 4.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
                MobileSheetHeader(
                    icon = LucideIcons.FileText,
                    iconBg = Color(0xFF007AFF),
                    title = "${itemTypeLabel(entity.kind, entity.subKind)} 详情",
                    subtitle = "${formatCardTime(entity.createdAt)} · $originLabel · 使用 ${entity.useCount} 次",
                    extraActions = {
                        if (entity.isSensitive && redactSecrets) {
                            TextButton(onClick = { previewRevealed = !previewRevealed }) {
                                Text(if (previewRevealed) "隐藏" else "显示", fontSize = 12.sp)
                            }
                        }
                        if (entity.subKind == "html" && !entity.richContent.isNullOrBlank()) {
                            TextButton(onClick = { showRawHtml = !showRawHtml }) {
                                Text(if (showRawHtml) "纯文本" else "源码", fontSize = 12.sp)
                            }
                        }
                        TextButton(onClick = {
                            scope.launch {
                                val ok = runtime.copyItem(entity.id, ClipboardPasteMode.NORMAL)
                                Toast.makeText(context, if (ok) "已复制" else "内容未就绪", Toast.LENGTH_SHORT).show()
                            }
                        }) { Text("复制", fontSize = 12.sp) }
                    },
                    onClose = { previewTarget = null },
                )
                HorizontalDivider(color = hairline)
                when {
                    entity.isSensitive && redactSecrets && !previewRevealed -> {
                        Text("••••••••••••••••（敏感内容已按隐私设置脱敏）", fontSize = 13.5.sp, color = MaterialTheme.colorScheme.onSurfaceVariant)
                    }
                    entity.kind == "image" -> {
                        val file = File(context.filesDir, entity.content)
                        val bmp = rememberCachedBitmap(file.absolutePath)
                        if (bmp != null) {
                            Box(modifier = Modifier.fillMaxWidth().heightIn(max = 360.dp).clip(RoundedCornerShape(12.dp))) {
                                CheckerboardCanvas(modifier = Modifier.matchParentSize())
                                Image(bmp, contentDescription = null, modifier = Modifier.fillMaxSize(), contentScale = ContentScale.Fit)
                            }
                            Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                                FilledTonalButton(
                                    onClick = {
                                        val ext = file.extension.ifBlank { "png" }
                                        val (_, msg) = SafFileHelper.openLocalFile(context, file, "PurePaste-${entity.id.take(8)}.$ext")
                                        Toast.makeText(context, msg, Toast.LENGTH_SHORT).show()
                                    },
                                    shape = CircleShape,
                                    modifier = Modifier.weight(1f),
                                ) { Text("打开") }
                                FilledTonalButton(
                                    onClick = {
                                        scope.launch {
                                            val ext = file.extension.ifBlank { "png" }
                                            val (ok, msg) = SafFileHelper.shareLocalFile(context, file, "PurePaste-${entity.id.take(8)}.$ext")
                                            if (!ok) Toast.makeText(context, msg, Toast.LENGTH_SHORT).show()
                                        }
                                    },
                                    shape = CircleShape,
                                    modifier = Modifier.weight(1f),
                                ) { Text("分享") }
                                OutlinedButton(
                                    onClick = {
                                        val ext = file.extension.ifBlank { "png" }
                                        onSaveFile(file, "PurePaste-${entity.id.take(8)}.$ext")
                                    },
                                    shape = CircleShape,
                                    modifier = Modifier.weight(1f),
                                ) { Text("另存为") }
                            }
                        } else {
                            Text("图片暂未就绪或位于远端", fontSize = 13.sp, color = MaterialTheme.colorScheme.onSurfaceVariant)
                        }
                    }
                    entity.kind == "files" -> {
                        val names = parseFileSummaryNames(entity.content)
                        names.forEach { fileName ->
                            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                                Icon(fileIconForName(fileName), null, tint = Color(0xFF007AFF), modifier = Modifier.size(18.dp))
                                Text(fileName, fontSize = 13.5.sp, modifier = Modifier.weight(1f))
                            }
                        }
                        if (entity.sizeBytes != null && entity.sizeBytes > 0) {
                            Text("总体积：${formatBytesCompact(entity.sizeBytes)}", fontSize = 12.sp, color = MaterialTheme.colorScheme.onSurfaceVariant)
                        }
                        Button(
                            onClick = {
                                previewTarget = null
                                fileDetailsTarget = entity
                            },
                            shape = CircleShape,
                            modifier = Modifier.fillMaxWidth(),
                        ) { Text("打开文件操作列表") }
                    }
                    else -> {
                        val shownText = if (showRawHtml && !entity.richContent.isNullOrBlank()) entity.richContent else entity.content
                        Text(
                            text = shownText,
                            fontSize = if (showRawHtml) 12.5.sp else 14.sp,
                            fontFamily = if (showRawHtml) FontFamily.Monospace else FontFamily.Default,
                            lineHeight = 20.sp,
                        )
                        FilledTonalButton(
                            onClick = {
                                val (ok, msg) = SafFileHelper.shareText(context, entity.content)
                                if (!ok) Toast.makeText(context, msg, Toast.LENGTH_SHORT).show()
                            },
                            shape = CircleShape,
                            modifier = Modifier.fillMaxWidth(),
                        ) {
                            Icon(LucideIcons.Share2, contentDescription = null, modifier = Modifier.size(16.dp))
                            Spacer(Modifier.width(6.dp))
                            Text("分享给其他应用")
                        }
                    }
                }
                Spacer(Modifier.height(16.dp))
            }
        }
    }

    // 编辑备注弹窗
    noteTarget?.let { target ->
        AlertDialog(
            onDismissRequest = { noteTarget = null },
            title = { Text("编辑备注") },
            text = {
                OutlinedTextField(value = noteDraft, onValueChange = { noteDraft = it }, placeholder = { Text("输入备注，留空清除") }, maxLines = 4)
            },
            confirmButton = {
                TextButton(onClick = {
                    val value = noteDraft.trim().ifEmpty { null }
                    noteTarget = null
                    scope.launch { runtime.updateNote(target.id, value) }
                }) { Text("保存") }
            },
            dismissButton = { TextButton(onClick = { noteTarget = null }) { Text("取消") } },
        )
    }

    // 移入分组弹窗
    assignGroupTarget?.let { target ->
        ModalBottomSheet(onDismissRequest = { assignGroupTarget = null }) {
            Column(modifier = Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 4.dp)) {
                MobileSheetHeader(
                    icon = LucideIcons.Bookmark,
                    iconBg = Color(0xFF007AFF),
                    title = "选择分组",
                    subtitle = "移入自定义分组便于快速筛选",
                    onClose = { assignGroupTarget = null },
                )
                Spacer(Modifier.height(6.dp))
                SheetActionItem(LucideIcons.X, "移出分组") {
                    assignGroupTarget = null; scope.launch { runtime.assignGroup(target.id, null) }
                }
                groups.forEach { g ->
                    Row(
                        modifier = Modifier
                            .fillMaxWidth()
                            .clip(RoundedCornerShape(12.dp))
                            .clickable {
                                assignGroupTarget = null
                                scope.launch { runtime.assignGroup(target.id, g.id) }
                            }
                            .padding(horizontal = 10.dp, vertical = 12.dp),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(12.dp),
                    ) {
                        Box(Modifier.size(10.dp).clip(CircleShape).background(parseHexColor(g.icon) ?: Color(0xFF007AFF)))
                        Text(g.name, fontSize = 14.5.sp)
                    }
                }
                Spacer(Modifier.height(16.dp))
            }
        }
    }

    // 排序选择弹窗
    if (showSortSheet) {
        ModalBottomSheet(onDismissRequest = { showSortSheet = false }) {
            Column(modifier = Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 4.dp)) {
                MobileSheetHeader(
                    icon = LucideIcons.ListFilter,
                    iconBg = Color(0xFF007AFF),
                    title = "排序方式",
                    subtitle = "调整剪贴板列表排列顺序",
                    onClose = { showSortSheet = false },
                )
                Spacer(Modifier.height(6.dp))
                listOf("recent" to "最近使用", "created" to "创建时间", "frequent" to "使用次数").forEach { (k, label) ->
                    SheetActionItem(if (sortMode == k) LucideIcons.Check else LucideIcons.ListFilter, label) {
                        sortMode = k; showSortSheet = false
                    }
                }
                Spacer(Modifier.height(16.dp))
            }
        }
    }

    // 来源应用筛选弹窗
    if (showAppFilterSheet) {
        ModalBottomSheet(onDismissRequest = { showAppFilterSheet = false }) {
            Column(modifier = Modifier.fillMaxWidth().verticalScroll(rememberScrollState()).padding(horizontal = 16.dp, vertical = 4.dp)) {
                MobileSheetHeader(
                    icon = LucideIcons.LayoutGrid,
                    iconBg = Color(0xFF007AFF),
                    title = "按来源应用筛选",
                    subtitle = "共收录 ${apps.size} 个来源应用",
                    onClose = { showAppFilterSheet = false },
                )
                Spacer(Modifier.height(6.dp))
                SheetActionItem(LucideIcons.LayoutGrid, "全部来源应用") { activeAppId = null; showAppFilterSheet = false }
                apps.forEach { app ->
                    SheetActionItem(if (activeAppId == app.id) LucideIcons.Check else LucideIcons.Smartphone, app.name) {
                        activeAppId = app.id; showAppFilterSheet = false
                    }
                }
                Spacer(Modifier.height(16.dp))
            }
        }
    }

    // 自定义分组管理弹窗
    if (showGroupManagerSheet) {
        GroupManagerSheet(groups = groups, runtime = runtime, onDismiss = { showGroupManagerSheet = false })
    }

    // 合并局域网 / 云端同步状态弹窗（LazyColumn 虚拟化列表 + 未配置云端空态引导）
    syncSheetTab?.let { activeTab ->
        ModalBottomSheet(onDismissRequest = { syncSheetTab = null }) {
            val hubServerVersion by runtime.hubServerVersion.collectAsState()
            val spaceTitle = syncState?.spaceName?.trim()?.ifEmpty { "我的同步空间" } ?: "我的同步空间"
            val pairedIds = remember(peers) { peers.map { it.deviceId }.toSet() }
            val sortedPeers = remember(peers, onlinePeerIds) {
                peers.sortedWith(
                    compareByDescending<com.purepaste.app.storage.SyncPeerEntity> { it.deviceId.lowercase() in onlinePeerIds }
                        .thenBy { it.deviceName.lowercase() },
                )
            }
            val onlineCount = remember(peers, onlinePeerIds) {
                peers.count { it.deviceId.lowercase() in onlinePeerIds }
            }
            var hubDevices by remember { mutableStateOf<List<HubDeviceItem>>(emptyList()) }
            var hubStatus by remember { mutableStateOf<HubSpaceStatus?>(null) }
            var cloudRecords by remember { mutableStateOf<List<DecryptedCloudRecord>>(emptyList()) }
            var cloudTotal by remember { mutableIntStateOf(0) }
            var cloudHasMore by remember { mutableStateOf(false) }
            var cloudNextBefore by remember { mutableStateOf<Long?>(null) }
            var cloudLoading by remember { mutableStateOf(false) }
            var hubErrorMsg by remember { mutableStateOf<String?>(null) }

            suspend fun loadHubManagement(append: Boolean = false) {
                if (!hubConfigured) return
                cloudLoading = true
                hubErrorMsg = null
                runCatching {
                    if (!append) {
                        runtime.refreshHubServerVersion()
                        val dResp = runtime.hubManagement.devices()
                        hubDevices = dResp.devices
                        hubStatus = dResp.hubStatus
                    }
                    val page = runtime.fetchDecryptedCloudRecords(
                        before = if (append) cloudNextBefore else null,
                        limit = 20,
                    ).getOrThrow()
                    hubStatus = page.hubStatus
                    cloudTotal = page.total
                    cloudHasMore = page.hasMore
                    cloudNextBefore = page.nextBeforeSeq
                    cloudRecords = if (append) cloudRecords + page.records else page.records
                }.onFailure { err ->
                    hubErrorMsg = "快照读取失败：${err.message ?: err.javaClass.simpleName}"
                }
                cloudLoading = false
            }

            LaunchedEffect(activeTab, hubConfigured) {
                if (activeTab == "hub" && hubConfigured) loadHubManagement(append = false)
            }

            LazyColumn(
                modifier = Modifier.fillMaxWidth().heightIn(max = 620.dp),
                contentPadding = PaddingValues(start = 18.dp, end = 18.dp, top = 4.dp, bottom = 22.dp),
                verticalArrangement = Arrangement.spacedBy(10.dp),
            ) {
                item(key = "sync_header") {
                    MobileSheetHeader(
                        icon = if (activeTab == "lan") LucideIcons.Wifi else if (hubConfigured) LucideIcons.Cloud else LucideIcons.CloudOff,
                        iconBg = if (activeTab == "lan") {
                            if (onlineCount > 0) colors.success else colors.muted
                        } else {
                            when {
                                !hubConfigured -> colors.muted
                                hubConnected -> colors.success
                                else -> colors.primary
                            }
                        },
                        title = if (activeTab == "lan") "局域网同步" else "云端同步",
                        subtitle = if (activeTab == "lan") {
                            "在线 $onlineCount / 已配对 ${peers.size} · $spaceTitle"
                        } else {
                            if (hubConfigured) "$spaceTitle · ${if (hubConnected) "已连接" else "重连中"}" else "纯局域网模式（未启用云端）"
                        },
                        extraActions = {
                            if (activeTab == "lan") {
                                TextButton(onClick = {
                                    runtime.refreshLanDiscovery()
                                    Toast.makeText(context, "正在重新扫描局域网设备…", Toast.LENGTH_SHORT).show()
                                }) { Text("扫描", fontSize = 12.sp) }
                            } else if (hubConfigured) {
                                TextButton(onClick = { scope.launch { loadHubManagement() } }) { Text("刷新", fontSize = 12.sp) }
                            }
                        },
                        onClose = { syncSheetTab = null },
                    )
                }

                item(key = "sync_tabs") {
                    SegmentedSyncTabs(
                        active = activeTab,
                        onSelect = { syncSheetTab = it },
                        modifier = Modifier.fillMaxWidth(),
                    )
                }

                if (activeTab == "lan") {
                    if (discoveredPeers.isNotEmpty()) {
                        item(key = "lan_discovered_title") {
                            Text("附近发现设备", fontSize = 12.sp, fontWeight = FontWeight.SemiBold, color = MaterialTheme.colorScheme.onSurfaceVariant)
                        }
                        items(discoveredPeers, key = { "disc_${it.deviceId}" }) { d ->
                            val alreadyPaired = d.deviceId in pairedIds
                            Surface(
                                shape = RoundedCornerShape(14.dp),
                                color = surfaceBg,
                                modifier = Modifier.fillMaxWidth().border(0.6.dp, hairline, RoundedCornerShape(14.dp)),
                            ) {
                                Row(
                                    modifier = Modifier.padding(horizontal = 12.dp, vertical = 10.dp),
                                    verticalAlignment = Alignment.CenterVertically,
                                    horizontalArrangement = Arrangement.spacedBy(10.dp),
                                ) {
                                    Icon(platformDeviceIcon(d.platform), null, tint = colors.primary, modifier = Modifier.size(22.dp))
                                    Column(modifier = Modifier.weight(1f)) {
                                        Text(d.name.ifBlank { d.host }, fontSize = 14.sp, fontWeight = FontWeight.SemiBold, maxLines = 1, overflow = TextOverflow.Ellipsis)
                                        Text("${platformDisplayName(d.platform)} · ${d.host}:${d.port}", fontSize = 11.5.sp, color = MaterialTheme.colorScheme.onSurfaceVariant)
                                    }
                                    if (alreadyPaired) {
                                        Surface(shape = CircleShape, color = colors.success.copy(alpha = 0.14f)) {
                                            Text("已配对", fontSize = 11.sp, fontWeight = FontWeight.SemiBold, color = colors.success, modifier = Modifier.padding(horizontal = 9.dp, vertical = 4.dp))
                                        }
                                    } else {
                                        Button(
                                            onClick = {
                                                syncSheetTab = null
                                                launchPairWithDiscovered(d)
                                            },
                                            enabled = !pairingBusy,
                                            shape = CircleShape,
                                            contentPadding = PaddingValues(horizontal = 14.dp, vertical = 0.dp),
                                            colors = ButtonDefaults.buttonColors(containerColor = colors.primary),
                                            modifier = Modifier.height(32.dp),
                                        ) { Text("配对", fontSize = 12.sp) }
                                    }
                                }
                            }
                        }
                    }

                    if (sortedPeers.isNotEmpty()) {
                        item(key = "lan_peers_title") {
                            Text("配对设备（在线 $onlineCount / 已配对 ${sortedPeers.size}）", fontSize = 12.sp, fontWeight = FontWeight.SemiBold, color = MaterialTheme.colorScheme.onSurfaceVariant)
                        }
                        items(sortedPeers, key = { "peer_${it.deviceId}" }) { peer ->
                            val isOnline = peer.deviceId.lowercase() in onlinePeerIds
                            val peerAddr = if (isOnline && !peer.lanHost.isNullOrBlank()) "${peer.lanHost}:${peer.lanPort ?: 0}" else null
                            Surface(
                                shape = RoundedCornerShape(14.dp),
                                color = surfaceBg,
                                modifier = Modifier.fillMaxWidth().border(0.6.dp, hairline, RoundedCornerShape(14.dp)),
                            ) {
                                Row(
                                    modifier = Modifier.padding(horizontal = 12.dp, vertical = 10.dp),
                                    verticalAlignment = Alignment.CenterVertically,
                                    horizontalArrangement = Arrangement.spacedBy(10.dp),
                                ) {
                                    Box(
                                        modifier = Modifier.size(8.dp).clip(CircleShape)
                                            .background(if (isOnline) colors.success else colors.muted),
                                    )
                                    Column(modifier = Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(3.dp)) {
                                        Text(peer.deviceName, fontSize = 14.sp, fontWeight = FontWeight.Medium)
                                        if (peerAddr != null) {
                                            Row(
                                                verticalAlignment = Alignment.CenterVertically,
                                                horizontalArrangement = Arrangement.spacedBy(6.dp),
                                            ) {
                                                Text(
                                                    platformDisplayName(peer.platform),
                                                    fontSize = 11.5.sp,
                                                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                                                )
                                                Surface(
                                                    shape = RoundedCornerShape(6.dp),
                                                    color = MaterialTheme.colorScheme.onSurface.copy(alpha = 0.06f),
                                                    modifier = Modifier.clip(RoundedCornerShape(6.dp)).clickable {
                                                        copyUiTextIgnoringCapture(context, "设备地址", peerAddr)
                                                    },
                                                ) {
                                                    Text(
                                                        text = peerAddr,
                                                        fontSize = 10.5.sp,
                                                        fontFamily = FontFamily.Monospace,
                                                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                                                        modifier = Modifier.padding(horizontal = 6.dp, vertical = 2.dp),
                                                    )
                                                }
                                            }
                                        } else {
                                            Text(
                                                "${platformDisplayName(peer.platform)} · ${if (isOnline) "在线" else "离线"}",
                                                fontSize = 11.5.sp,
                                                color = MaterialTheme.colorScheme.onSurfaceVariant,
                                            )
                                        }
                                    }
                                    TextButton(onClick = { scope.launch { runtime.reconnectPeer(peer.deviceId) } }) { Text("重连") }
                                }
                            }
                        }
                    }

                    if (discoveredPeers.isEmpty() && sortedPeers.isEmpty()) {
                        item(key = "lan_empty") {
                            Surface(
                                shape = RoundedCornerShape(14.dp),
                                color = surfaceBg,
                                modifier = Modifier.fillMaxWidth().border(0.6.dp, hairline, RoundedCornerShape(14.dp)),
                            ) {
                                Text(
                                    "暂未发现同局域网内的其他 PurePaste 设备，请确认两端连在同一 Wi-Fi，或扫码配对。",
                                    fontSize = 12.5.sp,
                                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                                    modifier = Modifier.padding(14.dp),
                                )
                            }
                        }
                    }

                    item(key = "lan_actions") {
                        Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                            Button(
                                onClick = { syncSheetTab = null; openSettings(SettingsDetail.SYNC) },
                                shape = CircleShape,
                                colors = ButtonDefaults.buttonColors(containerColor = colors.primary),
                                modifier = Modifier.weight(1f),
                            ) { Text("多端同步设置") }
                            OutlinedButton(
                                onClick = { syncSheetTab = null; showScannerSheet = true },
                                shape = CircleShape,
                                modifier = Modifier.weight(1f),
                            ) { Text("扫码加入") }
                        }
                    }
                } else {
                    if (!hubConfigured) {
                        item(key = "hub_unconfigured") {
                            CloudHubUnconfiguredCard(
                                colors = colors,
                                onConfigure = { syncSheetTab = null; openSettings(SettingsDetail.SYNC) },
                            )
                        }
                    } else {
                        item(key = "hub_status") {
                            CloudStatusSummaryCard(
                                hubConnected = hubConnected,
                                spaceName = spaceTitle,
                                serverVersion = hubServerVersion,
                                hubUrl = runtime.configuredHubUrl(),
                                colors = colors,
                                onCopyUrl = { copyUiTextIgnoringCapture(context, "云端地址", runtime.configuredHubUrl()) },
                                onReconnect = {
                                    scope.launch {
                                        runtime.reconnectHubOnly()
                                        Toast.makeText(context, "已触发云端重连", Toast.LENGTH_SHORT).show()
                                    }
                                },
                            )
                        }
                        hubErrorMsg?.let { msg ->
                            item(key = "hub_error") { Text(msg, fontSize = 12.sp, color = colors.danger) }
                        }
                        hubStatus?.let { st ->
                            item(key = "hub_quota") {
                                CloudQuotaSummaryCard(st = st, colors = colors)
                            }
                        }
                        if (hubDevices.isNotEmpty()) {
                            item(key = "hub_devices_title") {
                                Text("云端设备 (${hubDevices.size})", fontSize = 12.sp, fontWeight = FontWeight.SemiBold, color = MaterialTheme.colorScheme.onSurfaceVariant)
                            }
                            item(key = "hub_devices_list") {
                                CloudDevicesCard(devices = hubDevices, localDeviceId = runtime.deviceId, colors = colors)
                            }
                        }
                        item(key = "hub_records_title") {
                            Row(verticalAlignment = Alignment.CenterVertically) {
                                Text("云端剪贴板记录（只读 · $cloudTotal 条）", fontSize = 12.sp, fontWeight = FontWeight.SemiBold, color = MaterialTheme.colorScheme.onSurfaceVariant, modifier = Modifier.weight(1f))
                                if (cloudLoading) {
                                    CircularProgressIndicator(modifier = Modifier.size(14.dp), strokeWidth = 1.8.dp)
                                }
                            }
                        }
                        if (cloudRecords.isEmpty() && !cloudLoading) {
                            item(key = "hub_records_empty") {
                                Surface(
                                    shape = RoundedCornerShape(14.dp),
                                    color = surfaceBg,
                                    modifier = Modifier.fillMaxWidth().border(0.6.dp, hairline, RoundedCornerShape(14.dp)),
                                ) {
                                    Text(
                                        "云端暂无存活记录（端到端加密存储，本机自动解密预览）",
                                        fontSize = 12.sp,
                                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                                        modifier = Modifier.padding(12.dp),
                                    )
                                }
                            }
                        } else {
                            items(cloudRecords, key = { it.itemKey }) { rec ->
                                CloudRecordPreviewCard(
                                    record = rec,
                                    runtime = runtime,
                                    redactSecrets = redactSecrets,
                                    surfaceBg = surfaceBg,
                                    hairline = hairline,
                                )
                            }
                            if (cloudHasMore && !cloudLoading) {
                                item(key = "hub_load_more") {
                                    OutlinedButton(
                                        onClick = { scope.launch { loadHubManagement(append = true) } },
                                        shape = CircleShape,
                                        modifier = Modifier.fillMaxWidth(),
                                    ) { Text("加载更多云端记录", fontSize = 12.sp) }
                                }
                            }
                        }
                        item(key = "hub_manage_btn") {
                            Button(
                                onClick = { syncSheetTab = null; openSettings(SettingsDetail.SYNC) },
                                shape = CircleShape,
                                colors = ButtonDefaults.buttonColors(containerColor = colors.primary),
                                modifier = Modifier.fillMaxWidth(),
                            ) { Text("管理云端同步设置") }
                        }
                    }
                }
            }
        }
    }

    if (showScannerSheet) {
        ModalBottomSheet(onDismissRequest = { showScannerSheet = false }) {
            PairingScanner(
                onScanned = { raw ->
                    showScannerSheet = false
                    launchPairWithPayload(raw)
                },
                onClose = { showScannerSheet = false },
            )
        }
    }

    // Safari 风格传输中心弹窗（自然分组：进行中 / 传输失败 / 最近完成）
    if (showTransferSheet) {
        ModalBottomSheet(onDismissRequest = { showTransferSheet = false }) {
            val activeList = remember(transfers) { transfers.filter { it.state in setOf("running", "pending") } }
            val failedList = remember(transfers) { transfers.filter { it.state in setOf("failed", "paused") } }
            val completedList = remember(transfers) { transfers.filter { it.state == "completed" } }

            val labelMap = remember { mutableStateMapOf<String, String>() }
            LaunchedEffect(transfers) {
                transfers.take(30).forEach { t ->
                    if (t.syncKey !in labelMap) {
                        val item = runtime.itemBySyncKey(t.syncKey)
                        val label = when {
                            item == null -> "同步文件"
                            item.isSensitive && redactSecrets -> "敏感文件（已脱敏）"
                            item.kind == "files" -> parseFileSummaryNames(item.content).let { names ->
                                if (names.size > 1) "${names.first()} 等 ${names.size} 项" else names.firstOrNull() ?: "文件"
                            }
                            else -> item.summary?.takeIf(String::isNotBlank)?.take(40) ?: "图片 / 文件"
                        }
                        labelMap[t.syncKey] = label
                    }
                }
            }

            Column(
                modifier = Modifier.fillMaxWidth().verticalScroll(rememberScrollState()).padding(horizontal = 18.dp, vertical = 4.dp),
                verticalArrangement = Arrangement.spacedBy(10.dp),
            ) {
                MobileSheetHeader(
                    icon = LucideIcons.ArrowUpDown,
                    iconBg = if (failedList.isNotEmpty()) colors.danger else colors.primary,
                    title = "传输中心",
                    subtitle = when {
                        activeList.isNotEmpty() -> "正在传输 ${activeList.size} 项"
                        failedList.isNotEmpty() -> "${failedList.size} 项待处理"
                        completedList.isNotEmpty() -> "已完成 ${completedList.size} 项"
                        else -> "暂无大文件传输记录"
                    },
                    extraActions = {
                        if (completedList.isNotEmpty()) {
                            TextButton(onClick = {
                                scope.launch {
                                    val cleared = runtime.clearCompletedTransfers()
                                    if (cleared > 0) Toast.makeText(context, "已清理 $cleared 条已完成记录", Toast.LENGTH_SHORT).show()
                                }
                            }) { Text("清理已完成", fontSize = 12.sp) }
                        }
                    },
                    onClose = { showTransferSheet = false },
                )

                if (transfers.isEmpty()) {
                    Box(
                        modifier = Modifier.fillMaxWidth().padding(vertical = 28.dp),
                        contentAlignment = Alignment.Center,
                    ) {
                        Column(horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(6.dp)) {
                            Icon(LucideIcons.Cloud, null, tint = MaterialTheme.colorScheme.onSurfaceVariant.copy(alpha = 0.6f), modifier = Modifier.size(32.dp))
                            Text("当前没有大文件传输任务", fontSize = 13.sp, color = MaterialTheme.colorScheme.onSurfaceVariant)
                        }
                    }
                } else {
                    if (activeList.isNotEmpty()) {
                        Text("进行中 (${activeList.size})", fontSize = 12.sp, fontWeight = FontWeight.SemiBold, color = MaterialTheme.colorScheme.onSurfaceVariant)
                        activeList.forEach { task ->
                            TransferTaskRow(
                                task = task,
                                title = labelMap[task.syncKey] ?: "大文件传输",
                                surfaceBg = surfaceBg,
                                hairline = hairline,
                                onRetry = { scope.launch { runtime.retryTransfer(task.transferId) } },
                                onCancel = { scope.launch { runtime.cancelTransfer(task.transferId) } },
                            )
                        }
                    }
                    if (failedList.isNotEmpty()) {
                        Text("待处理 / 失败 (${failedList.size})", fontSize = 12.sp, fontWeight = FontWeight.SemiBold, color = colors.danger)
                        failedList.forEach { task ->
                            TransferTaskRow(
                                task = task,
                                title = labelMap[task.syncKey] ?: "大文件传输",
                                surfaceBg = surfaceBg,
                                hairline = hairline,
                                onRetry = { scope.launch { runtime.retryTransfer(task.transferId) } },
                                onCancel = { scope.launch { runtime.cancelTransfer(task.transferId) } },
                            )
                        }
                    }
                    if (completedList.isNotEmpty()) {
                        Text("最近完成 (${completedList.size})", fontSize = 12.sp, fontWeight = FontWeight.SemiBold, color = MaterialTheme.colorScheme.onSurfaceVariant)
                        completedList.take(15).forEach { task ->
                            TransferTaskRow(
                                task = task,
                                title = labelMap[task.syncKey] ?: "大文件传输",
                                surfaceBg = surfaceBg,
                                hairline = hairline,
                                onRetry = {},
                                onCancel = {},
                            )
                        }
                    }
                }
                Spacer(Modifier.height(16.dp))
            }
        }
    }
}
