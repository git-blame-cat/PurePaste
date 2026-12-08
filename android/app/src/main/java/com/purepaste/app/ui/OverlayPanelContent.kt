package com.purepaste.app.ui

import android.content.Intent
import android.widget.Toast
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.detectVerticalDragGestures
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.pager.HorizontalPager
import androidx.compose.foundation.pager.rememberPagerState
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.systemGestureExclusion
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.purepaste.app.MainActivity
import com.purepaste.app.platform.PurePastePreferences
import com.purepaste.app.storage.ClipboardItemEntity
import com.purepaste.app.storage.ClipboardListItem
import com.purepaste.app.storage.ClipboardQuery
import com.purepaste.app.sync.ClipboardPasteMode
import com.purepaste.app.sync.HubConnectionState
import com.purepaste.app.sync.PurePasteRuntime
import kotlinx.coroutines.launch

/**
 * 悬浮窗剪贴板抽屉面板（1:1 对齐 EcoPaste OverlayWindowHelper / OverlayItemRenderer，与主页共用 SharedClipboardCard）：
 * - 默认 FLAG_NOT_FOCUSABLE，点搜索或编辑备注时自动切为可输入态；
 * - 窗内 Box 叠层承接动作菜单/详情预览/备注编辑/分组/合并同步状态，支持 HorizontalPager 滑动与完整分层返回；
 * - 适配手势导航内边距与 systemGestureExclusion，防系统边缘误返回。
 */
