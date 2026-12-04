import AppKit
import SwiftUI

/// 应用全局状态协调器，连接 Database、ClipboardEngine、SyncEngine 与 FloatingPanelController。
@MainActor
public final class AppViewModel: ObservableObject {
    @Published public var items: [ClipboardItem] = []
    @Published public var groups: [ClipboardGroup] = []
    @Published public var selectedTab: ClipboardFilterTab = .all
    @Published public var selectedGroupId: String? = nil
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

    public let db: Database
    public let clipboard: ClipboardEngine
    public let sync: SyncEngine
    public let panelController: FloatingPanelController
    public let deviceId: String

    public init() throws {
        let db = try Database()
        self.db = db
        let loadedSettings = db.loadSettings()
        self.settings = loadedSettings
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

        let settingsBox = loadedSettings
        let engine = ClipboardEngine(db: db, deviceId: devId) { settingsBox }
        let syncEngine = try SyncEngine(db: db, deviceId: devId) { settingsBox }
        self.clipboard = engine
        self.sync = syncEngine

        engine.settingsProvider = { [weak self] in self?.settings ?? settingsBox }
        syncEngine.settingsProvider = { [weak self] in self?.settings ?? settingsBox }

        // 启动时用真实像素算法刷新已有 App 的主色调渐变
        engine.refreshExistingAppAccents()

        engine.onItemCaptured = { [weak self] item in
            guard let self else { return }
            self.reloadItems()
            self.sync.enqueueItemSync(item)
            self.sync.prepareBlobIfNeeded(item)
        }
        syncEngine.onCommittedRemoteItem = { [weak self] item in
            guard let self else { return }
            self.reloadItems()
            if item.blobId != nil, item.remoteFileState == "available" {
                Task {
                    try? await self.sync.downloadRemoteBlob(syncKey: item.syncKey)
                    self.reloadItems()
                }
                return
            }
            guard self.settings.autoWriteClipboard else { return }
            // ACK 已经发送成功；先登记第 2 层候选，再触碰系统剪贴板。
            switch item.kind {
            case .text:
                let text = self.db.fetchFullContent(itemId: item.id) ?? item.content
                self.clipboard.registerSuppression(
                    hash: SyncCrypto.sha256Hex(Data("text:\(text)".utf8)), isImage: false
                )
            case .image:
                let url = self.db.dataDir.appendingPathComponent(item.content)
                if let data = try? Data(contentsOf: url) { self.clipboard.registerImageSuppression(imageData: data) }
            case .files:
                break
            }
            self.clipboard.writeToClipboard(item: item, recordReuse: false)
        }
        syncEngine.onLanPeerAcked = { [weak self] _, _ in
            self?.reloadItems()
        }
        syncEngine.onPairingConfigApplied = { [weak self] hubUrl in
            guard let self else { return }
            if let hubUrl, !hubUrl.isEmpty { self.settings.hubUrl = hubUrl }
            self.settings.syncEnabled = true
            self.settings.lanEnabled = true
            self.saveSettings()
        }

        panel.onTogglePanel = { [weak self] in
            guard let self else { return }
            self.reloadItems()
            if self.settings.scrollToTopOnOpen {
                self.selectedItemId = self.items.first?.id
            }
            if self.settings.searchDefaultFocus {
                self.openSearch(initialText: nil)
            }
            self.panelController.togglePanel(positionMode: self.settings.windowPosition)
        }
        panel.onPanelHidden = { [weak self] in
            guard let self else { return }
            if self.settings.searchClearOnHide {
                self.closeSearch()
            }
            self.previewItem = nil
        }
        panel.onOpenSettings = { [weak self] in
            guard let self else { return }
            self.panelController.openSettingsWindow(rootView: SettingsView(vm: self))
        }
        panel.onQuit = {
            NSApp.terminate(nil)
        }
        panel.onWakeFromSleep = { [weak self] in
            self?.sync.reconnectNow()
        }
        panel.onPanelKeyDown = { [weak self] event in
            self?.handlePanelKeyDown(event) ?? false
        }

        self.groups = db.listGroups()
        self.reloadItems()
        engine.startMonitoring()
        syncEngine.start()
        panel.setupTray(
            visible: loadedSettings.trayIcon,
            clipboardShortcut: loadedSettings.openClipboardShortcut,
            preferenceShortcut: loadedSettings.openPreferenceShortcut
        )
        panel.registerHotKeys(
            clipboard: loadedSettings.openClipboardShortcut,
            preference: loadedSettings.openPreferenceShortcut
        )
    }

    public func reloadItems() {
        let fetched = db.queryItems(
            tab: selectedTab,
            groupId: selectedGroupId,
            keyword: keyword,
            sort: sort
        )
        self.items = fetched
        if selectedItemId == nil || !fetched.contains(where: { $0.id == selectedItemId }) {
            selectedItemId = fetched.first?.id
        }
    }

