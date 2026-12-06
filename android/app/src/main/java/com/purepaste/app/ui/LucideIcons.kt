package com.purepaste.app.ui

import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.StrokeJoin
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.graphics.vector.PathParser
import androidx.compose.ui.unit.dp

/**
 * 与 macOS `LucideIcon.swift` 完全同源的 Lucide 24×24 细线条矢量图标库。
 * 统一使用轻盈的 `1.7f` 圆角描边（仅实心收藏星额外带填充），彻底消除 Material 图标在移动端小尺寸下偏厚重的问题。
 */
object LucideIcons {
    private const val DEFAULT_STROKE = 1.7f

    val Wifi: ImageVector by lazy {
        strokeIcon(
            "LucideWifi",
            "M12 20h0.01",
            "M2 8.82a15 15 0 0 1 20 0",
            "M5 12.859a10 10 0 0 1 14 0",
            "M8.5 16.429a5 5 0 0 1 7 0",
        )
    }
    val WifiOff: ImageVector by lazy {
        strokeIcon(
            "LucideWifiOff",
            "M12 20h0.01",
            "M8.5 16.429a5 5 0 0 1 7 0",
            "M5 12.859a10 10 0 0 1 5.17-2.69",
            "M19 12.859a10 10 0 0 0-2.007-1.523",
            "M2 8.82a15 15 0 0 1 4.177-2.643",
            "M22 8.82a15 15 0 0 0-11.288-3.764",
            "M2 2l20 20",
        )
    }
    val Cloud: ImageVector by lazy {
        strokeIcon("LucideCloud", "M17.5 19H9a7 7 0 1 1 6.71-9h1.79a4.5 4.5 0 1 1 0 9")
    }
    val CloudOff: ImageVector by lazy {
        strokeIcon(
            "LucideCloudOff",
            "M10.94 5.274A7 7 0 0 1 15.71 10h1.79a4.5 4.5 0 0 1 4.222 6.057",
            "M18.796 18.81A4.5 4.5 0 0 1 17.5 19H9A7 7 0 0 1 5.79 5.78",
            "M2 2l20 20",
        )
    }
    val Search: ImageVector by lazy {
        strokeIcon(
            "LucideSearch",
            "M11 3a8 8 0 1 0 0 16a8 8 0 1 0 0-16z",
            "M21 21l-4.34-4.34",
        )
    }
    val SearchX: ImageVector by lazy {
        strokeIcon(
            "LucideSearchX",
            "M11 3a8 8 0 1 0 0 16a8 8 0 1 0 0-16z",
            "M21 21l-4.34-4.34",
            "M13.5 8.5l-5 5",
            "M8.5 8.5l5 5",
        )
    }
    val History: ImageVector by lazy {
        strokeIcon(
            "LucideHistory",
            "M3 12a9 9 0 1 0 9-9a9.75 9.75 0 0 0-6.74 2.74L3 8",
            "M3 3v5h5",
            "M12 7v5l4 2",
        )
    }
    val Star: ImageVector by lazy {
        strokeIcon(
            "LucideStar",
            "M11.525 2.295a0.53 0.53 0 0 1 0.95 0l2.31 4.679a2.12 2.12 0 0 0 1.595 1.16l5.166 0.756a0.53 0.53 0 0 1 0.294 0.904l-3.736 3.638a2.12 2.12 0 0 0-0.611 1.878l0.882 5.14a0.53 0.53 0 0 1-0.771 0.56l-4.618-2.428a2.12 2.12 0 0 0-1.973 0L6.396 21.01a0.53 0.53 0 0 1-0.77-0.56l0.881-5.139a2.12 2.12 0 0 0-0.611-1.879L2.16 9.795a0.53 0.53 0 0 1 0.294-0.906l5.165-0.755a2.12 2.12 0 0 0 1.597-1.16z",
        )
    }
    val StarFilled: ImageVector by lazy {
        filledIcon(
            "LucideStarFilled",
            "M11.525 2.295a0.53 0.53 0 0 1 0.95 0l2.31 4.679a2.12 2.12 0 0 0 1.595 1.16l5.166 0.756a0.53 0.53 0 0 1 0.294 0.904l-3.736 3.638a2.12 2.12 0 0 0-0.611 1.878l0.882 5.14a0.53 0.53 0 0 1-0.771 0.56l-4.618-2.428a2.12 2.12 0 0 0-1.973 0L6.396 21.01a0.53 0.53 0 0 1-0.77-0.56l0.881-5.139a2.12 2.12 0 0 0-0.611-1.879L2.16 9.795a0.53 0.53 0 0 1 0.294-0.906l5.165-0.755a2.12 2.12 0 0 0 1.597-1.16z",
        )
    }
    val Pin: ImageVector by lazy {
        strokeIcon(
            "LucidePin",
            "M12 17v5",
            "M9 10.76a2 2 0 0 1-1.11 1.79l-1.78 0.9A2 2 0 0 0 5 15.24V16a1 1 0 0 0 1 1h12a1 1 0 0 0 1-1v-0.76a2 2 0 0 0-1.11-1.79l-1.78-0.9A2 2 0 0 1 15 10.76V7a1 1 0 0 1 1-1a2 2 0 0 0 0-4H8a2 2 0 0 0 0 4a1 1 0 0 1 1 1z",
        )
    }
    val Plus: ImageVector by lazy {
        strokeIcon("LucidePlus", "M5 12h14", "M12 5v14")
    }
    val X: ImageVector by lazy {
        strokeIcon("LucideX", "M18 6L6 18", "M6 6l12 12")
    }
    val CircleX: ImageVector by lazy {
        strokeIcon(
            "LucideCircleX",
            "M12 2a10 10 0 1 0 0 20a10 10 0 1 0 0-20z",
            "M15 9l-6 6",
            "M9 9l6 6",
        )
    }
    val Copy: ImageVector by lazy {
        strokeIcon(
            "LucideCopy",
            "M10 8h10a2 2 0 0 1 2 2v10a2 2 0 0 1-2 2H10a2 2 0 0 1-2-2V10a2 2 0 0 1 2-2z",
            "M4 16c-1.1 0-2-0.9-2-2V4c0-1.1 0.9-2 2-2h10c1.1 0 2 0.9 2 2",
        )
    }
    val ClipboardPaste: ImageVector by lazy {
        strokeIcon(
            "LucideClipboardPaste",
            "M9 2h6a1 1 0 0 1 1 1v2a1 1 0 0 1-1 1H9a1 1 0 0 1-1-1V3a1 1 0 0 1 1-1z",
            "M8 4H6a2 2 0 0 0-2 2v14a2 2 0 0 0 2 2h12a2 2 0 0 0 1.793-1.113",
            "M16 4h2a2 2 0 0 1 2 2v1.344",
            "M11 14h10",
            "M17 18l4-4l-4-4",
        )
    }
    val CircleCheck: ImageVector by lazy {
        strokeIcon(
            "LucideCircleCheck",
            "M12 2a10 10 0 1 0 0 20a10 10 0 1 0 0-20z",
            "M9 12l2 2l4-4",
        )
    }
    val Check: ImageVector by lazy {
        strokeIcon("LucideCheck", "M20 6L9 17l-5-5")
    }
    val Trash2: ImageVector by lazy {
        strokeIcon(
            "LucideTrash2",
            "M3 6h18",
            "M19 6v14a2 2 0 0 1-2 2H7a2 2 0 0 1-2-2V6",
            "M8 6V4a2 2 0 0 1 2-2h4a2 2 0 0 1 2 2v2",
            "M10 11v6",
            "M14 11v6",
        )
    }
    val ArrowUpDown: ImageVector by lazy {
        strokeIcon(
            "LucideArrowUpDown",
            "M21 16l-4 4l-4-4",
            "M17 20V4",
            "M3 8l4-4l4 4",
            "M7 4v16",
        )
    }
    val ArrowUp: ImageVector by lazy {
        strokeIcon("LucideArrowUp", "M5 12l7-7l7 7", "M12 19V5")
    }
    val ArrowDown: ImageVector by lazy {
        strokeIcon("LucideArrowDown", "M12 5v14", "M19 12l-7 7l-7-7")
    }
    val ArrowLeft: ImageVector by lazy {
        strokeIcon("LucideArrowLeft", "M12 19l-7-7l7-7", "M19 12H5")
    }
    val ChevronUp: ImageVector by lazy {
        strokeIcon("LucideChevronUp", "M18 15l-6-6l-6 6")
    }
    val ChevronDown: ImageVector by lazy {
        strokeIcon("LucideChevronDown", "M6 9l6 6l6-6")
    }
    val ChevronRight: ImageVector by lazy {
        strokeIcon("LucideChevronRight", "M9 18l6-6l-6-6")
    }
    val Download: ImageVector by lazy {
        strokeIcon(
            "LucideDownload",
            "M21 15v4a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2v-4",
            "M7 10l5 5l5-5",
            "M12 15V3",
        )
    }
    val Upload: ImageVector by lazy {
        strokeIcon(
            "LucideUpload",
            "M21 15v4a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2v-4",
            "M17 8l-5-5l-5 5",
            "M12 3v12",
        )
    }
    val Share2: ImageVector by lazy {
        strokeIcon(
            "LucideShare2",
            "M18 2a3 3 0 1 0 0 6a3 3 0 1 0 0-6z",
            "M6 9a3 3 0 1 0 0 6a3 3 0 1 0 0-6z",
            "M18 16a3 3 0 1 0 0 6a3 3 0 1 0 0-6z",
            "M8.59 13.51l6.83 3.98",
            "M15.41 6.51l-6.82 3.98",
        )
    }
    val ExternalLink: ImageVector by lazy {
        strokeIcon(
            "LucideExternalLink",
            "M21 13v6a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2V5a2 2 0 0 1 2-2h6",
            "M21 3l-9 9",
            "M15 3h6v6",
        )
    }
    val Link: ImageVector by lazy {
        strokeIcon(
            "LucideLink",
            "M10 13a5 5 0 0 0 7.54 0.54l3-3a5 5 0 0 0-7.07-7.07l-1.72 1.71",
            "M14 11a5 5 0 0 0-7.54-0.54l-3 3a5 5 0 0 0 7.07 7.07l1.71-1.71",
        )
    }
    val NotebookPen: ImageVector by lazy {
        strokeIcon(
            "LucideNotebookPen",
            "M13.4 2H6a2 2 0 0 0-2 2v16a2 2 0 0 0 2 2h12a2 2 0 0 0 2-2v-7.4",
            "M2 6h4",
            "M2 10h4",
            "M2 14h4",
            "M2 18h4",
            "M21.378 5.626a1 1 0 1 0-3.004-3.004l-5.01 5.012a2 2 0 0 0-0.506 0.854l-0.837 2.87a0.5 0.5 0 0 0 0.62 0.62l2.87-0.837a2 2 0 0 0 0.854-0.506z",
        )
    }
    val Pencil: ImageVector by lazy {
        strokeIcon(
            "LucidePencil",
            "M21.174 6.812a1 1 0 0 0-3.986-3.987L3.842 16.174a2 2 0 0 0-0.5 0.83l-1.321 4.352a0.5 0.5 0 0 0 0.623 0.622l4.353-1.32a2 2 0 0 0 0.83-0.497z",
            "M15 5l4 4",
        )
    }
    val Bookmark: ImageVector by lazy {
        strokeIcon("LucideBookmark", "M19 21l-7-4l-7 4V5a2 2 0 0 1 2-2h10a2 2 0 0 1 2 2v16z")
    }
    val Folder: ImageVector by lazy {
        strokeIcon(
            "LucideFolder",
            "M20 20a2 2 0 0 0 2-2V8a2 2 0 0 0-2-2h-7.9a2 2 0 0 1-1.69-0.9L9.6 3.9A2 2 0 0 0 7.93 3H4a2 2 0 0 0-2 2v13a2 2 0 0 0 2 2z",
        )
    }
    val FolderOpen: ImageVector by lazy {
        strokeIcon(
            "LucideFolderOpen",
            "M6 14l1.5-2.9A2 2 0 0 1 9.24 10H20a2 2 0 0 1 1.94 2.5l-1.54 6a2 2 0 0 1-1.95 1.5H4a2 2 0 0 1-2-2V5a2 2 0 0 1 2-2h3.9a2 2 0 0 1 1.69 0.9l0.81 1.2a2 2 0 0 0 1.67 0.9H18a2 2 0 0 1 2 2v2",
        )
    }
    val FolderPlus: ImageVector by lazy {
        strokeIcon(
            "LucideFolderPlus",
            "M12 10v6",
            "M9 13h6",
            "M20 20a2 2 0 0 0 2-2V8a2 2 0 0 0-2-2h-7.9a2 2 0 0 1-1.69-0.9L9.6 3.9A2 2 0 0 0 7.93 3H4a2 2 0 0 0-2 2v13a2 2 0 0 0 2 2z",
        )
    }
    val FolderArchive: ImageVector by lazy {
        strokeIcon(
            "LucideFolderArchive",
            "M15 20a2 2 0 0 1-2 2H4a2 2 0 0 1-2-2V5a2 2 0 0 1 2-2h3.9a2 2 0 0 1 1.69 0.9l0.81 1.2a2 2 0 0 0 1.67 0.9H20a2 2 0 0 1 2 2v10a2 2 0 0 1-2 2h-1",
            "M15 11v-1",
            "M15 17v-2",
            "M15 18a2 2 0 1 0 0 4a2 2 0 1 0 0-4z",
        )
    }
    val FileText: ImageVector by lazy {
        strokeIcon(
            "LucideFileText",
            "M15 2H6a2 2 0 0 0-2 2v16a2 2 0 0 0 2 2h12a2 2 0 0 0 2-2V7z",
            "M14 2v4a2 2 0 0 0 2 2h4",
            "M10 9H8",
            "M16 13H8",
            "M16 17H8",
        )
    }
    val File: ImageVector by lazy {
        strokeIcon(
            "LucideFile",
            "M15 2H6a2 2 0 0 0-2 2v16a2 2 0 0 0 2 2h12a2 2 0 0 0 2-2V7z",
            "M14 2v4a2 2 0 0 0 2 2h4",
        )
    }
    val Image: ImageVector by lazy {
        strokeIcon(
            "LucideImage",
            "M5 3h14a2 2 0 0 1 2 2v14a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2V5a2 2 0 0 1 2-2z",
            "M9 7a2 2 0 1 0 0 4a2 2 0 1 0 0-4z",
            "M21 15l-3.086-3.086a2 2 0 0 0-2.828 0L6 21",
        )
    }
    val Film: ImageVector by lazy {
        strokeIcon(
            "LucideFilm",
            "M5 3h14a2 2 0 0 1 2 2v14a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2V5a2 2 0 0 1 2-2z",
            "M7 3v18",
            "M3 7.5h4",
            "M3 12h18",
            "M3 16.5h4",
            "M17 3v18",
            "M17 7.5h4",
            "M17 16.5h4",
        )
    }
    val Music: ImageVector by lazy {
        strokeIcon(
            "LucideMusic",
            "M9 18V5l12-2v13",
            "M6 15a3 3 0 1 0 0 6a3 3 0 1 0 0-6z",
            "M18 13a3 3 0 1 0 0 6a3 3 0 1 0 0-6z",
        )
    }
    val Eye: ImageVector by lazy {
        strokeIcon(
            "LucideEye",
            "M2.062 12.348a1 1 0 0 1 0-0.696a10.75 10.75 0 0 1 19.876 0a1 1 0 0 1 0 0.696a10.75 10.75 0 0 1-19.876 0",
            "M12 9a3 3 0 1 0 0 6a3 3 0 1 0 0-6z",
        )
    }
    val EyeOff: ImageVector by lazy {
        strokeIcon(
            "LucideEyeOff",
            "M10.733 5.076a10.744 10.744 0 0 1 11.205 6.575a1 1 0 0 1 0 0.696a10.747 10.747 0 0 1-1.444 2.49",
            "M14.084 14.158a3 3 0 0 1-4.242-4.242",
            "M17.479 17.499a10.75 10.75 0 0 1-15.417-5.151a1 1 0 0 1 0-0.696a10.75 10.75 0 0 1 4.446-5.143",
            "M2 2l20 20",
        )
    }
    val LayoutGrid: ImageVector by lazy {
        strokeIcon(
            "LucideLayoutGrid",
            "M4 3h5a1 1 0 0 1 1 1v5a1 1 0 0 1-1 1H4a1 1 0 0 1-1-1V4a1 1 0 0 1 1-1z",
            "M15 3h5a1 1 0 0 1 1 1v5a1 1 0 0 1-1 1h-5a1 1 0 0 1-1-1V4a1 1 0 0 1 1-1z",
            "M15 14h5a1 1 0 0 1 1 1v5a1 1 0 0 1-1 1h-5a1 1 0 0 1-1-1v-5a1 1 0 0 1 1-1z",
            "M4 14h5a1 1 0 0 1 1 1v5a1 1 0 0 1-1 1H4a1 1 0 0 1-1-1v-5a1 1 0 0 1 1-1z",
        )
    }
    val Layers: ImageVector by lazy {
        strokeIcon(
            "LucideLayers",
            "M12.83 2.18a2 2 0 0 0-1.66 0L2.6 6.08a1 1 0 0 0 0 1.83l8.58 3.91a2 2 0 0 0 1.66 0l8.58-3.9a1 1 0 0 0 0-1.83z",
            "M2 12a1 1 0 0 0 0.58 0.91l8.6 3.91a2 2 0 0 0 1.65 0l8.58-3.9A1 1 0 0 0 22 12",
            "M2 17a1 1 0 0 0 0.58 0.91l8.6 3.91a2 2 0 0 0 1.65 0l8.58-3.9A1 1 0 0 0 22 17",
        )
    }
    val MoreVertical: ImageVector by lazy {
        strokeIcon(
            "LucideMoreVertical",
            "M12 11a1 1 0 1 0 0 2a1 1 0 1 0 0-2z",
            "M12 4a1 1 0 1 0 0 2a1 1 0 1 0 0-2z",
            "M12 18a1 1 0 1 0 0 2a1 1 0 1 0 0-2z",
        )
    }
    val Settings: ImageVector by lazy {
        strokeIcon(
            "LucideSettings",
            "M12.22 2h-0.44a2 2 0 0 0-2 2v0.18a2 2 0 0 1-1 1.73l-0.43 0.25a2 2 0 0 1-2 0l-0.15-0.08a2 2 0 0 0-2.73 0.73l-0.22 0.38a2 2 0 0 0 0.73 2.73l0.15 0.1a2 2 0 0 1 1 1.72v0.51a2 2 0 0 1-1 1.74l-0.15 0.09a2 2 0 0 0-0.73 2.73l0.22 0.38a2 2 0 0 0 2.73 0.73l0.15-0.08a2 2 0 0 1 2 0l0.43 0.25a2 2 0 0 1 1 1.73V20a2 2 0 0 0 2 2h0.44a2 2 0 0 0 2-2v-0.18a2 2 0 0 1 1-1.73l0.43-0.25a2 2 0 0 1 2 0l0.15 0.08a2 2 0 0 0 2.73-0.73l0.22-0.39a2 2 0 0 0-0.73-2.73l-0.15-0.08a2 2 0 0 1-1-1.74v-0.5a2 2 0 0 1 1-1.74l0.15-0.09a2 2 0 0 0 0.73-2.73l-0.22-0.38a2 2 0 0 0-2.73-0.73l-0.15 0.08a2 2 0 0 1-2 0l-0.43-0.25a2 2 0 0 1-1-1.73V4a2 2 0 0 0-2-2z",
            "M12 9a3 3 0 1 0 0 6a3 3 0 1 0 0-6z",
        )
    }
    val SlidersHorizontal: ImageVector by lazy {
        strokeIcon(
            "LucideSlidersHorizontal",
            "M21 4h-7",
            "M10 4H3",
            "M21 12h-9",
            "M8 12H3",
            "M21 20h-5",
            "M12 20H3",
            "M14 2v4",
            "M8 10v4",
            "M16 18v4",
        )
    }
    val RefreshCw: ImageVector by lazy {
        strokeIcon(
            "LucideRefreshCw",
            "M3 12a9 9 0 0 1 9-9a9.75 9.75 0 0 1 6.74 2.74L21 8",
            "M21 3v5h-5",
            "M21 12a9 9 0 0 1-9 9a9.75 9.75 0 0 1-6.74-2.74L3 16",
            "M8 16H3v5",
        )
    }
    val RotateCcw: ImageVector by lazy {
        strokeIcon(
            "LucideRotateCcw",
            "M3 12a9 9 0 1 0 9-9a9.75 9.75 0 0 0-6.74 2.74L3 8",
            "M3 3v5h5",
        )
    }
    val ShieldCheck: ImageVector by lazy {
        strokeIcon(
            "LucideShieldCheck",
            "M20 13c0 5-3.5 7.5-7.66 8.95a1 1 0 0 1-0.67-0.01C7.5 20.5 4 18 4 13V6a1 1 0 0 1 1-1c2 0 4.5-1.2 6.24-2.72a1.17 1.17 0 0 1 1.52 0C14.51 3.81 17 5 19 5a1 1 0 0 1 1 1z",
            "M9 12l2 2l4-4",
        )
    }
    val Shield: ImageVector by lazy {
        strokeIcon(
            "LucideShield",
            "M20 13c0 5-3.5 7.5-7.66 8.95a1 1 0 0 1-0.67-0.01C7.5 20.5 4 18 4 13V6a1 1 0 0 1 1-1c2 0 4.5-1.2 6.24-2.72a1.17 1.17 0 0 1 1.52 0C14.51 3.81 17 5 19 5a1 1 0 0 1 1 1z",
        )
    }
    val HardDrive: ImageVector by lazy {
        strokeIcon(
            "LucideHardDrive",
            "M22 12H2",
            "M5.45 5.11L2 12v6a2 2 0 0 0 2 2h16a2 2 0 0 0 2-2v-6l-3.45-6.89A2 2 0 0 0 16.76 4H7.24a2 2 0 0 0-1.79 1.11z",
            "M6 16h0.01",
            "M10 16h0.01",
        )
    }
    val Info: ImageVector by lazy {
        strokeIcon(
            "LucideInfo",
            "M12 2a10 10 0 1 0 0 20a10 10 0 1 0 0-20z",
            "M12 16v-4",
            "M12 8h0.01",
        )
    }
    val AlertCircle: ImageVector by lazy {
        strokeIcon(
            "LucideAlertCircle",
            "M12 2a10 10 0 1 0 0 20a10 10 0 1 0 0-20z",
            "M12 8v4",
            "M12 16h0.01",
        )
    }
    val Zap: ImageVector by lazy {
        strokeIcon(
            "LucideZap",
            "M4 14a1 1 0 0 1-0.78-1.63l9.9-10.2a0.5 0.5 0 0 1 0.86 0.46l-1.92 6.02A1 1 0 0 0 13 10h7a1 1 0 0 1 0.78 1.63l-9.9 10.2a0.5 0.5 0 0 1-0.86-0.46l1.92-6.02A1 1 0 0 0 11 14z",
        )
    }
    val HandPointer: ImageVector by lazy {
        strokeIcon(
            "LucideHandPointer",
            "M22 14a8 8 0 0 1-8 8",
            "M18 11v-1a2 2 0 0 0-2-2a2 2 0 0 0-2 2",
            "M14 10V9a2 2 0 0 0-2-2a2 2 0 0 0-2 2v1",
            "M10 9.5V4a2 2 0 0 0-2-2a2 2 0 0 0-2 2v10",
            "M18 11a2 2 0 1 1 4 0v3a8 8 0 0 1-8 8h-2c-2.8 0-4.5-0.86-5.99-2.34l-3.6-3.6a2 2 0 0 1 2.83-2.82L7 15",
        )
    }
    val Smartphone: ImageVector by lazy {
        strokeIcon(
            "LucideSmartphone",
            "M7 2h10a2 2 0 0 1 2 2v16a2 2 0 0 1-2 2H7a2 2 0 0 1-2-2V4a2 2 0 0 1 2-2z",
            "M12 18h0.01",
        )
    }
    val Laptop: ImageVector by lazy {
        strokeIcon(
            "LucideLaptop",
            "M20 16V7a2 2 0 0 0-2-2H6a2 2 0 0 0-2 2v9m16 0H4m16 0l1.28 2.55a1 1 0 0 1-0.9 1.45H3.62a1 1 0 0 1-0.9-1.45L4 16",
        )
    }
    val Monitor: ImageVector by lazy {
        strokeIcon(
            "LucideMonitor",
            "M4 3h16a2 2 0 0 1 2 2v10a2 2 0 0 1-2 2H4a2 2 0 0 1-2-2V5a2 2 0 0 1 2-2z",
            "M8 21h8",
            "M12 17v4",
        )
    }
    val MonitorSmartphone: ImageVector by lazy {
        strokeIcon(
            "LucideMonitorSmartphone",
            "M18 8V6a2 2 0 0 0-2-2H4a2 2 0 0 0-2 2v7a2 2 0 0 0 2 2h8",
            "M10 19v-3.96",
            "M7 19h5",
            "M18 12h2a2 2 0 0 1 2 2v6a2 2 0 0 1-2 2h-2a2 2 0 0 1-2-2v-6a2 2 0 0 1 2-2z",
        )
    }
    val ListFilter: ImageVector by lazy {
        strokeIcon("LucideListFilter", "M3 6h18", "M7 12h10", "M10 18h4")
    }
    val Eraser: ImageVector by lazy {
        strokeIcon(
            "LucideEraser",
            "M7 21h10",
            "M2.992 16.342a2 2 0 0 1 0.094 1.167l-1.065 3.29a1 1 0 0 0 1.236 1.168l3.413-0.998a2 2 0 0 1 1.099 0.092",
            "M20.2 7.8l-7.7 7.7a2 2 0 0 1-2.8 0L5.5 11.3a2 2 0 0 1 0-2.8l7.7-7.7a2 2 0 0 1 2.8 0l4.2 4.2a2 2 0 0 1 0 2.8z",
            "M10.5 5.5l8 8",
        )
    }