@Composable
fun OverlayClipboardPanel(
    runtime: PurePasteRuntime,
    preferences: PurePastePreferences,
    backPressEpoch: Int = 0,
    blurBehindEnabled: Boolean = false,
    onSearchFocusMode: (Boolean) -> Unit = {},
    onResizeDeltaPx: (Float) -> Unit,
    onResizeFinished: () -> Unit = {},
    onDismiss: () -> Unit,
    onPaste: (String, ClipboardPasteMode) -> Unit,
) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    val focusManager = LocalFocusManager.current
    val searchFocusRequester = remember { FocusRequester() }
    val dark = isSystemInDarkTheme()
    val colors = PurePasteColors.current(dark)
    val prefGen by preferences.generation.collectAsState()
    val pairedPeers by runtime.pairedPeers.collectAsState(initial = emptyList())
    val onlinePeerIds by runtime.onlinePeerIds.collectAsState()
    val discoveredPeers by runtime.discoveredPeers.collectAsState()
    val groups by runtime.groups.collectAsState(initial = emptyList())
    val syncState by runtime.syncState.collectAsState(initial = null)
    val hubConnectionState by runtime.hubConnectionState.collectAsState()
    val hubConnected = hubConnectionState == HubConnectionState.CONNECTED
    val hubServerVersion by runtime.hubServerVersion.collectAsState()
    val syncOn = remember(prefGen) { preferences.boolean("sync_enabled", true) }
    val hubConfigured = remember(prefGen) { syncOn && runtime.configuredHubUrl().isNotBlank() }
    val lanEnabled = remember(prefGen) { syncOn && preferences.boolean(PurePastePreferences.LAN_ENABLED, true) }
    val lanOnline = onlinePeerIds.isNotEmpty()

    var keyword by remember { mutableStateOf("") }
    var searchEditing by remember { mutableStateOf(false) }
    var activeGroupId by remember { mutableStateOf<String?>(null) }
    val pagerState = rememberPagerState(initialPage = 0, pageCount = { BUILTIN_CLIPBOARD_TABS.size })
    val chipRowState = rememberLazyListState()

    var actionTarget by remember { mutableStateOf<ClipboardListItem?>(null) }
    var previewTarget by remember { mutableStateOf<ClipboardItemEntity?>(null) }
    var noteTarget by remember { mutableStateOf<ClipboardListItem?>(null) }
    var noteDraft by remember { mutableStateOf("") }
    var assignGroupTarget by remember { mutableStateOf<ClipboardListItem?>(null) }
    var syncSheetTab by remember { mutableStateOf<String?>(null) } // "lan" or "hub"
    var deleteConfirmTarget by remember { mutableStateOf<ClipboardListItem?>(null) }

    val sort = remember(prefGen) { preferences.string(PurePastePreferences.DEFAULT_SORT, "recent") }
    val redactSecrets = remember(prefGen) { preferences.boolean(PurePastePreferences.REDACT_SECRETS, false) }
    val fileLimit = remember(prefGen) { preferences.int(PurePastePreferences.FILE_CARD_LIMIT, 3).coerceIn(1, 5) }
    val deleteConfirm = remember(prefGen) { preferences.boolean(PurePastePreferences.DELETE_CONFIRM, true) }
    val deleteFavConfirm = remember(prefGen) { preferences.boolean(PurePastePreferences.DELETE_FAVORITE_CONFIRM, true) }
    val deletePinConfirm = remember(prefGen) { preferences.boolean(PurePastePreferences.DELETE_PINNED_CONFIRM, true) }
    val deletePolicy = remember(prefGen) { runtime.policy().deletePolicy }
    val visibleGroups = remember(groups) { groups.filter { !it.isHidden } }

    LaunchedEffect(pagerState.currentPage, activeGroupId, visibleGroups) {
        val targetIndex = if (activeGroupId != null) {
            val gIdx = visibleGroups.indexOfFirst { it.id == activeGroupId }
            if (gIdx >= 0) BUILTIN_CLIPBOARD_TABS.size + gIdx else 0
        } else {
            pagerState.currentPage
        }
        chipRowState.animateScrollToItem(targetIndex)
    }

    LaunchedEffect(searchEditing, noteTarget != null) {
        onSearchFocusMode(searchEditing || noteTarget != null)
    }

    // 分层返回关闭（删除确认 -> 动作菜单 -> 分组 -> 备注 -> 详情 -> 同步弹窗 -> 退出搜索 -> 收起抽屉）
    var handledBackEpoch by remember { mutableIntStateOf(backPressEpoch) }
    LaunchedEffect(backPressEpoch) {
        if (backPressEpoch <= handledBackEpoch) return@LaunchedEffect
        handledBackEpoch = backPressEpoch
        when {
            deleteConfirmTarget != null -> deleteConfirmTarget = null
            actionTarget != null -> actionTarget = null
            assignGroupTarget != null -> assignGroupTarget = null
            noteTarget != null -> noteTarget = null
            previewTarget != null -> previewTarget = null
            syncSheetTab != null -> syncSheetTab = null
            searchEditing || keyword.isNotEmpty() -> {
                keyword = ""
                searchEditing = false
                focusManager.clearFocus()
            }
            else -> onDismiss()
        }
    }

    fun isFavoriteTabActive(): Boolean = activeGroupId == null && BUILTIN_CLIPBOARD_TABS[pagerState.currentPage].category == "favorite"

    val actionHandler = remember(context, runtime, preferences) {
        ClipboardItemActionHandler(
            context = context,
            scope = scope,
            runtime = runtime,
            preferences = preferences,
            onBeforeExternalActivity = onDismiss,
            onShowPreview = { previewTarget = it },
            onConfirmDelete = { deleteConfirmTarget = it },
        )
    }

    fun requestDelete(target: ClipboardListItem) {
        actionHandler.requestDelete(
            item = target,
            deletePolicy = deletePolicy,
            isFavoriteTab = isFavoriteTabActive(),
            deleteConfirm = deleteConfirm,
            deleteFavConfirm = deleteFavConfirm,
            deletePinConfirm = deletePinConfirm,
        )
    }

    val panelBg = when {
        dark && blurBehindEnabled -> Color(0xD8121212)
        dark -> Color(0xF8121212)
        blurBehindEnabled -> Color(0xD0F2F2F7)
        else -> Color(0xF8F2F2F7)
    }
    val surfaceBg = colors.surfaceBg
    val sheetSurfaceBg = colors.elevatedSurfaceBg

    val cardCallbacks = remember(prefGen, activeGroupId, pagerState.currentPage, actionHandler) {
        CardActionCallbacks(
            onTap = {
                val mode = when {
                    it.kind == "files" && preferences.boolean(PurePastePreferences.PASTE_FILES_AS_PATH, false) -> ClipboardPasteMode.PATH
                    it.kind == "text" && preferences.boolean(PurePastePreferences.PASTE_PLAIN, false) -> ClipboardPasteMode.PLAIN_TEXT
                    else -> ClipboardPasteMode.NORMAL
                }
                onPaste(it.id, mode)
            },
            onLongPress = { actionTarget = it },
            onFavorite = { scope.launch { runtime.toggleFavorite(it.id) } },
            onCopy = { actionHandler.copyItem(it) },
            onSaveOrDownload = { target ->
                if (target.isRemoteBlobUnready) {
                    scope.launch { actionHandler.triggerRemoteFileDownload(target) }
                } else {
                    Toast.makeText(context, "请在主界面另存为", Toast.LENGTH_SHORT).show()
                }
            },
            onDelete = ::requestDelete,
            onSyncChannel = { target, ch, action -> actionHandler.handleSyncChannel(target, ch, action) },
            onCancelTransfer = { target ->
                scope.launch { runtime.cancelActiveTransferForItem(target.syncKey) }
            },
        )
    }

    Box(
        modifier = Modifier
            .fillMaxSize()
            .clip(RoundedCornerShape(topStart = 16.dp, topEnd = 16.dp))
            .background(panelBg)
            .navigationBarsPadding()
            .imePadding(),
    ) {
        Column(modifier = Modifier.fillMaxSize()) {
            // 顶部拖拽调高条
            Box(
                modifier = Modifier
                    .fillMaxWidth()
                    .pointerInput(Unit) {
                        detectVerticalDragGestures(
                            onDragEnd = { onResizeFinished() },
                            onDragCancel = { onResizeFinished() },
                        ) { _, dragAmount -> onResizeDeltaPx(dragAmount) }
                    }
                    .padding(top = 7.dp, bottom = 3.dp),
                contentAlignment = Alignment.Center,
            ) {
                Box(
                    modifier = Modifier
                        .width(36.dp)
                        .height(3.5.dp)
                        .background(MaterialTheme.colorScheme.onSurfaceVariant.copy(alpha = 0.36f), CircleShape),
                )
            }

            // 顶栏（对齐 EcoPaste：[搜索框] [LAN] [Cloud]，不加冗余关闭按钮）
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(horizontal = 12.dp, vertical = 4.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(4.dp),
            ) {
                Row(
                    modifier = Modifier
                        .weight(1f)
                        .height(36.dp)
                        .clip(RoundedCornerShape(12.dp))
                        .background(surfaceBg)
                        .clickable {
                            searchEditing = true
                            onSearchFocusMode(true)
                            searchFocusRequester.requestFocus()
                        }
                        .padding(horizontal = 10.dp),
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    Icon(LucideIcons.Search, null, tint = MaterialTheme.colorScheme.onSurfaceVariant.copy(alpha = 0.7f), modifier = Modifier.size(16.dp))
                    Spacer(Modifier.width(7.dp))
                    Box(modifier = Modifier.weight(1f)) {
                        if (keyword.isEmpty()) {
                            Text("搜索剪贴板历史…", fontSize = 13.sp, color = MaterialTheme.colorScheme.onSurfaceVariant.copy(alpha = 0.7f))
                        }
                        BasicTextField(
                            value = keyword,
                            onValueChange = { keyword = it },
                            singleLine = true,
                            textStyle = TextStyle(fontSize = 13.sp, color = MaterialTheme.colorScheme.onSurface),
                            cursorBrush = SolidColor(colors.primary),
                            modifier = Modifier
                                .fillMaxWidth()
                                .focusRequester(searchFocusRequester)
                                .onFocusChanged { searchEditing = it.isFocused },
                        )
                    }
                    if (keyword.isNotEmpty() || searchEditing) {
                        Icon(
                            LucideIcons.CircleX,
                            contentDescription = "结束搜索",
                            tint = MaterialTheme.colorScheme.onSurfaceVariant,
                            modifier = Modifier.size(15.dp).clickable {
                                keyword = ""
                                searchEditing = false
                                focusManager.clearFocus()
                            },
                        )
                    }
                }
                val pairedIds = remember(pairedPeers) { pairedPeers.map { it.deviceId }.toSet() }
                val hasUnpaired = discoveredPeers.any { it.deviceId !in pairedIds }
                LanStatusIconButton(
                    lanEnabled = lanEnabled,
                    lanOnline = lanOnline,
                    hasUnpaired = hasUnpaired,
                    colors = colors,
                    size = 36.dp,
                    onClick = { syncSheetTab = "lan" },
                )
                CloudStatusIconButton(
                    hubConfigured = hubConfigured,
                    hubConnectionState = hubConnectionState,
                    colors = colors,
                    size = 36.dp,
                    onClick = { syncSheetTab = "hub" },
                )
            }

            // 分类胶囊滑块（与主页共用 CategoryTabsBar + 自定义分组色点 + 自动居中滚动）
            CategoryTabsBar(
                listState = chipRowState,
                currentPage = pagerState.currentPage,
                activeGroupId = activeGroupId,
                visibleGroups = visibleGroups,
                surfaceBg = surfaceBg,
                verticalPadding = 5.dp,
                modifier = Modifier.systemGestureExclusion(),
                onSelectBuiltinTab = { idx ->
                    activeGroupId = null
                    scope.launch { pagerState.animateScrollToPage(idx) }
                },
                onSelectGroup = { activeGroupId = it },
            )

            // 内容列表（与主页共用 ClipboardCardListPage）
            if (activeGroupId != null) {
                val query = remember(keyword, activeGroupId, sort) {
                    ClipboardQuery(keyword = keyword, groupId = activeGroupId, sort = sort)
                }
                ClipboardCardListPage(
                    runtime = runtime,
                    query = query,
                    redactSecrets = redactSecrets,
                    fileLimit = fileLimit,
                    deletePolicy = deletePolicy,
                    isFavoriteTab = false,
                    callbacks = cardCallbacks,
                    compact = true,
                    modifier = Modifier.weight(1f).fillMaxWidth().systemGestureExclusion(),
                )
            } else {
                HorizontalPager(
                    state = pagerState,
                    modifier = Modifier.weight(1f).fillMaxWidth().systemGestureExclusion(),
                ) { pageIndex ->
                    val tabCategory = BUILTIN_CLIPBOARD_TABS[pageIndex].category
                    val query = remember(keyword, tabCategory, sort) {
                        ClipboardQuery(keyword = keyword, category = tabCategory ?: "all", sort = sort)
                    }
                    ClipboardCardListPage(
                        runtime = runtime,
                        query = query,
                        redactSecrets = redactSecrets,
                        fileLimit = fileLimit,
                        deletePolicy = deletePolicy,
                        isFavoriteTab = tabCategory == "favorite",
                        callbacks = cardCallbacks,
                        compact = true,
                        modifier = Modifier.fillMaxSize(),
                    )
                }
            }
        }

        // 1. 窗内长按动作菜单叠层
        actionTarget?.let { target ->
            OverlayScrimSheet(surfaceBg = sheetSurfaceBg, bottomSheet = true, onDismiss = { actionTarget = null }) {
                Text(itemTypeLabel(target.kind, target.subKind), fontSize = 15.sp, fontWeight = FontWeight.Bold, modifier = Modifier.padding(bottom = 6.dp))
                ClipboardItemActionsContent(
                    target = target,
                    isOverlay = true,
                    onPreview = { actionTarget = null; scope.launch { previewTarget = runtime.item(target.id) } },
                    onPrimaryAction = { actionTarget = null; onPaste(target.id, ClipboardPasteMode.NORMAL) },
                    onShare = { actionTarget = null; actionHandler.shareExternal(target) },
                    onPlainTextAction = { actionTarget = null; onPaste(target.id, ClipboardPasteMode.PLAIN_TEXT) },
                    onPathAction = { actionTarget = null; onPaste(target.id, ClipboardPasteMode.PATH) },
                    onOpenExternal = { actionTarget = null; actionHandler.openExternal(target, openImagesInSystemViewer = false) },
                    onTogglePinned = { actionTarget = null; scope.launch { runtime.togglePinned(target.id) } },
                    onEditNote = { actionTarget = null; noteDraft = target.note.orEmpty(); noteTarget = target },
                    onAssignGroup = { actionTarget = null; assignGroupTarget = target },
                    onDelete = { actionTarget = null; requestDelete(target) },
                )
            }
        }

        // 2. 窗内移入分组叠层
        assignGroupTarget?.let { target ->
            OverlayScrimSheet(surfaceBg = sheetSurfaceBg, bottomSheet = true, onDismiss = { assignGroupTarget = null }) {
                Text("选择分组", fontSize = 15.sp, fontWeight = FontWeight.Bold, modifier = Modifier.padding(bottom = 6.dp))
                GroupPickerContent(groups = groups) { groupId ->
                    assignGroupTarget = null
                    scope.launch { runtime.assignGroup(target.id, groupId) }
                }
            }
        }

        // 3. 窗内合并同步状态叠层（[局域网 | 云端] 一键切换）
        syncSheetTab?.let { activeTab ->
            OverlayScrimSheet(
                surfaceBg = sheetSurfaceBg,
                bottomSheet = true,
                verticalSpacing = 10.dp,
                onDismiss = { syncSheetTab = null },
            ) {
                Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    SegmentedSyncTabs(
                        active = activeTab,
                        onSelect = { syncSheetTab = it },
                        modifier = Modifier.weight(1f),
                    )
                    IconButton(onClick = { syncSheetTab = null }, modifier = Modifier.size(30.dp)) {
                        Icon(LucideIcons.X, contentDescription = "关闭", modifier = Modifier.size(18.dp))
                    }
                }
                val spaceTitle = syncState?.spaceName?.trim()?.ifEmpty { "我的同步空间" } ?: "我的同步空间"
                if (activeTab == "lan") {
                    val pairedIds = pairedPeers.map { it.deviceId }.toSet()
                    val unpairedCount = discoveredPeers.count { it.deviceId !in pairedIds }
                    Row(verticalAlignment = Alignment.CenterVertically) {
                        Column(modifier = Modifier.weight(1f)) {
                            Text("已配对设备 (${pairedPeers.size})", fontSize = 13.sp, fontWeight = FontWeight.SemiBold)
                            Text(spaceTitle, fontSize = 11.sp, color = MaterialTheme.colorScheme.onSurfaceVariant)
                        }
                        TextButton(onClick = {
                            runtime.refreshLanDiscovery()
                            Toast.makeText(context, "正在重新扫描局域网设备…", Toast.LENGTH_SHORT).show()
                        }) { Text("刷新扫描", fontSize = 12.sp) }
                    }
                    if (pairedPeers.isEmpty()) {
                        val hint = if (unpairedCount > 0) {
                            "暂未配对设备（附近发现 $unpairedCount 台未配对设备），请在主界面完成配对"
                        } else {
                            "暂未配对设备，请确认两端连在同一 Wi-Fi 并在主界面完成配对"
                        }
                        Text(hint, fontSize = 12.5.sp, color = MaterialTheme.colorScheme.onSurfaceVariant)
                    } else {
                        pairedPeers.forEach { peer ->
                            PairedPeerRow(
                                deviceName = peer.deviceName,
                                platform = peer.platform,
                                lanHost = peer.lanHost,
                                lanPort = peer.lanPort,
                                isOnline = peer.deviceId.lowercase() in onlinePeerIds,
                                colors = colors,
                                onCopyAddress = { copyUiTextIgnoringCapture(context, "设备地址", it) },
                                onReconnect = { scope.launch { runtime.reconnectPeer(peer.deviceId) } },
                            )
                        }
                    }
                } else {
                    if (!hubConfigured) {
                        Text(
                            text = "当前为纯局域网模式，未启用云端同步",
                            fontSize = 13.sp,
                            color = MaterialTheme.colorScheme.onSurfaceVariant,
                        )
                    } else {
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
                }
                FilledTonalButton(
                    onClick = {
                        val targetRoute = if (activeTab == "hub") MainActivity.ROUTE_CLOUD else MainActivity.ROUTE_SYNC
                        syncSheetTab = null
                        onDismiss()
                        val intent = Intent(context, MainActivity::class.java)
                            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP)
                            .putExtra(MainActivity.EXTRA_OPEN_ROUTE, targetRoute)
                        runCatching { context.startActivity(intent) }
                    },
                    shape = CircleShape,
                    modifier = Modifier.fillMaxWidth().height(38.dp),
                ) {
                    Text(
                        text = if (activeTab == "hub") "前往主界面查看云端记录与设备" else "打开完整多端同步管理",
                        fontSize = 12.5.sp,
                        fontWeight = FontWeight.Medium,
                    )
                }
            }
        }

        // 4. 窗内完整预览叠层
        previewTarget?.let { entity ->
            var previewRevealed by remember(entity.id) { mutableStateOf(false) }
            OverlayScrimSheet(
                surfaceBg = sheetSurfaceBg,
                bottomSheet = false,
                outerPadding = 16.dp,
                verticalSpacing = 10.dp,
                onDismiss = { previewTarget = null },
            ) {
                Row(verticalAlignment = Alignment.CenterVertically) {
                    Text("${itemTypeLabel(entity.kind, entity.subKind)} 预览", fontSize = 15.sp, fontWeight = FontWeight.Bold, modifier = Modifier.weight(1f))
                    if (entity.isSensitive && redactSecrets) {
                        TextButton(onClick = { previewRevealed = !previewRevealed }) {
                            Text(if (previewRevealed) "隐藏" else "显示原文", fontSize = 12.sp)
                        }
                    }
                    TextButton(onClick = {
                        scope.launch {
                            val ok = runtime.copyItem(entity.id, ClipboardPasteMode.NORMAL)
                            Toast.makeText(context, if (ok) "已复制" else "内容未就绪", Toast.LENGTH_SHORT).show()
                        }
                    }) { Text("复制", fontSize = 12.sp) }
                    TextButton(onClick = { previewTarget = null }) { Text("关闭", fontSize = 12.sp) }
                }
                ClipboardItemPreviewBody(
                    entity = entity,
                    filesDir = context.filesDir,
                    redactSecrets = redactSecrets,
                    previewRevealed = previewRevealed,
                    showRawHtml = false,
                    imageMaxHeight = 260.dp,
                )
            }
        }

        // 5. 窗内删除二次确认叠层（敏感内容强制脱敏）
        deleteConfirmTarget?.let { target ->
            OverlayScrimSheet(
                surfaceBg = sheetSurfaceBg,
                bottomSheet = false,
                outerPadding = 24.dp,
                verticalSpacing = 12.dp,
                scrollable = false,
                onDismiss = { deleteConfirmTarget = null },
            ) {
                Text("确认删除该条记录？", fontSize = 15.sp, fontWeight = FontWeight.Bold)
                Text(
                    deleteConfirmPreview(target, redactSecrets, maxLen = 60),
                    fontSize = 12.5.sp,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                    maxLines = 2,
                    overflow = TextOverflow.Ellipsis,
                )
                Row(modifier = Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.End) {
                    TextButton(onClick = { deleteConfirmTarget = null }) { Text("取消") }
                    TextButton(onClick = {
                        deleteConfirmTarget = null
                        actionHandler.confirmDeleteNow(target, isFavoriteTabActive())
                    }) { Text("删除", color = Color(0xFFFF3B30)) }
                }
            }
        }

        // 6. 窗内备注编辑叠层
        noteTarget?.let { target ->
            OverlayScrimSheet(
                surfaceBg = sheetSurfaceBg,
                bottomSheet = false,
                outerPadding = 20.dp,
                verticalSpacing = 12.dp,
                scrollable = false,
                onDismiss = { noteTarget = null },
            ) {
                Text("编辑备注", fontSize = 15.sp, fontWeight = FontWeight.Bold)
                NoteEditorField(value = noteDraft, onValueChange = { noteDraft = it }, maxLines = 3)
                Row(modifier = Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.End) {
                    TextButton(onClick = { noteTarget = null }) { Text("取消") }
                    Spacer(Modifier.width(8.dp))
                    Button(onClick = {
                        val text = noteDraft.trim().ifEmpty { null }
                        noteTarget = null
                        scope.launch { runtime.updateNote(target.id, text) }
                    }) { Text("保存") }
                }
            }
        }
    }
}