    public func saveSettings() {
        db.saveSettings(settings)
        FloatingPanelController.applyAutoStart(settings.autoStart)
        panelController.setupTray(
            visible: settings.trayIcon,
            clipboardShortcut: settings.openClipboardShortcut,
            preferenceShortcut: settings.openPreferenceShortcut
        )
        panelController.registerHotKeys(
            clipboard: settings.openClipboardShortcut,
            preference: settings.openPreferenceShortcut
        )
        NSApp.setActivationPolicy(settings.dockIcon ? .regular : .accessory)
        sync.applySettings()
        reloadItems()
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
            reloadItems()
        }
        searchFocusToken += 1
    }

    public func closeSearch() {
        searchOpen = false
        if !keyword.isEmpty {
            keyword = ""
            reloadItems()
        }
    }

    /// 1:1 复刻原 EcoPaste useListKeyboardNav.ts 的全部面板键盘导航与直输搜索。
    public func handlePanelKeyDown(_ event: NSEvent) -> Bool {
        // 如果正在编辑备注或预览弹窗打开，优先处理 Esc
        if editingNoteItem != nil { return false }

        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let isCmd = mods.contains(.command)
        let keyCode = event.keyCode
        let chars = event.charactersIgnoringModifiers ?? ""

        // 判断当前焦点是否在搜索框 NSTextView 中
        let firstResponder = NSApp.keyWindow?.firstResponder
        let isEditingSearch = searchOpen && (firstResponder is NSTextView || firstResponder is NSTextField)
        if let tv = firstResponder as? NSTextView, tv.hasMarkedText() {
            // 中文 IME 组合输入中，完全交给输入法处理，绝不抢按键
            return false
        }

        // 1. Escape 分层关闭
        if keyCode == 53 {
            if previewItem != nil {
                previewItem = nil
                return true
            }
            if searchOpen {
                closeSearch()
                return true
            }
            if selectedGroupId != nil {
                selectedGroupId = nil
                reloadItems()
                return true
            }
            if selectedTab != .all {
                selectedTab = .all
                reloadItems()
                return true
            }
            panelController.forceHidePanel()
            return true
        }

        // 2. ⌘F 打开并聚焦搜索框
        if isCmd && chars.lowercased() == "f" {
            openSearch(initialText: nil)
            return true
        }

        // 3. 搜索框内按 ↓ 切回卡片列表；按 Enter 直接粘贴选中卡片
        if isEditingSearch {
            if keyCode == 125 { // Down
                NSApp.keyWindow?.makeFirstResponder(nil)
                return true
            }
            if keyCode == 36 || keyCode == 76 { // Return / Enter
                if let item = activeItem() {
                    pasteItem(item, asPlainText: isCmd)
                    return true
                }
            }
            return false
        }

        // 4. 卡片态：↑ 跳到搜索框
        if keyCode == 126 && mods.isEmpty {
            openSearch(initialText: nil)
            return true
        }

        // 5. 左右方向键切换选中卡片
        if (keyCode == 123 || keyCode == 124) && mods.isEmpty {
            guard !items.isEmpty else { return true }
            let curIdx = items.firstIndex(where: { $0.id == selectedItemId }) ?? 0
            let nextIdx = keyCode == 123 ? max(0, curIdx - 1) : min(items.count - 1, curIdx + 1)
            selectedItemId = items[nextIdx].id
            if previewItem != nil { previewItem = items[nextIdx] }
            return true
        }

        // 6. Enter / ⌘Enter 粘贴
        if keyCode == 36 || keyCode == 76 {
            if let item = activeItem() {
                previewItem = nil
                pasteItem(item, asPlainText: isCmd)
                return true
            }
        }

        // 7. Space 预览
        if keyCode == 49 && mods.isEmpty && settings.spacePreview {
            if previewItem != nil {
                previewItem = nil
            } else if let item = activeItem() {
                previewItem = item
            }
            return true
        }

        // 8. ⌘1~9 快捷粘贴
        if isCmd, let digit = Int(chars), (1...9).contains(digit), digit - 1 < items.count {
            pasteItem(items[digit - 1])
            return true
        }

        // 9. ⌘C / ⌘D / ⌘T / ⌘P / ⌘M / ⌘O / ⌘⌫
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
                if keyCode == 51 || keyCode == 117 { // Backspace / Forward Delete
                    if let item = activeItem() { deleteItemWithGuard(item); return true }
                }
            }
            return false
        }

        // 10. 直接打字触发搜索（Type-to-Search）：无修饰键敲任意可见字符立刻进入搜索并输入
        if !mods.contains(.control) && !mods.contains(.option),
           let typed = event.characters,
           !typed.isEmpty,
           typed.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) && $0 != " " }) {
            openSearch(initialText: typed)
            return true
        }

        return false
    }

    public func openItemExternal(_ item: ClipboardItem) {
        if item.subKind == .url, let u = URL(string: item.content.trimmingCharacters(in: .whitespacesAndNewlines)) {
            NSWorkspace.shared.open(u)
        } else if item.kind == .files, let first = item.fileEntries.first(where: \.exists) {
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: first.path)])
        }
    }

    public func pasteItem(_ item: ClipboardItem, asPlainText: Bool = false, asFilePath: Bool = false) {
        let plain = asPlainText || settings.pastePlain
        let pathMode = asFilePath || (item.kind == .files && settings.pasteFilesAsPath)
        clipboard.writeToClipboard(item: item, asPlainText: plain, asFilePath: pathMode)
        panelController.hidePanelIfUnpinned()
        panelController.restorePasteTargetFocus()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) { [weak self] in
            self?.clipboard.simulatePaste()
        }
        reloadItems()
    }

    public func copyItem(_ item: ClipboardItem, asPlainText: Bool = false) {
        if item.blobId != nil && (item.remoteFileState == "available" || item.remoteFileState == "failed") {
            Task {
                try? await sync.downloadRemoteBlob(syncKey: item.syncKey, userInitiated: true)
                reloadItems()
                if let local = items.first(where: { $0.syncKey == item.syncKey }) { copyItem(local, asPlainText: asPlainText) }
            }
            return
        }
        let plain = asPlainText || settings.copyPlain
        clipboard.writeToClipboard(item: item, asPlainText: plain)
        if settings.copyThenHideWindow {
            panelController.hidePanelIfUnpinned()
        }
        reloadItems()
    }

    public func saveImageToDisk(_ item: ClipboardItem) {
        guard item.kind == .image else { return }
        let src = db.dataDir.appendingPathComponent(item.content)
        guard let data = try? Data(contentsOf: src) else { return }
        let save = NSSavePanel()
        save.nameFieldStringValue = "PurePaste_\(item.id.prefix(8)).png"
        if save.runModal() == .OK, let dst = save.url {
            try? data.write(to: dst, options: .atomic)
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
        return true
    }

    public func deleteItemWithGuard(_ item: ClipboardItem) {
        guard canDelete(item) else { return }
        let needsConfirm = (item.isPinned && settings.deletePinnedConfirm)
            || (item.isFavorite && settings.deleteFavoriteConfirm)
            || (!item.isPinned && !item.isFavorite && settings.deleteConfirm)
        if needsConfirm {
            let alert = NSAlert()
            alert.messageText = "确认删除该条剪贴板记录？"
            alert.informativeText = String(item.summary.prefix(80))
            alert.alertStyle = .warning
            alert.addButton(withTitle: "删除")
            alert.addButton(withTitle: "取消")
            if alert.runModal() != .alertFirstButtonReturn { return }
        }
        db.softDelete(itemId: item.id, deviceId: deviceId)
        sync.kickDispatch()
        reloadItems()
    }

    public func clearCurrentHistory() {
        let favOnly = selectedTab == .favorite
        let alert = NSAlert()
        alert.messageText = favOnly ? "确认清空所有未置顶的收藏记录？" : "确认清空所有普通历史记录？（收藏与置顶项保留）"
        alert.alertStyle = .warning
        alert.addButton(withTitle: "清空")
        alert.addButton(withTitle: "取消")
        if alert.runModal() == .alertFirstButtonReturn {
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

    public func beginEditNote(_ item: ClipboardItem) {
        editingNoteItem = item
        noteDraft = item.note ?? ""
    }

    public func commitNote() {
        guard let target = editingNoteItem else { return }
        let trimmed = noteDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        db.updateNote(itemId: target.id, note: trimmed.isEmpty ? nil : trimmed, deviceId: deviceId)
        sync.kickDispatch()
        editingNoteItem = nil
        reloadItems()
    }

    public func toggleWindowPin() {
        isPinned.toggle()
        panelController.isPinned = isPinned
    }
}

final class DockUIState: ObservableObject {
    @Published var showTransferPopover = false
    @Published var showLanPopover = false
    @Published var showCloudPopover = false
    @Published var showCreateGroupPopover = false
    @Published var newGroupName = ""
}

/// 原生可自动聚焦 NSTextField（完美支持直输文字搜索 + 中文 IME 组合输入）。
struct FocusableSearchField: NSViewRepresentable {
    @Binding var text: String
    let focusToken: Int
    let onTextChange: () -> Void

    func makeNSView(context: Context) -> NSTextField {
        let tf = NSTextField(string: text)
        tf.placeholderString = "搜索剪贴板历史..."
        tf.isBordered = false
        tf.drawsBackground = false
        tf.focusRingType = .none
        tf.font = .systemFont(ofSize: 13)
        tf.delegate = context.coordinator
        DispatchQueue.main.async {
            tf.window?.makeFirstResponder(tf)
            if let editor = tf.currentEditor() {
                editor.selectedRange = NSRange(location: tf.stringValue.utf16.count, length: 0)
            }
        }
        return tf
    }

    func updateNSView(_ nsView: NSTextField, context: Context) {
        if nsView.stringValue != text {
            nsView.stringValue = text
        }
        if context.coordinator.lastFocusToken != focusToken {
            context.coordinator.lastFocusToken = focusToken
            DispatchQueue.main.async {
                nsView.window?.makeFirstResponder(nsView)
                if let editor = nsView.currentEditor() {
                    editor.selectedRange = NSRange(location: nsView.stringValue.utf16.count, length: 0)
                }
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: FocusableSearchField
        var lastFocusToken: Int = -1
        init(parent: FocusableSearchField) { self.parent = parent }

        func controlTextDidChange(_ obj: Notification) {
            guard let tf = obj.object as? NSTextField else { return }
            parent.text = tf.stringValue
            parent.onTextChange()
        }
    }
}

/// 1:1 复刻原 EcoPaste 桌面端 Paste 风格横向毛玻璃底栏。
public struct DockView: View {
    @ObservedObject var vm: AppViewModel
    @StateObject private var ui = DockUIState()

    public init(vm: AppViewModel) {
        self.vm = vm
    }

    public var body: some View {
        VStack(spacing: 0) {
            headerDesktopBar
            cardListStrip
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.clear)
        .overlay(
            RoundedRectangle(cornerRadius: 26, style: .continuous)
                .strokeBorder(Color.white.opacity(0.45), lineWidth: 1)
                .allowsHitTesting(false)
        )
        .sheet(item: $vm.previewItem) { item in
            PreviewSheet(item: item, db: vm.db)
        }
        .sheet(item: $vm.editingNoteItem) { _ in
            VStack(alignment: .leading, spacing: 12) {
                Text("编辑备注").font(.headline)
                TextEditor(text: $vm.noteDraft)
                    .frame(height: 110)
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.secondary.opacity(0.3)))
                HStack {
                    Spacer()
                    Button("取消") { vm.editingNoteItem = nil }
                    Button("保存") { vm.commitNote() }.keyboardShortcut(.defaultAction)
                }
            }
            .padding(16)
            .frame(width: 360)
        }
    }

    private var headerDesktopBar: some View {
        ZStack {
            if vm.searchOpen {
                HStack(spacing: 8) {
                    HStack(spacing: 6) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                        FocusableSearchField(text: $vm.keyword, focusToken: vm.searchFocusToken) {
                            vm.reloadItems()
                        }
                        if !vm.keyword.isEmpty {
                            Button {
                                vm.keyword = ""
                                vm.reloadItems()
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 12))
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .frame(width: 264)
                    .background(Color(nsColor: .controlBackgroundColor).opacity(0.88), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(Color.primary.opacity(0.14), lineWidth: 1))

                    Button("取消") { vm.closeSearch() }
                        .buttonStyle(.plain)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
            } else {
                HStack(spacing: 8) {
                    Button { vm.openSearch(initialText: nil) } label: {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(.primary.opacity(0.82))
                            .frame(width: 24, height: 24)
                    }
                    .buttonStyle(.plain)
                    .help("搜索 (⌘F 或直接输入文字)")

                    let isAllActive = vm.selectedTab == .all && vm.selectedGroupId == nil
                    Button {
                        vm.selectedTab = .all
                        vm.selectedGroupId = nil
                        vm.reloadItems()
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "clock.arrow.circlepath")
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(isAllActive ? Color.primary.opacity(0.75) : Color.secondary)
                            Text("剪贴板").font(.system(size: 13, weight: .medium))
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 5)
                        .background(isAllActive ? Color.primary.opacity(0.11) : Color.clear, in: Capsule())
                        .foregroundStyle(isAllActive ? Color.primary : Color.primary.opacity(0.75))
                    }
                    .buttonStyle(.plain)
                    .contextMenu {
                        Button("清空历史记录...", role: .destructive) { vm.clearCurrentHistory() }
                    }

                    let isFavActive = vm.selectedTab == .favorite && vm.selectedGroupId == nil
                    Button {
                        vm.selectedTab = .favorite
                        vm.selectedGroupId = nil
                        vm.reloadItems()
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: isFavActive ? "star.fill" : "star")
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(isFavActive ? Color(hex: "#F59E0B") : Color.secondary)
                            Text("收藏").font(.system(size: 13, weight: .medium))
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 5)
                        .background(isFavActive ? Color.primary.opacity(0.11) : Color.clear, in: Capsule())
                        .foregroundStyle(isFavActive ? Color.primary : Color.primary.opacity(0.75))
                    }
                    .buttonStyle(.plain)

                    ForEach(vm.groups.filter { !$0.isHidden }) { grp in
                        let isCur = vm.selectedGroupId == grp.id
                        Button {
                            vm.selectedGroupId = grp.id
                            vm.reloadItems()
                        } label: {
                            HStack(spacing: 6) {
                                Circle()
                                    .fill(Color(hex: grp.icon.hasPrefix("#") ? grp.icon : "#007AFF"))
                                    .frame(width: 9, height: 9)
                                Text(grp.name).font(.system(size: 13, weight: .medium))
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 5)
                            .background(isCur ? Color.primary.opacity(0.11) : Color.clear, in: Capsule())
                            .foregroundStyle(isCur ? Color.primary : Color.primary.opacity(0.75))
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            Button("删除画板「\(grp.name)」", role: .destructive) { vm.deleteGroup(grp) }
                        }
                    }

                    Button { ui.showCreateGroupPopover.toggle() } label: {
                        Image(systemName: "plus")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(.primary.opacity(0.82))
                            .frame(width: 24, height: 24)
                    }
                    .buttonStyle(.plain)
                    .help("新建画板")
                    .popover(isPresented: $ui.showCreateGroupPopover) {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("新建画板").font(.headline)
                            TextField("输入画板名称", text: $ui.newGroupName)
                                .textFieldStyle(.roundedBorder)
                                .onSubmit {
                                    vm.createGroup(name: ui.newGroupName)
                                    ui.newGroupName = ""
                                    ui.showCreateGroupPopover = false
                                }
                            HStack {
                                Spacer()
                                Button("取消") { ui.showCreateGroupPopover = false }
                                Button("创建") {
                                    vm.createGroup(name: ui.newGroupName)
                                    ui.newGroupName = ""
                                    ui.showCreateGroupPopover = false
                                }
                                .keyboardShortcut(.defaultAction)
                            }
                        }
                        .padding(12)
                        .frame(width: 230)
                    }
                }
            }

            HStack(spacing: 4) {
                Spacer()

                Button { ui.showLanPopover.toggle() } label: {
                    Image(systemName: "wifi")
                        .font(.system(size: 13.5))
                        .foregroundStyle(vm.sync.lanPeers.isEmpty ? Color.secondary : Color(hex: "#22C55E"))
                        .frame(width: 28, height: 28)
                }
                .buttonStyle(.plain)
                .popover(isPresented: $ui.showLanPopover) {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("局域网自动发现与同步").font(.headline)
                            Spacer()
                            Button("扫描") { vm.sync.refreshNearbyDevices() }.font(.caption)
                        }
                        Text(vm.sync.lanStatusText).font(.caption).foregroundStyle(.secondary)
                        Text("本机端口：\(vm.sync.localLanPort) · 附近设备：\(vm.sync.nearbyDevices.count) 台").font(.caption2).foregroundStyle(.tertiary)
                        if vm.sync.lanPeers.isEmpty {
                            Text("暂未发现同空间局域网设备").font(.caption).foregroundStyle(.secondary)
                        } else {
                            ForEach(vm.sync.lanPeers) { peer in
                                HStack(spacing: 6) {
                                    Circle().fill(Color(hex: "#22C55E")).frame(width: 7, height: 7)
                                    Text(peer.deviceName).font(.caption)
                                }
                            }
                        }
                        Divider()
                        Button("打开同步与配对设置...") {
                            ui.showLanPopover = false
                            vm.panelController.openSettingsWindow(rootView: SettingsView(vm: vm))
                        }
                        .font(.caption)
                    }
                    .padding(12)
                    .frame(width: 270)
                }

                Button { ui.showCloudPopover.toggle() } label: {
                    Image(systemName: "cloud")
                        .font(.system(size: 13.5))
                        .foregroundStyle(vm.sync.hubConnected ? Color(hex: "#22C55E") : Color.secondary)
                        .frame(width: 28, height: 28)
                }
                .buttonStyle(.plain)
                .popover(isPresented: $ui.showCloudPopover) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("自建 Go Hub").font(.headline)
                        Text(vm.sync.hubConnected ? "已连接 · 最新序号 #\(vm.sync.hubLatestSeq)" : "未连接（纯局域网模式下无需配置）")
                            .font(.caption)
                            .foregroundStyle(vm.sync.hubConnected ? Color(hex: "#22C55E") : .secondary)
                    }
                    .padding(12)
                    .frame(width: 240)
                }

                Button { ui.showTransferPopover.toggle() } label: {
                    Image(systemName: "arrow.up.arrow.down.circle")
                        .font(.system(size: 13.5))
                        .foregroundStyle(vm.sync.transfers.isEmpty ? Color.secondary : Color(hex: "#007AFF"))
                        .frame(width: 28, height: 28)
                }
                .buttonStyle(.plain)
                .popover(isPresented: $ui.showTransferPopover) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("传输中心").font(.headline)
                        if vm.sync.transfers.isEmpty {
                            Text("当前无进行中的大文件传输").font(.caption).foregroundStyle(.secondary)
                        } else {
                            ForEach(vm.sync.transfers) { task in
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(task.title).font(.caption).lineLimit(1)
                                    ProgressView(value: task.progress)
                                }
                            }
                        }
                    }
                    .padding(12)
                    .frame(width: 260)
                }

                Button { vm.toggleWindowPin() } label: {
                    Image(systemName: vm.isPinned ? "pin.slash" : "pin")
                        .font(.system(size: 13))
                        .rotationEffect(vm.isPinned ? .zero : .degrees(45))
                        .foregroundStyle(vm.isPinned ? Color(hex: "#007AFF") : Color.secondary)
                        .frame(width: 28, height: 28)
                        .background(vm.isPinned ? Color(hex: "#007AFF").opacity(0.15) : Color.clear, in: Circle())
                }
                .buttonStyle(.plain)
                .help(vm.isPinned ? "取消固定窗口 (⌘P)" : "固定窗口 (⌘P)")

                Menu {
                    Section("按类型筛选") {
                        ForEach(ClipboardFilterTab.allCases, id: \.self) { tab in
                            Button(tab.title) {
                                vm.selectedTab = tab
                                vm.selectedGroupId = nil
                                vm.reloadItems()
                            }
                        }
                    }
                    Section("排序方式") {
                        ForEach(ClipboardSort.allCases, id: \.self) { s in
                            Button(s.title) {
                                vm.sort = s
                                vm.reloadItems()
                            }
                        }
                    }
                    Divider()
                    Button("清空历史记录...", role: .destructive) { vm.clearCurrentHistory() }
                    Button("偏好设置...") { vm.panelController.openSettingsWindow(rootView: SettingsView(vm: vm)) }
                    Button("退出 PurePaste") { NSApp.terminate(nil) }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 28, height: 28)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .frame(width: 28, height: 28)
            }
        }
        .frame(height: 52)
        .padding(.horizontal, 20)
    }

    private var cardListStrip: some View {
        GeometryReader { geo in
            let cardSide = max(210, geo.size.height - 18)
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    if vm.items.isEmpty {
                        VStack(spacing: 6) {
                            Image(systemName: "doc.on.clipboard")
                                .font(.system(size: 28))
                                .foregroundStyle(.secondary)
                            Text(vm.keyword.isEmpty ? "暂无剪贴板记录，复制任意内容即可自动收录" : "没有找到匹配「\(vm.keyword)」的记录")
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                        }
                        .frame(width: max(geo.size.width - 40, 400), height: cardSide)
                    } else {
                        LazyHStack(spacing: 14) {
                            ForEach(Array(vm.items.enumerated()), id: \.element.id) { index, item in
                                ClipboardCardView(
                                    item: item,
                                    index: index,
                                    isSelected: vm.selectedItemId == item.id,
                                    sideLength: cardSide,
                                    vm: vm
                                )
                                .id(item.id)
                            }
                        }
                        .padding(.horizontal, 20)
                        .padding(.top, 2)
                        .padding(.bottom, 16)
                    }
                }
                .onChange(of: vm.selectedItemId) { _, newId in
                    if let newId {
                        withAnimation(.easeOut(duration: 0.15)) {
                            proxy.scrollTo(newId, anchor: .center)
                        }
                    }
                }
            }
        }
    }
}

