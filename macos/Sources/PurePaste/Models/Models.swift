import Foundation

enum ClipboardKind: String, Codable, CaseIterable, Sendable {
    case text
    case image
    case files

    var label: String {
        switch self {
        case .text: return "文本"
        case .image: return "图片"
        case .files: return "文件"
        }
    }
}

enum ClipboardSubKind: String, Codable, Sendable {
    case rtf
    case html
    case url
    case email
    case color
    case path

    var label: String {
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

enum ClipboardSort: String, Codable, CaseIterable, Sendable {
    case updatedAtDesc
    case createdAtDesc
    case useCountDesc

    var title: String {
        switch self {
        case .updatedAtDesc: return "最近使用"
        case .createdAtDesc: return "创建时间"
        case .useCountDesc: return "使用次数"
        }
    }
}

enum ClipboardFilterTab: String, Codable, CaseIterable, Sendable {
    case all
    case text
    case image
    case files
    case favorite

    var title: String {
        switch self {
        case .all: return "全部"
        case .text: return "文本"
        case .image: return "图片"
        case .files: return "文件"
        case .favorite: return "收藏"
        }
    }
}

struct ClipboardAppRecord: Identifiable, Codable, Sendable, Hashable {
    var id: String
    var name: String
    var iconHash: String?
    var accentStart: String
    var accentEnd: String
    var platform: String
}

struct ClipboardGroup: Identifiable, Codable, Sendable, Hashable {
    var id: String
    var name: String
    var icon: String
    var isHidden: Bool
    var sortOrder: Int
}

struct FileEntryInfo: Identifiable, Sendable, Hashable {
    var id: String { path }
    var path: String
    var name: String
    var isDir: Bool
    var exists: Bool
    var isImage: Bool
}

struct SyncItemFacts: Sendable, Hashable {
    var prepState: String = "ready"
    var prepError: String? = nil
    var origin: String = "local"
    var syncEligible: Bool = true
    var cloudBlobPolicy: String = "auto"
    var localState: String = "managed"
    var hasRequiredBlob: Bool = false
    var localAvailable: Bool = true
    var cloudBlobAvailable: Bool = false
    var lanConfirmedContent: String = "none"
    var lanPushedUpToDate: Bool = false
    var lanLastError: String? = nil
    var hubConfirmedContent: String = "none"
    var hubPushedUpToDate: Bool = false
    var hubLastError: String? = nil
    var activeLanDirection: String? = nil
    var activeLanProgress: Double? = nil
    var activeLanBytesPerSecond: Double? = nil
    var activeHubDirection: String? = nil
    var activeHubProgress: Double? = nil
    var activeHubBytesPerSecond: Double? = nil

    static let empty = SyncItemFacts()
}

struct DecryptedCloudRecord: Identifiable, Sendable, Hashable {
    var id: String { "\(itemKey)#\(seq)" }
    let seq: Int64
    let itemKey: String
    let syncKey: String
    let kind: String
    let subKind: String?
    let summary: String
    let content: String
    let contentDeviceName: String
    let platform: String
    let createdAt: String
    let sizeBytes: Int64
    let isSensitive: Bool
    let isFavorite: Bool
    let isPinned: Bool
    let note: String?
    let fileName: String?
    let imageBlobId: String?
    let imageBlobAvailable: Bool
    let imagePlaintextSHA256: String?
    let imageChunkCount: Int
}

struct ClipboardItem: Identifiable, Sendable, Hashable {
    var id: String
    var syncKey: String
    var kind: ClipboardKind
    var subKind: ClipboardSubKind?
    var groupId: String?
    var sourceAppId: String?
    var sourceAppName: String?
    var sourceAppIconHash: String?
    var sourceAppAccentStart: String
    var sourceAppAccentEnd: String
    var sourceRevision: String
    var contentDeviceId: String
    var contentDeviceName: String
    var updatedByDeviceId: String
    var content: String
    var richContent: String?
    var contentHash: String
    var perceptualHash: String?
    var summary: String
    var textCharCount: Int
    var searchText: String?
    var fileTypes: String?
    var sizeBytes: Int64
    var width: Int?
    var height: Int?
    var thumbnailFile: String?
    var useCount: Int
    var isFavorite: Bool
    var isPinned: Bool
    var isSensitive: Bool
    var note: String?
    var remoteFileState: String?
    var platform: String
    var createdAt: Date
    var updatedAt: Date
    var metaUpdatedAt: Date
    var syncFacts: SyncItemFacts

    var displayTypeLabel: String {
        if let sub = subKind { return sub.label }
        return kind.label
    }

    var fallbackHeaderSymbol: String {
        switch subKind {
        case .url: return "link"
        case .email: return "envelope.fill"
        case .color: return "paintpalette.fill"
        case .path: return "folder.fill"
        case .html, .rtf: return "doc.richtext.fill"
        case nil:
            switch kind {
            case .text: return "doc.text.fill"
            case .image: return "photo.fill"
            case .files: return "folder.fill"
            }
        }
    }

    private static let displayDateLock = NSLock()
    private static let todayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()
    private static let thisYearFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm"
        return f
    }()
    private static let fullDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return f
    }()

