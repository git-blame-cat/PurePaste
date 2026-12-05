package com.purepaste.app.ui

import android.Manifest
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.BitmapFactory
import android.net.Uri
import android.os.PowerManager
import android.provider.Settings
import androidx.activity.compose.BackHandler
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.automirrored.filled.Sort
import androidx.compose.material.icons.filled.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.unit.dp
import androidx.core.content.ContextCompat
import androidx.core.content.FileProvider
import com.purepaste.app.BuildConfig
import com.purepaste.app.platform.PurePastePreferences
import com.purepaste.app.service.PurePasteAccessibilityService
import com.purepaste.app.storage.ClipboardListItem
import com.purepaste.app.storage.ClipboardQuery
import com.purepaste.app.storage.SyncBlobTransferEntity
import com.purepaste.app.sync.PairingQrTarget
import com.purepaste.app.sync.PurePasteRuntime
import com.purepaste.app.update.AndroidRelease
import com.purepaste.app.update.AndroidUpdateClient
import com.purepaste.app.update.InstallerLaunchResult
import java.io.File
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import org.json.JSONObject

private enum class AppPage { HOME, SETTINGS }

@Composable
fun PurePasteApp(
    runtime: PurePasteRuntime,
    preferences: PurePastePreferences,
    onOpenFiles: () -> Unit,
    onOpenFolder: () -> Unit,
    onShowOverlay: () -> Unit,
    onOverlayGestureChanged: (Boolean) -> Unit,
    onKeepAliveChanged: (Boolean) -> Unit,
) {
    preferences.generation.collectAsState()
    var onboarding by remember { mutableStateOf(!preferences.boolean(PurePastePreferences.ONBOARDING_COMPLETE)) }
    var page by remember { mutableStateOf(AppPage.HOME) }
    if (onboarding) {
        Onboarding(
            runtime = runtime,
            preferences = preferences,
            onComplete = { preferences.putBoolean(PurePastePreferences.ONBOARDING_COMPLETE, true); onboarding = false },
            onShowOverlay = onShowOverlay,
        )
        return
    }
    when (page) {
        AppPage.HOME -> HomeScreen(runtime, preferences, onSettings = { page = AppPage.SETTINGS }, onOpenFiles, onOpenFolder, onShowOverlay)
        AppPage.SETTINGS -> SettingsScreen(runtime, preferences, onBack = { page = AppPage.HOME }, onRestartOnboarding = { onboarding = true }, onShowOverlay, onOverlayGestureChanged, onKeepAliveChanged)
    }
    BackHandler(enabled = page != AppPage.HOME) { page = AppPage.HOME }
}

private enum class HomeSheet { NONE, TRANSFERS, LAN, HUB, NOTE, GROUP, PREVIEW, GROUPS }

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun HomeScreen(
    runtime: PurePasteRuntime,
    preferences: PurePastePreferences,
    onSettings: () -> Unit,
    onOpenFiles: () -> Unit,
    onOpenFolder: () -> Unit,
    onShowOverlay: () -> Unit,
) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    var keyword by rememberSaveable { mutableStateOf("") }
    var category by rememberSaveable { mutableStateOf("all") }
    var source by rememberSaveable { mutableStateOf<String?>(null) }
    var group by rememberSaveable { mutableStateOf<String?>(null) }
    var sort by rememberSaveable { mutableStateOf(preferences.string(PurePastePreferences.DEFAULT_SORT, "recent")) }
    var selected by remember { mutableStateOf<ClipboardListItem?>(null) }
    var sheet by remember { mutableStateOf(HomeSheet.NONE) }
    var confirmDelete by remember { mutableStateOf<ClipboardListItem?>(null) }
    var snackbar by remember { mutableStateOf<String?>(null) }
    val query = remember(keyword, category, source, group, sort) { ClipboardQuery(keyword, category, group, source, sort) }
    val entries by remember(query) { runtime.clipboardRepository.observe(query) }.collectAsState(initial = emptyList())
    val groups by runtime.groups.collectAsState(initial = emptyList())
    val apps by runtime.sourceApps.collectAsState(initial = emptyList())
    val transfers by runtime.transfers.collectAsState(initial = emptyList())
    val preferenceGeneration by preferences.generation.collectAsState()
    val actions = remember(preferenceGeneration) {
        val enabled = preferences.stringSet(PurePastePreferences.CARD_ACTIONS_ENABLED, CardAction.entries.map { it.wire }.toSet())
        CardAction.parse(preferences.string(PurePastePreferences.CARD_ACTIONS, CardAction.defaultOrder)).filter { it.wire in enabled }
    }
    val redact = runtime.policy().redactSensitiveDisplay

    Scaffold(
        topBar = {
            TopAppBar(
                title = { Text("PurePaste", fontWeight = FontWeight.SemiBold) },
                actions = {
                    IconButton(onClick = { sheet = HomeSheet.TRANSFERS }) { Icon(Icons.Default.Sync, "传输中心") }
                    IconButton(onClick = { sheet = HomeSheet.LAN }) { Icon(Icons.Default.Wifi, "局域网状态") }
                    IconButton(onClick = { sheet = HomeSheet.HUB }) { Icon(Icons.Default.Cloud, "Hub 状态") }
                    IconButton(onClick = onSettings) { Icon(Icons.Default.Settings, "设置") }
                },
            )
        },
        bottomBar = {
            Surface(tonalElevation = 3.dp) {
                Row(Modifier.fillMaxWidth().navigationBarsPadding().padding(horizontal = 14.dp, vertical = 8.dp), verticalAlignment = Alignment.CenterVertically) {
                    Text("${entries.size} 条结果", color = MaterialTheme.colorScheme.onSurfaceVariant, modifier = Modifier.weight(1f))
                    TextButton(onClick = onOpenFiles) { Icon(Icons.Default.FileOpen, null); Spacer(Modifier.width(4.dp)); Text("文件") }
                    TextButton(onClick = onOpenFolder) { Icon(Icons.Default.CreateNewFolder, null); Spacer(Modifier.width(4.dp)); Text("目录") }
                    IconButton(onClick = onShowOverlay) { Icon(Icons.Default.PictureInPictureAlt, "悬浮窗") }
                }
            }
        },
        snackbarHost = { snackbar?.let { message -> Snackbar(action = { TextButton(onClick = { snackbar = null }) { Text("知道了") } }) { Text(message) } } },
    ) { padding ->
        Column(Modifier.fillMaxSize().padding(padding)) {
            OutlinedTextField(
                value = keyword, onValueChange = { keyword = it }, singleLine = true,
                placeholder = { Text("搜索正文、备注与文件名") }, leadingIcon = { Icon(Icons.Default.Search, null) },
                trailingIcon = { if (keyword.isNotEmpty()) IconButton(onClick = { keyword = "" }) { Icon(Icons.Default.Clear, "清空") } },
                modifier = Modifier.fillMaxWidth().padding(horizontal = 12.dp, vertical = 6.dp), shape = MaterialTheme.shapes.extraLarge,
            )
            CategoryBar(category, { category = it }, groups, group, { group = it; category = "all" }, onManage = { sheet = HomeSheet.GROUPS })
            FilterBar(source, { source = it }, apps.map { it.id to it.name }, sort, { sort = it })
            if (entries.isEmpty()) {
                Box(Modifier.fillMaxSize(), contentAlignment = Alignment.Center) { Text("暂无匹配内容", color = MaterialTheme.colorScheme.onSurfaceVariant) }
            } else LazyColumn(contentPadding = PaddingValues(12.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) {
                items(entries, key = { it.id }) { item ->
                    val sourceIcon = rememberSourceIcon(runtime, item.iconHash)
                    SharedClipboardCard(
                        item = item, searchKeyword = keyword, redactSensitive = redact,
                        actions = actions, actionsAlwaysVisible = preferences.boolean(PurePastePreferences.CARD_ACTIONS_ALWAYS, true),
                        callbacks = cardCallbacks(item, runtime, scope, context,
                            preferences = preferences,
                            onGroup = { selected = item; sheet = HomeSheet.GROUP },
                            onNote = { selected = item; sheet = HomeSheet.NOTE },
                            onPreview = { selected = item; sheet = HomeSheet.PREVIEW },
                            delete = {
                                if (preferences.boolean("confirm_delete", true)) confirmDelete = item
                                else scope.launch { if (!runtime.deleteItem(item, category == "favorite")) snackbar = "收藏或置顶保护阻止了删除" }
                            },
                            feedback = { snackbar = it },
                        ),
                        transfer = transfers.firstOrNull { it.syncKey == item.syncKey },
                        fileItemLimit = preferences.int(PurePastePreferences.FILE_CARD_LIMIT, 3),
                        sourceIcon = sourceIcon,
                    )
                }
            }
        }
    }

    if (sheet != HomeSheet.NONE) ModalBottomSheet(onDismissRequest = { sheet = HomeSheet.NONE }) {
        when (sheet) {
            HomeSheet.TRANSFERS -> TransferCenter(runtime)
            HomeSheet.LAN -> LanStatus(runtime)
            HomeSheet.HUB -> HubStatus(runtime)
            HomeSheet.NOTE -> selected?.let { NoteEditor(it, runtime) { sheet = HomeSheet.NONE } }
            HomeSheet.GROUP -> selected?.let { GroupPicker(it, groups, runtime) { sheet = HomeSheet.NONE } }
            HomeSheet.PREVIEW -> selected?.let { PreviewPanel(it, runtime) }
            HomeSheet.GROUPS -> GroupManager(groups, runtime)
            HomeSheet.NONE -> Unit
        }
    }
    confirmDelete?.let { item ->
        AlertDialog(onDismissRequest = { confirmDelete = null }, title = { Text("删除此条记录？") }, text = { Text("删除会同步到同空间设备，且无法从列表恢复。") },
            confirmButton = { TextButton(onClick = { confirmDelete = null; scope.launch { if (!runtime.deleteItem(item, category == "favorite")) snackbar = "收藏或置顶保护阻止了删除" } }) { Text("删除") } },
            dismissButton = { TextButton(onClick = { confirmDelete = null }) { Text("取消") } })
    }
}

