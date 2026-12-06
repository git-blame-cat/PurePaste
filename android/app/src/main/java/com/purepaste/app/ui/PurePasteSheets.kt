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
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.io.File


@Composable
internal fun CloudRecordPreviewCard(
    record: DecryptedCloudRecord,
    runtime: PurePasteRuntime,
    redactSecrets: Boolean,
    surfaceBg: Color,
    hairline: Color,
) {
    var revealed by remember(record.itemKey, redactSecrets) { mutableStateOf(false) }
    var imageFilePath by remember(record.imageBlobId) { mutableStateOf<String?>(null) }
    LaunchedEffect(record.imageBlobId, record.imageBlobAvailable) {
        if (record.kind == "image" && record.imageBlobId != null) {
            imageFilePath = runtime.loadCloudRecordImage(record)?.absolutePath
        }
    }
    val bmp = rememberCachedBitmap(imageFilePath)
    val redacted = record.isSensitive && redactSecrets && !revealed

    Surface(
        shape = RoundedCornerShape(14.dp),
        color = surfaceBg,
        modifier = Modifier.fillMaxWidth().border(0.6.dp, hairline, RoundedCornerShape(14.dp)),
    ) {
        Column(modifier = Modifier.padding(horizontal = 12.dp, vertical = 9.dp), verticalArrangement = Arrangement.spacedBy(5.dp)) {
            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                Surface(shape = CircleShape, color = Color(0xFF007AFF).copy(alpha = 0.12f)) {
                    Text(
                        text = itemTypeLabel(record.kind, record.subKind),
                        fontSize = 10.5.sp,
                        fontWeight = FontWeight.SemiBold,
                        color = Color(0xFF007AFF),
                        modifier = Modifier.padding(horizontal = 7.dp, vertical = 2.dp),
                    )
                }
                if (record.isPinned) Icon(LucideIcons.Pin, null, tint = Color(0xFF007AFF), modifier = Modifier.size(12.dp))
                if (record.isFavorite) Icon(LucideIcons.StarFilled, null, tint = Color(0xFFF59E0B), modifier = Modifier.size(12.dp))
                Text(
                    text = "${record.contentDeviceName} · ${formatCardTime(record.createdAt)}",
                    fontSize = 11.sp,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                    modifier = Modifier.weight(1f),
                )
                if (record.sizeBytes > 0L) {
                    Text(formatBytesCompact(record.sizeBytes), fontSize = 10.5.sp, fontFamily = FontFamily.Monospace, color = MaterialTheme.colorScheme.onSurfaceVariant)
                }
            }
            if (redacted) {
                Text(
                    text = "••••••••（敏感内容，点击临时查看）",
                    fontSize = 12.5.sp,
                    color = Color(0xFFFF9500),
                    modifier = Modifier.clickable { revealed = true },
                )
            } else {
                if (!record.note.isNullOrBlank()) {
                    Text("备注：${record.note}", fontSize = 12.sp, fontWeight = FontWeight.Medium, color = Color(0xFF007AFF), maxLines = 2, overflow = TextOverflow.Ellipsis)
                }
                if (record.kind == "image" && bmp != null) {
                    Box(modifier = Modifier.fillMaxWidth().height(110.dp).clip(RoundedCornerShape(8.dp))) {
                        CheckerboardCanvas(modifier = Modifier.matchParentSize())
                        Image(bmp, contentDescription = null, modifier = Modifier.fillMaxSize(), contentScale = ContentScale.Fit)
                    }
                } else {
                    Text(
                        text = record.summary.ifBlank { record.fileName ?: "（无摘要）" },
                        fontSize = 12.5.sp,
                        maxLines = 3,
                        overflow = TextOverflow.Ellipsis,
                        color = MaterialTheme.colorScheme.onSurface,
                    )
                }
            }
        }
    }
}

