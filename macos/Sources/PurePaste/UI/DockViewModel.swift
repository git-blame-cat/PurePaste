import AppKit
import SwiftUI

/// 应用全局状态协调器，连接 Database、ClipboardEngine、SyncEngine 与 FloatingPanelController。
@MainActor
public final class AppViewModel: ObservableObject {
    @Published public var items: [ClipboardItem] = []
    @Published public var groups: [ClipboardGroup] = []
    @Published public var sourceApps: [ClipboardAppRecord] = []
    @Published public var selectedTab: ClipboardFilterTab = .all
    @Published public var selectedGroupId: String? = nil
    @Published public var selectedSourceAppId: String? = nil
    @Published public var selectedItemId: String? = nil
    @Published public var searchOpen: Bool = false
    @Published public var searchFocusToken: Int = 0
    @Published public var keyword: String = ""
    @Published public var sort: ClipboardSort = .updatedAtDesc
    @Published public var settings: AppSettings
    @Published public var isPinned: Bool = false
    @Published public var previewItem: ClipboardItem? = nil
    @Published public var editingNoteItem: ClipboardItem? = nil
    @Published public var noteDraft: String = ""
    @Published public var totalCount: Int = 0
    @Published public var shortcutGuidePresented = false
    @Published public var groupCreationRequested = false
    @Published public var commandPressed = false
    @Published public var isClipboardPaused = false
    @Published public var scrollResetToken = 0
    @Published public var copiedFeedbackItemId: String? = nil
    @Published public var deleteGroupCandidate: ClipboardGroup? = nil
    @Published public var displayLimit: Int = 100
    @Published public var autoStartError: String? = nil
    @Published public var hotKeyConflictMessage: String? = nil

    public let db: Database
    public let clipboard: ClipboardEngine
    public let sync: SyncEngine
    public let panelController: FloatingPanelController
    public let updater: UpdateClient
    public let deviceId: String
    public var cardFramesInPanel: [String: CGRect] = [:]
    private let previewAnchor = PreviewAnchorState()
    private var previewCardSize: NSSize = .zero
    private var lastPreviewAnchorX: CGFloat?
    private var lastSavedSettings: AppSettings
    private var cleanupScheduleTask: Task<Void, Never>?
    private var searchDebounceTask: Task<Void, Never>?
    private var copiedFeedbackTask: Task<Void, Never>?
    private var reloadTask: Task<Void, Never>?
    private var syncStatusReloadTask: Task<Void, Never>?
    private var reloadGeneration: Int = 0

