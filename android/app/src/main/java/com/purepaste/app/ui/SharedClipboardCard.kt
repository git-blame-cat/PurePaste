package com.purepaste.app.ui

import android.graphics.BitmapFactory
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.OpenInNew
import androidx.compose.material.icons.automirrored.filled.StickyNote2
import androidx.compose.material.icons.automirrored.filled.TextSnippet
import androidx.compose.material.icons.filled.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.purepaste.app.storage.ClipboardListItem
import com.purepaste.app.storage.SyncBlobTransferEntity
import java.io.File
import java.time.Instant
import java.time.ZoneId
import java.time.format.DateTimeFormatter
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

enum class CardAction(val wire: String, val title: String, val icon: ImageVector) {
    COPY("copy", "复制", Icons.Default.ContentCopy),
    PASTE("paste", "粘贴", Icons.Default.ContentPaste),
    PASTE_PLAIN("paste_plain", "纯文本粘贴", Icons.AutoMirrored.Filled.TextSnippet),
    PASTE_PATH("paste_path", "粘贴路径", Icons.Default.Route),
    COPY_PLAIN("copy_plain", "复制纯文本", Icons.Default.TextFields),
    OPEN("open", "打开链接", Icons.AutoMirrored.Filled.OpenInNew),
    EMAIL("email", "发邮件", Icons.Default.Email),
    SHOW_IN_FOLDER("show_in_folder", "在文件中显示", Icons.Default.FolderOpen),
    NOTE("note", "备注", Icons.Default.EditNote),
    FAVORITE("favorite", "收藏", Icons.Default.Favorite),
    PIN("pin", "置顶", Icons.Default.PushPin),
    DELETE("delete", "删除", Icons.Default.Delete),
    ;

    companion object {
        val defaultOrder = entries.joinToString(",") { it.wire }
        fun parse(value: String): List<CardAction> = value.split(',').mapNotNull { key -> entries.firstOrNull { it.wire == key } }.distinct().ifEmpty { entries }
    }
}

data class CardCallbacks(
    val onCopy: () -> Unit,
    val onPrimary: () -> Unit = onCopy,
    val onPaste: () -> Unit = onCopy,
    val onPastePlain: () -> Unit = onCopy,
    val onPastePath: () -> Unit = onCopy,
    val onCopyPlain: () -> Unit = onCopy,
    val onOpen: () -> Unit = {},
    val onEmail: () -> Unit = {},
    val onShowInFolder: () -> Unit = {},
    val onNote: () -> Unit = {},
    val onGroup: () -> Unit = {},
    val onFavorite: () -> Unit = {},
    val onPin: () -> Unit = {},
    val onPreview: () -> Unit = {},
    val onRetry: () -> Unit = {},
    val onCancelTransfer: () -> Unit = {},
    val onDelete: () -> Unit = {},
)