@Composable
internal fun TransferTaskRow(
    task: LiveTransferState,
    title: String,
    surfaceBg: Color,
    hairline: Color,
    onRetry: () -> Unit,
    onCancel: () -> Unit,
) {
    val directionLabel = if (task.direction == "upload") "上传" else "下载"
    val channelLabel = if (task.sourceKind == "hub") "Go Hub" else "局域网"
    val stateLabel = when (task.state) {
        "pending" -> "排队中"
        "running" -> "传输中"
        "paused" -> "等待手动下载"
        "completed" -> "已完成"
        "failed" -> "传输失败"
        else -> task.state
    }
    val progress = task.progress
    val pct = (progress * 100).toInt()

    Surface(
        shape = RoundedCornerShape(14.dp),
        color = surfaceBg,
        modifier = Modifier.fillMaxWidth().border(0.6.dp, hairline, RoundedCornerShape(14.dp)),
    ) {
        Column(modifier = Modifier.padding(horizontal = 12.dp, vertical = 10.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                Box(
                    modifier = Modifier
                        .size(30.dp)
                        .clip(RoundedCornerShape(8.dp))
                        .background(
                            when (task.state) {
                                "completed" -> Color(0xFF52C41A).copy(alpha = 0.14f)
                                "failed" -> Color(0xFFFF4D4F).copy(alpha = 0.14f)
                                else -> Color(0xFF1677FF).copy(alpha = 0.14f)
                            },
                        ),
                    contentAlignment = Alignment.Center,
                ) {
                    Icon(
                        imageVector = when {
                            task.state == "completed" -> LucideIcons.CircleCheck
                            task.state == "failed" -> LucideIcons.AlertCircle
                            task.direction == "upload" -> LucideIcons.Upload
                            else -> LucideIcons.Download
                        },
                        contentDescription = null,
                        tint = when (task.state) {
                            "completed" -> Color(0xFF52C41A)
                            "failed" -> Color(0xFFFF4D4F)
                            else -> Color(0xFF1677FF)
                        },
                        modifier = Modifier.size(16.dp),
                    )
                }
                Column(modifier = Modifier.weight(1f)) {
                    Text(title, fontWeight = FontWeight.Medium, fontSize = 13.5.sp, maxLines = 1, overflow = TextOverflow.Ellipsis)
                    Text(
                        "$directionLabel · ${formatBytesCompact(task.plaintextBytes)} · $channelLabel · $stateLabel",
                        fontSize = 11.5.sp,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                    )
                }
                if (task.state == "failed" || task.state == "paused") {
                    TextButton(onClick = onRetry, contentPadding = PaddingValues(horizontal = 8.dp)) {
                        Text(if (task.state == "paused") "开始" else "重试", fontSize = 12.sp)
                    }
                } else if (task.state == "running" || task.state == "pending") {
                    TextButton(onClick = onCancel, contentPadding = PaddingValues(horizontal = 8.dp)) {
                        Text("取消", fontSize = 12.sp, color = Color(0xFFFF3B30))
                    }
                }
            }
            if (task.state in setOf("running", "pending")) {
                val speed = task.formattedSpeed()
                val label = if (speed != null) "$pct% · $speed" else "$pct%"
                Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    SleekTransferBar(
                        progress = progress,
                        modifier = Modifier.weight(1f),
                    )
                    Text(
                        label,
                        fontSize = 11.sp,
                        color = Color(0xFF0A84FF),
                        style = LocalTextStyle.current.copy(fontFeatureSettings = "tnum"),
                    )
                }
            }
            if (task.state == "failed" && !task.lastError.isNullOrBlank()) {
                Text(
                    text = "原因：${humanTransferError(task.lastError)}",
                    fontSize = 11.sp,
                    color = Color(0xFFFF4D4F),
                    maxLines = 2,
                    overflow = TextOverflow.Ellipsis,
                )
            }
        }
    }
}

