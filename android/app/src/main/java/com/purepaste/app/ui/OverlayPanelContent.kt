package com.purepaste.app.ui

import android.content.Intent
import android.net.Uri
import android.widget.Toast
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.detectVerticalDragGestures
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
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.purepaste.app.MainActivity
import com.purepaste.app.platform.PurePastePreferences
import com.purepaste.app.platform.SafFileHelper
import com.purepaste.app.storage.ClipboardItemEntity
import com.purepaste.app.storage.ClipboardListItem
import com.purepaste.app.storage.ClipboardQuery
import com.purepaste.app.storage.DeletePolicy
import com.purepaste.app.sync.ClipboardPasteMode
import com.purepaste.app.sync.HubConnectionState
import com.purepaste.app.sync.PurePasteRuntime
import kotlinx.coroutines.launch
import java.io.File

private val OVERLAY_TABS = listOf(
    Triple(null, "全部", LucideIcons.History),
    Triple("favorite", "收藏", LucideIcons.StarFilled),
    Triple("text", "文本", LucideIcons.FileText),
    Triple("image", "图片", LucideIcons.Image),
    Triple("files", "文件", LucideIcons.Folder),
)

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
    val pagerState = rememberPagerState(initialPage = 0, pageCount = { OVERLAY_TABS.size })
    val chipRowState = rememberLazyListState()

    var actionTarget by remember { mutableStateOf<ClipboardListItem?>(null) }
    var previewTarget by remember { mutableStateOf<ClipboardItemEntity?>(null) }
    var noteTarget by remember { mutableStateOf<ClipboardListItem?>(null) }
    var noteDraft by remember { mutableStateOf("") }
    var assignGroupTarget by remember { mutableStateOf<ClipboardListItem?>(null) }
    var syncSheetTab by remember { mutableStateOf<String?>(null) } // "lan" or "hub"
    var deleteConfirmTarget by remember { mutableStateOf<ClipboardListItem?>(null) }

    val sort = remember(prefGen) { preferences.string(PurePastePreferences.DEFAULT_SORT, "recent") }
    val redactSecrets = remember(prefGen) { preferences.boolean(PurePastePreferences.REDACT_SECRETS, true) }
    val fileLimit = remember(prefGen) { preferences.int(PurePastePreferences.FILE_CARD_LIMIT, 3).coerceIn(1, 5) }
    val deleteConfirm = remember(prefGen) { preferences.boolean(PurePastePreferences.DELETE_CONFIRM, true) }
    val deleteFavConfirm = remember(prefGen) { preferences.boolean(PurePastePreferences.DELETE_FAVORITE_CONFIRM, true) }
    val deletePinConfirm = remember(prefGen) { preferences.boolean(PurePastePreferences.DELETE_PINNED_CONFIRM, true) }
    val deletePolicy = remember(prefGen) { runtime.policy().deletePolicy }
    val visibleGroups = remember(groups) { groups.filter { !it.isHidden } }

    LaunchedEffect(pagerState.currentPage, activeGroupId, visibleGroups) {
        val targetIndex = if (activeGroupId != null) {
            val gIdx = visibleGroups.indexOfFirst { it.id == activeGroupId }
            if (gIdx >= 0) OVERLAY_TABS.size + gIdx else 0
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

    fun isFavoriteTabActive(): Boolean = activeGroupId == null && OVERLAY_TABS[pagerState.currentPage].first == "favorite"

    fun requestDelete(target: ClipboardListItem) {
        val isFavTab = isFavoriteTabActive()
        if (!deletePolicy.canDelete(target, isFavTab)) {
            Toast.makeText(context, "受删除保护限制，无法删除此条目", Toast.LENGTH_SHORT).show()
            return
        }
        val needsConfirm = deleteConfirm || (target.isFavorite && deleteFavConfirm) || (target.isPinned && deletePinConfirm)
        if (needsConfirm) {
            deleteConfirmTarget = target
        } else {
            scope.launch {
                val ok = runtime.deleteItem(target, isFavTab)
                if (!ok) Toast.makeText(context, "受删除保护限制，无法删除此条目", Toast.LENGTH_SHORT).show()
            }
        }
    }

    fun openExternal(target: ClipboardListItem) {
        scope.launch {
            val entity = runtime.item(target.id) ?: return@launch
            when {
                entity.subKind == "url" -> {
                    val raw = entity.content.trim()
                    val url = if (raw.startsWith("http://", true) || raw.startsWith("https://", true)) raw else "https://$raw"
                    onDismiss()
                    runCatching {
                        context.startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(url)).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
                    }
                }
                entity.subKind == "email" -> {
                    onDismiss()
                    runCatching {
                        context.startActivity(Intent(Intent.ACTION_SENDTO, Uri.parse("mailto:${entity.content.trim()}")).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
                    }
                }
                entity.kind == "files" -> {
                    val info = runtime.localContentInfo(entity.syncKey)
                    val extUri = info?.externalUri
                    if (extUri != null) {
                        val name = parseFileSummaryNames(entity.content).firstOrNull() ?: entity.summary.orEmpty().ifBlank { "file" }
                        onDismiss()
                        val (_, msg) = SafFileHelper.openExternalUri(context, extUri, name, isTree = info.isExternalTree)
                        Toast.makeText(context, msg, Toast.LENGTH_SHORT).show()
                        return@launch
                    }
                    val file = info?.file
                    val single = when {
                        file == null -> null
                        file.isFile -> file
                        file.isDirectory -> file.walkTopDown().firstOrNull(File::isFile)
                        else -> null
                    }
                    if (single != null) {
                        val name = parseFileSummaryNames(entity.content).firstOrNull() ?: single.name
                        onDismiss()
                        val (_, msg) = SafFileHelper.openLocalFile(context, single, name)
                        Toast.makeText(context, msg, Toast.LENGTH_SHORT).show()
                    } else if (runtime.isOverAutoDownloadLimit(entity.sizeBytes)) {
                        Toast.makeText(context, "文件较大，请在主界面选择保存位置后下载", Toast.LENGTH_SHORT).show()
                    } else {
                        runtime.requestRemoteFile(entity.syncKey)
                        Toast.makeText(context, "远端文件尚未下载，已开始拉取", Toast.LENGTH_SHORT).show()
                    }
                }
                else -> previewTarget = entity
            }
        }
    }

    fun shareExternal(target: ClipboardListItem) {
        scope.launch {
            val entity = runtime.item(target.id) ?: return@launch
            when (entity.kind) {
                "text" -> {
                    onDismiss()
                    val (ok, msg) = SafFileHelper.shareText(context, entity.content)
                    if (!ok) Toast.makeText(context, msg, Toast.LENGTH_SHORT).show()
                }
                "image" -> {
                    if (target.isRemoteBlobUnready) {
                        runtime.requestRemoteFile(entity.syncKey)
                        Toast.makeText(context, "远端图片尚未下载，已开始拉取", Toast.LENGTH_SHORT).show()
                        return@launch
                    }
                    val file = File(context.filesDir, entity.content)
                    val ext = file.extension.ifBlank { "png" }
                    onDismiss()
                    val (ok, msg) = SafFileHelper.shareLocalFile(context, file, "PurePaste-${entity.id.take(8)}.$ext")
                    if (!ok) Toast.makeText(context, msg, Toast.LENGTH_SHORT).show()
                }
                "files" -> {
                    if (target.isRemoteBlobUnready) {
                        if (runtime.isOverAutoDownloadLimit(entity.sizeBytes)) {
                            Toast.makeText(context, "文件较大，请在主界面选择保存位置后下载", Toast.LENGTH_SHORT).show()
                        } else {
                            runtime.requestRemoteFile(entity.syncKey)
                            Toast.makeText(context, "远端文件尚未下载，已开始拉取", Toast.LENGTH_SHORT).show()
                        }
                        return@launch
                    }
                    val info = runtime.localContentInfo(entity.syncKey)
                    val extUri = info?.externalUri
                    if (extUri != null) {
                        val fallbackName = parseFileSummaryNames(entity.content).firstOrNull() ?: entity.summary.orEmpty().ifBlank { "file" }
                        onDismiss()
                        val (ok, msg) = SafFileHelper.shareExternalUri(context, extUri, fallbackName, isTree = info.isExternalTree)
                        if (!ok) Toast.makeText(context, msg, Toast.LENGTH_SHORT).show()
                        return@launch
                    }
                    val file = info?.file
                    if (file == null || !file.exists()) {
                        if (runtime.isOverAutoDownloadLimit(entity.sizeBytes)) {
                            Toast.makeText(context, "文件较大，请在主界面选择保存位置后下载", Toast.LENGTH_SHORT).show()
                        } else {
                            runtime.requestRemoteFile(entity.syncKey)
                            Toast.makeText(context, "远端文件尚未下载，已开始拉取", Toast.LENGTH_SHORT).show()
                        }
                        return@launch
                    }
                    val fallbackName = parseFileSummaryNames(entity.content).firstOrNull() ?: file.name
                    onDismiss()
                    val (ok, msg) = SafFileHelper.shareZipOrDirectory(context, file, fallbackName)
                    if (!ok) Toast.makeText(context, msg, Toast.LENGTH_SHORT).show()
                }
            }
        }
    }

    val panelBg = when {
        dark && blurBehindEnabled -> Color(0xD8121212)
        dark -> Color(0xF8121212)
        blurBehindEnabled -> Color(0xD0F2F2F7)
        else -> Color(0xF8F2F2F7)
    }
    val surfaceBg = colors.surfaceBg
    val sheetSurfaceBg = colors.elevatedSurfaceBg

    val cardCallbacks = remember(prefGen, activeGroupId, pagerState.currentPage) {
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
            onCopy = {
                scope.launch {
                    val mode = if (it.kind == "text" && preferences.boolean(PurePastePreferences.COPY_PLAIN, false)) ClipboardPasteMode.PLAIN_TEXT else ClipboardPasteMode.NORMAL
                    val ok = runtime.copyItem(it.id, mode)
                    Toast.makeText(context, if (ok) "已复制到剪贴板" else "内容未就绪", Toast.LENGTH_SHORT).show()
                }
            },
            onSaveOrDownload = {
                scope.launch {
                    runtime.requestRemoteFile(it.syncKey)
                    Toast.makeText(context, "已加入下载队列", Toast.LENGTH_SHORT).show()
                }
            },
            onDelete = ::requestDelete,
            onRetrySync = { scope.launch { runtime.requestRemoteFile(it.syncKey) } },
            onSyncChannel = { target, ch, action ->
                scope.launch {
                    if (action == com.purepaste.app.storage.SyncChannelAction.DOWNLOAD) {
                        if (runtime.isOverAutoDownloadLimit(target.sizeBytes)) {
                            Toast.makeText(context, "文件较大，请在主界面选择保存位置后下载", Toast.LENGTH_SHORT).show()
                        } else {
                            runtime.requestRemoteFile(target.syncKey)
                            Toast.makeText(context, "已开始拉取远端文件", Toast.LENGTH_SHORT).show()
                        }
                    } else {
                        val (_, msg) = runtime.syncSingleItemNow(target.syncKey, ch)
                        Toast.makeText(context, msg, Toast.LENGTH_SHORT).show()
                    }
                }
            },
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
                // LAN 按钮（与主页语义完全一致：在线显绿、发现未配对设备显蓝与蓝点）
                val pairedIds = remember(pairedPeers) { pairedPeers.map { it.deviceId }.toSet() }
                val hasUnpaired = discoveredPeers.any { it.deviceId !in pairedIds }
                IconButton(onClick = { syncSheetTab = "lan" }, modifier = Modifier.size(36.dp)) {
                    Box(contentAlignment = Alignment.Center) {
                        Icon(
                            imageVector = if (!lanEnabled) LucideIcons.WifiOff else LucideIcons.Wifi,
                            contentDescription = "局域网同步",
                            tint = when {
                                !lanEnabled -> MaterialTheme.colorScheme.onSurfaceVariant.copy(alpha = 0.42f)
                                lanOnline -> colors.success
                                hasUnpaired -> colors.primary
                                else -> MaterialTheme.colorScheme.onSurfaceVariant
                            },
                            modifier = Modifier.size(16.dp),
                        )
                        if (lanEnabled && hasUnpaired) {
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
                // Cloud 按钮（已配置：连接中显蓝，在线显绿，断连失败显橙色与提示点）
                IconButton(onClick = { syncSheetTab = "hub" }, modifier = Modifier.size(36.dp)) {
                    Box(contentAlignment = Alignment.Center) {
                        Icon(
                            imageVector = if (hubConfigured) LucideIcons.Cloud else LucideIcons.CloudOff,
                            contentDescription = "云端同步状态",
                            tint = when {
                                !hubConfigured -> MaterialTheme.colorScheme.onSurfaceVariant.copy(alpha = 0.42f)
                                hubConnectionState == HubConnectionState.CONNECTED -> colors.success
                                hubConnectionState == HubConnectionState.CONNECTING -> colors.primary
                                else -> colors.warning
                            },
                            modifier = Modifier.size(16.dp),
                        )
                        if (hubConfigured && hubConnectionState == HubConnectionState.DISCONNECTED) {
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
            }

            // 分类胶囊滑块（无描边纯色胶囊 + 自定义分组色点 + 自动居中滚动）
            LazyRow(
                state = chipRowState,
                modifier = Modifier.systemGestureExclusion(),
                contentPadding = PaddingValues(horizontal = 12.dp, vertical = 5.dp),
                horizontalArrangement = Arrangement.spacedBy(5.dp),
            ) {
                items(OVERLAY_TABS.indices.toList()) { idx ->
                    val (_, label, icon) = OVERLAY_TABS[idx]
                    val active = activeGroupId == null && pagerState.currentPage == idx
                    Surface(
                        shape = CircleShape,
                        color = if (active) Color(0xFF007AFF) else surfaceBg,
                        modifier = Modifier
                            .clip(CircleShape)
                            .clickable {
                                activeGroupId = null
                                scope.launch { pagerState.animateScrollToPage(idx) }
                            },
                    ) {
                        Row(
                            modifier = Modifier.padding(horizontal = 10.dp, vertical = 5.5.dp),
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(3.5.dp),
                        ) {
                            Icon(
                                icon,
                                contentDescription = null,
                                tint = if (active) Color.White else MaterialTheme.colorScheme.onSurfaceVariant,
                                modifier = Modifier.size(13.dp),
                            )
                            Text(
                                text = label,
                                fontSize = 12.sp,
                                fontWeight = FontWeight.Medium,
                                color = if (active) Color.White else MaterialTheme.colorScheme.onSurfaceVariant,
                            )
                        }
                    }
                }
                items(visibleGroups, key = { it.id }) { group ->
                    val active = activeGroupId == group.id
                    val dotColor = parseHexColor(group.icon) ?: Color(0xFF007AFF)
                    Surface(
                        shape = CircleShape,
                        color = if (active) Color(0xFF007AFF) else surfaceBg,
                        modifier = Modifier
                            .clip(CircleShape)
                            .clickable { activeGroupId = if (active) null else group.id },
                    ) {
                        Row(
                            modifier = Modifier.padding(horizontal = 12.dp, vertical = 5.5.dp),
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(5.dp),
                        ) {
                            Box(
                                modifier = Modifier
                                    .size(7.5.dp)
                                    .clip(CircleShape)
                                    .background(if (active) Color.White else dotColor),
                            )
                            Text(
                                text = group.name,
                                fontSize = 12.sp,
                                fontWeight = FontWeight.Medium,
                                color = if (active) Color.White else MaterialTheme.colorScheme.onSurfaceVariant,
                            )
                        }
                    }
                }
            }

            // 内容列表
            if (activeGroupId != null) {
                val query = remember(keyword, activeGroupId, sort) {
                    ClipboardQuery(keyword = keyword, groupId = activeGroupId, sort = sort)
                }
                OverlayCardList(
                    runtime = runtime,
                    query = query,
                    keyword = keyword,
                    redactSecrets = redactSecrets,
                    fileLimit = fileLimit,
                    deletePolicy = deletePolicy,
                    isFavoriteTab = false,
                    callbacks = cardCallbacks,
                    modifier = Modifier.weight(1f).fillMaxWidth().systemGestureExclusion(),
                )
            } else {
                HorizontalPager(
                    state = pagerState,
                    modifier = Modifier.weight(1f).fillMaxWidth().systemGestureExclusion(),
                ) { pageIndex ->
                    val tabCategory = OVERLAY_TABS[pageIndex].first
                    val query = remember(keyword, tabCategory, sort) {
                        ClipboardQuery(keyword = keyword, category = tabCategory ?: "all", sort = sort)
                    }
                    OverlayCardList(
                        runtime = runtime,
                        query = query,
                        keyword = keyword,
                        redactSecrets = redactSecrets,
                        fileLimit = fileLimit,
                        deletePolicy = deletePolicy,
                        isFavoriteTab = tabCategory == "favorite",
                        callbacks = cardCallbacks,
                        modifier = Modifier.fillMaxSize(),
                    )
                }
            }
        }

        // 窗内长按动作菜单叠层（与主页完全对齐）
        actionTarget?.let { target ->
            Box(
                modifier = Modifier
                    .fillMaxSize()
                    .background(Color.Black.copy(alpha = 0.36f))
                    .clickable { actionTarget = null },
                contentAlignment = Alignment.BottomCenter,
            ) {
                Surface(
                    shape = RoundedCornerShape(topStart = 20.dp, topEnd = 20.dp),
                    color = sheetSurfaceBg,
                    modifier = Modifier.fillMaxWidth().clickable(enabled = false) {},
                ) {
                    Column(
                        modifier = Modifier.padding(16.dp).verticalScroll(rememberScrollState()),
                        verticalArrangement = Arrangement.spacedBy(2.dp),
                    ) {
                        Text(itemTypeLabel(target.kind, target.subKind), fontSize = 15.sp, fontWeight = FontWeight.Bold, modifier = Modifier.padding(bottom = 6.dp))
                        OverlayActionRow(LucideIcons.Eye, "查看完整内容") {
                            actionTarget = null; scope.launch { previewTarget = runtime.item(target.id) }
                        }
                        OverlayActionRow(LucideIcons.ClipboardPaste, "粘贴（默认）") { actionTarget = null; onPaste(target.id, ClipboardPasteMode.NORMAL) }
                        OverlayActionRow(LucideIcons.Share2, "分享给其他应用") { actionTarget = null; shareExternal(target) }
                        if (target.kind == "text") {
                            OverlayActionRow(LucideIcons.FileText, "纯文本粘贴") { actionTarget = null; onPaste(target.id, ClipboardPasteMode.PLAIN_TEXT) }
                        }
                        if (target.kind == "files") {
                            OverlayActionRow(LucideIcons.Link, "粘贴文件路径") { actionTarget = null; onPaste(target.id, ClipboardPasteMode.PATH) }
                            OverlayActionRow(LucideIcons.ExternalLink, "打开文件 / 安装 APK") { actionTarget = null; openExternal(target) }
                        }
                        if (target.subKind == "url" || target.subKind == "email") {
                            OverlayActionRow(LucideIcons.ExternalLink, if (target.subKind == "url") "在浏览器打开链接" else "发送邮件") {
                                actionTarget = null; openExternal(target)
                            }
                        }
                        OverlayActionRow(LucideIcons.Pin, if (target.isPinned) "取消置顶" else "置顶") {
                            actionTarget = null; scope.launch { runtime.togglePinned(target.id) }
                        }
                        OverlayActionRow(LucideIcons.NotebookPen, "添加 / 编辑备注") {
                            actionTarget = null; noteDraft = target.note.orEmpty(); noteTarget = target
                        }
                        OverlayActionRow(LucideIcons.Bookmark, "移入自定义分组") {
                            actionTarget = null; assignGroupTarget = target
                        }
                        OverlayActionRow(LucideIcons.Trash2, "删除条目", Color(0xFFFF3B30)) {
                            actionTarget = null; requestDelete(target)
                        }
                    }
                }
            }
        }

        // 窗内移入分组叠层
        assignGroupTarget?.let { target ->
            Box(
                modifier = Modifier.fillMaxSize().background(Color.Black.copy(alpha = 0.36f)).clickable { assignGroupTarget = null },
                contentAlignment = Alignment.BottomCenter,
            ) {
                Surface(
                    shape = RoundedCornerShape(topStart = 20.dp, topEnd = 20.dp),
                    color = sheetSurfaceBg,
                    modifier = Modifier.fillMaxWidth().clickable(enabled = false) {},
                ) {
                    Column(modifier = Modifier.padding(16.dp).verticalScroll(rememberScrollState()), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                        Text("选择分组", fontSize = 15.sp, fontWeight = FontWeight.Bold, modifier = Modifier.padding(bottom = 6.dp))
                        OverlayActionRow(LucideIcons.X, "移出分组") {
                            assignGroupTarget = null; scope.launch { runtime.assignGroup(target.id, null) }
                        }
                        groups.forEach { g ->
                            Row(
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .clip(RoundedCornerShape(10.dp))
                                    .clickable {
                                        assignGroupTarget = null
                                        scope.launch { runtime.assignGroup(target.id, g.id) }
                                    }
                                    .padding(horizontal = 10.dp, vertical = 11.dp),
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.spacedBy(10.dp),
                            ) {
                                Box(Modifier.size(9.dp).clip(CircleShape).background(parseHexColor(g.icon) ?: Color(0xFF007AFF)))
                                Text(g.name, fontSize = 14.sp)
                            }
                        }
                    }
                }
            }
        }

        // 窗内合并同步状态叠层（[局域网 | 云端] 一键切换）
        syncSheetTab?.let { activeTab ->
            Box(
                modifier = Modifier.fillMaxSize().background(Color.Black.copy(alpha = 0.36f)).clickable { syncSheetTab = null },
                contentAlignment = Alignment.BottomCenter,
            ) {
                Surface(
                    shape = RoundedCornerShape(topStart = 20.dp, topEnd = 20.dp),
                    color = sheetSurfaceBg,
                    modifier = Modifier.fillMaxWidth().clickable(enabled = false) {},
                ) {
                    Column(
                        modifier = Modifier.padding(16.dp).verticalScroll(rememberScrollState()),
                        verticalArrangement = Arrangement.spacedBy(10.dp),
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
                        if (activeTab == "lan") {
                            val pairedIds = pairedPeers.map { it.deviceId }.toSet()
                            val unpairedCount = discoveredPeers.count { it.deviceId !in pairedIds }
                            val spaceTitle = syncState?.spaceName?.trim()?.ifEmpty { "我的同步空间" } ?: "我的同步空间"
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
                                    val isOnline = peer.deviceId.lowercase() in onlinePeerIds
                                    val peerAddr = if (isOnline && !peer.lanHost.isNullOrBlank()) "${peer.lanHost}:${peer.lanPort ?: 0}" else null
                                    Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                                        Box(Modifier.size(8.dp).clip(CircleShape).background(if (isOnline) colors.success else colors.muted))
                                        Column(modifier = Modifier.weight(1f)) {
                                            Text(peer.deviceName, fontSize = 13.5.sp, fontWeight = FontWeight.Medium)
                                            Text(
                                                "${platformDisplayName(peer.platform)} · ${peerAddr ?: if (isOnline) "在线" else "离线"}",
                                                fontSize = 11.sp,
                                                color = MaterialTheme.colorScheme.onSurfaceVariant,
                                                modifier = if (peerAddr != null) {
                                                    Modifier.clickable { copyUiTextIgnoringCapture(context, "设备地址", peerAddr) }
                                                } else {
                                                    Modifier
                                                },
                                            )
                                        }
                                        TextButton(onClick = { scope.launch { runtime.reconnectPeer(peer.deviceId) } }) { Text("重连", fontSize = 12.sp) }
                                    }
                                }
                            }
                        } else {
                            val spaceTitle = syncState?.spaceName?.trim()?.ifEmpty { "我的同步空间" } ?: "我的同步空间"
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
            }
        }

        // 窗内完整预览叠层（修复文件列表解析 + 支持敏感原文开关与复制）
        previewTarget?.let { entity ->
            var previewRevealed by remember(entity.id) { mutableStateOf(false) }
            Box(
                modifier = Modifier.fillMaxSize().background(Color.Black.copy(alpha = 0.42f)).clickable { previewTarget = null },
                contentAlignment = Alignment.Center,
            ) {
                Surface(
                    shape = RoundedCornerShape(18.dp),
                    color = sheetSurfaceBg,
                    modifier = Modifier.fillMaxWidth().padding(16.dp).clickable(enabled = false) {},
                ) {
                    Column(
                        modifier = Modifier.padding(16.dp).verticalScroll(rememberScrollState()),
                        verticalArrangement = Arrangement.spacedBy(10.dp),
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
                        when {
                            entity.isSensitive && redactSecrets && !previewRevealed -> {
                                Text("••••••••••••••••（敏感内容已按隐私设置脱敏）", fontSize = 13.sp, color = MaterialTheme.colorScheme.onSurfaceVariant)
                            }
                            entity.kind == "image" -> {
                                val bmp = rememberCachedBitmap(File(context.filesDir, entity.content).absolutePath)
                                if (bmp != null) {
                                    Box(
                                        modifier = Modifier.fillMaxWidth().heightIn(max = 260.dp).clip(RoundedCornerShape(10.dp)),
                                    ) {
                                        CheckerboardCanvas(modifier = Modifier.matchParentSize())
                                        Image(bmp, contentDescription = null, modifier = Modifier.fillMaxSize(), contentScale = ContentScale.Fit)
                                    }
                                } else {
                                    Text("图片暂未就绪或位于远端", fontSize = 13.sp, color = MaterialTheme.colorScheme.onSurfaceVariant)
                                }
                            }
                            entity.kind == "files" -> {
                                val names = parseFileSummaryNames(entity.content)
                                names.forEach { name ->
                                    Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                                        Icon(fileIconForName(name), null, tint = Color(0xFF007AFF), modifier = Modifier.size(16.dp))
                                        Text(name, fontSize = 13.sp, maxLines = 2, overflow = TextOverflow.Ellipsis)
                                    }
                                }
                                entity.sizeBytes?.takeIf { it > 0 }?.let {
                                    Text("总体积：${formatBytesCompact(it)}", fontSize = 12.sp, color = MaterialTheme.colorScheme.onSurfaceVariant)
                                }
                            }
                            else -> {
                                Text(entity.content, fontSize = 13.5.sp, lineHeight = 19.sp)
                            }
                        }
                    }
                }
            }
        }

        // 窗内删除二次确认叠层（敏感内容强制脱敏）
        deleteConfirmTarget?.let { target ->
            Box(
                modifier = Modifier.fillMaxSize().background(Color.Black.copy(alpha = 0.42f)).clickable { deleteConfirmTarget = null },
                contentAlignment = Alignment.Center,
            ) {
                Surface(
                    shape = RoundedCornerShape(18.dp),
                    color = sheetSurfaceBg,
                    modifier = Modifier.fillMaxWidth().padding(24.dp).clickable(enabled = false) {},
                ) {
                    Column(modifier = Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
                        Text("确认删除该条记录？", fontSize = 15.sp, fontWeight = FontWeight.Bold)
                        val previewMsg = if (target.isSensitive && redactSecrets) {
                            "••••••••（敏感内容已隐藏）"
                        } else {
                            target.summary.orEmpty().take(60)
                        }
                        Text(previewMsg, fontSize = 12.5.sp, color = MaterialTheme.colorScheme.onSurfaceVariant, maxLines = 2, overflow = TextOverflow.Ellipsis)
                        Row(modifier = Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.End) {
                            TextButton(onClick = { deleteConfirmTarget = null }) { Text("取消") }
                            TextButton(onClick = {
                                deleteConfirmTarget = null
                                scope.launch {
                                    val ok = runtime.deleteItem(target, isFavoriteTabActive())
                                    if (!ok) Toast.makeText(context, "受删除保护限制，无法删除此条目", Toast.LENGTH_SHORT).show()
                                }
                            }) { Text("删除", color = Color(0xFFFF3B30)) }
                        }
                    }
                }
            }
        }

        // 窗内备注编辑叠层
        noteTarget?.let { target ->
            Box(
                modifier = Modifier.fillMaxSize().background(Color.Black.copy(alpha = 0.42f)).clickable { noteTarget = null },
                contentAlignment = Alignment.Center,
            ) {
                Surface(
                    shape = RoundedCornerShape(18.dp),
                    color = sheetSurfaceBg,
                    modifier = Modifier.fillMaxWidth().padding(20.dp).clickable(enabled = false) {},
                ) {
                    Column(modifier = Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
                        Text("编辑备注", fontSize = 15.sp, fontWeight = FontWeight.Bold)
                        OutlinedTextField(
                            value = noteDraft,
                            onValueChange = { noteDraft = it },
                            placeholder = { Text("输入备注（留空清除）") },
                            modifier = Modifier.fillMaxWidth(),
                            maxLines = 3,
                        )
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
    }
}

@Composable
private fun OverlayCardList(
    runtime: PurePasteRuntime,
    query: ClipboardQuery,
    keyword: String,
    redactSecrets: Boolean,
    fileLimit: Int,
    deletePolicy: DeletePolicy,
    isFavoriteTab: Boolean,
    callbacks: CardActionCallbacks,
    modifier: Modifier = Modifier,
) {
    val items by remember(query) { runtime.clipboardRepository.observe(query) }.collectAsState(initial = emptyList())
    if (items.isEmpty()) {
        Box(modifier = modifier, contentAlignment = Alignment.Center) {
            Text("暂无匹配的剪贴板记录", fontSize = 13.sp, color = MaterialTheme.colorScheme.onSurfaceVariant)
        }
    } else {
        val syncEnv = rememberSyncCardEnv(runtime)
        val listState = rememberLazyListState()
        val topKey = items.firstOrNull()?.let { "${it.id}:${it.updatedAt}" }
        var previousTopKey by remember(query) { mutableStateOf<String?>(null) }
        LaunchedEffect(query) { listState.scrollToItem(0) }
        LaunchedEffect(topKey) {
            if (topKey != null && previousTopKey != null && topKey != previousTopKey && listState.firstVisibleItemIndex <= 2) {
                listState.scrollToItem(0)
            }
            previousTopKey = topKey
        }
        LazyColumn(
            state = listState,
            modifier = modifier,
            contentPadding = PaddingValues(start = 12.dp, end = 12.dp, top = 4.dp, bottom = 14.dp),
            verticalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            items(items, key = { it.id }) { item ->
                SharedClipboardCard(
                    item = item,
                    runtime = runtime,
                    keyword = keyword,
                    redactSecrets = redactSecrets,
                    fileItemLimit = fileLimit,
                    callbacks = callbacks,
                    compact = true,
                    canDelete = deletePolicy.canDelete(item, isFavoriteTab),
                    syncEnv = syncEnv,
                )
            }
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

@Composable
private fun OverlayActionRow(
    icon: androidx.compose.ui.graphics.vector.ImageVector,
    label: String,
    tint: Color = MaterialTheme.colorScheme.onSurface,
    onClick: () -> Unit,
) {
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .clip(RoundedCornerShape(10.dp))
            .clickable(onClick = onClick)
            .padding(horizontal = 10.dp, vertical = 11.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(12.dp),
    ) {
        Icon(icon, null, tint = tint, modifier = Modifier.size(19.dp))
        Text(label, fontSize = 14.sp, color = tint)
    }
}
