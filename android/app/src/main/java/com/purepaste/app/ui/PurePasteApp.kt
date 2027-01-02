package com.purepaste.app.ui

import android.widget.Toast
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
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
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.purepaste.app.MainActivity
import com.purepaste.app.platform.AndroidModeManager
import com.purepaste.app.platform.PurePastePreferences
import com.purepaste.app.platform.SafFileHelper
import com.purepaste.app.storage.ClipboardItemEntity
import com.purepaste.app.storage.ClipboardListItem
import com.purepaste.app.storage.ClipboardQuery
import com.purepaste.app.storage.SyncPeerEntity
import com.purepaste.app.sync.ClipboardPasteMode
import com.purepaste.app.sync.DiscoveredPeer
import com.purepaste.app.sync.HubConnectionState
import com.purepaste.app.sync.LiveTransferState
import com.purepaste.app.sync.PendingPairing
import com.purepaste.app.sync.PurePasteRuntime
import com.purepaste.app.sync.TransferBadgeSummary
import com.purepaste.app.update.AndroidUpdateManager
import com.purepaste.app.update.formatUpdateSpeed
import kotlinx.coroutines.launch
import java.io.File

private enum class AppPage { HOME, PERMISSIONS, SETTINGS }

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
    onHomeListReady: () -> Unit = {},
) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    val dark = isSystemInDarkTheme()
    val colors = PurePasteColors.current(dark)
    val prefGen by preferences.generation.collectAsState()
    val permStatus by AndroidModeManager.snapshot.collectAsState()
    val incomingApprovals by runtime.incomingPairApprovals.collectAsState()
    val peers by runtime.pairedPeers.collectAsState(initial = emptyList())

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
        ConfirmActionDialog(
            title = "确认加入新同步空间？",
            message = "当前设备已与 ${peers.size} 台设备配对。与「$targetLabel」配对将退出当前同步空间并清除旧配对列表，但本机已保存的剪贴板历史会完整保留。",
            confirmText = "继续配对",
            confirmColor = colors.primary,
            usePillConfirmButton = true,
            onConfirm = { spaceConflictConfirm = null; proceed() },
            onDismiss = { spaceConflictConfirm = null },
        )
    }

    // 全局入站配对审批弹窗
    incomingApprovals.firstOrNull()?.let { req ->
        SasConfirmDialog(
            icon = LucideIcons.MonitorSmartphone,
            iconTint = colors.primary,
            title = "收到局域网配对请求",
            description = "${req.deviceName} (${platformDisplayName(req.platform)}) 请求加入你的同步空间，请核对两端 6 位比对码一致：",
            sasCode = req.sas,
            confirmText = "确认同意",
            dismissText = "拒绝",
            dismissColor = colors.danger,
            confirmEnabled = req.sas != null,
            onConfirm = {
                runtime.approvePairing(req.requestId, true)
                Toast.makeText(context, "已同意 ${req.deviceName} 加入同步空间", Toast.LENGTH_SHORT).show()
            },
            onDismissAction = { runtime.approvePairing(req.requestId, false) },
        )
    }

    // 全局出站配对 SAS 确认弹窗
    outgoingPairing?.let { (targetName, pending) ->
        var confirming by remember(pending.requestId) { mutableStateOf(false) }
        SasConfirmDialog(
            icon = LucideIcons.ShieldCheck,
            iconTint = colors.success,
            title = "核对 6 位比对码",
            description = "请确认「$targetName」屏幕上显示相同的 6 位比对码，并在两台设备上点击确认：",
            sasCode = pending.sas,
            confirmText = "比对一致，确认配对",
            dismissText = "取消",
            confirmEnabled = !confirming,
            dismissEnabled = !confirming,
            busyText = if (confirming) "正在等待对端同意并建立加密通道…" else null,
            onDismissRequest = { if (!confirming) outgoingPairing = null },
            onConfirm = {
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
            onDismissAction = {
                scope.launch { runCatching { runtime.confirmPairing(pending.requestId, false) } }
                outgoingPairing = null
            },
        )
    }

    // 全局配对扫码抽屉（主页与设置页共用单一实例）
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
        return
    }

    // --- 主页状态 ---
    var keyword by remember { mutableStateOf("") }
    var activeGroupId by remember { mutableStateOf<String?>(null) }
    var activeAppId by remember { mutableStateOf<String?>(null) }
    var sortMode by remember(prefGen) { mutableStateOf(preferences.string(PurePastePreferences.DEFAULT_SORT, "recent")) }
    val redactSecrets = remember(prefGen) { preferences.boolean(PurePastePreferences.REDACT_SECRETS, false) }
    val fileLimit = remember(prefGen) { preferences.int(PurePastePreferences.FILE_CARD_LIMIT, 3).coerceIn(1, 5) }

    val pagerState = rememberPagerState(initialPage = 0, pageCount = { BUILTIN_CLIPBOARD_TABS.size })
    val categoryRowState = rememberLazyListState()
    val groups by runtime.clipboardRepository.observeGroups().collectAsState(initial = emptyList())
    val visibleGroups = remember(groups) { groups.filter { !it.isHidden } }
    val apps by runtime.clipboardRepository.observeApps().collectAsState(initial = emptyList())
    val onlinePeerIds by runtime.onlinePeerIds.collectAsState()
    val discoveredPeers by runtime.discoveredPeers.collectAsState()
    val transferBadge by runtime.transferBadge.collectAsState(initial = TransferBadgeSummary())
    val syncState by runtime.database.syncDao().observeState().collectAsState(initial = null)
    val hubConnectionState by runtime.hubConnectionState.collectAsState()
    val hubConnected = hubConnectionState == HubConnectionState.CONNECTED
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
            if (gIdx >= 0) BUILTIN_CLIPBOARD_TABS.size + gIdx else 0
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
    val updateManager = remember(context) { AndroidUpdateManager.get(context) }
    val updateState by updateManager.state.collectAsState()
    var dismissedUpdateVersion by remember { mutableStateOf<String?>(null) }

    var actionTarget by remember { mutableStateOf<ClipboardListItem?>(null) }
    var previewTarget by remember { mutableStateOf<ClipboardItemEntity?>(null) }
    var fileDetailsTarget by remember { mutableStateOf<ClipboardItemEntity?>(null) }
    var noteTarget by remember { mutableStateOf<ClipboardListItem?>(null) }
    var noteDraft by remember { mutableStateOf("") }
    var assignGroupTarget by remember { mutableStateOf<ClipboardListItem?>(null) }

    LaunchedEffect(Unit) {
        updateManager.autoCheckIfDue()
    }

    val lifecycleOwner = androidx.lifecycle.compose.LocalLifecycleOwner.current
    DisposableEffect(lifecycleOwner) {
        val observer = androidx.lifecycle.LifecycleEventObserver { _, event ->
            if (event == androidx.lifecycle.Lifecycle.Event.ON_RESUME) {
                updateManager.resumePendingInstallIfPermitted()
                updateManager.autoCheckIfDue()
            }
        }
        lifecycleOwner.lifecycle.addObserver(observer)
        onDispose { lifecycleOwner.lifecycle.removeObserver(observer) }
    }

    val pageBg = colors.pageBg
    val surfaceBg = colors.surfaceBg
    val hairline = colors.hairline

    fun isFavoriteTabActive(): Boolean = activeGroupId == null && BUILTIN_CLIPBOARD_TABS[pagerState.currentPage].category == "favorite"

    val actionHandler = remember(context, runtime, preferences, onDownloadRemoteToSaf) {
        ClipboardItemActionHandler(
            context = context,
            scope = scope,
            runtime = runtime,
            preferences = preferences,
            onShowPreview = { previewTarget = it },
            onOpenFileDetails = { fileDetailsTarget = it },
            onDownloadRemoteToSaf = onDownloadRemoteToSaf,
            onConfirmDelete = { deleteConfirmTarget = it },
        )
    }

    fun requestDeleteItem(item: ClipboardListItem) {
        actionHandler.requestDelete(
            item = item,
            deletePolicy = deletePolicy,
            isFavoriteTab = isFavoriteTabActive(),
            deleteConfirm = deleteConfirmEnabled,
            deleteFavConfirm = deleteFavConfirm,
            deletePinConfirm = deletePinConfirm,
            protectedToast = "该条目受删除保护（收藏/置顶保护），可在设置中调整",
        )
    }

    fun handleSaveOrDownload(item: ClipboardListItem) {
        scope.launch {
            if (item.remoteFileState == "available" || item.remoteFileState == "failed") {
                actionHandler.triggerRemoteFileDownload(item)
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
                    extUri != null || file == null || (!file.isFile && !file.isDirectory) -> actionHandler.triggerRemoteFileDownload(item)
                    isMulti -> fileDetailsTarget = entity
                    else -> onSaveFile(file, names.firstOrNull() ?: file.name)
                }
            }
        }
    }

    val cardCallbacks = remember(sortMode, activeGroupId, prefGen, pagerState.currentPage, actionHandler) {
        CardActionCallbacks(
            onTap = { item ->
                // 对齐 EcoPaste ListItemRow：点击文本复制，点击图片/单文件直接打开，点击多文件展开 AndroidFileDetailsDrawer
                if (item.kind == "image" || item.kind == "files") {
                    actionHandler.openExternal(item)
                } else {
                    actionHandler.copyItem(item, successToast = "已复制到剪贴板", failToast = "内容未就绪，长按可查看")
                }
            },
            onLongPress = { actionTarget = it },
            onFavorite = { scope.launch { runtime.toggleFavorite(it.id) } },
            onCopy = { actionHandler.copyItem(it, successToast = "已复制", failToast = "内容尚未下载") },
            onSaveOrDownload = ::handleSaveOrDownload,
            onDelete = ::requestDeleteItem,
            onSyncChannel = { item, channel, action -> actionHandler.handleSyncChannel(item, channel, action) },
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

            val lanOnline = onlinePeerIds.isNotEmpty()
            val pairedIds = remember(peers) { peers.map { it.deviceId }.toSet() }
            val hasUnpaired = discoveredPeers.any { it.deviceId !in pairedIds }
            LanStatusIconButton(
                lanEnabled = lanEnabledPref,
                lanOnline = lanOnline,
                hasUnpaired = hasUnpaired,
                colors = colors,
                onClick = { syncSheetTab = "lan" },
            )
            CloudStatusIconButton(
                hubConfigured = hubConfigured,
                hubConnectionState = hubConnectionState,
                colors = colors,
                onClick = { syncSheetTab = "hub" },
            )
            // 传输中心图标（仅订阅去重后的徽标计数，避免大文件传输期间触发整屏 30fps 重组）
            val activeTransfers = transferBadge.activeCount
            val failedTransfers = transferBadge.failedCount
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
                        StatusDotBadge(
                            if (failedTransfers > 0) colors.danger else colors.primary,
                            modifier = Modifier.align(Alignment.TopEnd),
                        )
                    }
                }
            }
            // ⋮ 更多菜单
            Box {
                IconButton(onClick = { showMoreMenu = true }, modifier = Modifier.size(38.dp)) {
                    Box(contentAlignment = Alignment.Center) {
                        Icon(LucideIcons.MoreVertical, contentDescription = "更多", tint = MaterialTheme.colorScheme.onSurfaceVariant, modifier = Modifier.size(16.dp))
                        if (updateState.available != null) {
                            StatusDotBadge(colors.primary, modifier = Modifier.align(Alignment.TopEnd))
                        }
                    }
                }
                DropdownMenu(expanded = showMoreMenu, onDismissRequest = { showMoreMenu = false }) {
                    updateState.available?.let { rel ->
                        DropdownMenuItem(
                            leadingIcon = { Icon(LucideIcons.Download, null, tint = colors.primary) },
                            text = {
                                Text(
                                    if (updateState.isReadyToInstall) "立即安装 v${rel.versionName}" else "发现新版本 v${rel.versionName}",
                                    color = colors.primary,
                                    fontWeight = FontWeight.SemiBold,
                                )
                            },
                            onClick = {
                                showMoreMenu = false
                                if (updateState.isReadyToInstall) updateManager.downloadAndInstall()
                                else openSettings(SettingsDetail.ABOUT)
                            },
                        )
                        HorizontalDivider()
                    }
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

        // 非打断式新版本轻横幅（Wi-Fi 自动预下载完成后点击即可秒装）
        val bannerRelease = updateState.available
        if (bannerRelease != null && dismissedUpdateVersion != bannerRelease.versionName) {
            Surface(
                shape = RoundedCornerShape(12.dp),
                color = colors.primary.copy(alpha = 0.09f),
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(horizontal = 12.dp, vertical = 4.dp)
                    .border(0.6.dp, colors.primary.copy(alpha = 0.25f), RoundedCornerShape(12.dp)),
            ) {
                Column(modifier = Modifier.padding(horizontal = 12.dp, vertical = 8.dp), verticalArrangement = Arrangement.spacedBy(5.dp)) {
                    Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        Icon(LucideIcons.Download, null, tint = colors.primary, modifier = Modifier.size(15.dp))
                        Column(modifier = Modifier.weight(1f)) {
                            val speedSuffix = formatUpdateSpeed(updateState.speedBytesPerSec).let { if (it.isNotEmpty()) " · $it" else "" }
                            Text(
                                text = when {
                                    updateState.isReadyToInstall -> "新版本 v${bannerRelease.versionName} 已就绪"
                                    updateState.progress != null -> "正在下载 v${bannerRelease.versionName}… ${(updateState.progress!! * 100f).toInt()}%$speedSuffix"
                                    else -> "发现新版本 v${bannerRelease.versionName}"
                                },
                                fontSize = 12.5.sp,
                                fontWeight = FontWeight.SemiBold,
                                color = colors.primary,
                            )
                            if (bannerRelease.notes.isNotBlank()) {
                                Text(
                                    text = bannerRelease.notes.lineSequence().firstOrNull().orEmpty(),
                                    fontSize = 11.sp,
                                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                                    maxLines = 1,
                                    overflow = TextOverflow.Ellipsis,
                                )
                            }
                        }
                        if (updateState.progress == null) {
                            TextButton(
                                onClick = { updateManager.downloadAndInstall() },
                                contentPadding = PaddingValues(horizontal = 8.dp, vertical = 0.dp),
                                modifier = Modifier.height(28.dp),
                            ) {
                                Text(if (updateState.isReadyToInstall) "立即安装" else "更新", fontSize = 12.sp, fontWeight = FontWeight.SemiBold)
                            }
                        } else {
                            TextButton(
                                onClick = { updateManager.cancelDownload() },
                                contentPadding = PaddingValues(horizontal = 8.dp, vertical = 0.dp),
                                modifier = Modifier.height(28.dp),
                            ) {
                                Text("取消", fontSize = 12.sp, fontWeight = FontWeight.SemiBold)
                            }
                        }
                        IconButton(
                            onClick = { dismissedUpdateVersion = bannerRelease.versionName },
                            modifier = Modifier.size(24.dp),
                        ) {
                            Icon(LucideIcons.X, contentDescription = "关闭提示", tint = MaterialTheme.colorScheme.onSurfaceVariant, modifier = Modifier.size(13.dp))
                        }
                    }
                    updateState.progress?.let { pct ->
                        LinearProgressIndicator(
                            progress = { pct },
                            modifier = Modifier.fillMaxWidth().height(3.dp).clip(CircleShape),
                            color = colors.primary,
                        )
                    }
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

        // 3. 横向分类胶囊滑块（与悬浮面板共用 CategoryTabsBar）
        CategoryTabsBar(
            listState = categoryRowState,
            currentPage = pagerState.currentPage,
            activeGroupId = activeGroupId,
            visibleGroups = visibleGroups,
            surfaceBg = surfaceBg,
            onSelectBuiltinTab = { idx ->
                activeGroupId = null
                scope.launch { pagerState.animateScrollToPage(idx) }
            },
            onSelectGroup = { activeGroupId = it },
        )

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
                onListReady = onHomeListReady,
            )
        } else {
            HorizontalPager(
                state = pagerState,
                modifier = Modifier.weight(1f).fillMaxWidth(),
            ) { pageIndex ->
                val tab = BUILTIN_CLIPBOARD_TABS[pageIndex]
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
                    onListReady = if (pageIndex == pagerState.currentPage) onHomeListReady else ({}),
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
                ClipboardItemActionsContent(
                    target = target,
                    isOverlay = false,
                    onPreview = { actionTarget = null; scope.launch { previewTarget = runtime.item(target.id) } },
                    onPrimaryAction = {
                        actionTarget = null
                        actionHandler.copyItem(target, mode = ClipboardPasteMode.NORMAL, successToast = "已复制", failToast = "内容未就绪")
                    },
                    onShare = { actionTarget = null; actionHandler.shareExternal(target) },
                    onPlainTextAction = {
                        actionTarget = null
                        actionHandler.copyItem(target, mode = ClipboardPasteMode.PLAIN_TEXT, successToast = "已复制纯文本")
                    },
                    onOpenFileDetails = { actionTarget = null; scope.launch { fileDetailsTarget = runtime.item(target.id) } },
                    onPathAction = {
                        actionTarget = null
                        actionHandler.copyItem(target, mode = ClipboardPasteMode.PATH, successToast = "已复制路径")
                    },
                    onOpenExternal = { actionTarget = null; actionHandler.openExternal(target) },
                    onSaveOrDownload = { actionTarget = null; handleSaveOrDownload(target) },
                    onTogglePinned = { actionTarget = null; scope.launch { runtime.togglePinned(target.id) } },
                    onEditNote = { actionTarget = null; noteDraft = target.note.orEmpty(); noteTarget = target },
                    onAssignGroup = { actionTarget = null; assignGroupTarget = target },
                    onDelete = { actionTarget = null; requestDeleteItem(target) },
                )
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
        ConfirmActionDialog(
            title = "确认删除记录？",
            message = deleteConfirmPreview(target, redactSecrets),
            confirmText = "删除",
            confirmColor = colors.danger,
            onConfirm = {
                deleteConfirmTarget = null
                actionHandler.confirmDeleteNow(target, isFavoriteTabActive())
            },
            onDismiss = { deleteConfirmTarget = null },
        )
    }

    // 清空历史确认弹窗
    if (showClearConfirm) {
        val favOnly = isFavoriteTabActive()
        ConfirmActionDialog(
            title = if (favOnly) "确认清空收藏历史？" else "确认清空普通历史？",
            message = if (favOnly) "仅清除未置顶的收藏记录。" else "收藏与置顶项会自动保留。",
            confirmText = "清空",
            confirmColor = colors.danger,
            onConfirm = {
                showClearConfirm = false
                scope.launch {
                    runtime.clearHistory(favOnly)
                    Toast.makeText(context, "已清空历史记录", Toast.LENGTH_SHORT).show()
                }
            },
            onDismiss = { showClearConfirm = false },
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
                ClipboardItemPreviewBody(
                    entity = entity,
                    filesDir = context.filesDir,
                    redactSecrets = redactSecrets,
                    previewRevealed = previewRevealed,
                    showRawHtml = showRawHtml,
                    onOpenImage = { file ->
                        val ext = file.extension.ifBlank { "png" }
                        val (_, msg) = SafFileHelper.openLocalFile(context, file, "PurePaste-${entity.id.take(8)}.$ext")
                        Toast.makeText(context, msg, Toast.LENGTH_SHORT).show()
                    },
                    onShareImage = { file ->
                        scope.launch {
                            val ext = file.extension.ifBlank { "png" }
                            val (ok, msg) = SafFileHelper.shareLocalFile(context, file, "PurePaste-${entity.id.take(8)}.$ext")
                            if (!ok) Toast.makeText(context, msg, Toast.LENGTH_SHORT).show()
                        }
                    },
                    onSaveImage = { file ->
                        val ext = file.extension.ifBlank { "png" }
                        onSaveFile(file, "PurePaste-${entity.id.take(8)}.$ext")
                    },
                    onOpenFileList = { previewTarget = null; fileDetailsTarget = entity },
                    onShareText = {
                        val (ok, msg) = SafFileHelper.shareText(context, entity.content)
                        if (!ok) Toast.makeText(context, msg, Toast.LENGTH_SHORT).show()
                    },
                )
                Spacer(Modifier.height(16.dp))
            }
        }
    }

    // 编辑备注弹窗
    noteTarget?.let { target ->
        AlertDialog(
            onDismissRequest = { noteTarget = null },
            title = { Text("编辑备注") },
            text = { NoteEditorField(value = noteDraft, onValueChange = { noteDraft = it }) },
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
                GroupPickerContent(groups = groups) { groupId ->
                    assignGroupTarget = null
                    scope.launch { runtime.assignGroup(target.id, groupId) }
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
                    compareByDescending<SyncPeerEntity> { it.deviceId.lowercase() in onlinePeerIds }
                        .thenBy { it.deviceName.lowercase() },
                )
            }
            val onlineCount = remember(peers, onlinePeerIds) {
                peers.count { it.deviceId.lowercase() in onlinePeerIds }
            }
            val cloudState = rememberCloudSnapshotState(runtime, hubConfigured)

            LaunchedEffect(activeTab, hubConfigured) {
                if (activeTab == "hub" && hubConfigured) cloudState.load(append = false)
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
                                hubConnectionState == HubConnectionState.CONNECTED -> colors.success
                                hubConnectionState == HubConnectionState.CONNECTING -> colors.primary
                                else -> colors.warning
                            }
                        },
                        title = if (activeTab == "lan") "局域网同步" else "云端同步",
                        subtitle = if (activeTab == "lan") {
                            "在线 $onlineCount / 已配对 ${peers.size} · $spaceTitle"
                        } else {
                            if (hubConfigured) {
                                val hubLabel = when (hubConnectionState) {
                                    HubConnectionState.CONNECTED -> "已连接"
                                    HubConnectionState.CONNECTING -> "连接中"
                                    HubConnectionState.DISCONNECTED -> "重连中"
                                }
                                "$spaceTitle · $hubLabel"
                            } else {
                                "纯局域网模式（未启用云端）"
                            }
                        },
                        extraActions = {
                            if (activeTab == "lan") {
                                TextButton(onClick = {
                                    runtime.refreshLanDiscovery()
                                    Toast.makeText(context, "正在重新扫描局域网设备…", Toast.LENGTH_SHORT).show()
                                }) { Text("扫描", fontSize = 12.sp) }
                            } else if (hubConfigured) {
                                TextButton(onClick = { scope.launch { cloudState.load(append = false) } }) { Text("刷新", fontSize = 12.sp) }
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
                            RoundedBorderCard(surfaceBg = surfaceBg, borderColor = hairline) {
                                DiscoveredPeerRow(
                                    peer = d,
                                    alreadyPaired = d.deviceId in pairedIds,
                                    enabled = !pairingBusy,
                                    colors = colors,
                                    onPair = { syncSheetTab = null; launchPairWithDiscovered(d) },
                                    modifier = Modifier.padding(horizontal = 12.dp, vertical = 10.dp),
                                )
                            }
                        }
                    }

                    if (sortedPeers.isNotEmpty()) {
                        item(key = "lan_peers_title") {
                            Text("配对设备（在线 $onlineCount / 已配对 ${sortedPeers.size}）", fontSize = 12.sp, fontWeight = FontWeight.SemiBold, color = MaterialTheme.colorScheme.onSurfaceVariant)
                        }
                        items(sortedPeers, key = { "peer_${it.deviceId}" }) { peer ->
                            RoundedBorderCard(surfaceBg = surfaceBg, borderColor = hairline) {
                                PairedPeerRow(
                                    deviceName = peer.deviceName,
                                    platform = peer.platform,
                                    lanHost = peer.lanHost,
                                    lanPort = peer.lanPort,
                                    isOnline = peer.deviceId.lowercase() in onlinePeerIds,
                                    colors = colors,
                                    showAddressChip = true,
                                    onCopyAddress = { copyUiTextIgnoringCapture(context, "设备地址", it) },
                                    onReconnect = { scope.launch { runtime.reconnectPeer(peer.deviceId) } },
                                    modifier = Modifier.padding(horizontal = 12.dp, vertical = 10.dp),
                                )
                            }
                        }
                    }

                    if (discoveredPeers.isEmpty() && sortedPeers.isEmpty()) {
                        item(key = "lan_empty") {
                            RoundedBorderCard(surfaceBg = surfaceBg, borderColor = hairline) {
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
                    cloudSyncItems(
                        state = cloudState,
                        runtime = runtime,
                        hubConfigured = hubConfigured,
                        hubConnected = hubConnected,
                        spaceName = spaceTitle,
                        serverVersion = hubServerVersion,
                        redactSecrets = redactSecrets,
                        colors = colors,
                        onCopyUrl = { copyUiTextIgnoringCapture(context, "云端地址", runtime.configuredHubUrl()) },
                        onReconnect = {
                            scope.launch {
                                runtime.reconnectHubOnly()
                                Toast.makeText(context, "已触发云端重连", Toast.LENGTH_SHORT).show()
                            }
                        },
                        onLoadMore = { scope.launch { cloudState.load(append = true) } },
                        onManageHub = { syncSheetTab = null; openSettings(SettingsDetail.SYNC) },
                    )
                }
            }
        }
    }

    // Safari 风格传输中心弹窗（自然分组：进行中 / 传输失败 / 最近完成；仅弹窗打开时订阅完整 transfers 流）
    if (showTransferSheet) {
        ModalBottomSheet(onDismissRequest = { showTransferSheet = false }) {
            val transfers by runtime.transfers.collectAsState()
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
                        if (completedList.isNotEmpty() || failedList.isNotEmpty()) {
                            TextButton(onClick = {
                                scope.launch {
                                    val cleared = runtime.clearFinishedTransfers()
                                    if (cleared > 0) Toast.makeText(context, "已清理 $cleared 条记录", Toast.LENGTH_SHORT).show()
                                }
                            }) { Text("清理记录", fontSize = 12.sp) }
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
                    TransferGroupSection("进行中 (${activeList.size})", activeList, MaterialTheme.colorScheme.onSurfaceVariant, labelMap, surfaceBg, hairline,
                        onRetry = { scope.launch { runtime.retryTransfer(it) } },
                        onCancel = { scope.launch { runtime.cancelTransfer(it) } },
                    )
                    TransferGroupSection("待处理 / 失败 (${failedList.size})", failedList, colors.danger, labelMap, surfaceBg, hairline,
                        onRetry = { scope.launch { runtime.retryTransfer(it) } },
                        onCancel = { scope.launch { runtime.cancelTransfer(it) } },
                    )
                    TransferGroupSection("最近完成 (${completedList.size})", completedList.take(15), MaterialTheme.colorScheme.onSurfaceVariant, labelMap, surfaceBg, hairline,
                        onRetry = {},
                        onCancel = {},
                    )
                }
                Spacer(Modifier.height(16.dp))
            }
        }
    }
}

@Composable
private fun TransferGroupSection(
    title: String,
    tasks: List<LiveTransferState>,
    titleColor: Color,
    labelMap: Map<String, String>,
    surfaceBg: Color,
    hairline: Color,
    onRetry: (String) -> Unit,
    onCancel: (String) -> Unit,
) {
    if (tasks.isEmpty()) return
    Text(title, fontSize = 12.sp, fontWeight = FontWeight.SemiBold, color = titleColor)
    tasks.forEach { task ->
        TransferTaskRow(
            task = task,
            title = labelMap[task.syncKey] ?: "大文件传输",
            surfaceBg = surfaceBg,
            hairline = hairline,
            onRetry = { onRetry(task.transferId) },
            onCancel = { onCancel(task.transferId) },
        )
    }
}