/** 1:1 对齐 EcoPaste AndroidFileDetailsDrawer：列出多文件/目录内全部文件，逐项支持打开/安装 APK 与另存为，底部支持批量导出。 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun AndroidFileDetailsDrawer(
    entity: ClipboardItemEntity,
    runtime: PurePasteRuntime,
    surfaceBg: Color,
    hairline: Color,
    onSaveFile: (File, String) -> Unit,
    onExportZip: (File) -> Unit,
    onDismiss: () -> Unit,
) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    var snapshotFile by remember(entity.id) { mutableStateOf<File?>(null) }
    var externalTreeUri by remember(entity.id) { mutableStateOf<Uri?>(null) }
    var entries by remember(entity.id) { mutableStateOf<List<ResolvedFileEntry>>(emptyList()) }
    var loading by remember(entity.id) { mutableStateOf(true) }

    LaunchedEffect(entity.id, entity.sourceRevision) {
        loading = true
        val info = runtime.localContentInfo(entity.syncKey)
        val snap = info?.file?.takeIf(File::exists)
        snapshotFile = snap
        externalTreeUri = info?.externalUri?.takeIf { info.isExternalTree }
        entries = when {
            snap != null -> SafFileHelper.listSnapshotEntries(snap, parseFileSummaryNames(entity.content))
            info?.externalUri != null && info.isExternalTree -> {
                val listed = withContext(Dispatchers.IO) { SafFileHelper.listExternalTreeFiles(context, info.externalUri) }
                if (listed.isNotEmpty()) {
                    listed.map { (uri, name, size) ->
                        ResolvedFileEntry(name, name, size, null, null, externalUri = uri)
                    }
                } else {
                    parseFileSummaryNames(entity.content).map { ResolvedFileEntry(it, it, null, null, null) }
                }
            }
            info?.externalUri != null -> {
                val singleName = parseFileSummaryNames(entity.content).firstOrNull() ?: entity.summary.orEmpty().ifBlank { "file" }
                listOf(ResolvedFileEntry(singleName, singleName, entity.sizeBytes, null, null, externalUri = info.externalUri))
            }
            else -> SafFileHelper.listSnapshotEntries(null, parseFileSummaryNames(entity.content))
        }
        loading = false
    }

    suspend fun resolveSingleFile(entry: ResolvedFileEntry): File? {
        if (entry.localFile != null && entry.localFile.isFile) return entry.localFile
        val snap = snapshotFile ?: return null
        val zipEntry = entry.zipEntryName ?: return null
        return SafFileHelper.extractZipEntryToCache(context, snap, zipEntry)
    }

    ModalBottomSheet(onDismissRequest = onDismiss) {
        Column(
            modifier = Modifier.fillMaxWidth().verticalScroll(rememberScrollState()).padding(horizontal = 18.dp, vertical = 4.dp),
            verticalArrangement = Arrangement.spacedBy(10.dp),
        ) {
            MobileSheetHeader(
                icon = LucideIcons.FolderOpen,
                iconBg = Color(0xFFF97316),
                title = "文件详情 (${entries.size})",
                subtitle = entity.sizeBytes?.takeIf { it > 0 }?.let { "总体积 ${formatBytesCompact(it)}" } ?: "点击单个文件打开或另存",
                onClose = onDismiss,
            )

            if (loading) {
                Box(modifier = Modifier.fillMaxWidth().padding(vertical = 24.dp), contentAlignment = Alignment.Center) {
                    CircularProgressIndicator(modifier = Modifier.size(24.dp), strokeWidth = 2.dp)
                }
            } else {
                entries.forEach { entry ->
                    val available = entry.externalUri != null || entry.localFile?.isFile == true || (snapshotFile?.isFile == true && entry.zipEntryName != null)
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
                            Icon(
                                imageVector = fileIconForName(entry.displayName),
                                contentDescription = null,
                                tint = if (available) Color(0xFF007AFF) else MaterialTheme.colorScheme.onSurfaceVariant,
                                modifier = Modifier.size(20.dp),
                            )
                            Column(modifier = Modifier.weight(1f)) {
                                Text(entry.displayName, fontSize = 13.5.sp, fontWeight = FontWeight.Medium, maxLines = 1, overflow = TextOverflow.Ellipsis)
                                val sub = buildList {
                                    entry.sizeBytes?.takeIf { it >= 0 }?.let { add(formatBytesCompact(it)) }
                                    if (entry.relativePath != entry.displayName) add(entry.relativePath)
                                    if (!available) add("本地文件不可用")
                                }.joinToString(" · ")
                                if (sub.isNotBlank()) {
                                    Text(sub, fontSize = 11.sp, color = MaterialTheme.colorScheme.onSurfaceVariant, maxLines = 1, overflow = TextOverflow.Ellipsis)
                                }
                            }
                            if (available) {
                                IconButton(
                                    onClick = {
                                        scope.launch {
                                            val extUri = entry.externalUri
                                            if (extUri != null) {
                                                val (_, msg) = SafFileHelper.openExternalUri(context, extUri, entry.displayName, isTree = false)
                                                Toast.makeText(context, msg, Toast.LENGTH_SHORT).show()
                                            } else {
                                                val resolved = resolveSingleFile(entry)
                                                if (resolved != null) {
                                                    val (_, msg) = SafFileHelper.openLocalFile(context, resolved, entry.displayName)
                                                    Toast.makeText(context, msg, Toast.LENGTH_SHORT).show()
                                                } else {
                                                    Toast.makeText(context, "无法读取该文件", Toast.LENGTH_SHORT).show()
                                                }
                                            }
                                        }
                                    },
                                    modifier = Modifier.size(32.dp),
                                ) {
                                    Icon(LucideIcons.ExternalLink, contentDescription = "打开", tint = Color(0xFF007AFF), modifier = Modifier.size(18.dp))
                                }
                                IconButton(
                                    onClick = {
                                        scope.launch {
                                            val extUri = entry.externalUri
                                            if (extUri != null) {
                                                val (ok, msg) = SafFileHelper.shareExternalUri(context, extUri, entry.displayName, isTree = false)
                                                if (!ok) Toast.makeText(context, msg, Toast.LENGTH_SHORT).show()
                                            } else {
                                                val resolved = resolveSingleFile(entry)
                                                if (resolved != null) {
                                                    val (ok, msg) = SafFileHelper.shareLocalFile(context, resolved, entry.displayName)
                                                    if (!ok) Toast.makeText(context, msg, Toast.LENGTH_SHORT).show()
                                                } else {
                                                    Toast.makeText(context, "无法读取该文件", Toast.LENGTH_SHORT).show()
                                                }
                                            }
                                        }
                                    },
                                    modifier = Modifier.size(32.dp),
                                ) {
                                    Icon(LucideIcons.Share2, contentDescription = "分享", tint = MaterialTheme.colorScheme.onSurfaceVariant, modifier = Modifier.size(18.dp))
                                }
                                if (entry.externalUri == null) {
                                    IconButton(
                                        onClick = {
                                            scope.launch {
                                                val resolved = resolveSingleFile(entry)
                                                if (resolved != null) {
                                                    onDismiss()
                                                    onSaveFile(resolved, entry.displayName)
                                                } else {
                                                    Toast.makeText(context, "无法读取该文件", Toast.LENGTH_SHORT).show()
                                                }
                                            }
                                        },
                                        modifier = Modifier.size(32.dp),
                                    ) {
                                        Icon(LucideIcons.Download, contentDescription = "另存为", tint = MaterialTheme.colorScheme.onSurfaceVariant, modifier = Modifier.size(18.dp))
                                    }
                                }
                            }
                        }
                    }
                }
            }

            snapshotFile?.let { snap ->
                Row(horizontalArrangement = Arrangement.spacedBy(8.dp), modifier = Modifier.fillMaxWidth()) {
                    FilledTonalButton(
                        onClick = {
                            scope.launch {
                                val fallback = entries.firstOrNull()?.displayName ?: snap.name
                                val (ok, msg) = SafFileHelper.shareZipOrDirectory(context, snap, fallback)
                                if (!ok) Toast.makeText(context, msg, Toast.LENGTH_SHORT).show()
                            }
                        },
                        shape = CircleShape,
                        modifier = Modifier.weight(1f),
                    ) { Text(if (entries.size > 1) "分享全部" else "分享") }
                    Button(
                        onClick = {
                            onDismiss()
                            if (snap.isDirectory || snap.name.lowercase().endsWith(".zip")) {
                                onExportZip(snap)
                            } else {
                                val name = entries.firstOrNull()?.displayName ?: snap.name
                                onSaveFile(snap, name)
                            }
                        },
                        shape = CircleShape,
                        colors = ButtonDefaults.buttonColors(containerColor = Color(0xFF007AFF)),
                        modifier = Modifier.weight(1.4f),
                    ) { Text(if (entries.size > 1) "批量导出到文件夹" else "另存到本机") }
                }
            }
            if (snapshotFile == null) {
                externalTreeUri?.let { treeUri ->
                    Row(horizontalArrangement = Arrangement.spacedBy(8.dp), modifier = Modifier.fillMaxWidth()) {
                        FilledTonalButton(
                            onClick = {
                                scope.launch {
                                    val fallback = entries.firstOrNull()?.displayName ?: entity.summary.orEmpty().ifBlank { "files" }
                                    val (ok, msg) = SafFileHelper.shareExternalUri(context, treeUri, fallback, isTree = true)
                                    if (!ok) Toast.makeText(context, msg, Toast.LENGTH_SHORT).show()
                                }
                            },
                            shape = CircleShape,
                            modifier = Modifier.weight(1f),
                        ) { Text(if (entries.size > 1) "分享全部" else "分享") }
                        Button(
                            onClick = {
                                val (_, msg) = SafFileHelper.openExternalUri(context, treeUri, entity.summary.orEmpty(), isTree = true)
                                Toast.makeText(context, msg, Toast.LENGTH_SHORT).show()
                            },
                            shape = CircleShape,
                            colors = ButtonDefaults.buttonColors(containerColor = Color(0xFF007AFF)),
                            modifier = Modifier.weight(1.4f),
                        ) { Text("打开保存目录") }
                    }
                }
            }
            Spacer(Modifier.height(16.dp))
        }
    }
}

/** 统一底部抽屉头部（对齐 EcoPaste MobileSheet）。 */
@Composable
internal fun MobileSheetHeader(
    icon: ImageVector,
    iconBg: Color,
    title: String,
    subtitle: String? = null,
    extraActions: @Composable RowScope.() -> Unit = {},
    onClose: () -> Unit,
) {
    Row(
        modifier = Modifier.fillMaxWidth(),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(10.dp),
    ) {
        Box(
            modifier = Modifier
                .size(34.dp)
                .clip(RoundedCornerShape(10.dp))
                .background(iconBg.copy(alpha = 0.14f)),
            contentAlignment = Alignment.Center,
        ) {
            Icon(icon, contentDescription = null, tint = iconBg, modifier = Modifier.size(18.dp))
        }
        Column(modifier = Modifier.weight(1f)) {
            Text(title, fontSize = 16.sp, fontWeight = FontWeight.Bold, maxLines = 1, overflow = TextOverflow.Ellipsis)
            if (!subtitle.isNullOrBlank()) {
                Text(subtitle, fontSize = 11.5.sp, color = MaterialTheme.colorScheme.onSurfaceVariant, maxLines = 1, overflow = TextOverflow.Ellipsis)
            }
        }
        extraActions()
        IconButton(onClick = onClose, modifier = Modifier.size(30.dp)) {
            Icon(LucideIcons.X, contentDescription = "关闭", tint = MaterialTheme.colorScheme.onSurfaceVariant, modifier = Modifier.size(18.dp))
        }
    }
}