@OptIn(ExperimentalFoundationApi::class)
@Composable
fun SharedClipboardCard(
    item: ClipboardListItem,
    searchKeyword: String,
    redactSensitive: Boolean,
    actions: List<CardAction>,
    actionsAlwaysVisible: Boolean,
    callbacks: CardCallbacks,
    transfer: SyncBlobTransferEntity? = null,
    fileItemLimit: Int = 3,
    sourceIcon: ImageBitmap? = null,
    modifier: Modifier = Modifier,
) {
    var menu by remember { mutableStateOf(false) }
    var reveal by remember(item.id) { mutableStateOf(false) }
    var showNote by remember(item.id) { mutableStateOf(false) }
    val start = parsedColor(item.accentStart, MaterialTheme.colorScheme.primary)
    val end = parsedColor(item.accentEnd, MaterialTheme.colorScheme.tertiary)
    val body = if (showNote && !item.note.isNullOrBlank()) item.note else item.summary.orEmpty()
    val sensitiveHidden = item.isSensitive && redactSensitive && !reveal

    Box(modifier) {
        Surface(
            shape = RoundedCornerShape(18.dp),
            tonalElevation = 2.dp,
            modifier = Modifier.fillMaxWidth().clip(RoundedCornerShape(18.dp)).combinedClickable(
                onClick = {
                    if (item.kind == "files" && item.remoteFileState != null && item.remoteFileState != "available") callbacks.onRetry()
                    else callbacks.onPrimary()
                },
                onDoubleClick = callbacks.onPreview,
                onLongClick = { menu = true },
            ),
        ) {
            Column {
                Row(
                    Modifier.fillMaxWidth().background(Brush.horizontalGradient(listOf(start, end))).padding(horizontal = 14.dp, vertical = 9.dp),
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    Column(Modifier.weight(1f)) {
                        Text(contentType(item), color = Color.White, fontWeight = FontWeight.SemiBold, fontSize = 13.sp)
                        Text("${friendlyTime(item.updatedAt)} · ${item.contentDeviceName}", color = Color.White.copy(alpha = .86f), fontSize = 11.sp)
                    }
                    if (item.isFavorite) Icon(Icons.Default.Favorite, "已收藏", tint = Color.White, modifier = Modifier.size(16.dp))
                    if (item.isPinned) Icon(Icons.Default.PushPin, "已置顶", tint = Color.White, modifier = Modifier.padding(start = 6.dp).size(16.dp))
                    Surface(color = Color.White.copy(alpha = .22f), shape = RoundedCornerShape(8.dp), modifier = Modifier.padding(start = 8.dp).size(30.dp)) {
                        Box(contentAlignment = Alignment.Center) {
                            if (sourceIcon != null) Image(sourceIcon, item.sourceAppName ?: "来源应用", Modifier.fillMaxSize(), contentScale = androidx.compose.ui.layout.ContentScale.Crop)
                            else Text(item.sourceAppName?.take(1) ?: "P", color = Color.White, fontWeight = FontWeight.Bold)
                        }
                    }
                }

                when {
                    sensitiveHidden -> SensitiveMask { reveal = true }
                    item.kind == "image" -> Thumbnail(item)
                    else -> Text(
                        text = highlighted(body.ifBlank { "（无摘要）" }, searchKeyword),
                        maxLines = if (item.kind == "files") fileItemLimit.coerceIn(1, 5) else 6,
                        overflow = TextOverflow.Ellipsis,
                        fontSize = 14.sp,
                        modifier = Modifier.fillMaxWidth().padding(14.dp),
                    )
                }

                if (!item.note.isNullOrBlank()) {
                    TextButton(onClick = { showNote = !showNote }, modifier = Modifier.padding(horizontal = 6.dp)) {
                        Icon(Icons.AutoMirrored.Filled.StickyNote2, null, modifier = Modifier.size(15.dp))
                        Spacer(Modifier.width(4.dp)); Text(if (showNote) "显示正文" else "显示备注")
                    }
                }

                if (item.kind == "files" && item.remoteFileState != null && item.remoteFileState != "available") {
                    RemoteTransferState(item, transfer, callbacks)
                }

                HorizontalDivider(color = MaterialTheme.colorScheme.outlineVariant.copy(alpha = .5f))
                Row(Modifier.fillMaxWidth().padding(horizontal = 10.dp, vertical = 6.dp), verticalAlignment = Alignment.CenterVertically) {
                    Text(auxiliary(item), fontSize = 11.sp, color = MaterialTheme.colorScheme.onSurfaceVariant)
                    Spacer(Modifier.weight(1f))
                    if (actionsAlwaysVisible) ActionStrip(actions, callbacks)
                    SyncFacts(item, transfer, callbacks.onRetry)
                }
            }
        }
        DropdownMenu(expanded = menu, onDismissRequest = { menu = false }) {
            actions.forEach { action ->
                DropdownMenuItem(
                    text = { Text(dynamicActionTitle(action, item)) },
                    leadingIcon = { Icon(action.icon, null) },
                    onClick = { menu = false; callbacks.invoke(action) },
                )
            }
            HorizontalDivider()
            DropdownMenuItem(text = { Text("预览详情") }, leadingIcon = { Icon(Icons.Default.Visibility, null) }, onClick = { menu = false; callbacks.onPreview() })
            DropdownMenuItem(text = { Text("移动到分组") }, leadingIcon = { Icon(Icons.Default.Folder, null) }, onClick = { menu = false; callbacks.onGroup() })
            if (item.kind == "files" && item.remoteFileState != null && item.remoteFileState != "available") {
                DropdownMenuItem(text = { Text(if (item.remoteFileState == "failed") "重试拉取" else "下载远端文件") }, leadingIcon = { Icon(Icons.Default.Download, null) }, onClick = { menu = false; callbacks.onRetry() })
            }
            if (item.isSensitive && redactSensitive) DropdownMenuItem(text = { Text(if (reveal) "恢复脱敏" else "临时显示") }, leadingIcon = { Icon(Icons.Default.Password, null) }, onClick = { menu = false; reveal = !reveal })
        }
    }
}