@Composable internal fun rememberSourceIcon(runtime: PurePasteRuntime, hash: String?): ImageBitmap? {
    val icon by produceState<ImageBitmap?>(null, hash) {
        value = hash?.let { value -> withContext(Dispatchers.IO) { runCatching { runtime.requestSourceIcon(value); runtime.fetchAppIcon(value) }.getOrNull()?.let { bytes -> BitmapFactory.decodeByteArray(bytes, 0, bytes.size)?.asImageBitmap() } } }
    }
    return icon
}

internal fun cardCallbacks(
    item: ClipboardListItem,
    runtime: PurePasteRuntime,
    scope: kotlinx.coroutines.CoroutineScope,
    context: android.content.Context,
    preferences: PurePastePreferences,
    onGroup: () -> Unit,
    onNote: () -> Unit,
    onPreview: () -> Unit,
    delete: () -> Unit,
    feedback: (String) -> Unit,
) : CardCallbacks {
    fun copy(success: String) = scope.launch { feedback(if (runtime.copyItem(item.id)) success else "当前内容尚未就绪") }
    fun open(uri: Uri?, missing: String) {
        if (uri == null) feedback(missing)
        else runCatching { context.startActivity(Intent.createChooser(Intent(Intent.ACTION_VIEW, uri).addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION), "打开方式")) }
            .onFailure { feedback("没有可处理此内容的应用") }
    }
    val summary = item.summary.orEmpty().trim()
    val url = summary.takeIf { it.startsWith("https://") || it.startsWith("http://") }?.let(Uri::parse)
    val email = summary.takeIf { android.util.Patterns.EMAIL_ADDRESS.matcher(it).matches() }?.let { Uri.parse("mailto:$it") }
    val copyAction: () -> Unit = { copy("已复制"); Unit }
    val pasteAction: () -> Unit = { copy("已复制，请在目标应用粘贴"); Unit }
    val primary = when (preferences.string("tap_action", "single_copy")) {
        "single_paste" -> pasteAction
        "select" -> onPreview
        else -> copyAction
    }
    return CardCallbacks(
        onCopy = copyAction,
        onPrimary = primary,
        onPaste = pasteAction,
        onPastePlain = { copy("已复制纯文本，请在目标应用粘贴") },
        onPastePath = { copy(if (item.kind == "files") "已复制文件，可在目标应用粘贴" else "此条目不是文件，已复制正文") },
        onCopyPlain = { copy("已按纯文本写入剪贴板") },
        onOpen = { open(url, "此条目没有可打开的链接") },
        onEmail = { open(email, "此条目不是完整邮箱地址") },
        onShowInFolder = {
            scope.launch {
                val resource = runtime.contentResource(item.syncKey, item.sourceRevision)
                val file = resource?.snapshotFile?.let(::File)?.takeIf(File::exists)
                if (file == null) feedback("本地文件尚未就绪") else {
                    val uri = FileProvider.getUriForFile(context, "${context.packageName}.fileprovider", file)
                    open(uri, "无法打开文件")
                }
            }
        },
        onFavorite = { scope.launch { runtime.toggleFavorite(item.id) } },
        onPin = { scope.launch { runtime.togglePinned(item.id) } },
        onGroup = onGroup,
        onNote = onNote,
        onPreview = onPreview,
        onRetry = { scope.launch { runtime.requestRemoteFile(item.syncKey); feedback("已加入拉取队列") } },
        onCancelTransfer = {
            scope.launch {
                runtime.transfers.first().firstOrNull { it.syncKey == item.syncKey && it.state in setOf("pending", "running", "paused") }
                    ?.let { runtime.cancelTransfer(it.transferId) }
            }
        },
        onDelete = delete,
    )
}

@Composable
internal fun CategoryBar(
    category: String,
    onCategory: (String) -> Unit,
    groups: List<com.purepaste.app.storage.ClipboardGroupEntity>,
    selectedGroup: String?,
    onGroup: (String?) -> Unit,
    onManage: () -> Unit,
) {
    Row(Modifier.fillMaxWidth().horizontalScroll(rememberScrollState()).padding(horizontal = 10.dp), horizontalArrangement = Arrangement.spacedBy(7.dp)) {
        listOf("all" to "全部", "text" to "文本", "image" to "图片", "files" to "文件", "favorite" to "收藏").forEach { (key, title) ->
            FilterChip(selected = category == key && selectedGroup == null, onClick = { onGroup(null); onCategory(key) }, label = { Text(title) })
        }
        groups.filterNot { it.isHidden }.forEach { value -> FilterChip(selected = selectedGroup == value.id, onClick = { onGroup(value.id) }, label = { Text("${value.icon} ${value.name}") }) }
        AssistChip(onClick = onManage, label = { Text("管理") }, leadingIcon = { Icon(Icons.Default.Tune, null, Modifier.size(16.dp)) })
    }
}

@Composable
internal fun FilterBar(source: String?, onSource: (String?) -> Unit, apps: List<Pair<String, String>>, sort: String, onSort: (String) -> Unit) {
    var sourceMenu by remember { mutableStateOf(false) }; var sortMenu by remember { mutableStateOf(false) }
    Row(Modifier.fillMaxWidth().padding(horizontal = 12.dp, vertical = 4.dp), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
        Box { AssistChip(onClick = { sourceMenu = true }, label = { Text(apps.firstOrNull { it.first == source }?.second ?: "全部来源") }, leadingIcon = { Icon(Icons.Default.Apps, null, Modifier.size(16.dp)) }); DropdownMenu(sourceMenu, { sourceMenu = false }) { DropdownMenuItem({ Text("全部来源") }, { sourceMenu = false; onSource(null) }); apps.forEach { app -> DropdownMenuItem({ Text(app.second) }, { sourceMenu = false; onSource(app.first) }) } } }
        Box { AssistChip(onClick = { sortMenu = true }, label = { Text(when (sort) { "created" -> "创建时间"; "frequent" -> "常用"; else -> "最近使用" }) }, leadingIcon = { Icon(Icons.AutoMirrored.Filled.Sort, null, Modifier.size(16.dp)) }); DropdownMenu(sortMenu, { sortMenu = false }) { listOf("recent" to "最近使用", "created" to "创建时间", "frequent" to "使用次数").forEach { option -> DropdownMenuItem({ Text(option.second) }, { sortMenu = false; onSort(option.first) }) } } }
    }
}