@Composable
internal fun ClipboardCardListPage(
    runtime: PurePasteRuntime,
    query: ClipboardQuery,
    redactSecrets: Boolean,
    fileLimit: Int,
    deletePolicy: DeletePolicy,
    isFavoriteTab: Boolean,
    callbacks: CardActionCallbacks,
    onImportFiles: () -> Unit = {},
    onOpenLan: () -> Unit = {},
) {
    val items by remember(query) { runtime.clipboardRepository.observe(query) }.collectAsState(initial = emptyList())
    if (items.isEmpty()) {
        Box(modifier = Modifier.fillMaxSize().padding(horizontal = 32.dp), contentAlignment = Alignment.Center) {
            Column(horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(10.dp)) {
                Box(
                    modifier = Modifier
                        .size(64.dp)
                        .clip(CircleShape)
                        .background(Color(0xFF007AFF).copy(alpha = 0.09f)),
                    contentAlignment = Alignment.Center,
                ) {
                    Icon(
                        if (query.keyword.isNotBlank()) LucideIcons.SearchX else LucideIcons.ClipboardPaste,
                        contentDescription = null,
                        tint = Color(0xFF007AFF).copy(alpha = 0.72f),
                        modifier = Modifier.size(30.dp),
                    )
                }
                Text(
                    text = if (query.keyword.isNotBlank()) "未找到匹配的剪贴板记录" else "暂无剪贴板记录",
                    fontSize = 15.sp,
                    fontWeight = FontWeight.SemiBold,
                    color = MaterialTheme.colorScheme.onSurface.copy(alpha = 0.85f),
                )
                Text(
                    text = if (query.keyword.isNotBlank()) "试试更换关键词或切换分类标签" else "复制文字、图片或链接后将自动收录，也可直接导入文件或连接电脑同步",
                    fontSize = 12.5.sp,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                    textAlign = TextAlign.Center,
                    lineHeight = 18.sp,
                )
                if (query.keyword.isBlank()) {
                    Spacer(Modifier.height(4.dp))
                    Row(horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                        FilledTonalButton(
                            onClick = onOpenLan,
                            shape = CircleShape,
                            contentPadding = PaddingValues(horizontal = 16.dp, vertical = 0.dp),
                            modifier = Modifier.height(36.dp),
                        ) {
                            Icon(LucideIcons.Wifi, null, modifier = Modifier.size(15.dp))
                            Spacer(Modifier.width(5.dp))
                            Text("局域网配对", fontSize = 12.5.sp)
                        }
                        OutlinedButton(
                            onClick = onImportFiles,
                            shape = CircleShape,
                            contentPadding = PaddingValues(horizontal = 16.dp, vertical = 0.dp),
                            modifier = Modifier.height(36.dp),
                        ) {
                            Icon(LucideIcons.Upload, null, modifier = Modifier.size(15.dp))
                            Spacer(Modifier.width(5.dp))
                            Text("导入文件", fontSize = 12.5.sp)
                        }
                    }
                }
            }
        }
    } else {
        val listState = rememberLazyListState()
        val topKey = items.firstOrNull()?.let { "${it.id}:${it.updatedAt}" }
        var previousTopKey by remember(query) { mutableStateOf<String?>(null) }
        LaunchedEffect(query) {
            listState.scrollToItem(0)
        }
        LaunchedEffect(topKey) {
            if (topKey != null && previousTopKey != null && topKey != previousTopKey && listState.firstVisibleItemIndex <= 2) {
                listState.scrollToItem(0)
            }
            previousTopKey = topKey
        }
        LazyColumn(
            state = listState,
            modifier = Modifier.fillMaxSize(),
            contentPadding = PaddingValues(start = 12.dp, end = 12.dp, top = 4.dp, bottom = 18.dp),
            verticalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            items(items, key = { it.id }) { item ->
                SharedClipboardCard(
                    item = item,
                    runtime = runtime,
                    keyword = query.keyword,
                    redactSecrets = redactSecrets,
                    fileItemLimit = fileLimit,
                    callbacks = callbacks,
                    compact = false,
                    canDelete = deletePolicy.canDelete(item, isFavoriteTab),
                )
            }
        }
    }
}

