import Foundation

public enum ClipboardKind: String, Codable, CaseIterable, Sendable {
    case text
    case image
    case files

    public var label: String {
        switch self {
        case .text: return "文本"
        case .image: return "图片"
        case .files: return "文件"
        }
    }
}

public enum ClipboardSubKind: String, Codable, Sendable {
    case rtf
    case html
    case url
    case email
    case color
    case path

    public var label: String {
        switch self {
        case .rtf: return "富文本"
        case .html: return "富文本"
        case .url: return "链接"
        case .email: return "邮箱"
        case .color: return "颜色"
        case .path: return "路径"
        }
    }
}

public enum ClipboardSort: String, Codable, CaseIterable, Sendable {
    case updatedAtDesc
    case createdAtDesc
    case useCountDesc

    public var title: String {
        switch self {
        case .updatedAtDesc: return "最近使用"
        case .createdAtDesc: return "创建时间"
        case .useCountDesc: return "使用次数"
        }
    }
}

public enum ClipboardFilterTab: String, Codable, CaseIterable, Sendable {
    case all
    case text
    case image
    case files
    case favorite

    public var title: String {
        switch self {
        case .all: return "全部"
        case .text: return "文本"
        case .image: return "图片"
        case .files: return "文件"
        case .favorite: return "收藏"
        }
    }
}

public struct ClipboardAppRecord: Identifiable, Codable, Sendable, Hashable {
    public var id: String
    public var name: String
    public var iconHash: String?
    public var accentStart: String
    public var accentEnd: String
    public var platform: String
}

public struct ClipboardGroup: Identifiable, Codable, Sendable, Hashable {
    public var id: String
    public var name: String
    public var icon: String
    public var isHidden: Bool
    public var sortOrder: Int
}

public struct FileEntryInfo: Identifiable, Sendable, Hashable {
    public var id: String { path }
    public var path: String
    public var name: String
    public var isDir: Bool
    public var exists: Bool
    public var isImage: Bool
}

public struct SyncItemFacts: Sendable, Hashable {
    public var lanAckedPeers: [String]
    public var hubAckedSeq: Int64?
    public var blobLocalReady: Bool
    public var blobHubReady: Bool
    public var lastError: String?

    public static let empty = SyncItemFacts(lanAckedPeers: [], hubAckedSeq: nil, blobLocalReady: true, blobHubReady: false, lastError: nil)
}

public struct ClipboardItem: Identifiable, Sendable, Hashable {
    public var id: String
    public var syncKey: String
    public var kind: ClipboardKind
    public var subKind: ClipboardSubKind?
    public var groupId: String?
    public var sourceAppId: String?
    public var sourceAppName: String?
    public var sourceAppIconHash: String?
    public var sourceAppAccentStart: String
    public var sourceAppAccentEnd: String
    public var contentDeviceId: String
    public var contentDeviceName: String
    public var updatedByDeviceId: String
    public var content: String
    public var contentHash: String
    public var perceptualHash: String?
    public var summary: String
    public var textCharCount: Int
    public var fileTypes: String?
    public var sizeBytes: Int64
    public var width: Int?
    public var height: Int?
    public var thumbnailFile: String?
    public var useCount: Int
    public var isFavorite: Bool
    public var isPinned: Bool
    public var isSensitive: Bool
    public var note: String?
    public var blobId: String?
    public var remoteFileState: String?
    public var platform: String
    public var createdAt: Date
    public var updatedAt: Date
    public var metaUpdatedAt: Date
    public var syncFacts: SyncItemFacts

    public var displayTypeLabel: String {
        if let sub = subKind { return sub.label }
        return kind.label
    }

    public var displayCreatedAt: String {
        let cal = Calendar.current
        let fmt = DateFormatter()
        if cal.isDateInToday(createdAt) {
            fmt.dateFormat = "HH:mm"
        } else if cal.component(.year, from: createdAt) == cal.component(.year, from: Date()) {
            fmt.dateFormat = "MM-dd HH:mm"
        } else {
            fmt.dateFormat = "yyyy-MM-dd HH:mm"
        }
        return fmt.string(from: createdAt)
    }

    public var fileEntries: [FileEntryInfo] {
        guard kind == .files else { return [] }
        guard let data = content.data(using: .utf8),
              let paths = try? JSONDecoder().decode([String].self, from: data) else {
            return []
        }
        let types = (fileTypes ?? "").split(separator: ",").map(String.init)
        let imgExts: Set<String> = ["png", "jpg", "jpeg", "webp", "gif", "heic", "bmp", "tiff"]
        return paths.enumerated().map { idx, p in
            let url = URL(fileURLWithPath: p)
            let isDir = idx < types.count ? (types[idx] == "d") : false
            let exists = FileManager.default.fileExists(atPath: p)
            let isImage = !isDir && imgExts.contains(url.pathExtension.lowercased())
            return FileEntryInfo(path: p, name: url.lastPathComponent, isDir: isDir, exists: exists, isImage: isImage)
        }
    }
}