@Composable private fun TransferCenter(runtime: PurePasteRuntime) {
    val transfers by runtime.transfers.collectAsState(initial = emptyList())
    val backfill by runtime.backfillProgress.collectAsState(initial = com.purepaste.app.storage.BackfillProgress(0, 0, 0, 0))
    val scope = rememberCoroutineScope()
    var filter by remember { mutableStateOf("active") }
    val visible = transfers.filter { value -> when (filter) { "active" -> value.state in setOf("pending", "running", "paused"); "failed" -> value.state == "failed"; "completed" -> value.state == "completed"; else -> true } }
    Column(Modifier.fillMaxWidth().padding(18.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) {
        Text("传输中心", style = MaterialTheme.typography.titleLarge)
        if (backfill.total > 0) ElevatedCard(Modifier.fillMaxWidth()) { Column(Modifier.padding(12.dp)) { Text("历史回补", fontWeight = FontWeight.SemiBold); LinearProgressIndicator(progress = { (backfill.acked.toFloat() / backfill.total).coerceIn(0f, 1f) }, modifier = Modifier.fillMaxWidth().padding(vertical = 8.dp)); Text("已完成 ${backfill.acked}/${backfill.total} · 等待 ${backfill.pending} · 传输中 ${backfill.inFlight}", style = MaterialTheme.typography.bodySmall) } }
        Row(Modifier.horizontalScroll(rememberScrollState()), horizontalArrangement = Arrangement.spacedBy(6.dp)) {
            listOf("active" to "进行中", "failed" to "失败", "completed" to "已完成", "all" to "全部").forEach { (key, label) -> FilterChip(filter == key, { filter = key }, { Text(label) }) }
        }
        if (visible.isEmpty()) Text("当前筛选下没有传输任务", color = MaterialTheme.colorScheme.onSurfaceVariant)
        visible.take(100).forEach { transfer -> TransferRow(transfer, { scope.launch { runtime.cancelTransfer(transfer.transferId) } }, { scope.launch { runtime.retryTransfer(transfer.transferId) } }) }
        Spacer(Modifier.height(20.dp))
    }
}

@Composable private fun TransferRow(value: SyncBlobTransferEntity, onCancel: () -> Unit, onRetry: () -> Unit) {
    val progress = value.progressFraction()
    ElevatedCard(Modifier.fillMaxWidth()) { Column(Modifier.padding(12.dp)) { Text("${if (value.direction == "download") "下载" else "上传"} · ${value.syncKey.take(8)} · ${if (value.sourceKind == "lan") "局域网" else "Hub"}", fontWeight = FontWeight.Medium); LinearProgressIndicator(progress = { progress }, modifier = Modifier.fillMaxWidth().padding(vertical = 8.dp)); Text("${transferStateLabel(value.state)} · ${(progress * 100).toInt()}%${value.lastError?.let { " · $it" }.orEmpty()}", style = MaterialTheme.typography.bodySmall, color = if (value.state == "failed") MaterialTheme.colorScheme.error else MaterialTheme.colorScheme.onSurfaceVariant); Row(Modifier.align(Alignment.End)) { if (value.state in setOf("paused", "failed")) TextButton(onClick = onRetry) { Text("重试") }; if (value.state in setOf("pending", "running", "paused")) TextButton(onClick = onCancel) { Text("取消") } } } }
}

private fun transferStateLabel(value: String): String = when (value) { "pending" -> "等待中"; "running" -> "传输中"; "paused" -> "已暂停"; "completed" -> "已完成"; "failed" -> "失败"; else -> value }

@Composable private fun LanStatus(runtime: PurePasteRuntime) {
    val state by runtime.syncState.collectAsState(initial = null); val peers by runtime.pairedPeers.collectAsState(initial = emptyList()); val nearby by runtime.discoveredPeers.collectAsState()
    Column(Modifier.fillMaxWidth().padding(18.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) { Text("局域网状态", style = MaterialTheme.typography.titleLarge); Text("空间：${state?.spaceName?.ifBlank { "尚未建立" } ?: "加载中"}"); Text("设备 ID：${runtime.deviceId}", style = MaterialTheme.typography.bodySmall); Text("已配对设备", fontWeight = FontWeight.SemiBold); if (peers.isEmpty()) Text("暂无") else peers.forEach { Text("${it.deviceName} · ${it.platform} · ${if (it.lanHost != null) "已发现" else "离线"}") }; Text("附近设备", fontWeight = FontWeight.SemiBold); if (nearby.isEmpty()) Text("暂无") else nearby.forEach { Text("${it.name} · ${it.host}:${it.port}") }; Spacer(Modifier.height(20.dp)) }
}

@Composable private fun HubStatus(runtime: PurePasteRuntime) {
    val state by runtime.syncState.collectAsState(initial = null)
    val scope = rememberCoroutineScope()
    var devices by remember { mutableStateOf<List<HubDeviceUi>>(emptyList()) }
    var hubStatus by remember { mutableStateOf<HubStatusUi?>(null) }
    var records by remember { mutableStateOf<List<HubRecordUi>>(emptyList()) }
    var error by remember { mutableStateOf("") }
    var before by remember { mutableLongStateOf(Long.MAX_VALUE) }
    var hasMore by remember { mutableStateOf(true) }
    var confirm by remember { mutableStateOf<String?>(null) }
    fun refreshDevices() = scope.launch {
        runCatching { parseHubDevices(runtime.hubManagement.devices()) }
            .onSuccess { (newDevices, status) -> devices = newDevices; hubStatus = status; error = "" }
            .onFailure { error = it.message.orEmpty() }
    }
    fun loadRecords(reset: Boolean) = scope.launch {
        val cursor = if (reset) Long.MAX_VALUE else before
        runCatching { parseHubRecords(runtime.hubManagement.records(cursor, 30)) }
            .onSuccess { page -> records = if (reset) page.records else (records + page.records).distinctBy { it.seq }; before = page.nextBefore; hasMore = page.hasMore; error = "" }
            .onFailure { error = it.message.orEmpty() }
    }
    Column(Modifier.fillMaxWidth().padding(18.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) {
        Text("Hub 状态与云端管理", style = MaterialTheme.typography.titleLarge)
        Text(runtime.configuredHubUrl().ifBlank { "未配置 Hub（当前为纯局域网模式）" })
        Text("最新序号 ${state?.hubObservedLatestSeq ?: 0} · 已应用 ${state?.hubAppliedSeq ?: 0}")
        hubStatus?.let { status -> ElevatedCard(Modifier.fillMaxWidth()) { Column(Modifier.padding(12.dp)) { Text("云端配额", fontWeight = FontWeight.SemiBold); LinearProgressIndicator(progress = { if (status.maxBytes <= 0) 0f else (status.usedBytes.toFloat() / status.maxBytes).coerceIn(0f, 1f) }, Modifier.fillMaxWidth().padding(vertical = 8.dp)); Text("${formatStorage(status.usedBytes)} / ${if (status.maxBytes <= 0) "不限" else formatStorage(status.maxBytes)} · ${status.eventCount} 条记录 · ${status.blobCount} 个 Blob") } }
        }
        Row(Modifier.horizontalScroll(rememberScrollState()), horizontalArrangement = Arrangement.spacedBy(8.dp)) { Button(onClick = ::refreshDevices) { Text("刷新设备") }; Button(onClick = { loadRecords(true) }) { Text("刷新记录") }; OutlinedButton(onClick = { confirm = "clear" }, enabled = (state?.hubObservedLatestSeq ?: 0) > 0) { Text("清理云端记录") } }
        if (devices.isNotEmpty()) Text("Hub 设备", fontWeight = FontWeight.SemiBold)
        devices.forEach { device -> ListItem(headlineContent = { Text(device.name) }, supportingContent = { Text("${device.platform} ${device.appVersion} · ${if (device.online) "在线" else "离线"} · ${device.lastSeen}") }, leadingContent = { Icon(if (device.online) Icons.Default.CloudDone else Icons.Default.CloudOff, null) }, trailingContent = { if (!device.current) TextButton(onClick = { confirm = "device:${device.id}" }) { Text("撤销") } else Text("本机", style = MaterialTheme.typography.labelSmall) }) }
        if (records.isNotEmpty()) Text("云端中转记录", fontWeight = FontWeight.SemiBold)
        records.forEach { record -> ListItem(headlineContent = { Text("#${record.seq} · ${record.opType}") }, supportingContent = { Text("${record.syncKey.take(12)} · ${record.createdAt}") }, trailingContent = { TextButton(onClick = { confirm = "record:${record.seq}" }) { Text("删除") } }) }
        if (hasMore && records.isNotEmpty()) OutlinedButton(onClick = { loadRecords(false) }, modifier = Modifier.fillMaxWidth()) { Text("加载下一页") }
        if (error.isNotBlank()) Text(error, color = MaterialTheme.colorScheme.error)
        Spacer(Modifier.height(20.dp))
    }
    confirm?.let { action ->
        AlertDialog(onDismissRequest = { confirm = null }, title = { Text(if (action == "clear") "清理云端中转记录？" else "确认云端操作？") }, text = { Text(if (action.startsWith("device:")) "撤销后该设备将无法继续访问 Hub；如需安全撤销，请随后轮换空间密钥。" else "该操作只管理 Hub 中转密文，不会删除本地历史。") }, confirmButton = { TextButton(onClick = { confirm = null; scope.launch { runCatching { when { action == "clear" -> runtime.hubManagement.clear(state?.hubObservedLatestSeq ?: 0, state?.spaceId.orEmpty(), true); action.startsWith("device:") -> runtime.hubManagement.revoke(action.substringAfter(':')); action.startsWith("record:") -> runtime.hubManagement.deleteRecord(action.substringAfter(':').toLong()) } }.onSuccess { refreshDevices(); loadRecords(true) }.onFailure { error = it.message.orEmpty() } } }) { Text("确认") } }, dismissButton = { TextButton(onClick = { confirm = null }) { Text("取消") } })
    }
}

private data class HubDeviceUi(val id: String, val name: String, val platform: String, val appVersion: String, val online: Boolean, val current: Boolean, val lastSeen: String)
private data class HubStatusUi(val usedBytes: Long, val maxBytes: Long, val eventCount: Long, val blobCount: Long)
private data class HubRecordUi(val seq: Long, val syncKey: String, val opType: String, val createdAt: String)
private data class HubRecordPage(val records: List<HubRecordUi>, val nextBefore: Long, val hasMore: Boolean)

private fun parseHubDevices(value: String): Pair<List<HubDeviceUi>, HubStatusUi> {
    val root = JSONObject(value).also { require(it.getInt("protocol_version") == 2) }
    val array = root.getJSONArray("devices")
    val devices = (0 until array.length()).map { index -> array.getJSONObject(index).let { HubDeviceUi(it.getString("device_id"), it.optString("device_name", "未命名设备"), it.optString("platform"), it.optString("app_version"), it.optBoolean("online"), it.optBoolean("current"), it.optString("last_seen_at")) } }
    val status = root.getJSONObject("hub_status").let { HubStatusUi(it.optLong("used_bytes"), it.optLong("max_bytes"), it.optLong("event_count"), it.optLong("blob_count")) }
    return devices to status
}

private fun parseHubRecords(value: String): HubRecordPage {
    val root = JSONObject(value).also { require(it.getInt("protocol_version") == 2) }
    val array = root.getJSONArray("records")
    val records = (0 until array.length()).map { index -> array.getJSONObject(index).let { HubRecordUi(it.getLong("seq"), it.optString("sync_key"), it.optString("op_type"), it.optString("created_at")) } }
    return HubRecordPage(records, root.optLong("next_before_seq", Long.MAX_VALUE).takeIf { it > 0 } ?: Long.MAX_VALUE, root.optBoolean("has_more"))
}

@Composable internal fun NoteEditor(item: ClipboardListItem, runtime: PurePasteRuntime, onDone: () -> Unit) { var value by remember { mutableStateOf(item.note.orEmpty()) }; val scope = rememberCoroutineScope(); Column(Modifier.fillMaxWidth().padding(18.dp)) { Text("编辑备注", style = MaterialTheme.typography.titleLarge); OutlinedTextField(value, { value = it }, modifier = Modifier.fillMaxWidth().heightIn(min = 120.dp), label = { Text("备注") }); Button(onClick = { scope.launch { runtime.updateNote(item.id, value); onDone() } }, modifier = Modifier.align(Alignment.End).padding(top = 10.dp)) { Text("保存") }; Spacer(Modifier.height(20.dp)) } }

@Composable internal fun GroupPicker(item: ClipboardListItem, groups: List<com.purepaste.app.storage.ClipboardGroupEntity>, runtime: PurePasteRuntime, onDone: () -> Unit) { val scope = rememberCoroutineScope(); Column(Modifier.fillMaxWidth().padding(18.dp)) { Text("移动到分组", style = MaterialTheme.typography.titleLarge); ListItem(headlineContent = { Text("不分组") }, modifier = Modifier.fillMaxWidth().clickable { scope.launch { runtime.assignGroup(item.id, null); onDone() } }, trailingContent = { if (item.groupId == null) Icon(Icons.Default.Check, null) }); HorizontalDivider(); groups.filterNot { it.isHidden }.forEach { group -> ListItem(headlineContent = { Text("${group.icon} ${group.name}") }, trailingContent = { if (item.groupId == group.id) Icon(Icons.Default.Check, null) }, modifier = Modifier.fillMaxWidth().clickable { scope.launch { runtime.assignGroup(item.id, group.id); onDone() } }) }; Spacer(Modifier.height(20.dp)) } }

@Composable internal fun PreviewPanel(item: ClipboardListItem, runtime: PurePasteRuntime) {
    var entity by remember { mutableStateOf<com.purepaste.app.storage.ClipboardItemEntity?>(null) }
    var mode by remember(item.id) { mutableStateOf("rendered") }
    var reveal by remember(item.id) { mutableStateOf(false) }
    LaunchedEffect(item.id) { entity = runtime.item(item.id) }
    val value = entity
    val redacted = item.isSensitive && runtime.policy().redactSensitiveDisplay && !reveal
    val content = when {
        redacted -> "敏感内容已脱敏"
        mode == "source" -> value?.richContent.orEmpty()
        mode == "plain" -> value?.content.orEmpty()
        value?.subKind == "html" -> android.text.Html.fromHtml(value.richContent.orEmpty(), android.text.Html.FROM_HTML_MODE_COMPACT).toString()
        else -> value?.content.orEmpty()
    }
    Column(Modifier.fillMaxWidth().padding(18.dp)) {
        Row(verticalAlignment = Alignment.CenterVertically) { Text("详情预览", style = MaterialTheme.typography.titleLarge, modifier = Modifier.weight(1f)); if (item.isSensitive && runtime.policy().redactSensitiveDisplay) FilterChip(reveal, { reveal = !reveal }, { Text(if (reveal) "恢复脱敏" else "临时显示") }) }
        if (item.subKind in setOf("html", "rtf")) Row(Modifier.horizontalScroll(rememberScrollState()), horizontalArrangement = Arrangement.spacedBy(6.dp)) { listOf("rendered" to "富文本预览", "plain" to "纯文本", "source" to "原文").forEach { (key, label) -> FilterChip(mode == key, { mode = key }, { Text(label) }) } }
        SelectionContainer { Text(content.ifBlank { "（无可预览内容）" }, modifier = Modifier.fillMaxWidth().heightIn(min = 160.dp).padding(vertical = 12.dp)) }
        value?.let { Text("来源设备：${it.contentDeviceName}\n内容版本：${it.sourceRevision}\n大小：${it.sizeBytes ?: 0} 字节", style = MaterialTheme.typography.bodySmall) }
        Spacer(Modifier.height(20.dp))
    }
}

@Composable internal fun GroupManager(groups: List<com.purepaste.app.storage.ClipboardGroupEntity>, runtime: PurePasteRuntime) {
    var name by remember { mutableStateOf("") }
    var icon by remember { mutableStateOf("标签") }
    var editingId by remember { mutableStateOf<String?>(null) }
    var deleteId by remember { mutableStateOf<String?>(null) }
    val scope = rememberCoroutineScope()
    fun resetEditor() { name = ""; icon = "标签"; editingId = null }
    fun move(from: Int, to: Int) {
        if (to !in groups.indices) return
        scope.launch {
            val reordered = groups.toMutableList().also { list -> val value = list.removeAt(from); list.add(to, value) }
            reordered.forEachIndexed { index, group -> if (group.sortOrder != index) runtime.saveGroup(group.id, group.name, group.icon, group.isHidden, index) }
        }
    }
    Column(Modifier.fillMaxWidth().padding(18.dp)) {
        Text("自定义分组", style = MaterialTheme.typography.titleLarge)
        Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            OutlinedTextField(icon, { icon = it.take(16) }, label = { Text("图标") }, singleLine = true, modifier = Modifier.width(96.dp))
            OutlinedTextField(name, { name = it }, label = { Text(if (editingId == null) "新分组名称" else "重命名分组") }, singleLine = true, modifier = Modifier.weight(1f))
        }
        Row(Modifier.align(Alignment.End)) {
            if (editingId != null) TextButton(onClick = ::resetEditor) { Text("取消编辑") }
            Button(onClick = { if (name.isNotBlank()) scope.launch { runtime.saveGroup(editingId, name, icon, groups.firstOrNull { it.id == editingId }?.isHidden ?: false, groups.indexOfFirst { it.id == editingId }.takeIf { it >= 0 } ?: groups.size); resetEditor() } }) { Text(if (editingId == null) "新增" else "保存") }
        }
        groups.forEachIndexed { index, group ->
            ListItem(
                headlineContent = { Text("${group.icon} ${group.name}") },
                supportingContent = { Text(if (group.isHidden) "已隐藏" else "显示中") },
                modifier = Modifier.clickable { editingId = group.id; name = group.name; icon = group.icon },
                trailingContent = { Row { IconButton(onClick = { move(index, index - 1) }, enabled = index > 0) { Icon(Icons.Default.KeyboardArrowUp, "上移") }; IconButton(onClick = { move(index, index + 1) }, enabled = index < groups.lastIndex) { Icon(Icons.Default.KeyboardArrowDown, "下移") }; IconButton(onClick = { scope.launch { runtime.saveGroup(group.id, group.name, group.icon, !group.isHidden, index) } }) { Icon(if (group.isHidden) Icons.Default.Visibility else Icons.Default.VisibilityOff, "切换隐藏") }; IconButton(onClick = { deleteId = group.id }) { Icon(Icons.Default.Delete, "删除") } } },
            )
        }
        Spacer(Modifier.height(20.dp))
    }
    deleteId?.let { id -> AlertDialog(onDismissRequest = { deleteId = null }, title = { Text("删除分组？") }, text = { Text("组内条目会保留并回到未分组状态。") }, confirmButton = { TextButton(onClick = { deleteId = null; scope.launch { runtime.deleteGroup(id) } }) { Text("删除") } }, dismissButton = { TextButton(onClick = { deleteId = null }) { Text("取消") } }) }
}

@Composable
private fun Onboarding(runtime: PurePasteRuntime, preferences: PurePastePreferences, onComplete: () -> Unit, onShowOverlay: () -> Unit) {
    val context = LocalContext.current; val scope = rememberCoroutineScope(); var step by rememberSaveable { mutableIntStateOf(0) }; var hubUrl by rememberSaveable { mutableStateOf("") }; var token by rememberSaveable { mutableStateOf("") }; var ignoredApps by rememberSaveable { mutableStateOf(preferences.string("ignored_apps", "")) }; var error by remember { mutableStateOf("") }
    val notification = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) {}
    Scaffold(bottomBar = { Row(Modifier.fillMaxWidth().navigationBarsPadding().padding(16.dp), horizontalArrangement = Arrangement.SpaceBetween) { TextButton(onClick = { if (step > 0) step-- }) { Text(if (step == 0) "" else "上一步") }; Button(onClick = { if (step < 4) step++ else scope.launch { preferences.putString("ignored_apps", ignoredApps); if (hubUrl.isBlank() && token.isBlank()) onComplete() else runCatching { runtime.configureHub(hubUrl, token) }.onSuccess { onComplete() }.onFailure { error = it.message.orEmpty() } } }) { Text(if (step < 4) "下一步" else "开始使用") } } }) { padding ->
        Column(Modifier.fillMaxSize().padding(padding).padding(24.dp), verticalArrangement = Arrangement.Center) {
            Icon(Icons.Default.ContentPaste, null, Modifier.size(64.dp), tint = MaterialTheme.colorScheme.primary); Spacer(Modifier.height(18.dp))
            when (step) {
                0 -> { Text("欢迎使用 PurePaste", style = MaterialTheme.typography.headlineMedium); Text("本地优先、端到端加密的原生剪贴板管理器。不会导入旧库，也不会上传未配置的内容。", modifier = Modifier.padding(top = 12.dp)) }
                1 -> { Text("系统权限", style = MaterialTheme.typography.headlineMedium); Text("按需开启通知、悬浮窗、无障碍快捷粘贴与电池优化白名单。悬浮窗只在你明确启用时显示。", modifier = Modifier.padding(vertical = 12.dp)); Button(onClick = { notification.launch(Manifest.permission.POST_NOTIFICATIONS) }) { Text("授权通知") }; OutlinedButton(onClick = onShowOverlay, modifier = Modifier.padding(top = 8.dp)) { Text("配置悬浮窗") }; OutlinedButton(onClick = { context.startActivity(Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS)) }, modifier = Modifier.padding(top = 8.dp)) { Text("配置无障碍快捷粘贴") }; OutlinedButton(onClick = { context.startActivity(Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS)) }, modifier = Modifier.padding(top = 8.dp)) { Text("查看电池优化") } }
                2 -> { Text("采集与快捷入口", style = MaterialTheme.typography.headlineMedium); Text("系统限制下，仅在应用可读取剪贴板时采集；分享菜单与 SAF 可可靠导入文件。侧边手势面板与主页复用同一套卡片。", modifier = Modifier.padding(vertical = 12.dp)); Button(onClick = onShowOverlay) { Text("试用悬浮面板") } }
                3 -> { Text("忽略应用", style = MaterialTheme.typography.headlineMedium); Text("输入不希望采集的来源应用包名，多个包名用逗号分隔。密码管理器与系统敏感标记另受隐私开关保护。", modifier = Modifier.padding(vertical = 12.dp)); OutlinedTextField(ignoredApps, { ignoredApps = it }, label = { Text("忽略的应用包名") }, modifier = Modifier.fillMaxWidth()) }
                else -> { Text("选择同步方式", style = MaterialTheme.typography.headlineMedium); Text("不填写即可使用纯局域网；填写自建 Hub 后叠加公网离线中转。Token 只保存在 Android Keystore。", modifier = Modifier.padding(vertical = 12.dp)); OutlinedTextField(hubUrl, { hubUrl = it }, label = { Text("Hub 地址（可选）") }, modifier = Modifier.fillMaxWidth()); OutlinedTextField(token, { token = it }, label = { Text("Hub Token（可选）") }, visualTransformation = PasswordVisualTransformation(), modifier = Modifier.fillMaxWidth().padding(top = 8.dp)); if (error.isNotBlank()) Text(error, color = MaterialTheme.colorScheme.error) }
            }
        }
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun SettingsScreen(
    runtime: PurePasteRuntime,
    preferences: PurePastePreferences,
    onBack: () -> Unit,
    onRestartOnboarding: () -> Unit,
    onShowOverlay: () -> Unit,
    onOverlayGestureChanged: (Boolean) -> Unit,
    onKeepAliveChanged: (Boolean) -> Unit,
) {
    preferences.generation.collectAsState(); val context = LocalContext.current; val scope = rememberCoroutineScope(); val peers by runtime.pairedPeers.collectAsState(initial = emptyList()); val nearby by runtime.discoveredPeers.collectAsState(); val state by runtime.syncState.collectAsState(initial = null)
    var qrPayload by remember { mutableStateOf<String?>(null) }; var scanner by remember { mutableStateOf(false) }; var pendingTarget by remember { mutableStateOf<PairingQrTarget?>(null) }; var pendingSpace by remember { mutableStateOf<String?>(null) }; var sas by remember { mutableStateOf<String?>(null) }; var pendingRequestId by remember { mutableStateOf<String?>(null) }
    var hubUrl by remember { mutableStateOf(runtime.configuredHubUrl()) }; var hubToken by remember { mutableStateOf("") }; var rotationHubToken by remember { mutableStateOf("") }; var message by remember { mutableStateOf("") }; var hubManagement by remember { mutableStateOf(false) }; var updateRelease by remember { mutableStateOf<AndroidRelease?>(null) }; var updateProgress by remember { mutableFloatStateOf(0f) }; val updater = remember { AndroidUpdateClient(context) }
    LaunchedEffect(state?.keyEpoch) {
        if (rotationHubToken.isBlank()) runCatching { runtime.pendingHubTokenHandoff() }.getOrNull()?.let { rotationHubToken = it }
    }
    Scaffold(topBar = { TopAppBar(title = { Text("设置") }, navigationIcon = { IconButton(onClick = onBack) { Icon(Icons.AutoMirrored.Filled.ArrowBack, "返回") } }) }) { padding ->
        LazyColumn(Modifier.fillMaxSize().padding(padding), contentPadding = PaddingValues(14.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
            item { SettingsHeader("通用与系统集成") }
            item { SettingsButton("重新打开首次引导", "保留历史与已有偏好", Icons.Default.AutoStories, onRestartOnboarding) }
            item { SettingsButton("悬浮窗权限与预览", if (Settings.canDrawOverlays(context)) "已授权" else "未授权", Icons.Default.PictureInPictureAlt, onShowOverlay) }
            item { SettingsButton("无障碍快捷粘贴", if (PurePasteAccessibilityService.isConnected()) "已启用；仅在你点按粘贴动作时执行" else "未启用；用于从悬浮面板粘贴到原应用", Icons.Default.AccessibilityNew) { context.startActivity(Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS)) } }
            item { SettingsButton("通知与安装包权限", "跳转系统授权页", Icons.Default.AdminPanelSettings) { context.startActivity(Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.parse("package:${context.packageName}"))) } }
            item { SettingsSwitch("后台前台服务保活", "Android 15+ 的 dataSync 24 小时累计最多 6 小时，到限后系统会停止，本应用不会规避限制。", preferences.boolean(PurePastePreferences.BACKGROUND_KEEP_ALIVE, true)) { preferences.putBoolean(PurePastePreferences.BACKGROUND_KEEP_ALIVE, it); onKeepAliveChanged(it) } }

            item { SettingsHeader("内容采集、过滤与隐私") }
            items(listOf(PurePastePreferences.CAPTURE_TEXT to "纯文本", PurePastePreferences.CAPTURE_HTML to "HTML", PurePastePreferences.CAPTURE_RTF to "RTF", PurePastePreferences.CAPTURE_IMAGE to "图片", PurePastePreferences.CAPTURE_FILES to "文件")) { (key, title) -> SettingsSwitch("采集$title", "独立控制此格式", preferences.boolean(key, true)) { preferences.putBoolean(key, it) } }
            item { CaptureOrderEditor(preferences) }
            item { NumberSetting("文本上限 MB", preferences.int("max_text_mb", 4), "0 表示不限") { preferences.putInt("max_text_mb", it) } }
            item { NumberSetting("图片上限 MB", preferences.int("max_image_mb", 100), "0 表示不限") { preferences.putInt("max_image_mb", it) } }
            item { TextSetting("来源应用黑名单", preferences.string("ignored_apps", ""), "用逗号分隔包名") { preferences.putString("ignored_apps", it) } }
            item { SettingsSwitch("收录敏感内容", "关闭时忽略密码管理器、系统敏感标记与高置信密钥", preferences.boolean(PurePastePreferences.COLLECT_SECRETS, false)) { preferences.putBoolean(PurePastePreferences.COLLECT_SECRETS, it) } }
            item { SettingsSwitch("敏感内容脱敏", "列表与预览默认遮罩", preferences.boolean(PurePastePreferences.REDACT_SECRETS, true)) { preferences.putBoolean(PurePastePreferences.REDACT_SECRETS, it) } }
            item { SettingsSwitch("允许敏感内容同步", "默认关闭", preferences.boolean(PurePastePreferences.SYNC_SENSITIVE, false)) { preferences.putBoolean(PurePastePreferences.SYNC_SENSITIVE, it) } }

            item { SettingsHeader("内容操作与显示") }
            item { ChoiceSetting("点击行为", preferences.string("tap_action", "single_copy"), listOf("select" to "仅选中", "single_paste" to "单击粘贴", "double_paste" to "双击粘贴", "single_copy" to "单击复制", "double_copy" to "双击复制")) { preferences.putString("tap_action", it) } }
            item { ChoiceSetting("中键行为", preferences.string("middle_click", "off"), listOf("off" to "关闭", "paste" to "粘贴", "paste_plain" to "纯文本粘贴", "copy" to "复制", "copy_plain" to "纯文本复制")) { preferences.putString("middle_click", it) } }
            items(listOf("copy_plain" to "复制去格式", "copy_then_hide" to "复制后隐藏", "paste_plain" to "粘贴去格式", "paste_files_as_path" to "文件默认粘贴为路径", "hover_preview" to "悬停预览", "space_preview" to "空格预览", "show_original_preview" to "默认显示原文", "confirm_delete" to "普通删除二次确认", "auto_favorite" to "自动收藏", "update_on_reuse" to "复用刷新时间与次数", "copy_sound" to "复制音效")) { (key, title) -> SettingsSwitch(title, "", preferences.boolean(key, key in setOf("space_preview", "confirm_delete", "update_on_reuse"))) { preferences.putBoolean(key, it) } }
            item { SettingsSwitch("允许删除收藏条目", "关闭时收藏条目受保护", preferences.boolean(PurePastePreferences.ALLOW_DELETE_FAVORITE, false)) { preferences.putBoolean(PurePastePreferences.ALLOW_DELETE_FAVORITE, it) } }
            item { SettingsSwitch("允许删除置顶条目", "关闭时置顶条目受保护", preferences.boolean(PurePastePreferences.ALLOW_DELETE_PINNED, false)) { preferences.putBoolean(PurePastePreferences.ALLOW_DELETE_PINNED, it) } }
            item { SettingsSwitch("仅在收藏分类删除收藏条目", "避免从全部分类误删收藏", preferences.boolean(PurePastePreferences.DELETE_FAVORITE_ONLY_IN_FAVORITE, true)) { preferences.putBoolean(PurePastePreferences.DELETE_FAVORITE_ONLY_IN_FAVORITE, it) } }
            item { ChoiceSetting("悬停预览延迟", preferences.string("preview_delay", "500"), listOf("300" to "300ms", "500" to "500ms", "1000" to "1000ms")) { preferences.putString("preview_delay", it) } }
            item { ChoiceSetting("默认排序", preferences.string(PurePastePreferences.DEFAULT_SORT, "recent"), listOf("recent" to "最近使用", "created" to "创建时间", "frequent" to "使用次数")) { preferences.putString(PurePastePreferences.DEFAULT_SORT, it) } }
            item { NumberSetting("文件卡片条目上限", preferences.int(PurePastePreferences.FILE_CARD_LIMIT, 3), "1–5") { preferences.putInt(PurePastePreferences.FILE_CARD_LIMIT, it.coerceIn(1, 5)) } }
            item { SettingsSwitch("快捷动作常驻", "主页与悬浮窗一致", preferences.boolean(PurePastePreferences.CARD_ACTIONS_ALWAYS, true)) { preferences.putBoolean(PurePastePreferences.CARD_ACTIONS_ALWAYS, it) } }
            item { ActionOrderEditor(preferences) }

            item { SettingsHeader("窗口与搜索") }
            item { ChoiceSetting("弹窗位置", preferences.string("window_position", "last"), listOf("pointer" to "跟随触发区", "last" to "记住上次", "center" to "屏幕居中")) { preferences.putString("window_position", it) } }
            items(listOf("open_scroll_top" to "打开时滚回顶部", "focus_search" to "打开时聚焦搜索", "clear_search_on_hide" to "隐藏时清空搜索")) { (key, title) -> SettingsSwitch(title, "", preferences.boolean(key, true)) { preferences.putBoolean(key, it) } }

            item { SettingsHeader("保留与存储") }
            item { Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) { Box(Modifier.weight(1f)) { NumberSetting("保留时长", preferences.int(PurePastePreferences.RETENTION_VALUE, 30), "") { preferences.putInt(PurePastePreferences.RETENTION_VALUE, it) } }; Box(Modifier.weight(1f)) { ChoiceSetting("单位", preferences.string(PurePastePreferences.RETENTION_UNIT, "day"), listOf("hour" to "小时", "day" to "天", "week" to "周", "month" to "月", "forever" to "永久")) { preferences.putString(PurePastePreferences.RETENTION_UNIT, it) } } } }
            item { NumberSetting("最大条数", preferences.int(PurePastePreferences.MAX_COUNT, 0), "0 不限") { preferences.putInt(PurePastePreferences.MAX_COUNT, it) } }
            item { NumberSetting("最大容量 MB", preferences.int(PurePastePreferences.MAX_STORAGE_MB, 0), "0 不限") { preferences.putInt(PurePastePreferences.MAX_STORAGE_MB, it) } }
            item { StorageSummary(context) }
            item { SettingsButton("手动清理", "遵循未同步宽限与收藏/置顶保护", Icons.Default.CleaningServices) { scope.launch { message = "已清理 ${runtime.cleanupAccordingToPreferences(100)} 条可淘汰记录" } } }
            item { SettingsButton("重置全部偏好", "保留历史记录、本地文件与密钥", Icons.Default.RestartAlt) { preferences.resetUiPreferences(); message = "偏好已重置" } }

            item { SettingsHeader("多端同步") }
            item { SettingsSwitch("同步总开关", "", preferences.boolean("sync_enabled", true)) { preferences.putBoolean("sync_enabled", it); runtime.setSyncEnabled(it) } }
            item { SettingsSwitch("局域网直连", "无需 Hub 即可使用", preferences.boolean(PurePastePreferences.LAN_ENABLED, true)) { preferences.putBoolean(PurePastePreferences.LAN_ENABLED, it); if (preferences.boolean("sync_enabled", true)) runtime.setLanEnabled(it) } }
            item { SettingsSwitch("收到远端后写入剪贴板", "", preferences.boolean(PurePastePreferences.AUTO_WRITE_CLIPBOARD, true)) { preferences.putBoolean(PurePastePreferences.AUTO_WRITE_CLIPBOARD, it) } }
            item { NumberSetting("大文件自动上传阈值 MB", preferences.int("auto_upload_mb", 10), "0 仅手动") { preferences.putInt("auto_upload_mb", it) } }
            item { NumberSetting("大文件自动下载阈值 MB", preferences.int("auto_download_mb", 100), "0 仅元数据") { preferences.putInt("auto_download_mb", it) } }
            item { OutlinedTextField(hubUrl, { hubUrl = it }, label = { Text("Hub 地址") }, modifier = Modifier.fillMaxWidth()) }
            item { OutlinedTextField(hubToken, { hubToken = it }, label = { Text("Hub Token") }, visualTransformation = PasswordVisualTransformation(), modifier = Modifier.fillMaxWidth()) }
            item { Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) { Button(onClick = { scope.launch { runCatching { runtime.configureHub(hubUrl, hubToken) }.onSuccess { message = "Hub 配置已保存并连接" }.onFailure { message = it.message.orEmpty() } } }) { Text("保存并测试") }; OutlinedButton(onClick = { scope.launch { runtime.disableHub(); message = "已切换为纯局域网" } }) { Text("纯局域网") } } }
            item { SettingsButton("Hub 设备与云端记录管理", "查看配额、设备、分页记录并执行撤销或清理", Icons.Default.CloudQueue) { hubManagement = true } }
            item { Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) { Button(onClick = { scope.launch { runCatching { runtime.pairingQrPayload() }.onSuccess { qrPayload = it }.onFailure { message = it.message.orEmpty() } } }) { Text("显示本机二维码") }; Button(onClick = { scanner = true }) { Text("扫码加入") } } }
            item { Text("当前空间：${state?.spaceName?.ifBlank { "未建立" }} · 密钥轮次 ${state?.keyEpoch ?: 0}") }
            item { OutlinedTextField(rotationHubToken, { rotationHubToken = it }, label = { Text("轮换后的新 Hub Token（留空自动生成）") }, visualTransformation = PasswordVisualTransformation(), modifier = Modifier.fillMaxWidth()) }
            if (rotationHubToken.isNotBlank()) item { TextButton(onClick = { runtime.clearHubTokenHandoff(); rotationHubToken = "" }) { Text("已完成 Hub Token 更新") } }
            item { SettingsButton("轮换空间密钥", "同时轮换 Hub Token；调用 /lan/v2/key-rotate，离线设备保留待交付状态", Icons.Default.Key) { scope.launch { runCatching { runtime.rotateKeys(rotationHubToken.takeIf(String::isNotBlank)) }.onSuccess { result -> rotationHubToken = result.hubToken.orEmpty(); message = if (result.hubToken == null) "密钥已轮换到第 ${result.keyEpoch} 轮" else "密钥已轮换到第 ${result.keyEpoch} 轮；新 Hub Token 已保留在输入框，请复制并更新 Hub 的 HUB_TOKEN" }.onFailure { message = it.message.orEmpty() } } } }
            item { Text("已配对设备", fontWeight = FontWeight.SemiBold) }
            items(peers, key = { it.deviceId }) { peer -> ListItem(headlineContent = { Text(peer.deviceName) }, supportingContent = { Text("${peer.platform} · ${peer.lanHost ?: "离线"}") }, trailingContent = { Row { TextButton(onClick = { scope.launch { runtime.reconnectPeer(peer.deviceId); message = "已请求重连 ${peer.deviceName}" } }) { Text("重连") }; TextButton(onClick = { scope.launch { runtime.removePeer(peer.deviceId); message = "已移除 ${peer.deviceName}；安全撤销请继续轮换密钥" } }) { Text("移除") } } }) }
            item { Text("附近设备", fontWeight = FontWeight.SemiBold) }
            if (nearby.isEmpty()) item { Text("尚未发现设备；请确认双方已开启局域网直连。", color = MaterialTheme.colorScheme.onSurfaceVariant) }
            items(nearby, key = { it.deviceId }) { peer -> ListItem(headlineContent = { Text(peer.name.ifBlank { peer.deviceId.take(8) }) }, supportingContent = { Text("${peer.platform} · ${if (peer.spaceId == state?.spaceId) "同空间" else "其他空间"} · ${peer.host}:${peer.port}") }, trailingContent = { TextButton(onClick = { scanner = true }) { Text("扫码验证") } }) }
            item { IncomingApprovals(runtime) { message = it } }

            item { SettingsHeader("Android 悬浮手势") }
            item { SettingsSwitch("启用侧边手势", "主页与悬浮窗共享卡片组件", preferences.boolean(PurePastePreferences.OVERLAY_GESTURE, true)) { preferences.putBoolean(PurePastePreferences.OVERLAY_GESTURE, it); onOverlayGestureChanged(it) } }
            item { SettingsSwitch("隐藏悬浮指示条", "隐藏后可从设置重新显示", preferences.boolean(PurePastePreferences.HIDE_OVERLAY_HANDLE, false)) { preferences.putBoolean(PurePastePreferences.HIDE_OVERLAY_HANDLE, it) } }
            item { ChoiceSetting("手势触发侧", preferences.string(PurePastePreferences.TRIGGER_EDGE, "right"), listOf("left" to "左侧", "right" to "右侧")) { preferences.putString(PurePastePreferences.TRIGGER_EDGE, it) } }
            item { NumberSetting("面板高度百分比", preferences.int(PurePastePreferences.OVERLAY_HEIGHT, 76), "40–95") { preferences.putInt(PurePastePreferences.OVERLAY_HEIGHT, it.coerceIn(40, 95)) } }
            item { NumberSetting("触发区宽度 dp", preferences.int(PurePastePreferences.TRIGGER_WIDTH, 18), "8–48") { preferences.putInt(PurePastePreferences.TRIGGER_WIDTH, it.coerceIn(8, 48)) } }
            item { NumberSetting("触发区高度 dp", preferences.int(PurePastePreferences.TRIGGER_HEIGHT, 120), "48–300") { preferences.putInt(PurePastePreferences.TRIGGER_HEIGHT, it.coerceIn(48, 300)) } }

            item { SettingsHeader("软件更新与关于") }
            item { SettingsSwitch("自动检查更新", "", preferences.boolean(PurePastePreferences.UPDATE_AUTO, true)) { preferences.putBoolean(PurePastePreferences.UPDATE_AUTO, it) } }
            item { ChoiceSetting("检查频率", preferences.string(PurePastePreferences.UPDATE_FREQUENCY, "week"), listOf("day" to "每日", "week" to "每周", "month" to "每月")) { preferences.putString(PurePastePreferences.UPDATE_FREQUENCY, it) } }
            item { SettingsSwitch("接收测试版", "", preferences.boolean(PurePastePreferences.UPDATE_BETA, false)) { preferences.putBoolean(PurePastePreferences.UPDATE_BETA, it) } }
            item { TextSetting("Android v2 更新清单", preferences.string(PurePastePreferences.UPDATE_MANIFEST_URL, ""), "必须为 HTTPS") { preferences.putString(PurePastePreferences.UPDATE_MANIFEST_URL, it) } }
            item { SettingsButton("手动检查更新", "当前 ${BuildConfig.VERSION_NAME}", Icons.Default.SystemUpdate) { scope.launch { runCatching { updater.check(preferences.string(PurePastePreferences.UPDATE_MANIFEST_URL), preferences.boolean(PurePastePreferences.UPDATE_BETA)) }.onSuccess { release -> val skipped = preferences.string(PurePastePreferences.SKIPPED_VERSION); updateRelease = release.takeIf { it.isNewer && it.versionName != skipped }; message = when { !release.isNewer -> "当前已是最新版本"; release.versionName == skipped -> "版本 ${release.versionName} 已设置为跳过"; else -> "发现 ${release.versionName}" } }.onFailure { message = it.message.orEmpty() } } } }
            item { SettingsButton("GitHub 项目", "PurePaste · Android ${BuildConfig.VERSION_NAME}", Icons.Default.Code) { context.startActivity(Intent(Intent.ACTION_VIEW, Uri.parse("https://github.com/"))) } }
            item { Spacer(Modifier.height(28.dp)) }
        }
    }
    if (message.isNotBlank()) AlertDialog(onDismissRequest = { message = "" }, confirmButton = { TextButton(onClick = { message = "" }) { Text("知道了") } }, text = { Text(message) })
    qrPayload?.let { value -> AlertDialog(onDismissRequest = { qrPayload = null }, confirmButton = { TextButton(onClick = { qrPayload = null }) { Text("关闭") } }, title = { Text("本机配对码") }, text = { Column { PairingQrImage(value, Modifier.fillMaxWidth().aspectRatio(1f)); Text("二维码包含局域网地址与 SPKI 指纹，不包含 group_key 或 Hub Token。", style = MaterialTheme.typography.bodySmall) } }) }
    if (scanner) ModalBottomSheet(onDismissRequest = { scanner = false }) { PairingScanner(onScanned = { raw -> scanner = false; runCatching { runtime.parsePairingQr(raw) }.onSuccess { pendingTarget = it; pendingSpace = runCatching { JSONObject(raw).optString("space_id") }.getOrNull() }.onFailure { message = "无效的 v2 配对码：${it.message}" } }, onClose = { scanner = false }) }
    if (hubManagement) ModalBottomSheet(onDismissRequest = { hubManagement = false }) { HubStatus(runtime) }
    pendingTarget?.let { target -> val conflict = state?.spaceId?.isNotBlank() == true && pendingSpace?.isNotBlank() == true && state?.spaceId != pendingSpace; AlertDialog(onDismissRequest = { pendingTarget = null }, title = { Text(if (conflict) "检测到空间冲突" else "发起配对") }, text = { Text(if (conflict) "当前空间与二维码空间不同。替换空间会断开现有已配对设备，是否继续？" else "将通过固定 SPKI 的 HTTPS 发起配对，并显示六位 SAS 校验码。") }, confirmButton = { TextButton(onClick = { pendingTarget = null; scope.launch { runCatching { runtime.beginPairing(target, conflict) }.onSuccess { sas = it.sas; pendingRequestId = it.requestId }.onFailure { message = it.message.orEmpty() } } }) { Text(if (conflict) "替换并继续" else "继续") } }, dismissButton = { TextButton(onClick = { pendingTarget = null }) { Text("取消") } }) }
    sas?.let { code -> AlertDialog(onDismissRequest = {}, title = { Text("核对六位安全码") }, text = { Text(code, style = MaterialTheme.typography.displayMedium) }, confirmButton = { TextButton(onClick = { val id = pendingRequestId ?: return@TextButton; scope.launch { runCatching { runtime.confirmPairing(id, true) }.onSuccess { if (it) { sas = null; message = "配对完成" } else message = "等待对方批准" }.onFailure { message = it.message.orEmpty() } } }) { Text("一致，批准") } }, dismissButton = { TextButton(onClick = { val id = pendingRequestId; sas = null; if (id != null) scope.launch { runCatching { runtime.confirmPairing(id, false) } } }) { Text("不一致") } }) }
    updateRelease?.takeIf { it.isNewer }?.let { release -> AlertDialog(onDismissRequest = { updateRelease = null }, title = { Text("更新到 ${release.versionName}") }, text = { Column { Text(release.notes.ifBlank { "此版本未提供更新说明。" }); if (updateProgress > 0f) LinearProgressIndicator(progress = { updateProgress }, Modifier.fillMaxWidth().padding(top = 12.dp)) } }, confirmButton = { TextButton(onClick = { scope.launch { runCatching { updater.download(release) { updateProgress = it } }.onSuccess { file -> when (updater.launchInstaller(file)) { InstallerLaunchResult.STARTED -> updateRelease = null; InstallerLaunchResult.PERMISSION_REQUIRED -> message = "请允许安装未知来源应用后再次点按安装"; InstallerLaunchResult.UNAVAILABLE -> message = "系统安装器不可用，APK 已保留在更新缓存中" } }.onFailure { message = it.message.orEmpty() } } }) { Text("下载并安装") } }, dismissButton = { TextButton(onClick = { preferences.putString(PurePastePreferences.SKIPPED_VERSION, release.versionName); updateRelease = null }) { Text("跳过此版本") } }) }
}