    public init() throws {
        let db = try Database()
        self.db = db
        let loadedSettings = db.loadSettings()
        self.settings = loadedSettings
        self.lastSavedSettings = loadedSettings
        self.sort = loadedSettings.defaultSort
        Task.detached(priority: .utility) {
            _ = db.runCleanup(settings: loadedSettings)
        }

        let idKey = "purepaste_device_id"
        let devId: String
        if let saved = UserDefaults.standard.string(forKey: idKey), !saved.isEmpty {
            devId = saved
        } else {
            devId = UUID().uuidString.lowercased()
            UserDefaults.standard.set(devId, forKey: idKey)
        }
        self.deviceId = devId

        let panel = FloatingPanelController()
        self.panelController = panel
        self.updater = UpdateClient()

        let settingsBox = loadedSettings
        let engine = ClipboardEngine(db: db, deviceId: devId) { settingsBox }
        let syncEngine = try SyncEngine(db: db, deviceId: devId) { settingsBox }
        self.clipboard = engine
        self.sync = syncEngine

        engine.settingsProvider = { [weak self] in self?.settings ?? settingsBox }
        syncEngine.settingsProvider = { [weak self] in self?.settings ?? settingsBox }

        engine.refreshExistingAppAccents()

        engine.onItemCaptured = { [weak self] item in
            guard let self else { return }
            self.reloadItems(onComplete: { [weak self] in
                guard let self else { return }
                if self.sort == .updatedAtDesc, self.items.contains(where: { $0.id == item.id }) {
                    self.selectedItemId = self.items.first?.id ?? item.id
                    self.scrollResetToken &+= 1
                }
            })
            self.sync.notifyLocalMutation()
        }
        engine.onItemReused = { [weak self] item in
            guard let self else { return }
            self.reloadItems(refreshFilters: false, onComplete: { [weak self] in
                guard let self else { return }
                if self.settings.updateOnReuse, self.sort == .updatedAtDesc,
                   self.items.contains(where: { $0.id == item.id }) {
                    self.selectedItemId = self.items.first?.id ?? item.id
                    self.scrollResetToken &+= 1
                }
            })
            self.sync.notifyLocalMutation()
        }
        engine.onSourceIconCaptured = { [weak self] _, _ in
            self?.sync.notifyLocalMutation()
        }
        engine.onSourceIconUpdated = { [weak self] _ in
            self?.reloadItems(refreshFilters: false)
        }
        syncEngine.onCommittedRemoteItem = { [weak self] item in
            guard let self else { return }
            self.db.scheduleCleanupIfNeeded(settings: self.settings, addedBytes: item.sizeBytes) { [weak self] in
                Task { @MainActor in self?.reloadItems(refreshFilters: false) }
            }
            self.reloadItems(onComplete: { [weak self] in
                guard let self else { return }
                if self.sort == .updatedAtDesc {
                    self.selectedItemId = self.items.first?.id ?? item.id
                    self.scrollResetToken &+= 1
                }
            })
            guard self.settings.autoWriteClipboard else { return }
            guard item.remoteFileState == nil else { return }
            guard item.contentDeviceId.lowercased() != self.deviceId.lowercased() else { return }
            guard abs(Date().timeIntervalSince(item.updatedAt)) <= 60 else { return }
            switch item.kind {
            case .text:
                let text = self.db.fetchFullContent(itemId: item.id) ?? item.content
                guard !text.isEmpty else { return }
                self.clipboard.registerSuppression(hash: SyncCrypto.textContentHash(text), isImage: false)
            case .image:
                let url = self.db.dataDir.appendingPathComponent(item.content)
                guard let data = try? Data(contentsOf: url), !data.isEmpty else { return }
                self.clipboard.registerImageSuppression(imageData: data)
            case .files:
                let verified = item.verifiedFileEntries
                guard !verified.isEmpty, verified.allSatisfy(\.exists) else { return }
            }
            self.clipboard.writeToClipboard(item: item, recordReuse: false)
        }
        syncEngine.onSyncStatusChanged = { [weak self] in
            self?.scheduleSyncStatusReload()
        }
        syncEngine.onTransferProgressChanged = { [weak self] in
            self?.refreshActiveTransferFactsInPlace()
        }
        syncEngine.onPairingConfigApplied = { [weak self] hubUrl, hubSpkiPin in
            guard let self else { return }
            if let hubUrl, !hubUrl.isEmpty {
                self.settings.hubUrl = hubUrl
                self.settings.cloudEnabled = true
                self.settings.hubTlsSpkiPin = hubSpkiPin ?? ""
            } else {
                // 切入纯 LAN 空间时清空旧 Hub Pin 与云端开关，防止残留旧指纹导致握手失败
                self.settings.cloudEnabled = false
                self.settings.hubTlsSpkiPin = ""
            }
            self.settings.syncEnabled = true
            self.settings.lanEnabled = true
            self.saveSettings()
        }
        syncEngine.onRotationHubConfigReceived = { [weak self] hubUrl, hubSpkiPin in
            guard let self else { return }
            if let hubUrl, !hubUrl.isEmpty {
                self.settings.hubUrl = hubUrl
                self.settings.hubTlsSpkiPin = hubSpkiPin ?? ""
            } else if let hubSpkiPin {
                self.settings.hubTlsSpkiPin = hubSpkiPin
            }
            self.saveSettings()
        }
        syncEngine.onLocalDeviceRevoked = { [weak self] in
            guard let self else { return }
            self.settings.syncEnabled = false
            self.settings.lanEnabled = false
            self.settings.cloudEnabled = false
            self.saveSettings()
        }

        panel.onPanelOpening = { [weak self] in
            guard let self else { return }
            self.applyWindowOpenDefaults()
            self.displayLimit = 100
            self.reloadItems(onComplete: { [weak self] in
                guard let self else { return }
                if self.settings.scrollToTopOnOpen {
                    self.selectedItemId = self.items.first?.id
                    self.scrollResetToken &+= 1
                }
            })
            if self.settings.searchDefaultFocus {
                self.openSearch(initialText: nil)
            } else {
                // 保持隐形搜索框处于 firstResponder，确保任意首键原生直通中文输入法。
                self.searchFocusToken += 1
            }
        }
        panel.onTogglePanel = { [weak self] in
            guard let self else { return }
            self.panelController.togglePanel(positionMode: self.settings.windowPosition)
        }
        panel.onPanelHidden = { [weak self] in
            guard let self else { return }
            if self.settings.searchClearOnHide {
                self.closeSearch()
            }
            self.commandPressed = false
            self.presentPreview(nil)
        }
        panel.onTogglePauseClipboard = { [weak self] in
            guard let self else { return }
            self.toggleClipboardPaused()
        }
        panel.onCheckUpdate = { [weak self] in
            guard let self else { return }
            if self.updater.isReadyToInstall {
                Task { await self.updater.installAndRelaunch() }
                return
            }
            self.panelController.openSettingsWindow(vm: self, initialSection: .update)
            Task {
                await self.updater.check(
                    currentVersion: UpdateClient.currentAppVersion,
                    skippedVersion: self.settings.skippedVersion,
                    autoDownload: self.settings.autoDownloadUpdate
                )
            }
        }
        updater.onUpdateStateChanged = { [weak self] in
            guard let self else { return }
            self.refreshTrayMenu()
        }
        panel.onOpenSettings = { [weak self] in
            guard let self else { return }
            self.panelController.openSettingsWindow(vm: self)
        }
        panel.onQuit = {
            NSApp.terminate(nil)
        }
        panel.onWakeFromSleep = { [weak self] in
            guard let self else { return }
            let database = self.db
            let snapshot = self.settings
            Task.detached(priority: .utility) { [weak self] in
                let removed = database.runCleanup(settings: snapshot, includeOrphanScan: true, forceMeasure: true)
                if removed > 0 {
                    await MainActor.run { self?.reloadItems(refreshFilters: false) }
                }
            }
        }
        panel.onPanelKeyDown = { [weak self] event in
            self?.handlePanelKeyDown(event) ?? false
        }
        panel.onModifierFlagsChanged = { [weak self] flags in
            self?.commandPressed = flags.contains(.command)
        }
        panel.onPanelHeightChanged = { [weak self] height in
            guard let self else { return }
            self.settings.windowHeight = height
            self.lastSavedSettings.windowHeight = height
            self.db.saveSettings(self.settings)
        }

        self.groups = db.listGroups()
        self.sourceApps = db.listApps()
        self.reloadItems()
        engine.startMonitoring()
        syncEngine.start()
        panel.setupTray(
            visible: loadedSettings.trayIcon,
            clipboardShortcut: loadedSettings.openClipboardShortcut,
            preferenceShortcut: loadedSettings.openPreferenceShortcut
        )
        self.hotKeyConflictMessage = panel.registerHotKeys(
            clipboard: loadedSettings.openClipboardShortcut,
            preference: loadedSettings.openPreferenceShortcut
        )
        configureUpdateSchedule()
        configureCleanupSchedule()
    }

