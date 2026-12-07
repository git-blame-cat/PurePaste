import AppKit
import SwiftUI

final class DockUIState: ObservableObject {
    @Published var showTransferPopover = false
    @Published var showLanPopover = false
    @Published var showCloudPopover = false
    @Published var showCreateGroupPopover = false
    @Published var showGroupManager = false
    @Published var newGroupName = ""
    @Published var newGroupColor = "#007AFF"
    @Published var cloudTab = 0
    @Published var cloudRefreshing = false
    @Published var cloudErrorMessage: String? = nil
    @Published var hubRecordsTotal: Int64 = 0
    @Published var hubDevices: [HubDeviceSnapshot] = []
    @Published var hubRecords: [DecryptedCloudRecord] = []
    @Published var hubStatus: HubStatusSnapshot?
    @Published var hubRecordsNextBefore: Int64?
    @Published var hubRecordsHasMore = false
    @Published var copiedChipValue: String?
}

/// 原生常驻 NSTextField（面板唤出即持有 firstResponder，零拦截零重放直通 macOS 中文 IME 首键组合输入）。
struct FocusableSearchField: NSViewRepresentable {
    @Binding var text: String
    let isSearchOpen: Bool
    let focusToken: Int
    let onRegister: (NSTextField, @escaping (String, Bool) -> Void) -> Void
    let onInputStarted: () -> Void
    let onTextChange: () -> Void

    func makeNSView(context: Context) -> NSTextField {
        let tf = NSTextField(string: text)
        tf.placeholderString = "搜索剪贴板历史..."
        tf.isBordered = false
        tf.drawsBackground = false
        tf.focusRingType = .none
        tf.font = .systemFont(ofSize: 13)
        tf.delegate = context.coordinator
        let coordinator = context.coordinator
        onRegister(tf) { raw, isComposing in
            coordinator.handleEditorUpdate(raw: raw, isComposing: isComposing)
        }
        return tf
    }