    var displayUpdatedAt: String {
        Self.formatDisplayDate(updatedAt)
    }

    var displayCreatedAt: String {
        Self.formatDisplayDate(createdAt)
    }

    private static func formatDisplayDate(_ date: Date) -> String {
        let cal = Calendar.current
        displayDateLock.lock()
        defer { displayDateLock.unlock() }
        if cal.isDateInToday(date) {
            return todayFormatter.string(from: date)
        } else if cal.component(.year, from: date) == cal.component(.year, from: Date()) {
            return thisYearFormatter.string(from: date)
        } else {
            return fullDateFormatter.string(from: date)
        }
    }

    func parsedFileEntries(checkExists: Bool = true) -> [FileEntryInfo] {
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
            let exists = checkExists ? FileManager.default.fileExists(atPath: p) : (remoteFileState == nil)
            let isImage = !isDir && imgExts.contains(url.pathExtension.lowercased())
            return FileEntryInfo(path: p, name: url.lastPathComponent, isDir: isDir, exists: exists, isImage: isImage)
        }
    }

    var fileEntries: [FileEntryInfo] {
        parsedFileEntries(checkExists: false)
    }

    var verifiedFileEntries: [FileEntryInfo] {
        parsedFileEntries(checkExists: true)
    }

    func isLocalOrigin(localDeviceId: String) -> Bool {
        contentDeviceId.caseInsensitiveCompare(localDeviceId) == .orderedSame
    }

    var isRemoteBlobUnready: Bool {
        syncFacts.hasRequiredBlob && !syncFacts.localAvailable && syncFacts.localState != "external"
    }

    func lanPresentation(onlinePeerCount: Int, lanEnabled: Bool, syncSensitive: Bool = false) -> CardStatusOutput {
        CardStatusProjection.projectLAN(CardStatusInput(
            channelEnabled: lanEnabled,
            isEligible: syncFacts.syncEligible && (!isSensitive || syncSensitive),
            hasOnlinePeer: onlinePeerCount > 0,
            prepState: syncFacts.prepState,
            prepError: syncFacts.prepError,
            origin: syncFacts.origin,
            hasRequiredBlob: syncFacts.hasRequiredBlob,
            localAvailable: syncFacts.localAvailable,
            localState: syncFacts.localState,
            cloudBlobPolicy: syncFacts.cloudBlobPolicy,
            cloudBlobAvailable: syncFacts.cloudBlobAvailable,
            pushedUpToDate: syncFacts.lanPushedUpToDate,
            confirmedContent: syncFacts.lanConfirmedContent,
            anyPeerError: syncFacts.lanLastError,
            activeTransferDirection: syncFacts.activeLanDirection,
            activeTransferProgress: syncFacts.activeLanProgress
        ))
    }

    func cloudPresentation(hubConfigured: Bool, hubConnected: Bool, syncSensitive: Bool = false) -> CardStatusOutput {
        CardStatusProjection.projectHub(CardStatusInput(
            channelEnabled: hubConfigured,
            isEligible: syncFacts.syncEligible && (!isSensitive || syncSensitive),
            hasOnlinePeer: hubConnected,
            prepState: syncFacts.prepState,
            prepError: syncFacts.prepError,
            origin: syncFacts.origin,
            hasRequiredBlob: syncFacts.hasRequiredBlob,
            localAvailable: syncFacts.localAvailable,
            localState: syncFacts.localState,
            cloudBlobPolicy: syncFacts.cloudBlobPolicy,
            cloudBlobAvailable: syncFacts.cloudBlobAvailable,
            pushedUpToDate: syncFacts.hubPushedUpToDate,
            confirmedContent: syncFacts.hubConfirmedContent,
            anyPeerError: syncFacts.hubLastError,
            activeTransferDirection: syncFacts.activeHubDirection,
            activeTransferProgress: syncFacts.activeHubProgress
        ))
    }
}