public struct SyncPeer: Identifiable, Codable, Sendable, Hashable {
    public var id: String { deviceId }
    public var deviceId: String
    public var deviceName: String
    public var platform: String
    public var lanHost: String?
    public var lanPort: Int?
    public var isOnline: Bool
    public var lastSeenAt: Date?
}

public struct TransferTask: Identifiable, Sendable, Hashable {
    public var id: String { transferId }
    public var transferId: String
    public var syncKey: String
    public var title: String
    public var direction: String // upload | download
    public var sourceKind: String // lan | hub
    public var completedBytes: Int64
    public var totalBytes: Int64
    public var state: String // pending | running | completed | failed
    public var lastError: String?

    public var progress: Double {
        guard totalBytes > 0 else { return 0 }
        return min(1.0, Double(completedBytes) / Double(totalBytes))
    }
}

public enum AutoPasteMode: String, Codable, CaseIterable, Sendable {
    case disabled = "仅选中"
    case singleClickPaste = "单击粘贴"
    case doubleClickPaste = "双击粘贴"
    case singleClickCopy = "单击复制"
    case doubleClickCopy = "双击复制"
}

public enum WindowPositionMode: String, Codable, CaseIterable, Sendable {
    case followCursor = "跟随鼠标"
    case remember = "记住上次位置"
    case center = "屏幕底部居中"
}

public enum ItemActionKind: String, Codable, CaseIterable, Sendable, Identifiable {
    case paste = "粘贴"
    case pastePlain = "纯文本粘贴"
    case pastePath = "粘贴路径"
    case copy = "复制"
    case copyPlain = "纯文本复制"
    case openLink = "打开链接"
    case sendEmail = "发邮件"
    case reveal = "在访达中显示"
    case note = "备注"
    case star = "收藏"
    case pinItem = "置顶"
    case delete = "删除"

    public var id: String { rawValue }
}

public struct AppSettings: Codable, Sendable, Equatable {
    // 通用
    public var autoStart: Bool = false
    public var trayIcon: Bool = true
    public var dockIcon: Bool = false

    // 快捷键
    public var openClipboardShortcut: String = "Alt+C"
    public var openPreferenceShortcut: String = "Alt+X"

    // 采集与隐私
    public var captureText: Bool = true
    public var captureHtml: Bool = true
    public var captureRtf: Bool = true
    public var captureImage: Bool = true
    public var captureFiles: Bool = true
    public var maxTextMB: Int = 4
    public var maxImageMB: Int = 100
    public var excludedAppIds: [String] = ["com.apple.keychainaccess", "com.apple.Passwords"]
    public var collectSecrets: Bool = true
    public var redactSecrets: Bool = true

    // 内容与交互
    public var autoPaste: AutoPasteMode = .doubleClickPaste
    public var copyPlain: Bool = false
    public var copyThenHideWindow: Bool = false
    public var pastePlain: Bool = false
    public var pasteFilesAsPath: Bool = false
    public var hoverPreview: Bool = false
    public var hoverPreviewDelayMs: Int = 500
    public var spacePreview: Bool = true
    public var showOriginalPreview: Bool = true
    public var deleteConfirm: Bool = true
    public var deleteFavoriteItems: Bool = false
    public var deleteFavoriteConfirm: Bool = true
    public var deletePinnedItems: Bool = false
    public var deletePinnedConfirm: Bool = true
    public var autoFavorite: Bool = false
    public var updateOnReuse: Bool = false
    public var defaultSort: ClipboardSort = .updatedAtDesc
    public var alwaysShowItemActions: Bool = false
    public var enabledItemActions: [ItemActionKind] = [.copy, .star, .pinItem, .delete]
    public var fileMaxCount: Int = 3
    public var copySound: Bool = false

    // 窗口与搜索
    public var windowPosition: WindowPositionMode = .followCursor
    public var scrollToTopOnOpen: Bool = true
    public var searchDefaultFocus: Bool = false
    public var searchClearOnHide: Bool = true

    // 历史与存储
    public var retentionDays: Int = 0 // 0 = 永久
    public var maxCount: Int = 0 // 0 = 不限
    public var maxStorageMB: Int = 0 // 0 = 不限

    // 多端同步
    public var syncEnabled: Bool = false
    public var lanEnabled: Bool = true
    public var cloudEnabled: Bool = false
    public var hubUrl: String = ""
    public var autoWriteClipboard: Bool = false
    public var autoUploadMaxMB: Int = 10
    public var autoDownloadMaxMB: Int = 100
    public var syncSensitive: Bool = false

    // 更新
    public var autoCheckUpdate: Bool = true
    public var includeBeta: Bool = false
    public var skippedVersion: String = ""

    public init() {}
}