    /// 合并高频同步 ACK / 状态回调（60ms 防抖且跳过 groups/apps 重查），避免多页同步期间反复取消重跑 SQLite 查询。
    private func scheduleSyncStatusReload() {
        syncStatusReloadTask?.cancel()
        syncStatusReloadTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(60))
            guard !Task.isCancelled, let self else { return }
            self.reloadItems(refreshFilters: false)
        }
    }

    /// 异步卸载 SQLite 查询（避免大库搜索/同步刷新阻塞主线程），通过递增代次自动丢弃过期结果。
    public func reloadItems(refreshFilters: Bool = true, onComplete: (() -> Void)? = nil) {
        reloadGeneration &+= 1
        let gen = reloadGeneration
        let database = db
        let tab = selectedTab
        let groupId = selectedGroupId
        let sourceAppId = selectedSourceAppId
        let kw = keyword
        let currentSort = sort
        let limit = displayLimit
        let onlinePeers = sync.onlinePeerIds
        reloadTask?.cancel()
        reloadTask = Task { @MainActor [weak self] in
            let result = await Task.detached(priority: .userInitiated) { () -> (
                items: [ClipboardItem],
                totalCount: Int,
                groups: [ClipboardGroup]?,
                apps: [ClipboardAppRecord]?
            ) in
                let fetched = database.queryItems(
                    tab: tab,
                    groupId: groupId,
                    sourceAppId: sourceAppId,
                    keyword: kw,
                    sort: currentSort,
                    limit: limit,
                    onlinePeerIds: onlinePeers
                )
                let count = database.countItems(
                    tab: tab, groupId: groupId,
                    sourceAppId: sourceAppId, keyword: kw
                )
                let groups = refreshFilters ? database.listGroups() : nil
                let apps = refreshFilters ? database.listApps() : nil
                return (fetched, count, groups, apps)
            }.value
            guard let self, self.reloadGeneration == gen else { return }
            var fetched = result.items
            let activeByKey = Dictionary(grouping: self.sync.activeTransfers.filter { $0.state == "running" }, by: \.syncKey)
            if !activeByKey.isEmpty {
                for idx in fetched.indices {
                    if let list = activeByKey[fetched[idx].syncKey] {
                        for tx in list {
                            if tx.channel == "lan" {
                                fetched[idx].syncFacts.activeLanDirection = tx.direction
                                fetched[idx].syncFacts.activeLanProgress = tx.progress
                                fetched[idx].syncFacts.activeLanBytesPerSecond = tx.bytesPerSecond
                            } else if tx.channel == "hub" {
                                fetched[idx].syncFacts.activeHubDirection = tx.direction
                                fetched[idx].syncFacts.activeHubProgress = tx.progress
                                fetched[idx].syncFacts.activeHubBytesPerSecond = tx.bytesPerSecond
                            }
                        }
                    }
                }
            }
            self.items = fetched
            if let groups = result.groups { self.groups = groups }
            if let apps = result.apps { self.sourceApps = apps }
            self.totalCount = result.totalCount
            if self.selectedItemId == nil || !fetched.contains(where: { $0.id == self.selectedItemId }) {
                self.selectedItemId = fetched.first?.id
            }
            onComplete?()
        }
    }

    /// 供下载完成后顺序执行粘贴/复制等待最新列表刷新的异步入口。
    private func reloadItemsAndWait(refreshFilters: Bool = false) async {
        await withCheckedContinuation { continuation in
            reloadItems(refreshFilters: refreshFilters) {
                continuation.resume()
            }
        }
    }

    /// 传输分块进度热更新：仅原地覆写内存 items 的活跃传输进度与速率，零 SQLite 查询开销。
    private func refreshActiveTransferFactsInPlace() {
        let activeByKey = Dictionary(grouping: sync.activeTransfers.filter { $0.state == "running" }, by: \.syncKey)
        var changed = false
        var updated = items
        for idx in updated.indices {
            let list = activeByKey[updated[idx].syncKey] ?? []
            var lanDir: String? = nil; var lanProg: Double? = nil; var lanBps: Double? = nil
            var hubDir: String? = nil; var hubProg: Double? = nil; var hubBps: Double? = nil
            for tx in list {
                if tx.channel == "lan" {
                    lanDir = tx.direction; lanProg = tx.progress; lanBps = tx.bytesPerSecond
                } else if tx.channel == "hub" {
                    hubDir = tx.direction; hubProg = tx.progress; hubBps = tx.bytesPerSecond
                }
            }
            if updated[idx].syncFacts.activeLanDirection != lanDir
                || updated[idx].syncFacts.activeLanProgress != lanProg
                || updated[idx].syncFacts.activeLanBytesPerSecond != lanBps
                || updated[idx].syncFacts.activeHubDirection != hubDir
                || updated[idx].syncFacts.activeHubProgress != hubProg
                || updated[idx].syncFacts.activeHubBytesPerSecond != hubBps {
                updated[idx].syncFacts.activeLanDirection = lanDir
                updated[idx].syncFacts.activeLanProgress = lanProg
                updated[idx].syncFacts.activeLanBytesPerSecond = lanBps
                updated[idx].syncFacts.activeHubDirection = hubDir
                updated[idx].syncFacts.activeHubProgress = hubProg
                updated[idx].syncFacts.activeHubBytesPerSecond = hubBps
                changed = true
            }
        }
        if changed {
            items = updated
        }
    }

    public func loadMoreIfNeeded(currentIndex: Int) {
        guard currentIndex >= max(0, items.count - 12), items.count < totalCount else { return }
        displayLimit += 80
        reloadItems(refreshFilters: false)
    }

    public func toggleClipboardPaused() {
        isClipboardPaused.toggle()
        if isClipboardPaused {
            clipboard.stopMonitoring()
        } else {
            clipboard.startMonitoring()
        }
        refreshTrayMenu()
    }

    public func presentPreview(_ item: ClipboardItem?) {
        previewItem = item
        guard let item else {
            lastPreviewAnchorX = nil
            previewCardSize = .zero
            panelController.hidePreview()
            return
        }
        let anchorX = cardFramesInPanel[item.id]?.midX
        lastPreviewAnchorX = anchorX
        let preferredSize = PreviewLayoutHelper.preferredCardSize(for: item, db: db)
        previewCardSize = preferredSize
        guard let placement = panelController.computePreviewPlacement(
            cardSize: preferredSize,
            anchorCenterXInPanel: anchorX
        ) else { return }
        previewAnchor.arrowOffsetX = placement.arrowOffsetX
        panelController.showPreview(
            rootView: PreviewSheet(
                item: item,
                db: db,
                cardWidth: placement.cardWidth,
                cardHeight: placement.cardHeight,
                anchor: previewAnchor,
                redactSecrets: settings.redactSecrets,
                onCopy: { [weak self] in self?.copyItem(item) },
                onClose: { [weak self] in self?.presentPreview(nil) }
            ),
            windowFrame: placement.windowFrame
        )
    }

    public func updatePreviewAnchorIfNeeded(itemId: String, rect: CGRect) {
        cardFramesInPanel[itemId] = rect
        guard let current = previewItem, current.id == itemId else { return }
        if let prev = lastPreviewAnchorX, abs(prev - rect.midX) < 0.5 { return }
        lastPreviewAnchorX = rect.midX
        guard let placement = panelController.computePreviewPlacement(
            cardSize: previewCardSize,
            anchorCenterXInPanel: rect.midX
        ) else { return }
        previewAnchor.arrowOffsetX = placement.arrowOffsetX
        panelController.movePreviewWindow(to: placement.windowFrame)
    }

    public func syncAutoStartFromSystem() {
        let actual = FloatingPanelController.isAutoStartEnabled
        if settings.autoStart != actual {
            settings.autoStart = actual
            lastSavedSettings.autoStart = actual
            db.saveSettings(settings)
        }
    }

    public func resetPreferences() {
        var defaults = AppSettings()
        defaults.onboardingCompleted = true
        settings = defaults
        panelController.resetPanelLayout(defaultHeight: defaults.windowHeight)
        saveSettings()
    }

    public func resumeHotKeysAfterRecording() {
        let shortcutChanged = lastSavedSettings.openClipboardShortcut != settings.openClipboardShortcut
            || lastSavedSettings.openPreferenceShortcut != settings.openPreferenceShortcut
        if shortcutChanged {
            saveSettings()
        } else {
            hotKeyConflictMessage = panelController.registerHotKeys(
                clipboard: settings.openClipboardShortcut,
                preference: settings.openPreferenceShortcut
            )
        }
    }

    public func saveSettings() {
        let prev = lastSavedSettings
        settings.storageCleanupTriggerPercent = max(50, min(100, settings.storageCleanupTriggerPercent))
        settings.storageCleanupTargetPercent = max(
            10, min(settings.storageCleanupTriggerPercent - 1, settings.storageCleanupTargetPercent)
        )
        settings.retentionDays = 0
        if settings.retention.unit != .forever && settings.retention.value <= 0 {
            settings.retention.value = 30
        }

        if prev.autoStart != settings.autoStart {
            do {
                try FloatingPanelController.applyAutoStart(settings.autoStart)
                autoStartError = nil
            } catch {
                autoStartError = "开机自启设置失败：\(error.localizedDescription)"
                settings.autoStart = FloatingPanelController.isAutoStartEnabled
            }
        }

        let current = settings
        lastSavedSettings = current
        db.saveSettings(current)

        let shortcutChanged = prev.openClipboardShortcut != current.openClipboardShortcut
            || prev.openPreferenceShortcut != current.openPreferenceShortcut
        if prev.trayIcon != current.trayIcon || shortcutChanged {
            refreshTrayMenu()
        }
        if shortcutChanged {
            hotKeyConflictMessage = panelController.registerHotKeys(
                clipboard: current.openClipboardShortcut,
                preference: current.openPreferenceShortcut
            )
        }
        if prev.dockIcon != current.dockIcon {
            NSApp.setActivationPolicy(current.dockIcon ? .regular : .accessory)
        }

        let syncChanged = prev.syncEnabled != current.syncEnabled
            || prev.lanEnabled != current.lanEnabled
            || prev.cloudEnabled != current.cloudEnabled
            || prev.hubUrl != current.hubUrl
            || prev.hubTlsSpkiPin != current.hubTlsSpkiPin
            || prev.customDeviceName != current.customDeviceName
            || prev.autoWriteClipboard != current.autoWriteClipboard
            || prev.autoUploadMaxMB != current.autoUploadMaxMB
            || prev.autoDownloadMaxMB != current.autoDownloadMaxMB
            || prev.syncSensitive != current.syncSensitive
        if syncChanged {
            sync.applySettings()
        }

        let updateChanged = prev.autoCheckUpdate != current.autoCheckUpdate
            || prev.autoDownloadUpdate != current.autoDownloadUpdate
            || prev.updateFrequency != current.updateFrequency
            || prev.skippedVersion != current.skippedVersion
        if updateChanged {
            configureUpdateSchedule()
            if current.autoDownloadUpdate, updater.available != nil, !updater.isReadyToInstall {
                Task { await updater.downloadIfNeeded() }
            }
        }
        let storagePolicyChanged = prev.retention != current.retention
            || prev.maxCount != current.maxCount
            || prev.maxStorageMB != current.maxStorageMB
            || prev.storageCleanupTriggerPercent != current.storageCleanupTriggerPercent
            || prev.storageCleanupTargetPercent != current.storageCleanupTargetPercent
        if storagePolicyChanged {
            configureCleanupSchedule()
            db.scheduleCleanupIfNeeded(settings: current, addedBytes: 0, forceMeasure: true) { [weak self] in
                Task { @MainActor in self?.reloadItems(refreshFilters: false) }
            }
        }
        if prev.defaultSort != current.defaultSort {
            sort = current.defaultSort
        }

        let uiListChanged = prev.defaultSort != current.defaultSort
            || prev.redactSecrets != current.redactSecrets
            || prev.fileMaxCount != current.fileMaxCount
            || prev.showOriginalPreview != current.showOriginalPreview
            || prev.alwaysShowItemActions != current.alwaysShowItemActions
            || syncChanged
        if uiListChanged {
            reloadItems()
        }
    }

    private func refreshTrayMenu() {
        panelController.setupTray(
            visible: settings.trayIcon,
            clipboardShortcut: settings.openClipboardShortcut,
            preferenceShortcut: settings.openPreferenceShortcut,
            paused: isClipboardPaused,
            availableUpdateVersion: updater.available?.version,
            updateReady: updater.isReadyToInstall
        )
    }

    private func configureUpdateSchedule() {
        updater.configureAutomaticChecks(
            settingsProvider: { [weak self] in self?.settings ?? AppSettings() },
            currentVersion: UpdateClient.currentAppVersion
        )
    }

    private func configureCleanupSchedule() {
        cleanupScheduleTask?.cancel()
        cleanupScheduleTask = nil
        // 仅在配置了非永久保留时长时启动低频后台过期清理；永久保留模式零空转
        guard settings.retention.unit != .forever else { return }
        cleanupScheduleTask = Task { @MainActor [weak self] in
            while let self, !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(3600)) }
                catch { return }
                guard !Task.isCancelled else { return }
                let database = self.db
                let snapshot = self.settings
                let removed = await Task.detached(priority: .utility) {
                    database.runCleanup(settings: snapshot, includeOrphanScan: false, forceMeasure: false)
                }.value
                if removed > 0 { self.reloadItems(refreshFilters: false) }
            }
        }
    }

    private func applyWindowOpenDefaults() {
        sort = settings.defaultSort
        switch settings.selectRangeOnOpen {
        case .preserve: break
        case .all:
            if selectedTab == .favorite { selectedTab = .all }
        case .favorite:
            selectedTab = .favorite
            selectedGroupId = nil
        }
        let inFavoriteRange = (settings.selectRangeOnOpen == .favorite)
            || (settings.selectRangeOnOpen == .preserve && selectedTab == .favorite)
        if !inFavoriteRange {
            switch settings.selectCategoryOnOpen {
            case .preserve: break
            case .all: selectedTab = .all
            case .text: selectedTab = .text
            case .image: selectedTab = .image
            case .files: selectedTab = .files
            }
            if settings.selectGroupOnOpen != "preserve" {
                if settings.selectGroupOnOpen == "all" {
                    selectedGroupId = nil
                } else if groups.contains(where: { $0.id == settings.selectGroupOnOpen && !$0.isHidden }) {
                    selectedGroupId = settings.selectGroupOnOpen
                }
            }
        }
    }

    public func activeItem() -> ClipboardItem? {
        if let id = selectedItemId, let found = items.first(where: { $0.id == id }) {
            return found
        }
        return items.first
    }

    public func openSearch(initialText: String?) {
        searchOpen = true
        if let initialText, !initialText.isEmpty {
            keyword += initialText
            reloadItems(refreshFilters: false)
        }
        panelController.focusSearchField()
        searchFocusToken += 1
    }

    public func scheduleDebouncedSearch() {
        searchDebounceTask?.cancel()
        searchDebounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(200))
            guard let self, !Task.isCancelled else { return }
            self.displayLimit = 100
            self.reloadItems(refreshFilters: false)
        }
    }

    public func closeSearch() {
        searchDebounceTask?.cancel()
        searchDebounceTask = nil
        searchOpen = false
        if !keyword.isEmpty {
            keyword = ""
            reloadItems(refreshFilters: false)
        }
    }

    public func handlePanelKeyDown(_ event: NSEvent) -> Bool {
        if editingNoteItem != nil { return false }

        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let isCmd = mods.contains(.command)
        let keyCode = event.keyCode
        let chars = event.charactersIgnoringModifiers ?? ""

        let firstResponder = NSApp.keyWindow?.firstResponder
        let isEditingSearch = searchOpen && (firstResponder is NSTextView || firstResponder is NSTextField)
        if let tv = firstResponder as? NSTextView, tv.hasMarkedText() {
            return false
        }

        if keyCode == 53 {
            if previewItem != nil {
                presentPreview(nil)
                return true
            }
            if searchOpen {
                closeSearch()
                return true
            }
            if selectedGroupId != nil {
                selectedGroupId = nil
                reloadItems(refreshFilters: false)
                return true
            }
            if selectedTab != .all {
                selectedTab = .all
                reloadItems(refreshFilters: false)
                return true
            }
            panelController.forceHidePanel()
            return true
        }

        if isCmd && chars.lowercased() == "f" {
            openSearch(initialText: nil)
            return true
        }

        if isCmd {
            switch chars.lowercased() {
            case "q":
                selectedTab = selectedTab == .favorite ? .all : .favorite
                selectedGroupId = nil; reloadItems(refreshFilters: false); return true
            case "n": groupCreationRequested.toggle(); return true
            case "k": shortcutGuidePresented.toggle(); return true
            case ",": panelController.openSettingsWindow(vm: self); return true
            default: break
            }
        }

        if keyCode == 48 && !isEditingSearch {
            let visible: [String?] = [nil] + groups.filter { !$0.isHidden }.map { Optional($0.id) }
            let current = visible.firstIndex(where: { $0 == selectedGroupId }) ?? 0
            let step = mods.contains(.shift) ? -1 : 1
            selectedGroupId = visible[(current + step + visible.count) % visible.count]
            reloadItems(refreshFilters: false); return true
        }

        if isEditingSearch {
            if keyCode == 125 {
                NSApp.keyWindow?.makeFirstResponder(nil)
                if selectedItemId == nil { selectedItemId = items.first?.id }
                return true
            }
            if keyCode == 36 || keyCode == 76 {
                if let item = activeItem() {
                    presentPreview(nil)
                    pasteItem(item, asPlainText: isCmd)
                    return true
                }
            }
            return false
        }

        if (keyCode == 123 || keyCode == 124) && mods.isEmpty {
            guard !items.isEmpty else { return true }
            let curIdx = items.firstIndex(where: { $0.id == selectedItemId }) ?? 0
            let nextIdx = keyCode == 123 ? max(0, curIdx - 1) : min(items.count - 1, curIdx + 1)
            selectedItemId = items[nextIdx].id
            if previewItem != nil { presentPreview(items[nextIdx]) }
            return true
        }

        if keyCode == 126 && mods.isEmpty {
            openSearch(initialText: nil)
            return true
        }
        if keyCode == 125 && mods.isEmpty {
            if selectedItemId == nil { selectedItemId = items.first?.id }
            return true
        }

        if keyCode == 36 || keyCode == 76 {
            if let item = activeItem() {
                presentPreview(nil)
                pasteItem(item, asPlainText: isCmd)
                return true
            }
        }

        if keyCode == 49 && mods.isEmpty && settings.spacePreview {
            if previewItem != nil {
                presentPreview(nil)
            } else if let item = activeItem() {
                presentPreview(item)
            }
            return true
        }

        if isCmd && chars == "0" {
            if items.count >= 10 { pasteItem(items[9]); return true }
        }
        if isCmd, let digit = Int(chars), (1...9).contains(digit), digit - 1 < items.count {
            pasteItem(items[digit - 1])
            return true
        }

        if isCmd {
            switch chars.lowercased() {
            case "c":
                if let item = activeItem() { copyItem(item); return true }
            case "d":
                if let item = activeItem() { toggleFavorite(item); return true }
            case "t":
                if let item = activeItem() { togglePinned(item); return true }
            case "p":
                toggleWindowPin(); return true
            case "m":
                if let item = activeItem() { beginEditNote(item); return true }
            case "o":
                if let item = activeItem() { openItemExternal(item); return true }
            default:
                if keyCode == 51 || keyCode == 117 {
                    if let item = activeItem() { deleteItemWithGuard(item); return true }
                }
            }
            return false
        }

        // 未展开搜索栏时吞掉裸 Backspace/Delete，避免空隐藏输入框触发系统提示音。
        if (keyCode == 51 || keyCode == 117) && mods.isEmpty {
            return true
        }

        // 可打印字符不再拦截硬拼，同步确保常驻原生 NSTextField 持有焦点后直接放行给 AppKit / 系统中文 IME。
        if !mods.contains(.control) && !mods.contains(.option),
           let typed = event.characters,
           !typed.isEmpty,
           typed.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) && $0 != " " }) {
            panelController.focusSearchField()
            return false
        }

        return false
    }

    /// 外部打开动作统一先从数据库按 id 拉取完整正文，避免长链接/长路径被列表截断。
    public func openItemExternal(_ item: ClipboardItem) {
        let fullText = (db.fetchFullContent(itemId: item.id) ?? item.content)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if item.subKind == .url {
            let normalized = (fullText.lowercased().hasPrefix("http://") || fullText.lowercased().hasPrefix("https://"))
                ? fullText : "https://\(fullText)"
            if let u = URL(string: normalized) { NSWorkspace.shared.open(u) }
        } else if item.subKind == .email {
            if let u = URL(string: "mailto:\(fullText)") { NSWorkspace.shared.open(u) }
        } else if item.subKind == .path {
            let url = URL(fileURLWithPath: fullText)
            if FileManager.default.fileExists(atPath: url.path) {
                NSWorkspace.shared.activateFileViewerSelecting([url])
            }
        } else if item.kind == .files, let first = item.verifiedFileEntries.first(where: \.exists) {
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: first.path)])
        }
    }

    public func pasteItem(_ item: ClipboardItem, asPlainText: Bool = false, asFilePath: Bool = false) {
        if item.syncFacts.hasRequiredBlob && (item.remoteFileState == "available" || item.remoteFileState == "failed") {
            Task {
                try? await sync.downloadRemoteBlob(syncKey: item.syncKey, userInitiated: true)
                await reloadItemsAndWait(refreshFilters: false)
                if let local = items.first(where: { $0.syncKey == item.syncKey }), local.remoteFileState == nil {
                    pasteItem(local, asPlainText: asPlainText, asFilePath: asFilePath)
                }
            }
            return
        }
        let plain = asPlainText || settings.pastePlain
        let pathMode = asFilePath || (item.kind == .files && settings.pasteFilesAsPath)
        clipboard.writeToClipboard(item: item, asPlainText: plain, asFilePath: pathMode)
        if !isPinned {
            panelController.hidePanelIfUnpinned()
        }
        panelController.pasteIntoTarget(isPinnedWindow: isPinned) { [weak self] in
            self?.clipboard.simulatePaste()
        }
        reloadItems()
    }

    public func copyItem(_ item: ClipboardItem, asPlainText: Bool = false) {
        if item.syncFacts.hasRequiredBlob && (item.remoteFileState == "available" || item.remoteFileState == "failed") {
            Task {
                try? await sync.downloadRemoteBlob(syncKey: item.syncKey, userInitiated: true)
                await reloadItemsAndWait(refreshFilters: false)
                // 仅当远端下载真正落地（remoteFileState == nil）时继续复制，避免失败时无限递归
                if let local = items.first(where: { $0.syncKey == item.syncKey }), local.remoteFileState == nil {
                    copyItem(local, asPlainText: asPlainText)
                }
            }
            return
        }
        let plain = asPlainText || settings.copyPlain
        clipboard.writeToClipboard(item: item, asPlainText: plain)
        copiedFeedbackItemId = item.id
        copiedFeedbackTask?.cancel()
        copiedFeedbackTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard let self, !Task.isCancelled else { return }
            if self.copiedFeedbackItemId == item.id {
                self.copiedFeedbackItemId = nil
            }
        }
        if settings.copyThenHideWindow {
            panelController.hidePanelIfUnpinned()
        }
        reloadItems()
    }

    public func performMiddleClick(_ item: ClipboardItem) {
        switch settings.middleClick {
        case .disabled: break
        case .singleClickPaste: pasteItem(item)
        case .singleClickPastePlain: pasteItem(item, asPlainText: true)
        case .singleClickCopy: copyItem(item)
        case .singleClickCopyPlain: copyItem(item, asPlainText: true)
        }
    }

    public func saveImageToDisk(_ item: ClipboardItem) {
        guard item.kind == .image else { return }
        let src = db.dataDir.appendingPathComponent(item.content)
        guard let data = try? Data(contentsOf: src) else { return }
        panelController.withAutoHideSuspended {
            let save = NSSavePanel()
            save.nameFieldStringValue = "PurePaste_\(item.id.prefix(8)).png"
            if save.runModal() == .OK, let dst = save.url {
                try? data.write(to: dst, options: .atomic)
            }
        }
    }

    public func toggleFavorite(_ item: ClipboardItem) {
        db.toggleFavorite(itemId: item.id, deviceId: deviceId)
        sync.kickDispatch()
        reloadItems()
    }

    public func togglePinned(_ item: ClipboardItem) {
        db.togglePinned(itemId: item.id, deviceId: deviceId)
        sync.kickDispatch()
        reloadItems()
    }

    public func canDelete(_ item: ClipboardItem) -> Bool {
        if item.isPinned && !settings.deletePinnedItems { return false }
        if item.isFavorite && !settings.deleteFavoriteItems { return false }
        let currentRangeIsFavorite = selectedGroupId == nil && selectedTab == .favorite
        if item.isFavorite && settings.deleteFavoriteItemsOnlyInFavoriteGroup && !currentRangeIsFavorite { return false }
        return true
    }

    public func deleteItemWithGuard(_ item: ClipboardItem) {
        guard canDelete(item) else { return }
        let needsConfirm = (item.isPinned && settings.deletePinnedConfirm)
            || (item.isFavorite && settings.deleteFavoriteConfirm)
            || (!item.isPinned && !item.isFavorite && settings.deleteConfirm)
        if needsConfirm {
            let confirmed = panelController.withAutoHideSuspended {
                let alert = NSAlert()
                alert.messageText = "确认删除该条剪贴板记录？"
                alert.informativeText = (item.isSensitive && settings.redactSecrets)
                    ? "（敏感内容已按隐私设置隐藏）"
                    : String(item.summary.prefix(80))
                alert.alertStyle = .warning
                alert.addButton(withTitle: "删除")
                alert.addButton(withTitle: "取消")
                return alert.runModal() == .alertFirstButtonReturn
            }
            if !confirmed { return }
        }
        db.softDelete(itemId: item.id, deviceId: deviceId)
        sync.kickDispatch()
        reloadItems()
    }

    public func clearCurrentHistory() {
        let favOnly = selectedTab == .favorite
        let confirmed = panelController.withAutoHideSuspended {
            let alert = NSAlert()
            alert.messageText = favOnly ? "确认清空所有未置顶的收藏记录？" : "确认清空所有普通历史记录？（收藏与置顶项保留）"
            alert.alertStyle = .warning
            alert.addButton(withTitle: "清空")
            alert.addButton(withTitle: "取消")
            return alert.runModal() == .alertFirstButtonReturn
        }
        if confirmed {
            db.clearItems(favoriteOnly: favOnly, deviceId: deviceId)
            sync.kickDispatch()
            reloadItems()
        }
    }

    public func createGroup(name: String, icon: String = "#007AFF") {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let palette = ["#007AFF", "#34C759", "#FF9500", "#AF52DE", "#FF2D55", "#0D9488"]
        let color = icon == "#007AFF" ? palette[groups.count % palette.count] : icon
        let g = ClipboardGroup(
            id: UUID().uuidString.lowercased(),
            name: trimmed,
            icon: color,
            isHidden: false,
            sortOrder: groups.count
        )
        db.upsertGroup(g)
        sync.kickDispatch()
        groups = db.listGroups()
    }

    public func deleteGroup(_ group: ClipboardGroup) {
        db.deleteGroup(groupId: group.id)
        sync.kickDispatch()
        if selectedGroupId == group.id { selectedGroupId = nil }
        groups = db.listGroups()
        reloadItems()
    }

    public func assignItem(_ item: ClipboardItem, toGroup groupId: String?) {
        db.assignItemToGroup(itemId: item.id, groupId: groupId, deviceId: deviceId)
        sync.kickDispatch()
        reloadItems()
    }

    public func saveGroups(_ updated: [ClipboardGroup]) {
        for (index, var group) in updated.enumerated() {
            group.name = group.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !group.name.isEmpty else { continue }
            group.sortOrder = index
            db.upsertGroup(group)
        }
        groups = db.listGroups()
        sync.kickDispatch()
        reloadItems()
    }

    public func beginEditNote(_ item: ClipboardItem) {
        editingNoteItem = item
        noteDraft = item.note ?? ""
    }

    public func commitNote() {
        guard let target = editingNoteItem else { return }
        let trimmed = noteDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        db.updateNote(
            itemId: target.id,
            note: trimmed.isEmpty ? nil : trimmed,
            deviceId: deviceId,
            autoFavorite: settings.autoFavorite
        )
        sync.kickDispatch()
        editingNoteItem = nil
        reloadItems()
    }

    public func toggleWindowPin() {
        isPinned.toggle()
        panelController.isPinned = isPinned
    }
}
