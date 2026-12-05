package com.purepaste.app.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.gestures.detectHorizontalDragGestures
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.ChevronRight
import androidx.compose.material.icons.filled.ChevronLeft
import androidx.compose.material.icons.filled.Close
import androidx.compose.material.icons.filled.Search
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.unit.dp
import com.purepaste.app.platform.PurePastePreferences
import com.purepaste.app.service.PurePasteAccessibilityService
import com.purepaste.app.storage.ClipboardQuery
import com.purepaste.app.sync.PurePasteRuntime
import kotlinx.coroutines.launch
import kotlinx.coroutines.delay

private enum class OverlaySheet { NONE, NOTE, GROUP, PREVIEW, GROUPS }

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun OverlayClipboardPanel(
    runtime: PurePasteRuntime,
    preferences: PurePastePreferences,
    expanded: Boolean,
    onExpandedChange: (Boolean) -> Unit,
    onClose: () -> Unit,
) {
    if (!expanded) {
        val leftEdge = preferences.string(PurePastePreferences.TRIGGER_EDGE, "right") == "left"
        Surface(
            color = if (preferences.boolean(PurePastePreferences.HIDE_OVERLAY_HANDLE, false)) MaterialTheme.colorScheme.primary.copy(alpha = 0.01f) else MaterialTheme.colorScheme.primary,
            shape = if (leftEdge) RoundedCornerShape(topEnd = 18.dp, bottomEnd = 18.dp) else RoundedCornerShape(topStart = 18.dp, bottomStart = 18.dp),
            modifier = Modifier.fillMaxSize().pointerInput(Unit) {
                detectHorizontalDragGestures { _, drag -> if ((leftEdge && drag > 8f) || (!leftEdge && drag < -8f)) onExpandedChange(true) }
            },
        ) { Box(contentAlignment = Alignment.Center) { if (!preferences.boolean(PurePastePreferences.HIDE_OVERLAY_HANDLE, false)) Icon(if (leftEdge) Icons.Default.ChevronRight else Icons.Default.ChevronLeft, "滑动展开 PurePaste", tint = MaterialTheme.colorScheme.onPrimary) } }
        return
    }
    preferences.generation.collectAsState()
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    var keyword by remember { mutableStateOf("") }
    var category by remember { mutableStateOf("all") }
    var source by remember { mutableStateOf<String?>(null) }
    var group by remember { mutableStateOf<String?>(null) }
    var sort by remember { mutableStateOf(preferences.string(PurePastePreferences.DEFAULT_SORT, "recent")) }
    var selected by remember { mutableStateOf<com.purepaste.app.storage.ClipboardListItem?>(null) }
    var sheet by remember { mutableStateOf(OverlaySheet.NONE) }
    var feedback by remember { mutableStateOf<String?>(null) }
    val entries by remember(keyword, category, source, group, sort) { runtime.clipboardRepository.observe(ClipboardQuery(keyword, category, group, source, sort)) }.collectAsState(initial = emptyList())
    val groups by runtime.groups.collectAsState(initial = emptyList())
    val apps by runtime.sourceApps.collectAsState(initial = emptyList())
    val transfers by runtime.transfers.collectAsState(initial = emptyList())
    val enabled = preferences.stringSet(PurePastePreferences.CARD_ACTIONS_ENABLED, CardAction.entries.map { it.wire }.toSet())
    val actions = CardAction.parse(preferences.string(PurePastePreferences.CARD_ACTIONS, CardAction.defaultOrder)).filter { it.wire in enabled }
    val leftEdge = preferences.string(PurePastePreferences.TRIGGER_EDGE, "right") == "left"
    Surface(shape = if (leftEdge) RoundedCornerShape(topEnd = 26.dp, bottomEnd = 26.dp) else RoundedCornerShape(topStart = 26.dp, bottomStart = 26.dp), tonalElevation = 5.dp, modifier = Modifier.fillMaxSize()) {
        Column(Modifier.fillMaxSize().statusBarsPadding().navigationBarsPadding().padding(10.dp)) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Text("PurePaste", style = MaterialTheme.typography.titleLarge, modifier = Modifier.weight(1f))
                IconButton(onClick = { onExpandedChange(false) }) { Icon(Icons.Default.ChevronRight, "收起") }
                IconButton(onClick = onClose) { Icon(Icons.Default.Close, "关闭") }
            }
            OutlinedTextField(keyword, { keyword = it }, leadingIcon = { Icon(Icons.Default.Search, null) }, placeholder = { Text("搜索") }, singleLine = true, modifier = Modifier.fillMaxWidth())
            CategoryBar(category, { category = it }, groups, group, { group = it; category = "all" }, onManage = { sheet = OverlaySheet.GROUPS })
            FilterBar(source, { source = it }, apps.map { it.id to it.name }, sort, { sort = it })
            feedback?.let { AssistChip(onClick = { feedback = null }, label = { Text(it) }) }
            LazyColumn(verticalArrangement = Arrangement.spacedBy(8.dp), contentPadding = PaddingValues(bottom = 12.dp)) {
                items(entries, key = { it.id }) { item ->
                    val sourceIcon = rememberSourceIcon(runtime, item.iconHash)
                    val callbacks = cardCallbacks(
                        item, runtime, scope, context, preferences,
                        onGroup = { selected = item; sheet = OverlaySheet.GROUP },
                        onNote = { selected = item; sheet = OverlaySheet.NOTE },
                        onPreview = { selected = item; sheet = OverlaySheet.PREVIEW },
                        delete = { scope.launch { if (!runtime.deleteItem(item, category == "favorite")) feedback = "收藏或置顶保护阻止了删除" } },
                        feedback = { feedback = it },
                    )
                    fun pasteFromOverlay(message: String) {
                        scope.launch {
                            if (!runtime.copyItem(item.id)) { feedback = "当前内容尚未就绪"; return@launch }
                            onExpandedChange(false)
                            delay(220)
                            feedback = if (PurePasteAccessibilityService.pasteIntoFocusedField()) message else "已复制；启用无障碍快捷粘贴后可自动粘贴"
                        }
                    }
                    SharedClipboardCard(
                        item, keyword, runtime.policy().redactSensitiveDisplay, actions,
                        preferences.boolean(PurePastePreferences.CARD_ACTIONS_ALWAYS, true),
                        callbacks.copy(onPaste = { pasteFromOverlay("已粘贴") }, onPastePlain = { pasteFromOverlay("已按纯文本粘贴") }, onPastePath = { pasteFromOverlay("已粘贴文件/路径") }),
                        transfer = transfers.firstOrNull { it.syncKey == item.syncKey },
                        fileItemLimit = preferences.int(PurePastePreferences.FILE_CARD_LIMIT, 3),
                        sourceIcon = sourceIcon,
                    )
                }
            }
        }
    }
    if (sheet != OverlaySheet.NONE) ModalBottomSheet(onDismissRequest = { sheet = OverlaySheet.NONE }) {
        when (sheet) {
            OverlaySheet.NOTE -> selected?.let { NoteEditor(it, runtime) { sheet = OverlaySheet.NONE } }
            OverlaySheet.GROUP -> selected?.let { GroupPicker(it, groups, runtime) { sheet = OverlaySheet.NONE } }
            OverlaySheet.PREVIEW -> selected?.let { PreviewPanel(it, runtime) }
            OverlaySheet.GROUPS -> GroupManager(groups, runtime)
            OverlaySheet.NONE -> Unit
        }
    }
}