@Composable private fun SensitiveMask(onReveal: () -> Unit) {
    Surface(color = MaterialTheme.colorScheme.surfaceVariant, shape = RoundedCornerShape(12.dp), modifier = Modifier.fillMaxWidth().padding(12.dp)) {
        Row(Modifier.padding(16.dp), verticalAlignment = Alignment.CenterVertically) {
            Icon(Icons.Default.Security, null); Spacer(Modifier.width(8.dp)); Text("敏感内容已脱敏", Modifier.weight(1f)); TextButton(onClick = onReveal) { Text("显示") }
        }
    }
}

@Composable private fun Thumbnail(item: ClipboardListItem) {
    val context = LocalContext.current
    val bitmap by produceState<android.graphics.Bitmap?>(null, item.thumbnailFile) {
        value = withContext(Dispatchers.IO) {
            item.thumbnailFile?.let { relative ->
                listOf(File(context.cacheDir, "thumbnails/$relative"), File(context.filesDir, relative), File(relative)).firstOrNull(File::isFile)?.let { BitmapFactory.decodeFile(it.absolutePath) }
            }
        }
    }
    if (bitmap != null) Image(bitmap!!.asImageBitmap(), "图片预览", Modifier.fillMaxWidth().heightIn(min = 140.dp, max = 300.dp), contentScale = androidx.compose.ui.layout.ContentScale.Crop)
    else Box(Modifier.fillMaxWidth().height(150.dp).background(MaterialTheme.colorScheme.surfaceVariant), contentAlignment = Alignment.Center) { Icon(Icons.Default.Image, "图片", Modifier.size(46.dp)) }
}

@Composable private fun ActionStrip(actions: List<CardAction>, callbacks: CardCallbacks) {
    Row(Modifier.widthIn(max = 210.dp).horizontalScroll(rememberScrollState())) {
        actions.take(6).forEach { action -> IconButton(onClick = { callbacks.invoke(action) }, modifier = Modifier.size(34.dp)) { Icon(action.icon, action.title, Modifier.size(17.dp)) } }
    }
}

@Composable private fun RemoteTransferState(item: ClipboardListItem, transfer: SyncBlobTransferEntity?, callbacks: CardCallbacks) {
    val progress = transfer?.progressFraction()
    Column(Modifier.fillMaxWidth().padding(horizontal = 12.dp, vertical = 4.dp)) {
        if (progress != null && transfer.state in setOf("pending", "running", "paused")) {
            LinearProgressIndicator(progress = { progress }, modifier = Modifier.fillMaxWidth())
            Row(verticalAlignment = Alignment.CenterVertically) {
                Text("${transfer.state.toTransferLabel()} · ${(progress * 100).toInt()}%", style = MaterialTheme.typography.labelSmall, modifier = Modifier.weight(1f))
                TextButton(onClick = callbacks.onCancelTransfer) { Text("取消") }
            }
        } else {
            AssistChip(
                onClick = callbacks.onRetry,
                label = { Text(if (item.remoteFileState == "failed" || transfer?.state == "failed") "拉取失败，点按重试" else "远端文件/ZIP，点按下载") },
                leadingIcon = { Icon(if (transfer?.state == "failed") Icons.Default.ErrorOutline else Icons.Default.CloudDownload, null, Modifier.size(16.dp)) },
            )
        }
    }
}

@Composable private fun SyncFacts(item: ClipboardListItem, transfer: SyncBlobTransferEntity?, onRetry: () -> Unit) {
    Icon(Icons.Default.Wifi, "局域网状态", tint = if (item.lanAcked) Color(0xFF22A06B) else MaterialTheme.colorScheme.outlineVariant, modifier = Modifier.padding(start = 6.dp).size(15.dp))
    Icon(Icons.Default.Cloud, "Hub 状态", tint = if (item.hubAckedSeq != null) Color(0xFF22A06B) else MaterialTheme.colorScheme.outlineVariant, modifier = Modifier.padding(start = 6.dp).size(15.dp))
    if (transfer?.state == "failed" || !transfer?.lastError.isNullOrBlank()) {
        IconButton(onClick = onRetry, modifier = Modifier.size(28.dp)) { Icon(Icons.Default.ErrorOutline, "传输失败，重试", tint = MaterialTheme.colorScheme.error, modifier = Modifier.size(16.dp)) }
    }
}