struct SyncPeer: Identifiable, Codable, Sendable, Hashable {
    var id: String { deviceId }
    var deviceId: String
    var deviceName: String
    var platform: String
    var lanHost: String?
    var lanPort: Int?
    var isOnline: Bool
    var lastSeenAt: Date?
}

struct TransferTask: Identifiable, Sendable, Hashable {
    var id: String { "\(syncKey):\(channel)" }
    var syncKey: String
    var channel: String // "lan" | "hub"
    var direction: String // "upload" | "download"
    var title: String
    var completedBytes: Int64
    var totalBytes: Int64
    var bytesPerSecond: Double = 0
    var state: String // "running" | "completed" | "failed"
    var lastError: String? = nil

    var progress: Double {
        guard totalBytes > 0 else { return 0 }
        return min(1.0, Double(completedBytes) / Double(totalBytes))
    }

    static func formatSpeed(_ bytesPerSecond: Double?) -> String? {
        guard let bps = bytesPerSecond, bps >= 1024 else { return nil }
        if bps >= 1_048_576 {
            return String(format: "%.1f MB/s", bps / 1_048_576)
        }
        return String(format: "%.0f KB/s", bps / 1024)
    }
}

enum AutoPasteMode: String, Codable, CaseIterable, Sendable {
    case disabled = "仅选中"
    case singleClickPaste = "单击粘贴"
    case doubleClickPaste = "双击粘贴"
    case singleClickCopy = "单击复制"
    case doubleClickCopy = "双击复制"
}

enum MiddleClickAction: String, Codable, CaseIterable, Sendable {
    case disabled
    case singleClickPaste
    case singleClickPastePlain
    case singleClickCopy
    case singleClickCopyPlain

    var title: String {
        switch self {
        case .disabled: "不执行操作"
        case .singleClickPaste: "粘贴"
        case .singleClickPastePlain: "纯文本粘贴"
        case .singleClickCopy: "复制"
        case .singleClickCopyPlain: "纯文本复制"
        }
    }
}

enum CaptureKind: String, Codable, CaseIterable, Sendable {
    case files
    case image
    case html
    case rtf
    case text

    static let defaultOrder: [CaptureKind] = [.files, .image, .html, .rtf, .text]

    var title: String {
        switch self {
        case .files: "文件"
        case .image: "图片"
        case .html: "HTML"
        case .rtf: "RTF"
        case .text: "纯文本"
        }
    }
}

enum WindowOpenRangeSelection: String, Codable, CaseIterable, Sendable {
    case preserve
    case all
    case favorite

    var title: String {
        switch self { case .preserve: "保持上次范围"; case .all: "全部历史"; case .favorite: "收藏" }
    }
}

enum WindowOpenCategorySelection: String, Codable, CaseIterable, Sendable {
    case preserve
    case all
    case text
    case image
    case files

    var title: String {
        switch self {
        case .preserve: "保持上次分类"
        case .all: "全部类型"
        case .text: "文本"
        case .image: "图片"
        case .files: "文件"
        }
    }
}

enum WindowGlassStyle: String, Codable, CaseIterable, Sendable {
    case clear
    case regular

    var title: String {
        switch self {
        case .clear: "清透玻璃"
        case .regular: "标准磨砂"
        }
    }
}

enum RetentionUnit: String, Codable, CaseIterable, Sendable {
    case hours
    case days
    case weeks
    case months
    case forever

    var title: String {
        switch self {
        case .hours: "小时"
        case .days: "天"
        case .weeks: "周"
        case .months: "月"
        case .forever: "永久"
        }
    }
}

struct RetentionPolicy: Codable, Sendable, Equatable {
    var value: Int = 0
    var unit: RetentionUnit = .forever

    init(value: Int = 0, unit: RetentionUnit = .forever) {
        self.value = max(0, value)
        self.unit = unit
    }

    var interval: TimeInterval? {
        guard unit != .forever, value > 0 else { return nil }
        let secondsPerUnit: Int
        switch unit {
        case .hours: secondsPerUnit = 3_600
        case .days: secondsPerUnit = 86_400
        case .weeks: secondsPerUnit = 604_800
        case .months: secondsPerUnit = 2_592_000
        case .forever: return nil
        }
        return TimeInterval(value * secondsPerUnit)
    }
}

enum UpdateFrequency: String, Codable, CaseIterable, Sendable {
    case daily
    case weekly
    case monthly
}

enum WindowPositionMode: String, Codable, CaseIterable, Sendable {
    case followCursor = "跟随鼠标"
    case remember = "记住上次位置"
    case center = "屏幕正中央"
}

