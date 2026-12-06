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

public enum SyncChannelVisualState: Sendable, Hashable {
    case error
    case syncing
    case complete
    case metadataOnly
    case manualUpload
    case queued
    case idle
}

public enum SyncChannelAction: Sendable, Hashable {
    case none
    case upload
    case download
    case retry
}

public struct SyncChannelPresentation: Sendable, Hashable {
    public var state: SyncChannelVisualState
    public var action: SyncChannelAction
    public var tooltip: String
}

public struct SyncItemFacts: Sendable, Hashable {
    public var prepState: String
    public var prepError: String?
    public var origin: String
    public var syncEligible: Bool
    public var cloudBlobPolicy: String
    public var localState: String
    public var hasRequiredBlob: Bool
    public var localAvailable: Bool
    public var cloudBlobAvailable: Bool
    public var lanConfirmedContent: String
    public var lanPushedUpToDate: Bool
    public var lanAllOnlineComplete: Bool
    public var lanLastError: String?
    public var hubConfirmedContent: String
    public var hubPushedUpToDate: Bool
    public var hubLastError: String?
    public var activeLanDirection: String?
    public var activeLanProgress: Double?
    public var activeLanBytesPerSecond: Double?
    public var activeHubDirection: String?
    public var activeHubProgress: Double?
    public var activeHubBytesPerSecond: Double?

    public init(
        prepState: String = "ready",
        prepError: String? = nil,
        origin: String = "local",
        syncEligible: Bool = true,
        cloudBlobPolicy: String = "auto",
        localState: String = "managed",
        hasRequiredBlob: Bool = false,
        localAvailable: Bool = true,
        cloudBlobAvailable: Bool = false,
        lanConfirmedContent: String = "none",
        lanPushedUpToDate: Bool = false,
        lanAllOnlineComplete: Bool = false,
        lanLastError: String? = nil,
        hubConfirmedContent: String = "none",
        hubPushedUpToDate: Bool = false,
        hubLastError: String? = nil,
        activeLanDirection: String? = nil,
        activeLanProgress: Double? = nil,
        activeLanBytesPerSecond: Double? = nil,
        activeHubDirection: String? = nil,
        activeHubProgress: Double? = nil,
        activeHubBytesPerSecond: Double? = nil
    ) {
        self.prepState = prepState
        self.prepError = prepError
        self.origin = origin
        self.syncEligible = syncEligible
        self.cloudBlobPolicy = cloudBlobPolicy
        self.localState = localState
        self.hasRequiredBlob = hasRequiredBlob
        self.localAvailable = localAvailable
        self.cloudBlobAvailable = cloudBlobAvailable
        self.lanConfirmedContent = lanConfirmedContent
        self.lanPushedUpToDate = lanPushedUpToDate
        self.lanAllOnlineComplete = lanAllOnlineComplete
        self.lanLastError = lanLastError
        self.hubConfirmedContent = hubConfirmedContent
        self.hubPushedUpToDate = hubPushedUpToDate
        self.hubLastError = hubLastError
        self.activeLanDirection = activeLanDirection
        self.activeLanProgress = activeLanProgress
        self.activeLanBytesPerSecond = activeLanBytesPerSecond
        self.activeHubDirection = activeHubDirection
        self.activeHubProgress = activeHubProgress
        self.activeHubBytesPerSecond = activeHubBytesPerSecond
    }

    public static let empty = SyncItemFacts()
}