final class CardHoverState: ObservableObject {
    @Published var isHovered = false
}

struct ClipboardCardView: View {
    let item: ClipboardItem
    let index: Int
    let isSelected: Bool
    let sideLength: CGFloat
    @ObservedObject var vm: AppViewModel
    @StateObject private var hover = CardHoverState()

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 4) {
                        Text(item.displayTypeLabel)
                            .font(.system(size: 12, weight: .bold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                        if item.isPinned {
                            Image(systemName: "pin.fill")
                                .font(.system(size: 10))
                                .rotationEffect(.degrees(45))
                                .foregroundStyle(.white.opacity(0.9))
                        }
                        if item.isFavorite {
                            Image(systemName: "star.fill")
                                .font(.system(size: 10))
                                .foregroundStyle(Color(hex: "#FCD34D"))
                        }
                    }
                    let deviceLabel = item.contentDeviceId == vm.deviceId ? "本机" : item.contentDeviceName
                    Text("\(item.displayCreatedAt) · \(deviceLabel)")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.white.opacity(0.86))
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                if let iconHash = item.sourceAppIconHash,
                   let nsImg = NSImage(contentsOf: vm.db.dataDir.appendingPathComponent("app-icons/\(iconHash).png")) {
                    Image(nsImage: nsImg)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 38, height: 38)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                } else {
                    Image(systemName: "app.fill")
                        .font(.system(size: 24))
                        .foregroundStyle(.white.opacity(0.9))
                        .frame(width: 38, height: 38)
                }
            }
            .padding(.leading, 14)
            .padding(.trailing, 10)
            .frame(height: 46)
            .background(
                LinearGradient(
                    colors: [Color(hex: item.sourceAppAccentStart), Color(hex: item.sourceAppAccentEnd)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            )

            VStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 6) {
                    if let note = item.note, !note.isEmpty, !(hover.isHovered && vm.settings.showOriginalPreview) {
                        Text(note)
                            .font(.system(size: 13.5, weight: .medium))
                            .foregroundStyle(.primary)
                            .lineLimit(8)
                    } else {
                        cardBody
                    }
                    Spacer(minLength: 0)
                }
                .padding(10)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)

                HStack(spacing: 4) {
                    HStack(spacing: 4) {
                        if let meta = compactMetaText {
                            Text("\(meta) ·").lineLimit(1)
                        }
                        HStack(spacing: 3) {
                            Image(systemName: "doc.on.doc").font(.system(size: 10))
                            Text("\(item.useCount) ·")
                        }
                        .fixedSize()

                        HStack(spacing: 4) {
                            Image(systemName: "wifi")
                                .font(.system(size: 11.5))
                                .foregroundStyle(item.syncFacts.lanAckedPeers.isEmpty ? Color.secondary.opacity(0.45) : Color(hex: "#22C55E"))
                            Image(systemName: "cloud")
                                .font(.system(size: 11.5))
                                .foregroundStyle(item.syncFacts.hubAckedSeq != nil ? Color(hex: "#22C55E") : Color.secondary.opacity(0.45))
                        }
                    }
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Color(nsColor: .tertiaryLabelColor))

                    Spacer(minLength: 4)

                    if hover.isHovered || vm.settings.alwaysShowItemActions {
                        HStack(spacing: 6) {
                            Button { vm.copyItem(item) } label: { Image(systemName: "doc.on.doc") }
                                .buttonStyle(.plain).help("复制")
                            Button { vm.toggleFavorite(item) } label: {
                                Image(systemName: item.isFavorite ? "star.fill" : "star")
                                    .foregroundStyle(item.isFavorite ? Color(hex: "#F59E0B") : .secondary)
                            }.buttonStyle(.plain).help("收藏")
                            Button { vm.togglePinned(item) } label: {
                                Image(systemName: item.isPinned ? "pin.fill" : "pin")
                                    .foregroundStyle(item.isPinned ? Color(hex: "#007AFF") : .secondary)
                            }.buttonStyle(.plain).help("置顶")
                            if vm.canDelete(item) {
                                Button { vm.deleteItemWithGuard(item) } label: {
                                    Image(systemName: "trash").foregroundStyle(.red.opacity(0.85))
                                }.buttonStyle(.plain).help("删除")
                            }
                        }
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    } else if index < 9 {
                        HStack(spacing: 2) {
                            Text("≡").font(.system(size: 9)).opacity(0.75)
                            Text("\(index + 1)").font(.system(size: 10.5, design: .monospaced))
                        }
                        .foregroundStyle(Color(nsColor: .tertiaryLabelColor))
                    }
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 4)
                .frame(height: 28)
            }
            .background(
                Group {
                    if item.kind == .image { CheckerboardBackground() }
                    else { Color(nsColor: .textBackgroundColor) }
                }
            )
        }
        .frame(width: sideLength, height: sideLength)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(
                    isSelected ? Color(hex: "#007AFF") : Color.black.opacity(0.06),
                    lineWidth: isSelected ? 2.5 : 0.5
                )
        )
        .shadow(color: .black.opacity(hover.isHovered ? 0.14 : 0.08), radius: hover.isHovered ? 10 : 6, y: 2)
        .onHover { hovering in hover.isHovered = hovering }
        .onTapGesture(count: 2) {
            vm.selectedItemId = item.id
            if vm.settings.autoPaste == .doubleClickPaste { vm.pasteItem(item) }
            else if vm.settings.autoPaste == .doubleClickCopy { vm.copyItem(item) }
        }
        .onTapGesture(count: 1) {
            vm.selectedItemId = item.id
            if vm.settings.autoPaste == .singleClickPaste { vm.pasteItem(item) }
            else if vm.settings.autoPaste == .singleClickCopy { vm.copyItem(item) }
        }
        .contextMenu {
            Button("粘贴") { vm.pasteItem(item) }
            if item.kind == .text {
                Button("粘贴为纯文本") { vm.pasteItem(item, asPlainText: true) }
            }
            if item.kind == .files {
                Button("粘贴为路径") { vm.pasteItem(item, asFilePath: true) }
            }
            Button("复制") { vm.copyItem(item) }
            if item.kind == .image {
                Button("另存图片...") { vm.saveImageToDisk(item) }
            }
            Button("预览详情 (Space)") { vm.previewItem = item }
            Divider()
            if item.subKind == .url, let u = URL(string: item.content.trimmingCharacters(in: .whitespacesAndNewlines)) {
                Button("在浏览器中打开") { NSWorkspace.shared.open(u) }
            }
            if item.kind == .files, let first = item.fileEntries.first(where: \.exists) {
                Button("在访达中显示") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: first.path)]) }
            }
            Button(item.isFavorite ? "取消收藏" : "收藏") { vm.toggleFavorite(item) }
            Button(item.isPinned ? "取消置顶" : "置顶") { vm.togglePinned(item) }
            Button("添加备注") { vm.beginEditNote(item) }
            if !vm.groups.isEmpty {
                Menu("移动到画板") {
                    Button("移出画板（仅保留在剪贴板）") { vm.assignItem(item, toGroup: nil) }
                    Divider()
                    ForEach(vm.groups.filter { !$0.isHidden }) { grp in
                        Button(grp.name) { vm.assignItem(item, toGroup: grp.id) }
                    }
                }
            }
            if vm.canDelete(item) {
                Divider()
                Button("删除", role: .destructive) { vm.deleteItemWithGuard(item) }
            }
        }
    }

    @ViewBuilder
    private var cardBody: some View {
        switch item.kind {
        case .text:
            if item.isSensitive && vm.settings.redactSecrets {
                Text("••••••••••••••••（敏感内容已脱敏）")
                    .font(.system(size: 13.5, design: .monospaced))
                    .foregroundStyle(.secondary)
            } else if item.subKind == .color {
                VStack(alignment: .leading, spacing: 10) {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color(hex: item.summary.trimmingCharacters(in: .whitespacesAndNewlines)))
                        .frame(maxWidth: .infinity)
                        .frame(height: 80)
                        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.black.opacity(0.1), lineWidth: 1))
                    Text(item.summary.trimmingCharacters(in: .whitespacesAndNewlines))
                        .font(.system(size: 12, weight: .bold, design: .monospaced))
                        .foregroundStyle(.primary)
                }
            } else {
                Text(item.summary)
                    .font(.system(size: 14))
                    .lineSpacing(3)
                    .foregroundStyle(.primary)
                    .multilineTextAlignment(.leading)
                    .lineLimit(9)
            }
        case .image:
            let path = item.thumbnailFile ?? item.content
            if let img = NSImage(contentsOf: vm.db.dataDir.appendingPathComponent(path)) {
                Image(nsImage: img)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            } else {
                Text("图片文件不可用").font(.caption).foregroundStyle(.secondary)
            }
        case .files:
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(item.fileEntries.prefix(vm.settings.fileMaxCount))) { entry in
                    HStack(spacing: 6) {
                        Image(nsImage: NSWorkspace.shared.icon(forFile: entry.path))
                            .resizable()
                            .frame(width: 20, height: 20)
                        Text(entry.name)
                            .font(.system(size: 13))
                            .strikethrough(!entry.exists)
                            .foregroundStyle(entry.exists ? .primary : .secondary)
                            .lineLimit(1)
                    }
                }
            }
        }
    }

    private var compactMetaText: String? {
        if item.subKind == .color { return nil }
        switch item.kind {
        case .text:
            if item.subKind == .url, let host = URL(string: item.summary.trimmingCharacters(in: .whitespacesAndNewlines))?.host {
                return host
            }
            return "\(item.textCharCount) 字符"
        case .image:
            if let w = item.width, let h = item.height, w > 0, h > 0 { return "\(w) × \(h)" }
            return "图片"
        case .files:
            return "\(item.fileEntries.count) 项"
        }
    }
}