@Composable
internal fun CategoryPillChip(
    label: String,
    icon: ImageVector?,
    dotColor: Color?,
    selected: Boolean,
    surfaceBg: Color,
    onClick: () -> Unit,
) {
    Surface(
        shape = CircleShape,
        color = if (selected) Color(0xFF007AFF) else surfaceBg,
        shadowElevation = if (selected) 1.5.dp else 0.dp,
        modifier = Modifier
            .clip(CircleShape)
            .clickable(onClick = onClick),
    ) {
        Row(
            modifier = Modifier.padding(horizontal = 10.dp, vertical = 6.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(3.5.dp),
        ) {
            if (dotColor != null) {
                Box(
                    modifier = Modifier
                        .size(7.5.dp)
                        .clip(CircleShape)
                        .background(if (selected) Color.White else dotColor),
                )
            } else if (icon != null) {
                Icon(
                    icon,
                    contentDescription = null,
                    tint = if (selected) Color.White else MaterialTheme.colorScheme.onSurfaceVariant,
                    modifier = Modifier.size(13.dp),
                )
            }
            Text(
                text = label,
                fontSize = 12.sp,
                fontWeight = FontWeight.Medium,
                color = if (selected) Color.White else MaterialTheme.colorScheme.onSurfaceVariant,
            )
        }
    }
}

fun platformDisplayName(platform: String): String = when (platform.lowercase()) {
    "macos" -> "macOS"
    "windows" -> "Windows"
    "android" -> "Android"
    else -> platform.ifBlank { "未知设备" }
}

fun platformDeviceIcon(platform: String): ImageVector = when (platform.lowercase()) {
    "macos" -> LucideIcons.Laptop
    "windows" -> LucideIcons.Monitor
    "android" -> LucideIcons.Smartphone
    else -> LucideIcons.MonitorSmartphone
}

@Composable
internal fun SheetActionItem(
    icon: ImageVector,
    label: String,
    tint: Color = MaterialTheme.colorScheme.onSurface,
    onClick: () -> Unit,
) {
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .clip(RoundedCornerShape(12.dp))
            .clickable(onClick = onClick)
            .padding(horizontal = 10.dp, vertical = 12.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(12.dp),
    ) {
        Icon(icon, null, tint = tint, modifier = Modifier.size(20.dp))
        Text(label, fontSize = 14.5.sp, color = tint)
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun GroupManagerSheet(
    groups: List<ClipboardGroupEntity>,
    runtime: PurePasteRuntime,
    onDismiss: () -> Unit,
) {
    val scope = rememberCoroutineScope()
    val palette = listOf("#007AFF", "#34C759", "#FF9500", "#AF52DE", "#FF2D55", "#0D9488")
    var newName by remember { mutableStateOf("") }
    var newColor by remember { mutableStateOf(palette.first()) }
    var editingGroup by remember { mutableStateOf<ClipboardGroupEntity?>(null) }
    var editName by remember { mutableStateOf("") }
    var deleteGroupTarget by remember { mutableStateOf<ClipboardGroupEntity?>(null) }

    ModalBottomSheet(onDismissRequest = onDismiss) {
        Column(modifier = Modifier.fillMaxWidth().verticalScroll(rememberScrollState()).padding(horizontal = 18.dp, vertical = 4.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) {
            MobileSheetHeader(
                icon = LucideIcons.Bookmark,
                iconBg = Color(0xFF007AFF),
                title = "自定义分组管理",
                subtitle = "支持排序、显隐、颜色标记与跨端同步",
                onClose = onDismiss,
            )
            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                OutlinedTextField(
                    value = newName,
                    onValueChange = { newName = it },
                    placeholder = { Text("新建分组名称") },
                    singleLine = true,
                    modifier = Modifier.weight(1f),
                )
                Button(
                    onClick = {
                        val trimmed = newName.trim()
                        if (trimmed.isNotEmpty()) {
                            newName = ""
                            scope.launch { runtime.saveGroup(null, trimmed, newColor, false, groups.size) }
                        }
                    },
                    shape = CircleShape,
                ) { Text("添加") }
            }
            Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                palette.forEach { hex ->
                    Box(
                        modifier = Modifier
                            .size(20.dp)
                            .clip(CircleShape)
                            .background(parseHexColor(hex) ?: Color(0xFF007AFF))
                            .border(if (newColor == hex) 2.dp else 0.dp, Color.Black.copy(alpha = 0.65f), CircleShape)
                            .clickable { newColor = hex },
                    )
                }
            }
            groups.forEachIndexed { idx, group ->
                Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(4.dp)) {
                    Box(Modifier.size(10.dp).clip(CircleShape).background(parseHexColor(group.icon) ?: Color(0xFF007AFF)))
                    Spacer(Modifier.width(4.dp))
                    Text(group.name, modifier = Modifier.weight(1f), fontSize = 14.sp, maxLines = 1, overflow = TextOverflow.Ellipsis)
                    IconButton(
                        onClick = {
                            if (idx > 0) {
                                val prev = groups[idx - 1]
                                scope.launch {
                                    runtime.saveGroup(group.id, group.name, group.icon, group.isHidden, idx - 1)
                                    runtime.saveGroup(prev.id, prev.name, prev.icon, prev.isHidden, idx)
                                }
                            }
                        },
                        enabled = idx > 0,
                        modifier = Modifier.size(28.dp),
                    ) {
                        Icon(LucideIcons.ChevronUp, contentDescription = "上移", modifier = Modifier.size(17.dp))
                    }
                    IconButton(
                        onClick = {
                            if (idx < groups.lastIndex) {
                                val next = groups[idx + 1]
                                scope.launch {
                                    runtime.saveGroup(group.id, group.name, group.icon, group.isHidden, idx + 1)
                                    runtime.saveGroup(next.id, next.name, next.icon, next.isHidden, idx)
                                }
                            }
                        },
                        enabled = idx < groups.lastIndex,
                        modifier = Modifier.size(28.dp),
                    ) {
                        Icon(LucideIcons.ChevronDown, contentDescription = "下移", modifier = Modifier.size(17.dp))
                    }
                    IconButton(
                        onClick = { scope.launch { runtime.saveGroup(group.id, group.name, group.icon, !group.isHidden, group.sortOrder) } },
                        modifier = Modifier.size(28.dp),
                    ) {
                        Icon(if (group.isHidden) LucideIcons.EyeOff else LucideIcons.Eye, contentDescription = "显示/隐藏", modifier = Modifier.size(16.dp))
                    }
                    IconButton(
                        onClick = { editingGroup = group; editName = group.name },
                        modifier = Modifier.size(28.dp),
                    ) {
                        Icon(LucideIcons.Pencil, contentDescription = "重命名", modifier = Modifier.size(16.dp))
                    }
                    IconButton(onClick = { deleteGroupTarget = group }, modifier = Modifier.size(28.dp)) {
                        Icon(LucideIcons.Trash2, contentDescription = "删除", tint = Color(0xFFFF3B30), modifier = Modifier.size(16.dp))
                    }
                }
            }
            Spacer(Modifier.height(16.dp))
        }
    }

    editingGroup?.let { target ->
        AlertDialog(
            onDismissRequest = { editingGroup = null },
            title = { Text("编辑分组") },
            text = { OutlinedTextField(value = editName, onValueChange = { editName = it }, singleLine = true) },
            confirmButton = {
                TextButton(onClick = {
                    val trimmed = editName.trim()
                    if (trimmed.isNotEmpty()) {
                        scope.launch { runtime.saveGroup(target.id, trimmed, target.icon, target.isHidden, target.sortOrder) }
                    }
                    editingGroup = null
                }) { Text("保存") }
            },
            dismissButton = { TextButton(onClick = { editingGroup = null }) { Text("取消") } },
        )
    }

    deleteGroupTarget?.let { target ->
        AlertDialog(
            onDismissRequest = { deleteGroupTarget = null },
            title = { Text("确认删除分组「${target.name}」？") },
            text = { Text("分组内的剪贴板记录不会丢失，会保留在全部历史中。") },
            confirmButton = {
                TextButton(onClick = {
                    deleteGroupTarget = null
                    scope.launch { runtime.deleteGroup(target.id) }
                }) { Text("删除", color = Color(0xFFFF3B30)) }
            },
            dismissButton = { TextButton(onClick = { deleteGroupTarget = null }) { Text("取消") } },
        )
    }
}