    func updateNSView(_ nsView: NSTextField, context: Context) {
        context.coordinator.parent = self
        let coordinator = context.coordinator
        onRegister(nsView) { raw, isComposing in
            coordinator.handleEditorUpdate(raw: raw, isComposing: isComposing)
        }

        let editor = nsView.currentEditor() as? NSTextView
        let isComposing = editor?.hasMarkedText() ?? false

        // 搜索栏关闭或外部主动清空（如点击清除按钮 ×）时结束残留组合态并清空文本；
        // 普通刷新在拼音组合态期间绝不回写 stringValue，避免打断输入法候选取词。
        let externallyCleared = text.isEmpty && !context.coordinator.lastSyncedText.isEmpty
        if (context.coordinator.wasSearchOpen && !isSearchOpen) || externallyCleared {
            if isComposing {
                editor?.unmarkText()
            }
            if !nsView.stringValue.isEmpty {
                nsView.stringValue = ""
            }
            context.coordinator.lastSyncedText = ""
        } else if !isComposing && nsView.stringValue != text {
            nsView.stringValue = text
            context.coordinator.lastSyncedText = text
        }
        context.coordinator.wasSearchOpen = isSearchOpen

        if context.coordinator.lastFocusToken != focusToken {
            context.coordinator.lastFocusToken = focusToken
            DispatchQueue.main.async {
                guard let win = nsView.window, win.isVisible else { return }
                if win.firstResponder !== nsView.currentEditor() {
                    win.makeFirstResponder(nsView)
                }
                if let ed = nsView.currentEditor(),
                   !((ed as? NSTextView)?.hasMarkedText() ?? false) {
                    ed.selectedRange = NSRange(location: nsView.stringValue.utf16.count, length: 0)
                }
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: FocusableSearchField
        var lastFocusToken: Int = -1
        var wasSearchOpen: Bool = false
        var lastSyncedText: String = ""
        init(parent: FocusableSearchField) { self.parent = parent }

        func handleEditorUpdate(raw: String, isComposing: Bool) {
            // 中文输入法组合态会在拼音音节间插入单引号或分词空格（如 "do'c'ker"），检索时剔除单引号以便直接命中英文词。
            let query = isComposing ? raw.replacingOccurrences(of: "'", with: "") : raw
            if isComposing || !query.isEmpty {
                parent.onInputStarted()
            }
            guard query != lastSyncedText else { return }
            lastSyncedText = query
            if parent.text != query {
                parent.text = query
            }
            parent.onTextChange()
        }

        func controlTextDidChange(_ obj: Notification) {
            guard let tf = obj.object as? NSTextField else { return }
            let isComposing = (tf.currentEditor() as? NSTextView)?.hasMarkedText() ?? false
            handleEditorUpdate(raw: tf.stringValue, isComposing: isComposing)
        }
    }
}

/// 1:1 复刻原 EcoPaste 桌面端 Paste 风格横向毛玻璃底栏。
public struct DockView: View {
    @ObservedObject var vm: AppViewModel
    @ObservedObject private var updater: UpdateClient
    @StateObject private var ui = DockUIState()
    @Environment(\.colorScheme) private var colorScheme

    public init(vm: AppViewModel) {
        self.vm = vm
        self.updater = vm.updater
    }

    public var body: some View {
        ZStack(alignment: .top) {
            VStack(spacing: 0) {
                headerDesktopBar
                cardListStrip
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            // 桌面端顶部 10px 隐形上下拉伸调节热区（1:1 对齐 EcoPaste，全局鼠标纵坐标零抖动）。
            Color.clear
                .frame(height: 10)
                .frame(maxWidth: .infinity)
                .contentShape(Rectangle())
                .onHover { hovering in
                    if hovering { NSCursor.resizeUpDown.push() }
                    else { NSCursor.pop() }
                }
                .gesture(DragGesture(minimumDistance: 1)
                    .onChanged { _ in
                        vm.panelController.updateTopEdgeResize()
                    }
                    .onEnded { _ in
                        vm.panelController.finishPanelResize()
                    })
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .coordinateSpace(name: "dockPanel")
        .background(Color.clear)
        .overlay(
            RoundedRectangle(cornerRadius: 26, style: .continuous)
                .strokeBorder(Color.white.opacity(colorScheme == .dark ? 0.14 : 0.42), lineWidth: 0.75)
                .allowsHitTesting(false)
        )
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
        .sheet(isPresented: $ui.showGroupManager) {
            GroupManagerView(vm: vm)
        }
        .alert("确认删除分组？", isPresented: Binding(
            get: { vm.deleteGroupCandidate != nil },
            set: { if !$0 { vm.deleteGroupCandidate = nil } }
        )) {
            Button("取消", role: .cancel) { vm.deleteGroupCandidate = nil }
            Button("删除", role: .destructive) {
                if let target = vm.deleteGroupCandidate {
                    vm.deleteGroup(target)
                }
                vm.deleteGroupCandidate = nil
            }
        } message: {
            Text("删除分组「\(vm.deleteGroupCandidate?.name ?? "")」后，分组内记录会保留在剪贴板历史中。")
        }
        .onChange(of: vm.groupCreationRequested) { _, _ in
            ui.showCreateGroupPopover = true
        }
        .onChange(of: anyModalOpen) { _, open in
            vm.panelController.hasActiveModal = open
        }
        .onAppear {
            vm.panelController.hasActiveModal = anyModalOpen
            let uiRef = ui
            let vmRef = vm
            vm.panelController.onDismissPopovers = { [weak uiRef, weak vmRef] in
                uiRef?.showLanPopover = false
                uiRef?.showCloudPopover = false
                uiRef?.showTransferPopover = false
                uiRef?.showCreateGroupPopover = false
                vmRef?.shortcutGuidePresented = false
            }
        }
    }

    /// 仅真正的模态弹窗（分组管理、备注编辑、删除确认）阻止外部点击自动收起主面板；
    /// 轻悬浮框（局域网/云端/传输/新建分组/快捷键）在点击主面板与悬浮框外部时随主面板一并收起。
    private var anyModalOpen: Bool {
        ui.showGroupManager || vm.editingNoteItem != nil || vm.deleteGroupCandidate != nil
    }

    private var activeFilterBadge: String? {
        var parts: [String] = []
        if vm.selectedGroupId == nil, vm.selectedTab == .text || vm.selectedTab == .image || vm.selectedTab == .files {
            parts.append(vm.selectedTab.title)
        }
        if let appId = vm.selectedSourceAppId, let app = vm.sourceApps.first(where: { $0.id == appId }) {
            parts.append(app.name)
        }
        if vm.sort != vm.settings.defaultSort {
            parts.append(vm.sort.title)
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private var headerDesktopBar: some View {
        ZStack {
            // 左侧：仅在启用附加筛选/非默认排序时克制展示清除胶囊，默认完全空白。
            HStack(spacing: 6) {
                if let badge = activeFilterBadge {
                    Button {
                        if vm.selectedTab != .favorite { vm.selectedTab = .all }
                        vm.selectedSourceAppId = nil
                        vm.sort = vm.settings.defaultSort
                        vm.reloadItems(refreshFilters: false)
                    } label: {
                        HStack(spacing: 4) {
                            Text(badge).font(.system(size: 11.5, weight: .medium))
                            Image(systemName: "xmark").font(.system(size: 9, weight: .semibold))
                        }
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(Color.primary.opacity(0.08), in: Capsule())
                        .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("清除当前筛选")
                }
                Spacer()
            }

            if !vm.searchOpen {
                // 居中极简分组胶囊栏（1:1 复刻 EcoPaste HeaderDesktopBar 图标/字号/字重与间距）
                HStack(spacing: 8) {
                    Button { vm.openSearch(initialText: nil) } label: {
                        LucideIcon(.search, size: 16, strokeWidth: 1.75)
                            .foregroundStyle(colorScheme == .dark ? Color.white.opacity(0.80) : Color(hex: "#262626"))
                            .frame(width: 24, height: 24)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .padding(.trailing, 4)
                    .hoverTooltip("搜索 (⌘F 或直接输入文字)", alignment: .bottom)

                    let isAllActive = vm.selectedTab != .favorite && vm.selectedGroupId == nil
                    Button {
                        vm.selectedTab = .all
                        vm.selectedGroupId = nil
                        vm.reloadItems(refreshFilters: false)
                    } label: {
                        HStack(spacing: 6) {
                            LucideIcon(.history, size: 14, strokeWidth: 1.75)
                                .foregroundStyle(
                                    isAllActive
                                        ? (colorScheme == .dark ? Color.white.opacity(0.80) : Color(hex: "#4B5563"))
                                        : (colorScheme == .dark ? Color.white.opacity(0.60) : Color(hex: "#A3A3A3"))
                                )
                            Text("剪贴板").font(.system(size: 13, weight: .medium))
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 4)
                        .background(
                            isAllActive
                                ? (colorScheme == .dark ? Color.white.opacity(0.20) : Color(hex: "#E5E7EB"))
                                : Color.clear,
                            in: Capsule()
                        )
                        .hoverHighlight(enabled: !isAllActive, shape: Capsule(), opacity: 0.04)
                        .foregroundStyle(
                            isAllActive
                                ? (colorScheme == .dark ? Color.white : Color(hex: "#111827"))
                                : (colorScheme == .dark ? Color.white.opacity(0.82) : Color(hex: "#404040"))
                        )
                    }
                    .buttonStyle(.plain)
                    .contextMenu {
                        Button("清空历史记录...", role: .destructive) { vm.clearCurrentHistory() }
                    }

                    let isFavActive = vm.selectedTab == .favorite && vm.selectedGroupId == nil
                    Button {
                        vm.selectedTab = .favorite
                        vm.selectedGroupId = nil
                        vm.reloadItems(refreshFilters: false)
                    } label: {
                        HStack(spacing: 6) {
                            LucideIcon(.star, size: 14, strokeWidth: 1.75, filled: isFavActive)
                                .foregroundStyle(
                                    isFavActive
                                        ? Color(hex: "#F59E0B")
                                        : (colorScheme == .dark ? Color.white.opacity(0.60) : Color(hex: "#A3A3A3"))
                                )
                            Text("收藏").font(.system(size: 13, weight: .medium))
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 4)
                        .background(
                            isFavActive
                                ? (colorScheme == .dark ? Color.white.opacity(0.20) : Color(hex: "#E5E7EB"))
                                : Color.clear,
                            in: Capsule()
                        )
                        .hoverHighlight(enabled: !isFavActive, shape: Capsule(), opacity: 0.04)
                        .foregroundStyle(
                            isFavActive
                                ? (colorScheme == .dark ? Color.white : Color(hex: "#111827"))
                                : (colorScheme == .dark ? Color.white.opacity(0.82) : Color(hex: "#404040"))
                        )
                    }
                    .buttonStyle(.plain)
                    .contextMenu {
                        Button("清空历史记录...", role: .destructive) { vm.clearCurrentHistory() }
                    }

                    ForEach(vm.groups.filter { !$0.isHidden }) { grp in
                        let isCur = vm.selectedGroupId == grp.id
                        Button {
                            vm.selectedTab = .all
                            vm.selectedGroupId = grp.id
                            vm.reloadItems(refreshFilters: false)
                        } label: {
                            HStack(spacing: 6) {
                                Circle()
                                    .fill(Color(hex: grp.icon.hasPrefix("#") ? grp.icon : "#007AFF"))
                                    .frame(width: 10, height: 10)
                                Text(grp.name).font(.system(size: 13, weight: .medium))
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 4)
                            .background(
                                isCur
                                    ? (colorScheme == .dark ? Color.white.opacity(0.20) : Color(hex: "#E5E7EB"))
                                    : Color.clear,
                                in: Capsule()
                            )
                            .hoverHighlight(enabled: !isCur, shape: Capsule(), opacity: 0.04)
                            .foregroundStyle(
                                isCur
                                    ? (colorScheme == .dark ? Color.white : Color(hex: "#111827"))
                                    : (colorScheme == .dark ? Color.white.opacity(0.82) : Color(hex: "#404040"))
                            )
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            Button("管理分组...") { ui.showGroupManager = true }
                            Button("删除分组「\(grp.name)」", role: .destructive) { vm.deleteGroupCandidate = grp }
                        }
                    }

                    Button { ui.showCreateGroupPopover.toggle() } label: {
                        LucideIcon(.plus, size: 16, strokeWidth: 1.75)
                            .foregroundStyle(colorScheme == .dark ? Color.white.opacity(0.80) : Color(hex: "#262626"))
                            .frame(width: 24, height: 24)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .padding(.leading, 4)
                    .hoverTooltip("新建分组 (⌘N)", alignment: .bottom)
                    .nativePopover(isPresented: $ui.showCreateGroupPopover, id: "createGroup", panelController: vm.panelController) {
                        DockCreateGroupPopoverView(vm: vm, ui: ui)
                    }
                }
                .offset(y: 1)
            }

            // 常驻原位搜索栏：未展开时透明且穿透点击，面板唤出即持有 firstResponder，确保首键原生直通中文 IME。
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    LucideIcon(.search, size: 13.5, strokeWidth: 1.85)
                        .foregroundStyle(.secondary)
                    FocusableSearchField(
                        text: $vm.keyword,
                        isSearchOpen: vm.searchOpen,
                        focusToken: vm.searchFocusToken,
                        onRegister: { field, handler in
                            vm.panelController.registerSearchField(field, onTextOrMarkedChange: handler)
                        },
                        onInputStarted: {
                            if !vm.searchOpen { vm.searchOpen = true }
                        },
                        onTextChange: {
                            vm.scheduleDebouncedSearch()
                        }
                    )
                    if !vm.keyword.isEmpty {
                        Button {
                            vm.keyword = ""
                            vm.displayLimit = 100
                            vm.reloadItems(refreshFilters: false)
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
                .background(Color(nsColor: .controlBackgroundColor).opacity(0.78), in: Capsule())
                .overlay(Capsule().stroke(Color.primary.opacity(0.12), lineWidth: 1))

                Button("取消") { vm.closeSearch() }
                    .buttonStyle(.plain)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            .offset(y: 1)
            .opacity(vm.searchOpen ? 1 : 0)
            .allowsHitTesting(vm.searchOpen)

            HStack(spacing: 4) {
                Spacer()

                DesktopSyncToolbarCluster(vm: vm, sync: vm.sync, ui: ui)

                Button { vm.toggleWindowPin() } label: {
                    LucideIcon(vm.isPinned ? .pinOff : .pin, size: 15, strokeWidth: 2.0)
                        .rotationEffect(vm.isPinned ? .zero : .degrees(45))
                        .offset(y: vm.isPinned ? 0 : 0.5)
                        .foregroundStyle(vm.isPinned ? Color(hex: "#1677FF") : Color.primary.opacity(0.45))
                        .frame(width: 28, height: 28)
                        .background(vm.isPinned ? Color(hex: "#1677FF").opacity(0.15) : Color.clear, in: Circle())
                        .hoverHighlight(enabled: !vm.isPinned, shape: Circle(), opacity: 0.06)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .hoverTooltip(vm.isPinned ? "取消固定窗口 (⌘P)" : "固定窗口 (⌘P)", alignment: .bottomTrailing)

                Menu {
                    if let release = updater.available {
                        Button(updater.isReadyToInstall ? "重启更新到 v\(release.version)" : "发现新版本 v\(release.version)…") {
                            if updater.isReadyToInstall {
                                Task { await updater.installAndRelaunch() }
                            } else {
                                vm.panelController.openSettingsWindow(vm: vm, initialSection: .update)
                            }
                        }
                        Divider()
                    }
                    Menu("按类型筛选") {
                        ForEach(ClipboardFilterTab.allCases, id: \.self) { tab in
                            Button {
                                vm.selectedTab = tab
                                vm.selectedGroupId = nil
                                vm.reloadItems(refreshFilters: false)
                            } label: {
                                if vm.selectedTab == tab && vm.selectedGroupId == nil {
                                    Label(tab.title, systemImage: "checkmark")
                                } else {
                                    Text(tab.title)
                                }
                            }
                        }
                    }
                    Menu("按来源应用筛选") {
                        Button("所有来源") { vm.selectedSourceAppId = nil; vm.reloadItems(refreshFilters: false) }
                        if !vm.sourceApps.isEmpty { Divider() }
                        ForEach(vm.sourceApps) { app in
                            Button {
                                vm.selectedSourceAppId = app.id
                                vm.reloadItems(refreshFilters: false)
                            } label: {
                                if vm.selectedSourceAppId == app.id {
                                    Label(app.name, systemImage: "checkmark")
                                } else {
                                    Text(app.name)
                                }
                            }
                        }
                    }
                    Menu("排序方式") {
                        ForEach(ClipboardSort.allCases, id: \.self) { s in
                            Button {
                                vm.sort = s
                                vm.reloadItems(refreshFilters: false)
                            } label: {
                                if vm.sort == s {
                                    Label(s.title, systemImage: "checkmark")
                                } else {
                                    Text(s.title)
                                }
                            }
                        }
                    }
                    Button("管理分组...") { ui.showGroupManager = true }
                    Button("快捷键速查 (⌘K)") { vm.shortcutGuidePresented = true }
                    Divider()
                    Button("当前共 \(vm.totalCount) 条记录") {}.disabled(true)
                    Button("清空历史记录...", role: .destructive) { vm.clearCurrentHistory() }
                    Button("设置... (⌘,)") { vm.panelController.openSettingsWindow(vm: vm) }
                    Button("退出 PurePaste") { NSApp.terminate(nil) }
                } label: {
                    ZStack(alignment: .topTrailing) {
                        Image(nsImage: LucideIcon.templateNSImage(.moreHorizontal, size: 16, strokeWidth: 2.0))
                            .renderingMode(.template)
                            .foregroundStyle(Color.primary.opacity(0.45))
                            .frame(width: 28, height: 28)
                            .hoverHighlight(shape: Circle(), opacity: 0.06)
                            .contentShape(Circle())
                        if updater.available != nil {
                            Circle()
                                .fill(Color(hex: "#1677FF"))
                                .frame(width: 6, height: 6)
                                .offset(x: -4, y: 5)
                        }
                    }
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .frame(width: 28, height: 28)
                .nativePopover(isPresented: $vm.shortcutGuidePresented, id: "shortcutGuide", panelController: vm.panelController) {
                    ShortcutGuideView()
                }
            }
            .offset(y: 1)
        }
        .frame(height: 52)
        .padding(.horizontal, 20)
        .background(Color.clear)
    }

    private var cardListStrip: some View {
        GeometryReader { geo in
            // 对齐 EcoPaste ListItemRow（aspect-square h-full px-[6px] pt-0 pb-2.5 + 外层 16px 边距）：
            // 左右外距 22pt（contentMargins 不被 scrollTo 吃掉）、底部留 10pt、选中框壳间距 12pt（白卡间距 16pt）。
            let shellWidth = max(184, geo.size.height - 12)
            let shellHeight = max(186, geo.size.height - 10)
            let cardWidth = shellWidth - 4
            let cardHeight = shellHeight - 4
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
                        .frame(width: max(geo.size.width - 44, 400), height: shellHeight)
                    } else {
                        let cardEnv = CardRenderEnv(
                            deviceId: vm.deviceId,
                            onlinePeerCount: vm.sync.onlinePeerIds.count,
                            lanEnabled: vm.settings.syncEnabled && vm.settings.lanEnabled,
                            hubConfigured: vm.settings.syncEnabled && vm.settings.cloudEnabled && !vm.settings.hubUrl.isEmpty,
                            hubConnected: vm.sync.hubConnected,
                            autoUploadMaxMB: vm.settings.autoUploadMaxMB,
                            syncSensitive: vm.settings.syncSensitive,
                            keyword: vm.keyword,
                            showOriginalPreview: vm.settings.showOriginalPreview,
                            alwaysShowItemActions: vm.settings.alwaysShowItemActions,
                            redactSecrets: vm.settings.redactSecrets,
                            fileMaxCount: vm.settings.fileMaxCount,
                            groups: vm.groups
                        )
                        LazyHStack(spacing: 12) {
                            ForEach(Array(vm.items.enumerated()), id: \.element.id) { index, item in
                                ClipboardCardView(
                                    item: item,
                                    index: index,
                                    isSelected: vm.selectedItemId == item.id,
                                    isCopiedFeedback: vm.copiedFeedbackItemId == item.id,
                                    isCommandLinkActive: vm.commandPressed && (item.subKind == .url || item.subKind == .email),
                                    cardWidth: cardWidth,
                                    cardHeight: cardHeight,
                                    env: cardEnv,
                                    vm: vm
                                )
                                .equatable()
                                .id(item.id)
                                .onAppear {
                                    vm.loadMoreIfNeeded(currentIndex: index)
                                }
                            }
                        }
                        .padding(.top, 0)
                        .padding(.bottom, 10)
                    }
                }
                .contentMargins(.horizontal, 22, for: .scrollContent)
                .onChange(of: vm.scrollResetToken) { _, _ in
                    if let firstId = vm.items.first?.id {
                        withAnimation(.easeOut(duration: 0.15)) {
                            proxy.scrollTo(firstId, anchor: .leading)
                        }
                    }
                }
                .onChange(of: vm.selectedItemId) { oldId, newId in
                    guard let newId else { return }
                    let viewportW = geo.size.width
                    let margin: CGFloat = 22
                    if let rect = vm.cardFramesInPanel[newId] {
                        // 已完整处于可视区域内时不滚动，让预览窗顺着卡片当前位置左右跟随
                        if rect.minX >= margin - 1 && rect.maxX <= viewportW - margin + 1 {
                            return
                        }
                        let anchor: UnitPoint = rect.minX < margin ? .leading : .trailing
                        withAnimation(.easeOut(duration: 0.15)) {
                            proxy.scrollTo(newId, anchor: anchor)
                        }
                    } else {
                        let oldIdx = oldId.flatMap { id in vm.items.firstIndex(where: { $0.id == id }) } ?? 0
                        let newIdx = vm.items.firstIndex(where: { $0.id == newId }) ?? 0
                        let anchor: UnitPoint = newIdx < oldIdx ? .leading : .trailing
                        withAnimation(.easeOut(duration: 0.15)) {
                            proxy.scrollTo(newId, anchor: anchor)
                        }
                    }
                }
            }
        }
    }
}