@Composable private fun IncomingApprovals(runtime: PurePasteRuntime, feedback: (String) -> Unit) { var approvals by remember { mutableStateOf(runtime.pendingPairApprovals()) }; Column { Row(verticalAlignment = Alignment.CenterVertically) { Text("待审批配对", fontWeight = FontWeight.SemiBold, modifier = Modifier.weight(1f)); IconButton(onClick = { approvals = runtime.pendingPairApprovals() }) { Icon(Icons.Default.Refresh, "刷新") } }; approvals.forEach { value -> ListItem(headlineContent = { Text(value.deviceName) }, supportingContent = { Text("${value.platform} · SAS ${value.sas ?: "等待揭示"}") }, trailingContent = { Row { TextButton(onClick = { runtime.approvePairing(value.requestId, true); feedback("已批准，请等待对方确认") }) { Text("批准") }; TextButton(onClick = { runtime.approvePairing(value.requestId, false); approvals = runtime.pendingPairApprovals() }) { Text("拒绝") } } }) } } }

@Composable private fun SettingsHeader(title: String) { Text(title, style = MaterialTheme.typography.titleMedium, color = MaterialTheme.colorScheme.primary, modifier = Modifier.padding(top = 12.dp, bottom = 2.dp)) }
@Composable private fun SettingsSwitch(title: String, subtitle: String, checked: Boolean, onChange: (Boolean) -> Unit) { ListItem(headlineContent = { Text(title) }, supportingContent = if (subtitle.isBlank()) null else ({ Text(subtitle) }), trailingContent = { Switch(checked, onChange) }) }
@Composable private fun SettingsButton(title: String, subtitle: String, icon: androidx.compose.ui.graphics.vector.ImageVector, onClick: () -> Unit) { ListItem(headlineContent = { Text(title) }, supportingContent = { Text(subtitle) }, leadingContent = { Icon(icon, null) }, trailingContent = { Icon(Icons.Default.ChevronRight, null) }, modifier = Modifier.fillMaxWidth().clickable(onClick = onClick)) }