/** 悬浮窗内部半透明遮罩弹层壳（底部抽屉 / 居中对话框统一复用，替代系统 Dialog 以兼容 TYPE_APPLICATION_OVERLAY）。 */
@Composable
private fun OverlayScrimSheet(
    surfaceBg: Color,
    bottomSheet: Boolean,
    outerPadding: Dp = 0.dp,
    verticalSpacing: Dp = 2.dp,
    scrollable: Boolean = true,
    onDismiss: () -> Unit,
    content: @Composable ColumnScope.() -> Unit,
) {
    val shape = if (bottomSheet) RoundedCornerShape(topStart = 20.dp, topEnd = 20.dp) else RoundedCornerShape(18.dp)
    Box(
        modifier = Modifier
            .fillMaxSize()
            .background(Color.Black.copy(alpha = if (bottomSheet) 0.36f else 0.42f))
            .clickable(onClick = onDismiss),
        contentAlignment = if (bottomSheet) Alignment.BottomCenter else Alignment.Center,
    ) {
        Surface(
            shape = shape,
            color = surfaceBg,
            modifier = Modifier
                .fillMaxWidth()
                .then(if (outerPadding > 0.dp) Modifier.padding(outerPadding) else Modifier)
                .clickable(enabled = false) {},
        ) {
            Column(
                modifier = Modifier
                    .padding(16.dp)
                    .then(if (scrollable) Modifier.verticalScroll(rememberScrollState()) else Modifier),
                verticalArrangement = Arrangement.spacedBy(verticalSpacing),
                content = content,
            )
        }
    }
}