struct CheckerboardBackground: View {
    var body: some View {
        Canvas { ctx, size in
            let cell: CGFloat = 8
            let rows = Int(ceil(size.height / cell))
            let cols = Int(ceil(size.width / cell))
            for r in 0..<rows {
                for c in 0..<cols {
                    let isLight = (r + c) % 2 == 0
                    ctx.fill(
                        Path(CGRect(x: CGFloat(c) * cell, y: CGFloat(r) * cell, width: cell, height: cell)),
                        with: .color(isLight ? Color(hex: "#F4F4F5") : Color.white)
                    )
                }
            }
        }
    }
}

struct PreviewSheet: View {
    let item: ClipboardItem
    let db: Database
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("\(item.displayTypeLabel) 预览").font(.headline)
                Spacer()
                Button("关闭 (Esc)") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Divider()
            ScrollView {
                if item.kind == .image, let img = NSImage(contentsOf: db.dataDir.appendingPathComponent(item.content)) {
                    Image(nsImage: img).resizable().scaledToFit()
                } else {
                    Text(db.fetchFullContent(itemId: item.id) ?? item.content)
                        .font(.system(size: 13.5))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .padding(16)
        .frame(width: 600, height: 420)
    }
}

extension Color {
    init(hex: String) {
        let cleaned = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        var int: UInt64 = 0
        Scanner(string: cleaned).scanHexInt64(&int)
        let r = Double((int >> 16) & 0xFF) / 255.0
        let g = Double((int >> 8) & 0xFF) / 255.0
        let b = Double(int & 0xFF) / 255.0
        self.init(red: r, green: g, blue: b)
    }
}