private fun CardCallbacks.invoke(action: CardAction) = when (action) {
    CardAction.COPY -> onCopy(); CardAction.PASTE -> onPaste(); CardAction.PASTE_PLAIN -> onPastePlain()
    CardAction.PASTE_PATH -> onPastePath(); CardAction.COPY_PLAIN -> onCopyPlain(); CardAction.OPEN -> onOpen()
    CardAction.EMAIL -> onEmail(); CardAction.SHOW_IN_FOLDER -> onShowInFolder(); CardAction.NOTE -> onNote()
    CardAction.FAVORITE -> onFavorite(); CardAction.PIN -> onPin(); CardAction.DELETE -> onDelete()
}

private fun dynamicActionTitle(action: CardAction, item: ClipboardListItem): String = when (action) {
    CardAction.FAVORITE -> if (item.isFavorite) "取消收藏" else "收藏"
    CardAction.PIN -> if (item.isPinned) "取消置顶" else "置顶"
    else -> action.title
}

fun SyncBlobTransferEntity.progressFraction(): Float {
    if (chunkCount <= 0) return if (state == "completed") 1f else 0f
    val verified = verifiedRanges.split(',').filter(String::isNotBlank).sumOf { token ->
        val values = token.split('-').mapNotNull(String::toIntOrNull)
        if (values.size == 2) values[1] - values[0] + 1 else 1
    }
    return (verified.toFloat() / chunkCount).coerceIn(0f, 1f)
}

private fun String.toTransferLabel(): String = when (this) {
    "pending" -> "等待中"; "running" -> "传输中"; "paused" -> "已暂停"; "failed" -> "失败"; "completed" -> "完成"; else -> this
}

private fun contentType(item: ClipboardListItem): String = when {
    item.kind == "image" -> "图片"
    item.kind == "files" -> if (item.fileTypes?.contains("zip", true) == true) "ZIP" else "文件"
    item.subKind == "html" -> "HTML 富文本"
    item.subKind == "rtf" -> "RTF 富文本"
    item.subKind == "url" -> "链接"
    item.subKind == "email" -> "邮箱"
    item.subKind == "color" -> "颜色"
    else -> "文本"
}

private fun auxiliary(item: ClipboardListItem): String = when (item.kind) {
    "image" -> listOfNotNull(item.width?.let { w -> item.height?.let { "$w×$it" } }, item.sizeBytes?.let(::formatBytes)).joinToString(" · ")
    "files" -> item.sizeBytes?.let(::formatBytes) ?: "文件"
    else -> "${item.textCharCount ?: item.summary?.length ?: 0} 字符"
}

private fun formatBytes(bytes: Long): String = when {
    bytes >= 1L shl 30 -> "%.1f GB".format(bytes.toDouble() / (1L shl 30))
    bytes >= 1L shl 20 -> "%.1f MB".format(bytes.toDouble() / (1L shl 20))
    bytes >= 1L shl 10 -> "%.1f KB".format(bytes.toDouble() / (1L shl 10))
    else -> "$bytes B"
}

private fun friendlyTime(value: String): String = runCatching {
    val time = Instant.parse(value).atZone(ZoneId.systemDefault())
    val now = java.time.ZonedDateTime.now()
    when {
        time.toLocalDate() == now.toLocalDate() -> "今日 ${time.format(DateTimeFormatter.ofPattern("HH:mm"))}"
        time.year == now.year -> time.format(DateTimeFormatter.ofPattern("MM-dd HH:mm"))
        else -> time.format(DateTimeFormatter.ofPattern("yyyy-MM-dd HH:mm"))
    }
}.getOrDefault(value.take(16))

@Composable private fun highlighted(text: String, keyword: String): AnnotatedString {
    val highlight = MaterialTheme.colorScheme.tertiaryContainer
    return remember(text, keyword, highlight) {
        val tokens = keyword.trim().split(Regex("\\s+")).filter(String::isNotBlank).distinctBy(String::lowercase)
        if (tokens.isEmpty()) AnnotatedString(text) else buildAnnotatedString {
            var cursor = 0
            while (cursor < text.length) {
                val match = tokens.map { token -> token to text.indexOf(token, cursor, ignoreCase = true) }
                    .filter { it.second >= 0 }.minByOrNull { it.second }
                val index = match?.second ?: -1
                if (index < 0) { append(text.substring(cursor)); break }
                append(text.substring(cursor, index))
                val length = requireNotNull(match).first.length
                pushStyle(SpanStyle(background = highlight, fontWeight = FontWeight.SemiBold)); append(text.substring(index, index + length)); pop()
                cursor = index + length
            }
        }
    }
}

@Composable private fun parsedColor(value: String?, fallback: Color): Color = remember(value, fallback) {
    value?.let { runCatching { Color(android.graphics.Color.parseColor(it)) }.getOrNull() } ?: fallback
}