public struct DecryptedCloudRecord: Identifiable, Sendable, Hashable {
    public var id: String { "\(itemKey)#\(seq)" }
    public let seq: Int64
    public let itemKey: String
    public let syncKey: String
    public let kind: String
    public let subKind: String?
    public let summary: String
    public let content: String
    public let contentDeviceName: String
    public let platform: String
    public let createdAt: String
    public let sizeBytes: Int64
    public let isSensitive: Bool
    public let isFavorite: Bool
    public let isPinned: Bool
    public let note: String?
    public let fileName: String?
    public let imageBlobId: String?
    public let imageBlobAvailable: Bool
    public let imagePlaintextSHA256: String?
    public let imageChunkCount: Int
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
    public var sourceRevision: String
    public var contentDeviceId: String
    public var contentDeviceName: String
    public var updatedByDeviceId: String
    public var content: String
    public var richContent: String?
    public var contentHash: String
    public var perceptualHash: String?
    public var summary: String
    public var textCharCount: Int
    public var searchText: String?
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
    public var remoteFileState: String?
    public var platform: String
    public var createdAt: Date
    public var updatedAt: Date
    public var metaUpdatedAt: Date
    public var deletedAt: Date?
    public var syncFacts: SyncItemFacts

    public var displayTypeLabel: String {
        if let sub = subKind { return sub.label }
        return kind.label
    }