@Composable private fun NumberSetting(title: String, value: Int, subtitle: String, onChange: (Int) -> Unit) { var text by remember(value) { mutableStateOf(value.toString()) }; OutlinedTextField(text, { candidate -> if (candidate.all(Char::isDigit)) { text = candidate; onChange(candidate.toIntOrNull() ?: 0) } }, label = { Text(title) }, supportingText = { if (subtitle.isNotBlank()) Text(subtitle) }, singleLine = true, modifier = Modifier.fillMaxWidth()) }
@Composable private fun TextSetting(title: String, value: String, subtitle: String = "", onChange: (String) -> Unit) { var text by remember(value) { mutableStateOf(value) }; OutlinedTextField(text, { text = it; onChange(it) }, label = { Text(title) }, supportingText = { if (subtitle.isNotBlank()) Text(subtitle) }, singleLine = true, modifier = Modifier.fillMaxWidth()) }
@Composable private fun ChoiceSetting(title: String, selected: String, options: List<Pair<String, String>>, onChange: (String) -> Unit) { Column { Text(title, style = MaterialTheme.typography.labelLarge); Row(Modifier.horizontalScroll(rememberScrollState()), horizontalArrangement = Arrangement.spacedBy(6.dp)) { options.forEach { (key, label) -> FilterChip(selected == key, { onChange(key) }, { Text(label) }) } } } }