    private fun strokeIcon(name: String, vararg paths: String, strokeWidth: Float = DEFAULT_STROKE): ImageVector =
        ImageVector.Builder(
            name = name,
            defaultWidth = 24.dp,
            defaultHeight = 24.dp,
            viewportWidth = 24f,
            viewportHeight = 24f,
        ).apply {
            val stroke = SolidColor(Color.Black)
            for (d in paths) {
                addPath(
                    pathData = PathParser().parsePathString(d).toNodes(),
                    stroke = stroke,
                    strokeLineWidth = strokeWidth,
                    strokeLineCap = StrokeCap.Round,
                    strokeLineJoin = StrokeJoin.Round,
                )
            }
        }.build()

    private fun filledIcon(name: String, vararg paths: String, strokeWidth: Float = DEFAULT_STROKE): ImageVector =
        ImageVector.Builder(
            name = name,
            defaultWidth = 24.dp,
            defaultHeight = 24.dp,
            viewportWidth = 24f,
            viewportHeight = 24f,
        ).apply {
            val brush = SolidColor(Color.Black)
            for (d in paths) {
                addPath(
                    pathData = PathParser().parsePathString(d).toNodes(),
                    fill = brush,
                    stroke = brush,
                    strokeLineWidth = strokeWidth,
                    strokeLineCap = StrokeCap.Round,
                    strokeLineJoin = StrokeJoin.Round,
                )
            }
        }.build()
}