@Composable
internal fun SegmentedSyncTabs(
    active: String,
    onSelect: (String) -> Unit,
    modifier: Modifier = Modifier,
) {
    val dark = isSystemInDarkTheme()
    val trackBg = if (dark) Color(0xFF2C2C2E) else Color(0xFFE5E5EA)
    val thumbBg = if (dark) Color(0xFF3A3A3C) else Color.White
    Row(
        modifier = modifier
            .clip(RoundedCornerShape(10.dp))
            .background(trackBg)
            .padding(3.dp),
        horizontalArrangement = Arrangement.spacedBy(3.dp),
    ) {
        listOf("lan" to "局域网", "hub" to "云端同步").forEach { (key, label) ->
            val selected = active == key
            Box(
                modifier = Modifier
                    .weight(1f)
                    .clip(RoundedCornerShape(8.dp))
                    .background(if (selected) thumbBg else Color.Transparent)
                    .clickable { onSelect(key) }
                    .padding(vertical = 6.dp),
                contentAlignment = Alignment.Center,
            ) {
                Text(
                    text = label,
                    fontSize = 12.5.sp,
                    fontWeight = if (selected) FontWeight.SemiBold else FontWeight.Medium,
                    color = if (selected) MaterialTheme.colorScheme.onSurface else MaterialTheme.colorScheme.onSurfaceVariant,
                )
            }
        }
    }
}