@Composable private fun ActionOrderEditor(preferences: PurePastePreferences) {
    val generation by preferences.generation.collectAsState()
    var actions by remember(generation) { mutableStateOf(CardAction.parse(preferences.string(PurePastePreferences.CARD_ACTIONS, CardAction.defaultOrder))) }
    var enabled by remember(generation) { mutableStateOf(preferences.stringSet(PurePastePreferences.CARD_ACTIONS_ENABLED, CardAction.entries.map { it.wire }.toSet())) }
    fun persistOrder(value: List<CardAction>) { actions = value; preferences.putString(PurePastePreferences.CARD_ACTIONS, value.joinToString(",") { it.wire }) }
    Column {
        Text("12 项卡片快捷动作", fontWeight = FontWeight.SemiBold)
        Text("可分别开关并调整顺序，主页与悬浮窗同步生效。", style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
        actions.forEachIndexed { index, action ->
            Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                Switch(action.wire in enabled, { checked -> enabled = if (checked) enabled + action.wire else enabled - action.wire; preferences.putStringSet(PurePastePreferences.CARD_ACTIONS_ENABLED, enabled) })
                Icon(action.icon, null, Modifier.padding(start = 8.dp)); Text(action.title, Modifier.weight(1f).padding(horizontal = 10.dp))
                IconButton(onClick = { if (index > 0) persistOrder(actions.toMutableList().also { java.util.Collections.swap(it, index, index - 1) }) }, enabled = index > 0) { Icon(Icons.Default.KeyboardArrowUp, "上移") }
                IconButton(onClick = { if (index < actions.lastIndex) persistOrder(actions.toMutableList().also { java.util.Collections.swap(it, index, index + 1) }) }, enabled = index < actions.lastIndex) { Icon(Icons.Default.KeyboardArrowDown, "下移") }
            }
        }
    }
}