enum ItemActionKind: String, CaseIterable, Sendable, Identifiable {
    case copy = "复制"
    case star = "收藏"
    case pinItem = "置顶"
    case delete = "删除"

    var id: String { rawValue }
}

struct AppSettings: Codable, Sendable, Equatable {
    // 通用
    var autoStart: Bool = true
    var trayIcon: Bool = true
    var dockIcon: Bool = false

    // 快捷键
    var openClipboardShortcut: String = "Alt+C"
    var openPreferenceShortcut: String = "Alt+X"

    // 采集与隐私
    var captureText: Bool = true
    var captureHtml: Bool = true
    var captureRtf: Bool = true
    var captureImage: Bool = true
    var captureFiles: Bool = true
    var captureOrder: [CaptureKind] = CaptureKind.defaultOrder
    var maxTextMB: Int = 4
    var maxImageMB: Int = 100
    var excludedAppIds: [String] = []
    var collectSecrets: Bool = true
    var redactSecrets: Bool = false

    // 内容与交互
    var autoPaste: AutoPasteMode = .doubleClickPaste
    var middleClick: MiddleClickAction = .disabled
    var copyPlain: Bool = false
    var copyThenHideWindow: Bool = false
    var pastePlain: Bool = false
    var pasteFilesAsPath: Bool = false
    var hoverPreview: Bool = false
    var hoverDelayMs: Int = 500
    var spacePreview: Bool = true
    var showOriginalPreview: Bool = true
    var deleteConfirm: Bool = true
    var deleteFavoriteItems: Bool = false
    var deleteFavoriteConfirm: Bool = true
    var deleteFavoriteItemsOnlyInFavoriteGroup: Bool = true
    var deletePinnedItems: Bool = false
    var deletePinnedConfirm: Bool = true
    var autoFavorite: Bool = false
    var updateOnReuse: Bool = true
    var defaultSort: ClipboardSort = .updatedAtDesc
    var alwaysShowItemActions: Bool = false
    var fileMaxCount: Int = 3
    var copySound: Bool = false

    // 窗口与搜索
    var windowPosition: WindowPositionMode = .followCursor
    var scrollToTopOnOpen: Bool = true
    var selectRangeOnOpen: WindowOpenRangeSelection = .preserve
    var selectCategoryOnOpen: WindowOpenCategorySelection = .preserve
    var selectGroupOnOpen: String = "preserve"
    var windowHeight: Double = 340
    var dockGlassStyle: WindowGlassStyle = .clear
    var dockClearBlurRadius: Int = 10
    var previewGlassStyle: WindowGlassStyle = .regular
    var previewClearBlurRadius: Int = 14
    var searchDefaultFocus: Bool = false
    var searchClearOnHide: Bool = true

    // 历史与存储
    var retention: RetentionPolicy = .init()
    var maxCount: Int = 0 // 0 = 不限
    var maxStorageMB: Int = 1000 // 默认 1000 MB，0 = 不限
    var storageCleanupTriggerPercent: Int = 90
    var storageCleanupTargetPercent: Int = 70

    // 多端同步
    var syncEnabled: Bool = true
    var lanEnabled: Bool = true
    var cloudEnabled: Bool = false
    var customDeviceName: String = ""
    var hubUrl: String = ""
    var hubTlsSpkiPin: String? = nil
    var autoWriteClipboard: Bool = true
    var autoUploadMaxMB: Int = 10
    var autoDownloadMaxMB: Int = 100
    var syncSensitive: Bool = true

    // 更新
    static let defaultUpdateManifestURL = "https://github.com/git-blame-cat/PurePaste/releases/download/updates/macos-update.json"
    static let githubRepositoryURL = "https://github.com/git-blame-cat/PurePaste"

    var autoCheckUpdate: Bool = true
    var autoDownloadUpdate: Bool = true
    var updateFrequency: UpdateFrequency = .daily
    var skippedVersion: String = ""

    var onboardingCompleted: Bool = false

    var resolvedDeviceName: String {
        let trimmed = customDeviceName.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? (Host.current().localizedName ?? "Mac") : trimmed
    }

    var resolvedHubTlsSpkiPin: String {
        (hubTlsSpkiPin ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 去重并补齐用户配置中的采集顺序，避免手改配置造成漏采或重复读取。
    var orderedCaptureKinds: [CaptureKind] {
        var result: [CaptureKind] = []
        for kind in captureOrder + CaptureKind.defaultOrder where !result.contains(kind) {
            result.append(kind)
        }
        return result
    }
}