    public var fallbackHeaderSymbol: String {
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

    public var displayCreatedAt: String {
        let cal = Calendar.current
        Self.displayDateLock.lock()
        defer { Self.displayDateLock.unlock() }
        if cal.isDateInToday(createdAt) {
            return Self.todayFormatter.string(from: createdAt)
        } else if cal.component(.year, from: createdAt) == cal.component(.year, from: Date()) {
            return Self.thisYearFormatter.string(from: createdAt)
        } else {
            return Self.fullDateFormatter.string(from: createdAt)
        }
    }

    public func parsedFileEntries(checkExists: Bool = true) -> [FileEntryInfo] {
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

    public var fileEntries: [FileEntryInfo] {
        parsedFileEntries(checkExists: false)
    }

    public var verifiedFileEntries: [FileEntryInfo] {
        parsedFileEntries(checkExists: true)
    }

    public func isLocalOrigin(localDeviceId: String) -> Bool {
        contentDeviceId.caseInsensitiveCompare(localDeviceId) == .orderedSame
    }

    public var isRemoteBlobUnready: Bool {
        syncFacts.hasRequiredBlob && !syncFacts.localAvailable
    }

    private static func mapVisualState(_ status: CardSyncStatus, action: CardSyncAction) -> SyncChannelVisualState {
        switch status {
        case .error: .error
        case .syncing: .syncing
        case .complete: .complete
        case .metadata, .partial: action == .upload ? .manualUpload : .metadataOnly
        case .queued: .queued
        case .idle: .idle
        }
    }

    private static func mapAction(_ action: CardSyncAction) -> SyncChannelAction {
        switch action {
        case .none: .none
        case .upload: .upload
        case .download: .download
        case .retry: .retry
        }
    }

    public func lanPresentation(localDeviceId: String, onlinePeerCount: Int, lanEnabled: Bool, autoUploadMaxMB: Int, syncSensitive: Bool = false) -> SyncChannelPresentation {
        let out = CardStatusProjection.projectLAN(CardStatusInput(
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
            allOnlinePeersComplete: syncFacts.lanAllOnlineComplete,
            anyPeerError: syncFacts.lanLastError,
            activeTransferDirection: syncFacts.activeLanDirection,
            activeTransferProgress: syncFacts.activeLanProgress
        ))
        return .init(state: Self.mapVisualState(out.status, action: out.action), action: Self.mapAction(out.action), tooltip: out.tooltip)
    }

    public func cloudPresentation(localDeviceId: String, hubConfigured: Bool, hubConnected: Bool, autoUploadMaxMB: Int, syncSensitive: Bool = false) -> SyncChannelPresentation {
        let out = CardStatusProjection.projectHub(CardStatusInput(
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
            allOnlinePeersComplete: syncFacts.hubConfirmedContent == "complete",
            anyPeerError: syncFacts.hubLastError,
            activeTransferDirection: syncFacts.activeHubDirection,
            activeTransferProgress: syncFacts.activeHubProgress
        ))
        return .init(state: Self.mapVisualState(out.status, action: out.action), action: Self.mapAction(out.action), tooltip: out.tooltip)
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
    public var bytesPerSecond: Double = 0
    public var lastError: String?

    public var progress: Double {
        guard totalBytes > 0 else { return 0 }
        return min(1.0, Double(completedBytes) / Double(totalBytes))
    }

    public static func formatSpeed(_ bytesPerSecond: Double?) -> String? {
        guard let bps = bytesPerSecond, bps >= 1024 else { return nil }
        if bps >= 1_048_576 {
            return String(format: "%.1f MB/s", bps / 1_048_576)
        }
        return String(format: "%.0f KB/s", bps / 1024)
    }
}

public enum AutoPasteMode: String, Codable, CaseIterable, Sendable {
    case disabled = "仅选中"
    case singleClickPaste = "单击粘贴"
    case doubleClickPaste = "双击粘贴"
    case singleClickCopy = "单击复制"
    case doubleClickCopy = "双击复制"
}

public enum MiddleClickAction: String, Codable, CaseIterable, Sendable {
    case disabled
    case singleClickPaste
    case singleClickPastePlain
    case singleClickCopy
    case singleClickCopyPlain

    public var title: String {
        switch self {
        case .disabled: "不执行操作"
        case .singleClickPaste: "粘贴"
        case .singleClickPastePlain: "纯文本粘贴"
        case .singleClickCopy: "复制"
        case .singleClickCopyPlain: "纯文本复制"
        }
    }
}

public enum CaptureKind: String, Codable, CaseIterable, Sendable {
    case files
    case image
    case html
    case rtf
    case text

    public static let defaultOrder: [CaptureKind] = [.files, .image, .html, .rtf, .text]

    public var title: String {
        switch self {
        case .files: "文件"
        case .image: "图片"
        case .html: "HTML"
        case .rtf: "RTF"
        case .text: "纯文本"
        }
    }
}

public enum WindowOpenRangeSelection: String, Codable, CaseIterable, Sendable {
    case preserve
    case all
    case favorite

    public var title: String {
        switch self { case .preserve: "保持上次范围"; case .all: "全部历史"; case .favorite: "收藏" }
    }
}

public enum WindowOpenCategorySelection: String, Codable, CaseIterable, Sendable {
    case preserve
    case all
    case text
    case image
    case files

    public var title: String {
        switch self {
        case .preserve: "保持上次分类"
        case .all: "全部类型"
        case .text: "文本"
        case .image: "图片"
        case .files: "文件"
        }
    }
}

public enum RetentionUnit: String, Codable, CaseIterable, Sendable {
    case hours
    case days
    case weeks
    case months
    case forever

    public var title: String {
        switch self {
        case .hours: "小时"
        case .days: "天"
        case .weeks: "周"
        case .months: "月"
        case .forever: "永久"
        }
    }
}

public struct RetentionPolicy: Codable, Sendable, Equatable {
    public var value: Int = 0
    public var unit: RetentionUnit = .forever

    public init(value: Int = 0, unit: RetentionUnit = .forever) {
        self.value = max(0, value)
        self.unit = unit
    }

    public var interval: TimeInterval? {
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

public enum UpdateFrequency: String, Codable, CaseIterable, Sendable {
    case daily
    case weekly
    case monthly
}

public enum WindowPositionMode: String, Codable, CaseIterable, Sendable {
    case followCursor = "跟随鼠标"
    case remember = "记住上次位置"
    case center = "屏幕正中央"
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
    public var captureOrder: [CaptureKind] = CaptureKind.defaultOrder
    public var maxTextMB: Int = 4
    public var maxImageMB: Int = 100
    public var excludedAppIds: [String] = ["com.apple.keychainaccess", "com.apple.Passwords"]
    public var collectSecrets: Bool = true
    public var redactSecrets: Bool = true

    // 内容与交互
    public var autoPaste: AutoPasteMode = .doubleClickPaste
    public var middleClick: MiddleClickAction = .disabled
    public var copyPlain: Bool = false
    public var copyThenHideWindow: Bool = false
    public var pastePlain: Bool = false
    public var pasteFilesAsPath: Bool = false
    public var hoverPreview: Bool = false
    public var hoverDelayMs: Int = 500
    public var spacePreview: Bool = true
    public var showOriginalPreview: Bool = true
    public var deleteConfirm: Bool = true
    public var deleteFavoriteItems: Bool = false
    public var deleteFavoriteConfirm: Bool = true
    public var deleteFavoriteItemsOnlyInFavoriteGroup: Bool = true
    public var deletePinnedItems: Bool = false
    public var deletePinnedConfirm: Bool = true
    public var autoFavorite: Bool = false
    public var updateOnReuse: Bool = false
    public var defaultSort: ClipboardSort = .updatedAtDesc
    public var alwaysShowItemActions: Bool = false
    public var enabledItemActions: [ItemActionKind] = [.copy, .star, .pinItem, .delete]
    public var itemActionOrder: [ItemActionKind] = ItemActionKind.allCases
    public var fileMaxCount: Int = 3
    public var copySound: Bool = false

    // 窗口与搜索
    public var windowPosition: WindowPositionMode = .followCursor
    public var scrollToTopOnOpen: Bool = true
    public var selectRangeOnOpen: WindowOpenRangeSelection = .preserve
    public var selectCategoryOnOpen: WindowOpenCategorySelection = .preserve
    public var selectGroupOnOpen: String = "preserve"
    public var windowHeight: Double = 340
    public var searchDefaultFocus: Bool = false
    public var searchClearOnHide: Bool = true

    // 历史与存储
    public var retentionDays: Int = 0 // 0 = 永久
    public var retention: RetentionPolicy = .init()
    public var maxCount: Int = 0 // 0 = 不限
    public var maxStorageMB: Int = 0 // 0 = 不限
    public var storageCleanupTriggerPercent: Int = 90
    public var storageCleanupTargetPercent: Int = 70
    public var storageCheckMinIntervalMinutes: Int = 10
    public var storageFallbackIntervalMinutes: Int = 60

    // 多端同步
    public var syncEnabled: Bool = false
    public var lanEnabled: Bool = true
    public var cloudEnabled: Bool = false
    public var customDeviceName: String = ""
    public var hubUrl: String = ""
    public var hubTlsSpkiPin: String? = nil
    public var autoWriteClipboard: Bool = false
    public var autoUploadMaxMB: Int = 10
    public var autoDownloadMaxMB: Int = 100
    public var syncSensitive: Bool = false

    // 更新
    public static let defaultUpdateManifestURL = "https://github.com/git-blame-cat/PurePaste/releases/download/updates/macos-update.json"
    public static let githubRepositoryURL = "https://github.com/git-blame-cat/PurePaste"

    public var autoCheckUpdate: Bool = true
    public var updateFrequency: UpdateFrequency = .daily
    public var includeBeta: Bool = false
    public var skippedVersion: String = ""
    public var updateManifestURL: String = AppSettings.defaultUpdateManifestURL

    public var onboardingCompleted: Bool = false

    public init() {}

    public var resolvedDeviceName: String {
        let trimmed = customDeviceName.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? (Host.current().localizedName ?? "Mac") : trimmed
    }

    public var resolvedHubTlsSpkiPin: String {
        (hubTlsSpkiPin ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 去重并补齐用户配置中的采集顺序，避免手改配置造成漏采或重复读取。
    public var orderedCaptureKinds: [CaptureKind] {
        var result: [CaptureKind] = []
        for kind in captureOrder + CaptureKind.defaultOrder where !result.contains(kind) {
            result.append(kind)
        }
        return result
    }
}