@Composable private fun CaptureOrderEditor(preferences: PurePastePreferences) {
    val labels = mapOf("files" to "文件", "image" to "图片", "html" to "HTML", "rtf" to "RTF", "text" to "纯文本")
    val stored = preferences.string(PurePastePreferences.CAPTURE_ORDER, "files,image,html,rtf,text")
    var order by remember(stored) {
        mutableStateOf(stored.split(',', '>', ' ').map { it.trim() }.mapNotNull { token -> labels.entries.firstOrNull { it.key == token || it.value == token }?.key }.distinct().let { parsed -> parsed + labels.keys.filterNot(parsed::contains) })
    }
    Column {
        Text("多格式采集优先级", fontWeight = FontWeight.SemiBold)
        order.forEachIndexed { index, key ->
            Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                Text("${index + 1}. ${labels[key]}", Modifier.weight(1f))
                IconButton(onClick = { if (index > 0) { order = order.toMutableList().also { java.util.Collections.swap(it, index, index - 1) }; preferences.putString(PurePastePreferences.CAPTURE_ORDER, order.joinToString(",")) } }, enabled = index > 0) { Icon(Icons.Default.KeyboardArrowUp, "上移") }
                IconButton(onClick = { if (index < order.lastIndex) { order = order.toMutableList().also { java.util.Collections.swap(it, index, index + 1) }; preferences.putString(PurePastePreferences.CAPTURE_ORDER, order.joinToString(",")) } }, enabled = index < order.lastIndex) { Icon(Icons.Default.KeyboardArrowDown, "下移") }
            }
        }
    }
}

@Composable private fun StorageSummary(context: android.content.Context) { var values by remember { mutableStateOf<List<Pair<String, Long>>>(emptyList()) }; LaunchedEffect(Unit) { values = withContext(Dispatchers.IO) { listOf("数据库" to File(context.dataDir, "databases").sizeOf(), "图片/文件" to File(context.filesDir, "clipboard-content").sizeOf(), "缩略图" to File(context.cacheDir, "thumbnails").sizeOf(), "文件缓存" to File(context.cacheDir, "share-import").sizeOf(), "应用图标" to File(context.noBackupFilesDir, "app-icons-encrypted").sizeOf()) } }; ElevatedCard(Modifier.fillMaxWidth()) { Column(Modifier.padding(12.dp)) { Text("空间占用明细", fontWeight = FontWeight.SemiBold); values.forEach { Text("${it.first}：${formatStorage(it.second)}") } } } }
private fun File.sizeOf(): Long = if (!exists()) 0 else if (isFile) length() else walkTopDown().filter(File::isFile).sumOf(File::length)
private fun formatStorage(value: Long): String = when { value >= 1L shl 30 -> "%.2f GB".format(value.toDouble() / (1L shl 30)); value >= 1L shl 20 -> "%.1f MB".format(value.toDouble() / (1L shl 20)); else -> "%.1f KB".format(value.toDouble() / (1L shl 10)) }
