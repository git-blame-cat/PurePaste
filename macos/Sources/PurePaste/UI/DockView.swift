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
    @StateObject private var ui = DockUIState()
    @Environment(\.colorScheme) private var colorScheme

    public init(vm: AppViewModel) {
        self.vm = vm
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
        .alert("确认删除画板？", isPresented: Binding(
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
            Text("删除画板「\(vm.deleteGroupCandidate?.name ?? "")」后，画板内记录会保留在剪贴板历史中。")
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

    /// 仅真正的模态弹窗（画板管理、备注编辑、删除确认）阻止外部点击自动收起主面板；
    /// 轻悬浮框（局域网/云端/传输/新建画板/快捷键）在点击主面板与悬浮框外部时随主面板一并收起。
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
                        vm.reloadItems()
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
                // 居中极简画板胶囊栏（1:1 复刻 EcoPaste HeaderDesktopBar 图标/字号/字重与间距）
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
                        vm.reloadItems()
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
                        vm.reloadItems()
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
                            vm.reloadItems()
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
                            Button("管理画板...") { ui.showGroupManager = true }
                            Button("删除画板「\(grp.name)」", role: .destructive) { vm.deleteGroupCandidate = grp }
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
                    .hoverTooltip("新建画板 (⌘N)", alignment: .bottom)
                    .popover(isPresented: $ui.showCreateGroupPopover) {
                        let palette = ["#007AFF", "#34C759", "#FF9500", "#AF52DE", "#FF2D55", "#0D9488"]
                        VStack(alignment: .leading, spacing: 10) {
                            Text("新建画板").font(.headline)
                            TextField("输入画板名称", text: $ui.newGroupName)
                                .textFieldStyle(.roundedBorder)
                                .onSubmit {
                                    vm.createGroup(name: ui.newGroupName, icon: ui.newGroupColor)
                                    ui.newGroupName = ""
                                    ui.showCreateGroupPopover = false
                                }
                            HStack(spacing: 8) {
                                ForEach(palette, id: \.self) { color in
                                    Button {
                                        ui.newGroupColor = color
                                    } label: {
                                        Circle()
                                            .fill(Color(hex: color))
                                            .frame(width: 18, height: 18)
                                            .overlay(
                                                Circle().stroke(Color.primary.opacity(ui.newGroupColor == color ? 0.85 : 0), lineWidth: 2)
                                            )
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            HStack {
                                Spacer()
                                Button("取消") { ui.showCreateGroupPopover = false }
                                Button("创建") {
                                    vm.createGroup(name: ui.newGroupName, icon: ui.newGroupColor)
                                    ui.newGroupName = ""
                                    ui.showCreateGroupPopover = false
                                }
                                .keyboardShortcut(.defaultAction)
                            }
                        }
                        .padding(12)
                        .frame(width: 240)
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

                DesktopSyncToolbarCluster(
                    vm: vm,
                    sync: vm.sync,
                    ui: ui,
                    lanPopover: { lanPopoverContent },
                    cloudPopover: { cloudPopoverContent },
                    transferPopover: { transferPopoverContent }
                )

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
                    Menu("按类型筛选") {
                        ForEach(ClipboardFilterTab.allCases, id: \.self) { tab in
                            Button {
                                vm.selectedTab = tab
                                vm.selectedGroupId = nil
                                vm.reloadItems()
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
                        Button("所有来源") { vm.selectedSourceAppId = nil; vm.reloadItems() }
                        if !vm.sourceApps.isEmpty { Divider() }
                        ForEach(vm.sourceApps) { app in
                            Button {
                                vm.selectedSourceAppId = app.id
                                vm.reloadItems()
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
                                vm.reloadItems()
                            } label: {
                                if vm.sort == s {
                                    Label(s.title, systemImage: "checkmark")
                                } else {
                                    Text(s.title)
                                }
                            }
                        }
                    }
                    Button("管理画板...") { ui.showGroupManager = true }
                    Button("快捷键速查 (⌘K)") { vm.shortcutGuidePresented = true }
                    Divider()
                    Button("当前共 \(vm.totalCount) 条记录") {}.disabled(true)
                    Button("清空历史记录...", role: .destructive) { vm.clearCurrentHistory() }
                    Button("设置... (⌘,)") { vm.panelController.openSettingsWindow(vm: vm) }
                    Button("退出 PurePaste") { NSApp.terminate(nil) }
                } label: {
                    Image(nsImage: LucideIcon.templateNSImage(.moreHorizontal, size: 16, strokeWidth: 2.0))
                        .renderingMode(.template)
                        .foregroundStyle(Color.primary.opacity(0.45))
                        .frame(width: 28, height: 28)
                        .hoverHighlight(shape: Circle(), opacity: 0.06)
                        .contentShape(Circle())
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .frame(width: 28, height: 28)
                .popover(isPresented: $vm.shortcutGuidePresented) {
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
                        LazyHStack(spacing: 12) {
                            ForEach(Array(vm.items.enumerated()), id: \.element.id) { index, item in
                                ClipboardCardView(
                                    item: item,
                                    index: index,
                                    isSelected: vm.selectedItemId == item.id,
                                    cardWidth: cardWidth,
                                    cardHeight: cardHeight,
                                    vm: vm
                                )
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

    private func refreshHubSnapshot(resetRecords: Bool) async {
        guard vm.settings.syncEnabled, vm.settings.cloudEnabled, !vm.settings.hubUrl.isEmpty else {
            ui.cloudErrorMessage = nil
            return
        }
        guard !ui.cloudRefreshing else { return }
        ui.cloudRefreshing = true
        ui.cloudErrorMessage = nil
        defer { ui.cloudRefreshing = false }
        do {
            let before = resetRecords ? nil : ui.hubRecordsNextBefore
            async let devices = vm.sync.hubDeviceSnapshot()
            async let records = vm.sync.fetchDecryptedCloudRecords(before: before, limit: 30)
            let (deviceValue, recordValue) = try await (devices, records)
            ui.hubDevices = deviceValue.devices
            ui.hubStatus = deviceValue.hubStatus
            ui.hubRecordsTotal = recordValue.total
            ui.hubRecords = resetRecords ? recordValue.records : ui.hubRecords + recordValue.records
            ui.hubRecordsNextBefore = recordValue.nextBeforeSequence
            ui.hubRecordsHasMore = recordValue.hasMore
        } catch {
            ui.cloudErrorMessage = "刷新云端状态失败：\(error.localizedDescription)"
        }
    }

    private func copyChip(_ value: String) {
        vm.clipboard.copyIgnoringCapture(value)
        ui.copiedChipValue = value
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            if ui.copiedChipValue == value { ui.copiedChipValue = nil }
        }
    }

    private func platformSymbol(_ platform: String) -> String {
        let lower = platform.lowercased()
        if lower.contains("mac") { return "laptopcomputer" }
        if lower.contains("win") { return "desktopcomputer" }
        if lower.contains("android") { return "smartphone" }
        return "display"
    }

    private func platformTitle(_ platform: String) -> String {
        let lower = platform.lowercased()
        if lower.contains("mac") { return "macOS" }
        if lower.contains("win") { return "Windows" }
        if lower.contains("android") { return "Android" }
        return platform.isEmpty ? "未知系统" : platform
    }

    private func compactTime(_ date: Date?) -> String? {
        guard let date else { return nil }
        let sec = Int(Date().timeIntervalSince(date))
        if sec < 60 { return "刚刚" }
        if sec < 3600 { return "\(sec / 60)分钟前" }
        if sec < 86400 { return "\(sec / 3600)小时前" }
        let fmt = DateFormatter()
        fmt.dateFormat = "MM-dd HH:mm"
        return fmt.string(from: date)
    }

    @ViewBuilder
    private var lanPopoverContent: some View {
        let pairedRaw = vm.db.listSyncPeers(includeRevoked: false)
        let onlineMap = Dictionary(uniqueKeysWithValues: vm.sync.lanPeers.map { ($0.deviceId, $0) })
        let mergedPeers: [SyncPeer] = pairedRaw.map { base in
            if let live = onlineMap[base.deviceId] { return live }
            return SyncPeer(
                deviceId: base.deviceId,
                deviceName: base.deviceName,
                platform: base.platform,
                lanHost: base.lanHost,
                lanPort: base.lanPort,
                isOnline: false,
                lastSeenAt: base.lastSeenAt
            )
        } + vm.sync.lanPeers.filter { live in !pairedRaw.contains(where: { $0.deviceId == live.deviceId }) }
        let sortedPeers = mergedPeers.sorted { lhs, rhs in
            if lhs.isOnline != rhs.isOnline { return lhs.isOnline && !rhs.isOnline }
            return lhs.deviceName.localizedStandardCompare(rhs.deviceName) == .orderedAscending
        }
        let onlineCount = sortedPeers.filter(\.isOnline).count
        let lanEnabled = vm.settings.syncEnabled && vm.settings.lanEnabled
        let unpairedNearbyCount = vm.sync.nearbyDevices.filter { !$0.isSameSpace }.count
        let spaceTitle = vm.sync.activeSpaceName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "我的同步空间" : vm.sync.activeSpaceName

        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Text("局域网同步").font(.system(size: 13.5, weight: .semibold))
                if lanEnabled && !sortedPeers.isEmpty {
                    Text("\(onlineCount)/\(sortedPeers.count)")
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background((onlineCount > 0 ? Color(hex: "#22C55E") : Color.secondary).opacity(0.14), in: Capsule())
                        .foregroundStyle(onlineCount > 0 ? Color(hex: "#16A34A") : .secondary)
                }
                Spacer()
                Button { vm.sync.reconnectAllLANPeers() } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 12))
                        .frame(width: 24, height: 24)
                        .hoverHighlight(enabled: lanEnabled && !sortedPeers.isEmpty, shape: Circle(), opacity: 0.08)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .disabled(!lanEnabled || sortedPeers.isEmpty)
                .hoverTooltip("重连全部局域网设备", alignment: .bottomTrailing)

                Button { vm.sync.refreshNearbyDevices() } label: {
                    Image(systemName: "dot.radiowaves.left.and.right")
                        .font(.system(size: 12))
                        .frame(width: 24, height: 24)
                        .hoverHighlight(enabled: lanEnabled, shape: Circle(), opacity: 0.08)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .disabled(!lanEnabled)
                .hoverTooltip("重新扫描附近设备", alignment: .bottomTrailing)

                Button {
                    ui.showLanPopover = false
                    vm.panelController.openSettingsWindow(vm: vm, initialSection: .sync)
                } label: {
                    Image(systemName: "gearshape")
                        .font(.system(size: 12))
                        .frame(width: 24, height: 24)
                        .hoverHighlight(shape: Circle(), opacity: 0.08)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .hoverTooltip("打开同步设置", alignment: .bottomTrailing)
            }

            // 通道概览卡片
            HStack(alignment: .top, spacing: 10) {
                let hasLanError = lanEnabled && onlineCount == 0 && (vm.sync.lanStatusText.contains("失败") || vm.sync.lanStatusText.contains("异常"))
                let stateColor: Color = !lanEnabled ? .secondary : (onlineCount > 0 ? Color(hex: "#22C55E") : (hasLanError ? Color(hex: "#FF4D4F") : .secondary))
                let lanHeadline: String = {
                    if !lanEnabled { return "局域网同步已关闭" }
                    if vm.sync.lanStatusText.contains("失败") || vm.sync.lanStatusText.contains("异常") {
                        return vm.sync.lanStatusText
                    }
                    return onlineCount > 0 ? "局域网就绪 · 已连接 \(onlineCount) 台设备" : "局域网就绪 · 等待发现同空间设备"
                }()
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(stateColor.opacity(0.14))
                    LucideIcon(lanEnabled ? .wifi : .wifiOff, size: 15, strokeWidth: 2.0)
                        .foregroundStyle(stateColor)
                }
                .frame(width: 30, height: 30)

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(lanHeadline)
                            .font(.system(size: 12.5, weight: .medium))
                        if lanEnabled {
                            Spacer(minLength: 4)
                            Text(spaceTitle)
                                .font(.system(size: 10.5, weight: .medium))
                                .lineLimit(1)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.primary.opacity(0.06), in: Capsule())
                                .foregroundStyle(.secondary)
                        }
                    }
                    if lanEnabled {
                        Text("本机：\(vm.clipboard.deviceName) · 端口 \(String(vm.sync.localLanPort))")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                        if !vm.sync.lanNetworkDetails.isEmpty {
                            Text(vm.sync.lanNetworkDetails)
                                .font(.system(size: 10.5))
                                .foregroundStyle(.tertiary)
                                .lineLimit(2)
                        }
                    } else {
                        Text("开启后可在同一局域网内直连同步剪贴板与大文件。")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                        Button("前往同步设置") {
                            ui.showLanPopover = false
                            vm.panelController.openSettingsWindow(vm: vm, initialSection: .sync)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .padding(.top, 2)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(10)
            .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 10, style: .continuous))

            if !sortedPeers.isEmpty {
                ScrollView {
                    LazyVStack(spacing: 6) {
                        ForEach(sortedPeers, id: \.deviceId) { peer in
                            VStack(alignment: .leading, spacing: 5) {
                                HStack(spacing: 8) {
                                    ZStack {
                                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                                            .fill((peer.isOnline ? Color(hex: "#22C55E") : Color.secondary).opacity(0.14))
                                        Image(systemName: platformSymbol(peer.platform))
                                            .font(.system(size: 12.5))
                                            .foregroundStyle(peer.isOnline ? Color(hex: "#16A34A") : .secondary)
                                    }
                                    .frame(width: 26, height: 26)

                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(peer.deviceName)
                                            .font(.system(size: 12.5, weight: .medium))
                                            .lineLimit(1)
                                        HStack(spacing: 4) {
                                            Text(platformTitle(peer.platform))
                                            if let seen = compactTime(peer.lastSeenAt) {
                                                Text("· \(seen)")
                                            }
                                        }
                                        .font(.system(size: 10.5))
                                        .foregroundStyle(.secondary)
                                    }

                                    Spacer(minLength: 4)

                                    Text(peer.isOnline ? "在线" : "离线")
                                        .font(.system(size: 10.5, weight: .medium))
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background((peer.isOnline ? Color(hex: "#22C55E") : Color.secondary).opacity(0.12), in: Capsule())
                                        .foregroundStyle(peer.isOnline ? Color(hex: "#16A34A") : .secondary)

                                    Button {
                                        vm.sync.reconnectPeer(peer.deviceId)
                                    } label: {
                                        Image(systemName: "arrow.clockwise")
                                            .font(.system(size: 11))
                                            .frame(width: 22, height: 22)
                                            .hoverHighlight(enabled: lanEnabled, shape: Circle(), opacity: 0.08)
                                            .contentShape(Circle())
                                    }
                                    .buttonStyle(.plain)
                                    .disabled(!lanEnabled)
                                    .hoverTooltip("重连 \(peer.deviceName)", alignment: .bottomTrailing)
                                }

                                if peer.isOnline, let host = peer.lanHost, !host.isEmpty {
                                    let addr = "\(host):\(peer.lanPort ?? 0)"
                                    Button { copyChip(addr) } label: {
                                        HStack(spacing: 4) {
                                            Image(systemName: ui.copiedChipValue == addr ? "checkmark" : "doc.on.doc")
                                                .font(.system(size: 9.5))
                                            Text(ui.copiedChipValue == addr ? "已复制地址" : addr)
                                                .font(.system(size: 10.5, design: .monospaced))
                                        }
                                        .padding(.horizontal, 7)
                                        .padding(.vertical, 2.5)
                                        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                                        .foregroundStyle(.secondary)
                                    }
                                    .buttonStyle(.plain)
                                    .hoverTooltip("点击复制设备地址", alignment: .bottomLeading)
                                }
                            }
                            .padding(8)
                            .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                        }
                    }
                }
                .frame(maxHeight: 220)
            } else if lanEnabled {
                VStack(spacing: 4) {
                    Text("暂未配对同空间设备")
                        .font(.system(size: 12, weight: .medium))
                    Text(unpairedNearbyCount > 0
                        ? "确保设备在同一局域网，并在同步设置中完成配对（附近发现 \(unpairedNearbyCount) 台未配对设备）"
                        : "确保设备在同一局域网，并在同步设置中完成配对")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
                .padding(.horizontal, 8)
                .background(Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            }

            if unpairedNearbyCount > 0 {
                Button {
                    ui.showLanPopover = false
                    vm.panelController.openSettingsWindow(vm: vm, initialSection: .sync)
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "radar").font(.system(size: 11))
                        Text("附近发现 \(unpairedNearbyCount) 台未配对设备，点击前往配对")
                            .font(.system(size: 11))
                        Spacer()
                        Image(systemName: "chevron.right").font(.system(size: 10))
                    }
                    .foregroundStyle(Color(hex: "#007AFF"))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(12)
        .frame(width: 356)
    }

    @ViewBuilder
    private var cloudPopoverContent: some View {
        let cloudConfigured = vm.settings.syncEnabled && vm.settings.cloudEnabled && !vm.settings.hubUrl.isEmpty
        let cursor = vm.db.hubCursor()
        let isCatchingUp = cloudConfigured && vm.sync.hubConnected && vm.sync.hubLatestSeq > cursor.applied
        let spaceTitle = vm.sync.activeSpaceName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "我的同步空间" : vm.sync.activeSpaceName
        let serverVersionLabel: String = {
            if let v = vm.sync.hubServerVersion, !v.isEmpty {
                return v.hasPrefix("v") ? "服务端 \(v)" : "服务端 v\(v)"
            }
            return vm.sync.hubConnected ? "服务端版本未知 · 建议更新镜像" : "连接后读取服务端版本"
        }()

        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Text("云端同步").font(.system(size: 13.5, weight: .semibold))
                Text(vm.sync.hubConnected ? "已连接" : (cloudConfigured ? "重连中" : "未启用"))
                    .font(.system(size: 10.5, weight: .medium))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background((vm.sync.hubConnected ? Color(hex: "#22C55E") : (cloudConfigured ? Color(hex: "#007AFF") : Color.secondary)).opacity(0.14), in: Capsule())
                    .foregroundStyle(vm.sync.hubConnected ? Color(hex: "#16A34A") : (cloudConfigured ? Color(hex: "#007AFF") : .secondary))

                Spacer()

                if cloudConfigured {
                    Button { vm.sync.reconnectHubOnly() } label: {
                        Image(systemName: "bolt.horizontal")
                            .font(.system(size: 12))
                            .frame(width: 24, height: 24)
                            .hoverHighlight(shape: Circle(), opacity: 0.08)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .hoverTooltip("重新连接云端", alignment: .bottomTrailing)

                    if ui.cloudRefreshing {
                        ProgressView()
                            .controlSize(.small)
                            .scaleEffect(0.75)
                            .frame(width: 24, height: 24)
                    } else {
                        Button { Task { await refreshHubSnapshot(resetRecords: true) } } label: {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 12))
                                .frame(width: 24, height: 24)
                                .hoverHighlight(shape: Circle(), opacity: 0.08)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .hoverTooltip("刷新云端状态与记录", alignment: .bottomTrailing)
                    }
                }

                Button {
                    ui.showCloudPopover = false
                    vm.panelController.openSettingsWindow(vm: vm, initialSection: .sync)
                } label: {
                    Image(systemName: "gearshape")
                        .font(.system(size: 12))
                        .frame(width: 24, height: 24)
                        .hoverHighlight(shape: Circle(), opacity: 0.08)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .hoverTooltip("打开同步设置", alignment: .bottomTrailing)
            }

            if cloudConfigured {
                Picker("视图", selection: $ui.cloudTab) {
                    Text("概览").tag(0)
                    Text("设备 (\(ui.hubDevices.count))").tag(1)
                    Text("记录 (\(ui.hubRecordsTotal > 0 ? Int(ui.hubRecordsTotal) : ui.hubRecords.count))").tag(2)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }

            if !cloudConfigured || ui.cloudTab == 0 {
                HStack(alignment: .top, spacing: 10) {
                    let badgeColor: Color = !cloudConfigured ? .secondary : (vm.sync.hubConnected ? (isCatchingUp ? Color(hex: "#007AFF") : Color(hex: "#22C55E")) : Color(hex: "#007AFF"))
                    ZStack {
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .fill(badgeColor.opacity(0.14))
                        LucideIcon(cloudConfigured ? .cloud : .cloudOff, size: 15, strokeWidth: 2.0)
                            .foregroundStyle(badgeColor)
                    }
                    .frame(width: 32, height: 32)

                    VStack(alignment: .leading, spacing: 5) {
                        HStack(spacing: 6) {
                            Text(
                                !cloudConfigured
                                    ? "未启用云端同步"
                                    : (!vm.sync.hubConnected
                                        ? "正在等待重连…"
                                        : (isCatchingUp ? "正在同步云端变更…" : "云端已同步"))
                            )
                            .font(.system(size: 12.5, weight: .semibold))

                            if cloudConfigured {
                                Spacer(minLength: 4)
                                Text(spaceTitle)
                                    .font(.system(size: 10.5, weight: .medium))
                                    .lineLimit(1)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Color.primary.opacity(0.06), in: Capsule())
                                    .foregroundStyle(.secondary)
                            }
                        }

                        if cloudConfigured {
                            Text(serverVersionLabel)
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)

                            Button { copyChip(vm.settings.hubUrl) } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: ui.copiedChipValue == vm.settings.hubUrl ? "checkmark" : "link")
                                        .font(.system(size: 9.5))
                                        .foregroundStyle(ui.copiedChipValue == vm.settings.hubUrl ? Color(hex: "#16A34A") : .secondary)
                                    Text(ui.copiedChipValue == vm.settings.hubUrl ? "已复制云端地址" : vm.settings.hubUrl)
                                        .font(.system(size: 10.5, design: .monospaced))
                                        .lineLimit(1)
                                }
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2.5)
                                .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                                .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .hoverTooltip("点击复制云端地址", alignment: .bottomLeading)
                        } else {
                            Text("纯局域网模式下无需配置；开启后支持跨公网加密同步与离线中转。")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                            Button("前往同步设置") {
                                ui.showCloudPopover = false
                                vm.panelController.openSettingsWindow(vm: vm, initialSection: .sync)
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .padding(.top, 2)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .padding(10)
                .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 10, style: .continuous))

                if let status = ui.hubStatus {
                    let formatter = ByteCountFormatter()
                    let ratio = status.maxBytes > 0 ? min(1.0, Double(status.usedBytes) / Double(status.maxBytes)) : 0
                    let percent = Int((ratio * 100).rounded())
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(alignment: .firstTextBaseline) {
                            Text("云端存储").font(.system(size: 12, weight: .medium))
                            Spacer()
                            Text("\(percent)%")
                                .font(.system(size: 11, weight: .medium, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                        ProgressView(value: ratio)
                        let retentionText = status.retentionDays > 0 ? "保留 \(status.retentionDays) 天" : "永久保留"
                        Text("已用 \(formatter.string(fromByteCount: status.usedBytes)) / \(formatter.string(fromByteCount: status.maxBytes)) · 记录 \(status.itemCount)/\(status.maxItems > 0 ? "\(status.maxItems)" : "不限") · 附件 \(status.blobCount) · \(retentionText)")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                    }
                    .padding(10)
                    .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                } else if cloudConfigured && ui.cloudRefreshing {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("正在读取云端空间配额…")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    .padding(10)
                }

                if let err = ui.cloudErrorMessage {
                    Label(err, systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(.red)
                }
            } else if ui.cloudTab == 1 {
                if ui.cloudRefreshing && ui.hubDevices.isEmpty {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("正在加载云端设备列表…").font(.caption).foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 12)
                } else if ui.hubDevices.isEmpty {
                    Text("云端暂未登记设备").font(.caption).foregroundStyle(.secondary).padding(.vertical, 12)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 6) {
                            ForEach(ui.hubDevices) { device in
                                HStack(spacing: 8) {
                                    Image(systemName: platformSymbol(device.platform))
                                        .font(.system(size: 13))
                                        .foregroundStyle(device.online ? Color(hex: "#16A34A") : .secondary)
                                    VStack(alignment: .leading, spacing: 1) {
                                        HStack(spacing: 5) {
                                            Text(device.deviceName).font(.system(size: 12, weight: .medium))
                                            if device.current {
                                                Text("本机")
                                                    .font(.system(size: 9.5, weight: .medium))
                                                    .padding(.horizontal, 5)
                                                    .padding(.vertical, 1)
                                                    .background(Color(hex: "#007AFF").opacity(0.14), in: Capsule())
                                                    .foregroundStyle(Color(hex: "#007AFF"))
                                            }
                                        }
                                        let verText = device.appVersion.trimmingCharacters(in: .whitespacesAndNewlines)
                                        Text(verText.isEmpty ? platformTitle(device.platform) : "\(platformTitle(device.platform)) · v\(verText)")
                                            .font(.system(size: 10.5))
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Text(device.online ? "在线" : "离线")
                                        .font(.system(size: 10.5, weight: .medium))
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background((device.online ? Color(hex: "#22C55E") : Color.secondary).opacity(0.12), in: Capsule())
                                        .foregroundStyle(device.online ? Color(hex: "#16A34A") : .secondary)
                                }
                                .padding(8)
                                .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                            }
                        }
                    }
                    .frame(maxHeight: 220)
                }
            } else {
                Text("共 \(ui.hubRecordsTotal) 条云端记录（端到端加密只读视图）")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if ui.cloudRefreshing && ui.hubRecords.isEmpty {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("正在端到端解密云端记录…").font(.caption).foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 12)
                } else if ui.hubRecords.isEmpty {
                    Text("当前无云端剪贴板记录").font(.caption).foregroundStyle(.secondary).padding(.vertical, 12)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 6) {
                            ForEach(ui.hubRecords) { record in
                                CloudRecordRowView(record: record, redactSecrets: vm.settings.redactSecrets, sync: vm.sync)
                            }
                        }
                    }
                    .frame(maxHeight: 240)
                    if ui.hubRecordsHasMore {
                        HStack(spacing: 8) {
                            Button("加载更多") { Task { await refreshHubSnapshot(resetRecords: false) } }
                                .font(.caption)
                                .disabled(ui.cloudRefreshing)
                            if ui.cloudRefreshing { ProgressView().controlSize(.mini) }
                        }
                    }
                }
            }
        }
        .padding(12)
        .frame(width: 390)
        .onAppear { Task { await refreshHubSnapshot(resetRecords: true) } }
    }

    @ViewBuilder
    private var transferPopoverContent: some View {
        let activeTasks = vm.sync.transfers.filter { $0.state == "running" || $0.state == "pending" }
        let failedTasks = vm.sync.transfers.filter { $0.state == "failed" }
        let completedTasks = vm.sync.transfers.filter { $0.state == "completed" }
        let cloudConfigured = vm.settings.syncEnabled && vm.settings.cloudEnabled && !vm.settings.hubUrl.isEmpty
        let cursor = vm.db.hubCursor()
        let isCatchingUp = cloudConfigured && vm.sync.hubLatestSeq > cursor.applied

        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Text("传输中心").font(.system(size: 13.5, weight: .semibold))
                if !activeTasks.isEmpty {
                    Text("\(activeTasks.count)")
                        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(Color(hex: "#1677FF").opacity(0.14), in: Capsule())
                        .foregroundStyle(Color(hex: "#1677FF"))
                }
                if !failedTasks.isEmpty {
                    Text("失败 \(failedTasks.count)")
                        .font(.system(size: 10.5, weight: .medium))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(Color(hex: "#FF4D4F").opacity(0.14), in: Capsule())
                        .foregroundStyle(Color(hex: "#FF4D4F"))
                }
                Spacer()
                if !failedTasks.isEmpty {
                    Button("全部重试") {
                        for task in failedTasks {
                            vm.sync.retryTransfer(task.transferId, syncKey: task.syncKey)
                        }
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(Color(hex: "#1677FF"))
                }
                if !completedTasks.isEmpty {
                    Button("清除") { vm.sync.clearFinishedTransfers() }
                        .buttonStyle(.plain)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .help("清除已完成记录")
                }
            }

            if isCatchingUp {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 6) {
                        LucideIcon(.history, size: 12, strokeWidth: 2.0)
                            .foregroundStyle(Color(hex: "#1677FF"))
                        Text("正在补齐离线记录")
                            .font(.system(size: 11.5, weight: .medium))
                        Spacer()
                        Text("\(cursor.applied) / \(vm.sync.hubLatestSeq)")
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                    ProgressView(value: Double(cursor.applied) / Double(max(1, vm.sync.hubLatestSeq)))
                }
                .padding(9)
                .background(Color(hex: "#1677FF").opacity(0.06), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            }

            if !isCatchingUp && vm.sync.transfers.isEmpty {
                VStack(spacing: 6) {
                    ZStack {
                        Circle()
                            .fill(Color.primary.opacity(0.05))
                            .frame(width: 34, height: 34)
                        LucideIcon(.arrowUpDown, size: 15, strokeWidth: 1.9)
                            .foregroundStyle(.secondary)
                    }
                    Text("暂无文件传输")
                        .font(.system(size: 12.5, weight: .medium))
                    Text("大文件与超 512 KB 图片的同步进度会显示在这里")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 16)
                .padding(.horizontal, 8)
            } else if !vm.sync.transfers.isEmpty {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        if !activeTasks.isEmpty {
                            transferSectionHeader("进行中", count: activeTasks.count)
                            ForEach(activeTasks) { task in
                                transferTaskRow(task)
                            }
                        }
                        if !failedTasks.isEmpty {
                            transferSectionHeader("传输失败", count: failedTasks.count)
                            ForEach(failedTasks) { task in
                                transferTaskRow(task)
                            }
                        }
                        if !completedTasks.isEmpty {
                            transferSectionHeader("最近完成", count: completedTasks.count)
                            ForEach(completedTasks) { task in
                                transferTaskRow(task)
                            }
                        }
                    }
                }
                .frame(maxHeight: 280)
            }
        }
        .padding(12)
        .frame(width: 320)
    }

    private func transferSectionHeader(_ title: String, count: Int) -> some View {
        HStack {
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
            Spacer()
            Text("\(count)")
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 2)
    }

    @ViewBuilder
    private func transferTaskRow(_ task: TransferTask) -> some View {
        let isActive = task.state == "running" || task.state == "pending"
        let isFailed = task.state == "failed"
        let routeLabel = task.sourceKind == "lan" ? "局域网" : "云端"
        let dirLabel = task.direction == "upload" ? "上传" : "下载"
        let totalText = ByteCountFormatter.string(fromByteCount: task.totalBytes, countStyle: .file)
        let doneText = ByteCountFormatter.string(fromByteCount: task.completedBytes, countStyle: .file)
        let badgeTint: Color = isFailed
            ? Color(hex: "#FF4D4F")
            : (isActive ? Color(hex: "#1677FF") : Color(hex: colorScheme == .dark ? "#49AA19" : "#52C41A"))

        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                ZStack {
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(badgeTint.opacity(0.13))
                    Image(systemName: isFailed ? "exclamationmark.triangle.fill" : (task.direction == "upload" ? "arrow.up" : "arrow.down"))
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(badgeTint)
                }
                .frame(width: 26, height: 26)

                VStack(alignment: .leading, spacing: 2) {
                    Text(task.title)
                        .font(.system(size: 12, weight: .medium))
                        .lineLimit(1)
                    if isFailed, let err = task.lastError, !err.isEmpty {
                        Text(err)
                            .font(.system(size: 10.5))
                            .foregroundStyle(Color(hex: "#FF4D4F"))
                            .lineLimit(1)
                    } else if isActive {
                        let speedPart = TransferTask.formatSpeed(task.bytesPerSecond).map { " · \($0)" } ?? ""
                        Text("\(routeLabel)\(dirLabel) · \(doneText) / \(totalText) · \(Int((task.progress * 100).rounded()))%\(speedPart)")
                            .font(.system(size: 10.5).monospacedDigit())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    } else {
                        Text("\(routeLabel)\(dirLabel) · \(totalText)")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 4)

                if isActive {
                    Button("取消") { vm.sync.cancelTransfer(task.transferId) }
                        .buttonStyle(.plain)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                } else if isFailed {
                    Button("重试") { vm.sync.retryTransfer(task.transferId, syncKey: task.syncKey) }
                        .buttonStyle(.plain)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Color(hex: "#1677FF"))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2.5)
                        .background(Color(hex: "#1677FF").opacity(0.12), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
            }

            if isActive {
                SleekTransferBar(progress: task.progress, height: 3.5)
            }
        }
        .padding(8)
        .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        .onTapGesture {
            if let matched = vm.items.first(where: { $0.syncKey == task.syncKey }) {
                vm.selectedItemId = matched.id
                ui.showTransferPopover = false
            }
        }
    }
}

struct ShortcutGuideView: View {
    private let rows = [
        ("⌘Q", "全部 / 收藏切换"), ("Tab / ⇧Tab", "切换画板"),
        ("← / →", "选择卡片"), ("↑ / ↓", "聚焦搜索 / 返回卡片"),
        ("Enter / ⌘Enter", "粘贴 / 纯文本粘贴"), ("Space", "预览详情"),
        ("⌘1…9 / ⌘0", "粘贴第 1~10 张卡片"), ("⌘C", "复制当前卡片"),
        ("⌘O / ⌘M", "外部打开 / 编辑备注"), ("⌘D / ⌘T / ⌘P", "收藏 / 置顶 / 固定窗口"),
        ("⌘N / ⌘F / ⌘,", "新建画板 / 搜索 / 偏好设置"), ("⌘⌫ / Esc", "删除 / 逐层关闭")
    ]
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("快捷键速查").font(.headline)
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                HStack {
                    Text(row.0).font(.system(size: 12, weight: .medium, design: .monospaced))
                    Spacer()
                    Text(row.1).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .padding(14)
        .frame(width: 300)
    }
}

final class GroupManagerState: ObservableObject {
    @Published var draft: [ClipboardGroup] = []
    @Published var newName: String = ""
    @Published var newColor: String = "#007AFF"
    @Published var lastRemoved: (group: ClipboardGroup, index: Int)? = nil
}

@MainActor
private final class ColorDotPickerState: ObservableObject {
    @Published var open = false
}

private struct GroupColorDotPicker: View {
    @Binding var selectedHex: String
    let palette: [(hex: String, name: String)]
    @StateObject private var state = ColorDotPickerState()

    var body: some View {
        Button { state.open.toggle() } label: {
            Circle()
                .fill(Color(hex: selectedHex))
                .frame(width: 16, height: 16)
                .overlay(Circle().strokeBorder(Color.primary.opacity(0.18), lineWidth: 0.75))
        }
        .buttonStyle(.plain)
        .frame(width: 24, height: 24)
        .help("选择画板颜色")
        .popover(isPresented: $state.open, arrowEdge: .bottom) {
            HStack(spacing: 8) {
                ForEach(palette, id: \.hex) { entry in
                    Button {
                        selectedHex = entry.hex
                        state.open = false
                    } label: {
                        ZStack {
                            Circle()
                                .fill(Color(hex: entry.hex))
                                .frame(width: 20, height: 20)
                            if selectedHex.caseInsensitiveCompare(entry.hex) == .orderedSame {
                                Image(systemName: "checkmark")
                                    .font(.system(size: 10, weight: .bold))
                                    .foregroundStyle(.white)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    .help(entry.name)
                }
            }
            .padding(10)
        }
    }
}

struct GroupManagerView: View {
    @ObservedObject var vm: AppViewModel
    @StateObject private var state = GroupManagerState()
    @Environment(\.dismiss) private var dismiss
    private let palette: [(hex: String, name: String)] = [
        ("#007AFF", "蓝色"),
        ("#34C759", "绿色"),
        ("#FF9500", "橙色"),
        ("#AF52DE", "紫色"),
        ("#FF2D55", "玫红"),
        ("#0D9488", "青色")
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("管理画板").font(.headline)
                Spacer()
                Text("共 \(state.draft.count) 个")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
            }

            if let removed = state.lastRemoved {
                HStack(spacing: 8) {
                    Image(systemName: "arrow.uturn.backward.circle.fill")
                        .foregroundStyle(.orange)
                    Text("已移除画板「\(removed.group.name)」，点击保存后生效（原记录会保留在历史中）")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer()
                    Button("撤销") {
                        let insertIndex = min(removed.index, state.draft.count)
                        state.draft.insert(removed.group, at: insertIndex)
                        state.lastRemoved = nil
                    }
                    .controlSize(.small)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }

            if state.draft.isEmpty {
                Text("暂无自定义画板，可在下方直接新建。")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 6)
            } else {
                ScrollView {
                    VStack(spacing: 8) {
                        ForEach(state.draft.indices, id: \.self) { index in
                            HStack(spacing: 8) {
                                GroupColorDotPicker(selectedHex: $state.draft[index].icon, palette: palette)
                                TextField("画板名称", text: $state.draft[index].name)
                                    .textFieldStyle(.roundedBorder)
                                Toggle("隐藏", isOn: $state.draft[index].isHidden).toggleStyle(.checkbox)
                                Button { move(index, -1) } label: { Image(systemName: "chevron.up") }
                                    .controlSize(.small)
                                    .disabled(index == 0)
                                Button { move(index, 1) } label: { Image(systemName: "chevron.down") }
                                    .controlSize(.small)
                                    .disabled(index == state.draft.count - 1)
                                Button(role: .destructive) {
                                    let target = state.draft.remove(at: index)
                                    state.lastRemoved = (target, index)
                                } label: { Image(systemName: "trash") }
                                    .controlSize(.small)
                            }
                        }
                    }
                }
                .frame(maxHeight: 240)
            }

            Divider()

            HStack(spacing: 8) {
                GroupColorDotPicker(selectedHex: $state.newColor, palette: palette)
                TextField("输入新画板名称…", text: $state.newName)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { appendNewDraft() }
                Button("添加画板") { appendNewDraft() }
                    .disabled(state.newName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }

            HStack {
                Spacer()
                Button("取消") { dismiss() }
                Button("保存") {
                    let removed = Set(vm.groups.map(\.id)).subtracting(state.draft.map(\.id))
                    for id in removed { if let group = vm.groups.first(where: { $0.id == id }) { vm.deleteGroup(group) } }
                    vm.saveGroups(state.draft)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(18)
        .frame(width: 520)
        .onAppear {
            state.draft = vm.groups.sorted { $0.sortOrder < $1.sortOrder }
            state.lastRemoved = nil
        }
    }

    private func appendNewDraft() {
        let trimmed = state.newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let color = state.newColor
        state.draft.append(ClipboardGroup(
            id: UUID().uuidString.lowercased(),
            name: trimmed,
            icon: color,
            isHidden: false,
            sortOrder: state.draft.count
        ))
        state.newName = ""
        state.newColor = palette[state.draft.count % palette.count].hex
    }

    private func move(_ index: Int, _ offset: Int) {
        let target = index + offset
        guard state.draft.indices.contains(target) else { return }
        state.draft.swapAt(index, target)
    }
}

/// 独立观察 SyncEngine 的顶栏状态按钮组：实时响应局域网/云端/传输态变化，且不触发下方卡片列表重绘。
private struct DesktopSyncToolbarCluster<LanPopover: View, CloudPopover: View, TransferPopover: View>: View {
    @ObservedObject var vm: AppViewModel
    @ObservedObject var sync: SyncEngine
    @ObservedObject var ui: DockUIState
    @Environment(\.colorScheme) private var colorScheme
    @ViewBuilder let lanPopover: () -> LanPopover
    @ViewBuilder let cloudPopover: () -> CloudPopover
    @ViewBuilder let transferPopover: () -> TransferPopover

    var body: some View {
        let lanDisabled = !vm.settings.syncEnabled || !vm.settings.lanEnabled
        let hasLanOnline = !lanDisabled && !sync.lanPeers.isEmpty
        let hasLanError = !lanDisabled && !hasLanOnline && (sync.lanStatusText.contains("失败") || sync.lanStatusText.contains("异常"))
        let lanTint: Color = lanDisabled
            ? Color.primary.opacity(0.45)
            : (hasLanOnline ? Color(hex: colorScheme == .dark ? "#49AA19" : "#52C41A")
                : (hasLanError ? Color(hex: "#FF4D4F") : Color.primary.opacity(0.45)))

        Button { ui.showLanPopover.toggle() } label: {
            ZStack(alignment: .topTrailing) {
                LucideIcon(lanDisabled ? .wifiOff : .wifi, size: 16, strokeWidth: 2.0)
                    .foregroundStyle(lanTint)
                    .offset(y: -0.5)
                    .frame(width: 28, height: 28)
                    .hoverHighlight(shape: Circle(), opacity: 0.06)
                    .contentShape(Circle())
                if hasLanError {
                    Circle()
                        .fill(Color(hex: "#FF4D4F"))
                        .frame(width: 6, height: 6)
                        .offset(x: -4, y: 4)
                }
            }
        }
        .buttonStyle(.plain)
        .hoverTooltip("局域网同步状态", alignment: .bottom)
        .popover(isPresented: $ui.showLanPopover) {
            lanPopover()
        }

        let cloudDisabled = !vm.settings.syncEnabled || !vm.settings.cloudEnabled || vm.settings.hubUrl.isEmpty
        let cloudTint: Color = cloudDisabled
            ? Color.primary.opacity(0.45)
            : (sync.hubConnected ? Color(hex: colorScheme == .dark ? "#49AA19" : "#52C41A") : Color(hex: "#1677FF"))
        Button { ui.showCloudPopover.toggle() } label: {
            ZStack(alignment: .topTrailing) {
                LucideIcon(cloudDisabled ? .cloudOff : .cloud, size: 16, strokeWidth: 2.0)
                    .foregroundStyle(cloudTint)
                    .frame(width: 28, height: 28)
                    .hoverHighlight(shape: Circle(), opacity: 0.06)
                    .contentShape(Circle())
            }
        }
        .buttonStyle(.plain)
        .hoverTooltip("云端同步状态", alignment: .bottom)
        .popover(isPresented: $ui.showCloudPopover) {
            cloudPopover()
        }

        let isHubCatchingUp = !cloudDisabled && sync.hubLatestSeq > vm.db.hubCursor().applied
        let hasActiveTransfers = isHubCatchingUp || sync.transfers.contains { $0.state == "running" || $0.state == "pending" }
        let hasFailedTransfers = sync.transfers.contains { $0.state == "failed" }
        let transferTint: Color = hasActiveTransfers
            ? Color(hex: "#1677FF")
            : (hasFailedTransfers ? Color(hex: "#FF4D4F") : Color.primary.opacity(0.45))
        Button { ui.showTransferPopover.toggle() } label: {
            ZStack(alignment: .topTrailing) {
                LucideIcon(.arrowUpDown, size: 15, strokeWidth: 2.0)
                    .foregroundStyle(transferTint)
                    .frame(width: 28, height: 28)
                    .hoverHighlight(shape: Circle(), opacity: 0.06)
                    .contentShape(Circle())
                if hasActiveTransfers || hasFailedTransfers {
                    Circle()
                        .fill(hasActiveTransfers ? Color(hex: "#1677FF") : Color(hex: "#FF4D4F"))
                        .frame(width: 6, height: 6)
                        .offset(x: -4, y: 4)
                }
            }
        }
        .buttonStyle(.plain)
        .hoverTooltip("传输中心", alignment: .bottom)
        .popover(isPresented: $ui.showTransferPopover) {
            transferPopover()
        }
    }
}

final class CardHoverState: ObservableObject {
    @Published var isHovered = false
    @Published var isFooterHovered = false
    var lastTapDate: Date = .distantPast
    var previewTask: Task<Void, Never>?
    var closePreviewTask: Task<Void, Never>?
}

struct MiddleClickMonitor: NSViewRepresentable {
    let action: () -> Void
    func makeNSView(context: Context) -> MiddleClickNSView {
        let view = MiddleClickNSView()
        view.action = action
        return view
    }
    func updateNSView(_ nsView: MiddleClickNSView, context: Context) { nsView.action = action }
}

final class MiddleClickNSView: NSView {
    var action: (() -> Void)?
    private var monitor: Any?
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
        guard window != nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .otherMouseDown) { [weak self] event in
            guard let self, event.buttonNumber == 2, event.window === self.window,
                  self.bounds.contains(self.convert(event.locationInWindow, from: nil)) else { return event }
            self.action?()
            return nil
        }
    }
    isolated deinit { if let monitor { NSEvent.removeMonitor(monitor) } }
}

private final class HoverBoolState: ObservableObject {
    @Published var hovered = false
}

private struct HoverHighlightModifier<S: Shape>: ViewModifier {
    let enabled: Bool
    let shape: S
    let opacity: Double
    @StateObject private var state = HoverBoolState()

    func body(content: Content) -> some View {
        content
            .background(
                shape.fill(enabled && state.hovered ? Color.primary.opacity(opacity) : Color.clear)
            )
            .onHover { hovering in
                state.hovered = hovering
            }
    }
}

@MainActor
private final class HoverTooltipAnchorBox {
    weak var view: NSView?
}

private final class HoverTooltipAnchorNSView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private struct HoverTooltipAnchorRepresentable: NSViewRepresentable {
    let anchorBox: HoverTooltipAnchorBox

    func makeNSView(context: Context) -> HoverTooltipAnchorNSView {
        let view = HoverTooltipAnchorNSView()
        anchorBox.view = view
        return view
    }

    func updateNSView(_ nsView: HoverTooltipAnchorNSView, context: Context) {
        anchorBox.view = nsView
    }
}

@MainActor
private final class HoverTooltipState: ObservableObject {
    let id = UUID()
    let anchorBox = HoverTooltipAnchorBox()

    isolated deinit {
        FloatingTooltipPresenter.shared.hide(ownerID: id)
    }
}

/// 非激活 NSPanel / NSPopover 中稳定显示的轻量鼠标悬浮提示（借由独立顶层 FloatingTooltipPresenter 渲染，避免被卡片遮挡）。
private struct HoverTooltipModifier: ViewModifier {
    let text: String
    let alignment: Alignment
    @StateObject private var state = HoverTooltipState()
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        content
            .background(HoverTooltipAnchorRepresentable(anchorBox: state.anchorBox))
            .accessibilityLabel(text)
            .onHover { hovering in
                if hovering {
                    FloatingTooltipPresenter.shared.scheduleShow(
                        ownerID: state.id,
                        text: text,
                        alignment: alignment,
                        anchorView: state.anchorBox.view,
                        colorScheme: colorScheme
                    )
                } else {
                    FloatingTooltipPresenter.shared.hide(ownerID: state.id)
                }
            }
            .onDisappear {
                FloatingTooltipPresenter.shared.hide(ownerID: state.id)
            }
    }
}

private extension View {
    func hoverHighlight<S: Shape>(enabled: Bool = true, shape: S, opacity: Double = 0.06) -> some View {
        modifier(HoverHighlightModifier(enabled: enabled, shape: shape, opacity: opacity))
    }

    func hoverTooltip(_ text: String, alignment: Alignment = .bottom) -> some View {
        modifier(HoverTooltipModifier(text: text, alignment: alignment))
    }
}

struct SearchHighlightedText: View {
    let value: String
    let keyword: String
    var linkActive = false

    var body: some View {
        if keyword.isEmpty && !linkActive {
            Text(value)
        } else {
            Text(attributed)
        }
    }

    private var attributed: AttributedString {
        var result = AttributedString(value)
        if linkActive {
            result.foregroundColor = Color(hex: "#007AFF")
            result.underlineStyle = .single
        }
        let tokens = keyword.split(whereSeparator: \Character.isWhitespace).map(String.init).filter { !$0.isEmpty }
        for token in tokens {
            var searchRange = result.startIndex..<result.endIndex
            while let found = result[searchRange].range(of: token, options: [.caseInsensitive, .diacriticInsensitive]) {
                result[found].backgroundColor = Color.yellow.opacity(0.42)
                if !linkActive {
                    result[found].foregroundColor = .primary
                }
                searchRange = found.upperBound..<result.endIndex
            }
        }
        return result
    }
}

struct ClipboardCardView: View {
    let item: ClipboardItem
    let index: Int
    let isSelected: Bool
    let cardWidth: CGFloat
    let cardHeight: CGFloat
    @ObservedObject var vm: AppViewModel
    @StateObject private var hover = CardHoverState()
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let lanPres = item.lanPresentation(
            localDeviceId: vm.deviceId,
            onlinePeerCount: vm.sync.onlinePeerIds.count,
            lanEnabled: vm.settings.syncEnabled && vm.settings.lanEnabled,
            autoUploadMaxMB: vm.settings.autoUploadMaxMB,
            syncSensitive: vm.settings.syncSensitive
        )
        let cloudPres = item.cloudPresentation(
            localDeviceId: vm.deviceId,
            hubConfigured: vm.settings.syncEnabled && vm.settings.cloudEnabled && !vm.settings.hubUrl.isEmpty,
            hubConnected: vm.sync.hubConnected,
            autoUploadMaxMB: vm.settings.autoUploadMaxMB,
            syncSensitive: vm.settings.syncSensitive
        )
        let deviceLabel = item.isLocalOrigin(localDeviceId: vm.deviceId) ? "本机" : item.contentDeviceName
        let sourceDesc = "\(item.sourceAppName ?? "未知应用") · \(deviceLabel)"

        VStack(spacing: 0) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 4) {
                        Text(item.displayTypeLabel)
                            .font(.system(size: 12, weight: .bold))
                            .tracking(-0.2)
                            .foregroundStyle(.white)
                            .lineLimit(1)
                        if item.isPinned {
                            LucideIcon(.pin, size: 12, strokeWidth: 2)
                                .rotationEffect(.degrees(45))
                                .foregroundStyle(.white.opacity(0.9))
                        }
                        if item.isFavorite {
                            LucideIcon(.star, size: 12, strokeWidth: 2, filled: true)
                                .foregroundStyle(Color(hex: "#FCD34D"))
                        }
                    }
                    Text("\(item.displayCreatedAt) · \(deviceLabel)")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.white.opacity(0.85))
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                Button {
                    // 消费来源图标点击，避免误触卡片粘贴
                } label: {
                    if let iconHash = item.sourceAppIconHash {
                        AsyncDiskImage(
                            url: vm.db.dataDir.appendingPathComponent("app-icons/\(iconHash).png"),
                            fallbackSystemName: item.fallbackHeaderSymbol,
                            fallbackTint: Color(hex: item.sourceAppAccentStart),
                            fallbackFontSize: 18
                        )
                        .frame(width: 38, height: 38)
                    } else {
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .fill(Color.white.opacity(0.94))
                            .frame(width: 34, height: 34)
                            .overlay(
                                Image(systemName: item.fallbackHeaderSymbol)
                                    .font(.system(size: 16, weight: .semibold))
                                    .foregroundStyle(Color(hex: item.sourceAppAccentStart))
                            )
                            .shadow(color: .black.opacity(0.10), radius: 2, y: 1)
                            .frame(width: 38, height: 38)
                    }
                }
                .buttonStyle(.plain)
                .help(sourceDesc)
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
                        HStack(alignment: .top, spacing: 5) {
                            LucideIcon(.notebookPen, size: 14, strokeWidth: 1.85)
                                .foregroundStyle(Color(hex: "#1677FF"))
                                .padding(.top, 2)
                            SearchHighlightedText(value: note, keyword: vm.keyword)
                                .font(.system(size: 14, weight: .regular))
                                .tracking(-0.2)
                                .lineSpacing(4)
                                .foregroundStyle(colorScheme == .dark ? Color(hex: "#F5F5F5") : Color(hex: "#171717"))
                                .lineLimit(8)
                        }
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
                            Text("\(meta) ·").lineLimit(1).help(fullMetaTooltip)
                        }
                        HStack(spacing: 4) {
                            LucideIcon(.copy, size: 12, strokeWidth: 1.9)
                            Text("\(item.useCount) ·")
                        }
                        .fixedSize()
                        .help("已使用 \(item.useCount) 次")

                        HStack(spacing: 2) {
                            Button {
                                if lanPres.action != .none {
                                    vm.sync.syncSingleItemNow(item: item, targetChannel: "lan")
                                }
                            } label: {
                                LucideIcon(.wifi, size: 14, strokeWidth: 1.95)
                                    .foregroundStyle(syncColor(for: lanPres.state))
                                    .frame(width: 20, height: 20)
                                    .hoverHighlight(
                                        enabled: lanPres.action != .none,
                                        shape: RoundedRectangle(cornerRadius: 6, style: .continuous),
                                        opacity: 0.06
                                    )
                                    .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                            }
                            .buttonStyle(.plain)
                            .help(lanPres.tooltip)

                            Button {
                                if cloudPres.action != .none {
                                    vm.sync.syncSingleItemNow(item: item, targetChannel: "hub")
                                }
                            } label: {
                                LucideIcon(.cloud, size: 14, strokeWidth: 1.95)
                                    .foregroundStyle(syncColor(for: cloudPres.state))
                                    .frame(width: 20, height: 20)
                                    .hoverHighlight(
                                        enabled: cloudPres.action != .none,
                                        shape: RoundedRectangle(cornerRadius: 6, style: .continuous),
                                        opacity: 0.06
                                    )
                                    .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                            }
                            .buttonStyle(.plain)
                            .help(cloudPres.tooltip)
                        }
                    }
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Color(hex: "#A3A3A3"))

                    Spacer(minLength: 4)

                    HStack(spacing: 4) {
                        if hover.isFooterHovered || vm.settings.alwaysShowItemActions {
                            HStack(spacing: 2) {
                                ForEach(visibleActions) { action in
                                    CardQuickActionButton(
                                        glyph: lucideGlyph(for: action),
                                        filled: action == .star && item.isFavorite,
                                        tint: tint(for: action),
                                        hoverTint: hoverTint(for: action),
                                        helpText: action.rawValue
                                    ) {
                                        perform(action)
                                    }
                                }
                            }
                        }
                        if index < 10 && (!hover.isFooterHovered || vm.settings.alwaysShowItemActions) {
                            HStack(spacing: 2) {
                                Text("≡").font(.system(size: 9)).opacity(0.75)
                                Text(index == 9 ? "0" : "\(index + 1)").font(.system(size: 10.5, design: .monospaced))
                            }
                            .foregroundStyle(Color(hex: "#A3A3A3"))
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 4)
                .frame(height: 28)
                .contentShape(Rectangle())
                .onHover { hovering in
                    withAnimation(.easeOut(duration: 0.14)) {
                        hover.isFooterHovered = hovering
                    }
                }
            }
            .background(
                Group {
                    if isImageSurface { CheckerboardBackground() }
                    else { colorScheme == .dark ? Color(hex: "#262626") : Color.white }
                }
            )
        }
        .frame(width: cardWidth, height: cardHeight)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .padding(2)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(isSelected ? Color(hex: "#007AFF") : Color.clear)
        )
        .onGeometryChange(for: CGRect.self) { proxy in
            proxy.frame(in: .named("dockPanel"))
        } action: { rect in
            vm.updatePreviewAnchorIfNeeded(itemId: item.id, rect: rect)
        }
        .overlay(MiddleClickMonitor { vm.performMiddleClick(item) }.allowsHitTesting(false))
        .shadow(
            color: isSelected
                ? Color(hex: "#007AFF").opacity(0.22)
                : (hover.isHovered ? Color.black.opacity(0.10) : Color.clear),
            radius: isSelected ? 8 : (hover.isHovered ? 6 : 0),
            y: isSelected ? 3 : (hover.isHovered ? 2 : 0)
        )
        .onHover { hovering in
            hover.isHovered = hovering
            hover.previewTask?.cancel()
            hover.previewTask = nil
            hover.closePreviewTask?.cancel()
            hover.closePreviewTask = nil
            if hovering {
                guard vm.settings.hoverPreview else { return }
                hover.previewTask = Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(vm.settings.hoverDelayMs))
                    guard !Task.isCancelled, hover.isHovered else { return }
                    vm.selectedItemId = item.id
                    vm.presentPreview(item)
                }
            } else if vm.settings.hoverPreview, vm.previewItem?.id == item.id {
                hover.closePreviewTask = Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(180))
                    guard !Task.isCancelled, !hover.isHovered else { return }
                    if vm.previewItem?.id == item.id {
                        vm.presentPreview(nil)
                    }
                }
            }
        }
        .onTapGesture(count: 1) {
            vm.selectedItemId = item.id
            if vm.previewItem != nil {
                vm.presentPreview(item)
            }
            let now = Date()
            let isDouble = now.timeIntervalSince(hover.lastTapDate) < 0.35
            hover.lastTapDate = now
            switch vm.settings.autoPaste {
            case .disabled:
                break
            case .singleClickPaste:
                vm.pasteItem(item)
            case .singleClickCopy:
                vm.copyItem(item)
            case .doubleClickPaste:
                if isDouble { vm.pasteItem(item) }
            case .doubleClickCopy:
                if isDouble { vm.copyItem(item) }
            }
        }
        .contextMenu {
            Button("粘贴 (Enter)") { vm.pasteItem(item) }
            if item.kind == .text {
                Button("粘贴为纯文本 (⌘Enter)") { vm.pasteItem(item, asPlainText: true) }
            }
            if item.kind == .files {
                Button("粘贴为路径") { vm.pasteItem(item, asFilePath: true) }
            }
            Button("复制 (⌘C)") { vm.copyItem(item) }
            if item.kind == .image {
                Button("另存图片...") { vm.saveImageToDisk(item) }
            }
            Button("预览详情 (Space)") { vm.presentPreview(item) }
            Divider()
            if item.subKind == .url {
                Button("在浏览器中打开 (⌘O)") { vm.openItemExternal(item) }
            }
            if item.subKind == .email {
                Button("发送邮件 (⌘O)") { vm.openItemExternal(item) }
            }
            if item.subKind == .path || (item.kind == .files && !item.fileEntries.isEmpty) {
                Button("在访达中显示 (⌘O)") { vm.openItemExternal(item) }
            }
            Button(item.isFavorite ? "取消收藏 (⌘D)" : "收藏 (⌘D)") { vm.toggleFavorite(item) }
            Button(item.isPinned ? "取消置顶 (⌘T)" : "置顶 (⌘T)") { vm.togglePinned(item) }
            Button((item.note?.isEmpty == false) ? "编辑备注 (⌘M)" : "添加备注 (⌘M)") { vm.beginEditNote(item) }
            if !vm.groups.isEmpty {
                Menu("移动到画板") {
                    Button {
                        vm.assignItem(item, toGroup: nil)
                    } label: {
                        if item.groupId == nil {
                            Label("移出画板（仅保留在剪贴板）", systemImage: "checkmark")
                        } else {
                            Text("移出画板（仅保留在剪贴板）")
                        }
                    }
                    Divider()
                    ForEach(vm.groups.filter { !$0.isHidden }) { grp in
                        Button {
                            vm.assignItem(item, toGroup: grp.id)
                        } label: {
                            if item.groupId == grp.id {
                                Label(grp.name, systemImage: "checkmark")
                            } else {
                                Text(grp.name)
                            }
                        }
                    }
                }
            }
            if vm.canDelete(item) {
                Divider()
                Button("删除 (⌘⌫)", role: .destructive) { vm.deleteItemWithGuard(item) }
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
                let rawColor = item.summary.trimmingCharacters(in: .whitespacesAndNewlines)
                VStack(alignment: .leading, spacing: 10) {
                    ZStack {
                        CheckerboardBackground()
                        if let brush = CSSColorParser.parse(rawColor) {
                            switch brush {
                            case .solid(let color): color
                            case .linear(let grad): grad
                            case .radial(let grad): grad
                            case .angular(let grad): grad
                            }
                        } else {
                            Color(hex: rawColor)
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: 80)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(Color.black.opacity(0.1), lineWidth: 1))

                    Text(rawColor)
                        .font(.system(size: 12, weight: .bold, design: .monospaced))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                }
            } else {
                let actionableLink = vm.commandPressed && (item.subKind == .url || item.subKind == .email)
                Group {
                    if actionableLink {
                        Button { perform(item.subKind == .email ? .sendEmail : .openLink) } label: {
                            SearchHighlightedText(value: item.summary, keyword: vm.keyword, linkActive: true)
                        }
                        .buttonStyle(.plain)
                        .help(item.subKind == .email ? "按住 ⌘ 点击写邮件" : "按住 ⌘ 点击打开链接")
                    } else {
                        SearchHighlightedText(value: item.summary, keyword: vm.keyword)
                            .foregroundStyle(colorScheme == .dark ? Color(hex: "#F5F5F5") : Color(hex: "#171717"))
                    }
                }
                .font(.system(size: 14, weight: .regular))
                .tracking(-0.2)
                .lineSpacing(4)
                .multilineTextAlignment(.leading)
                .lineLimit(20)
            }
        case .image:
            let path = item.thumbnailFile ?? item.content
            ZStack(alignment: .bottom) {
                AsyncDiskImage(
                    url: vm.db.dataDir.appendingPathComponent(path),
                    fallbackSystemName: "photo"
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                if let active = activeTransferDisplay {
                    CardTransferOverlayStrip(
                        label: active.label,
                        isUpload: active.isUpload,
                        progress: active.progress,
                        speedText: active.speedText
                    )
                    .padding(6)
                }
            }
        case .files:
            let entries = item.fileEntries
            VStack(alignment: .leading, spacing: 6) {
                if item.isRemoteBlobUnready && activeTransferDisplay == nil {
                    Button {
                        vm.sync.syncSingleItemNow(
                            item: item,
                            targetChannel: item.syncFacts.cloudBlobAvailable ? "hub" : "lan"
                        )
                    } label: {
                        HStack(spacing: 6) {
                            if item.remoteFileState == "failed" {
                                Image(systemName: "exclamationmark.arrow.circlepath")
                                Text("下载失败 · 点击重试")
                            } else {
                                Image(systemName: "arrow.down.circle")
                                Text("远端文件 · 点击下载 (\(ByteCountFormatter.string(fromByteCount: item.sizeBytes, countStyle: .file)))")
                            }
                        }
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(item.remoteFileState == "failed" ? Color.red : Color(hex: "#007AFF"))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background((item.remoteFileState == "failed" ? Color.red : Color(hex: "#007AFF")).opacity(0.10), in: Capsule())
                    }
                    .buttonStyle(.plain)
                }

                if entries.count == 1, entries[0].isImage, entries[0].exists {
                    ZStack(alignment: .bottom) {
                        AsyncDiskImage(
                            url: URL(fileURLWithPath: entries[0].path),
                            fallbackSystemName: "photo"
                        )
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        if let active = activeTransferDisplay {
                            CardTransferOverlayStrip(
                                label: active.label,
                                isUpload: active.isUpload,
                                progress: active.progress,
                                speedText: active.speedText
                            )
                            .padding(6)
                        }
                    }
                } else {
                    ForEach(Array(entries.prefix(vm.settings.fileMaxCount))) { entry in
                        let missingLocal = !entry.exists && !item.isRemoteBlobUnready
                        HStack(spacing: 6) {
                            Image(nsImage: NSWorkspace.shared.icon(forFile: entry.path))
                                .resizable()
                                .frame(width: 20, height: 20)
                            SearchHighlightedText(value: entry.name, keyword: vm.keyword)
                                .font(.system(size: 13))
                                .strikethrough(missingLocal)
                                .foregroundStyle((entry.exists || item.isRemoteBlobUnready) ? .primary : .secondary)
                                .lineLimit(1)
                        }
                    }
                    if entries.count > vm.settings.fileMaxCount {
                        Text("+\(entries.count - vm.settings.fileMaxCount) 项更多文件")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    if let active = activeTransferDisplay {
                        Spacer(minLength: 2)
                        CardTransferInlineStrip(
                            label: active.label,
                            isUpload: active.isUpload,
                            progress: active.progress,
                            speedText: active.speedText
                        )
                    }
                }
            }
        }
    }

    private var activeTransferDisplay: (label: String, isUpload: Bool, progress: Double, speedText: String?)? {
        if let dir = item.syncFacts.activeLanDirection {
            let isUp = dir == "upload"
            return (
                label: isUp ? "局域网发送" : "局域网下载",
                isUpload: isUp,
                progress: item.syncFacts.activeLanProgress ?? 0,
                speedText: TransferTask.formatSpeed(item.syncFacts.activeLanBytesPerSecond)
            )
        }
        if let dir = item.syncFacts.activeHubDirection {
            let isUp = dir == "upload"
            return (
                label: isUp ? "云端上传" : "云端下载",
                isUpload: isUp,
                progress: item.syncFacts.activeHubProgress ?? 0,
                speedText: TransferTask.formatSpeed(item.syncFacts.activeHubBytesPerSecond)
            )
        }
        return nil
    }

    private func syncColor(for state: SyncChannelVisualState) -> Color {
        switch state {
        case .complete: Color(hex: colorScheme == .dark ? "#49AA19" : "#52C41A")
        case .metadataOnly, .manualUpload, .syncing: Color(hex: "#1677FF")
        case .queued: Color.primary.opacity(0.65)
        case .error: Color(hex: "#FF4D4F")
        case .idle: Color.primary.opacity(0.45)
        }
    }

    private var compactMetaText: String? {
        if item.subKind == .color { return nil }
        switch item.kind {
        case .text:
            if item.subKind == .url {
                let raw = item.summary.trimmingCharacters(in: .whitespacesAndNewlines)
                let normalized = (raw.lowercased().hasPrefix("http://") || raw.lowercased().hasPrefix("https://")) ? raw : "https://\(raw)"
                if let host = URL(string: normalized)?.host {
                    return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
                }
            }
            return "\(item.textCharCount) 字"
        case .image:
            if let w = item.width, let h = item.height, w > 0, h > 0 { return "\(w) × \(h)" }
            return "图片"
        case .files:
            let count = item.fileEntries.count
            let sizeStr = item.sizeBytes > 0 ? ByteCountFormatter.string(fromByteCount: item.sizeBytes, countStyle: .file) : nil
            if count == 1, let sizeStr { return sizeStr }
            return sizeStr.map { "\(count) 项 · \($0)" } ?? "\(count) 项"
        }
    }

    private var fullMetaTooltip: String {
        let base = compactMetaText ?? item.displayTypeLabel
        if item.sizeBytes > 0 {
            return "\(base) · \(ByteCountFormatter.string(fromByteCount: item.sizeBytes, countStyle: .file))"
        }
        return base
    }

    private var visibleActions: [ItemActionKind] {
        let enabled = Set(vm.settings.enabledItemActions)
        return vm.settings.itemActionOrder.filter { action in
            guard enabled.contains(action) else { return false }
            switch action {
            case .pastePlain, .copyPlain: return item.kind == .text
            case .pastePath: return item.kind == .files
            case .reveal: return item.kind == .files || item.subKind == .path
            case .openLink: return item.subKind == .url
            case .sendEmail: return item.subKind == .email
            case .delete: return vm.canDelete(item)
            default: return true
            }
        }
    }

    private func perform(_ action: ItemActionKind) {
        switch action {
        case .paste: vm.pasteItem(item)
        case .pastePlain: vm.pasteItem(item, asPlainText: true)
        case .pastePath: vm.pasteItem(item, asFilePath: true)
        case .copy: vm.copyItem(item)
        case .copyPlain: vm.copyItem(item, asPlainText: true)
        case .openLink, .reveal: vm.openItemExternal(item)
        case .sendEmail:
            let value = item.content.trimmingCharacters(in: .whitespacesAndNewlines)
            if let url = URL(string: "mailto:\(value)") { NSWorkspace.shared.open(url) }
        case .note: vm.beginEditNote(item)
        case .star: vm.toggleFavorite(item)
        case .pinItem: vm.togglePinned(item)
        case .delete: vm.deleteItemWithGuard(item)
        }
    }

    private func lucideGlyph(for action: ItemActionKind) -> LucideGlyph {
        switch action {
        case .paste: .clipboardPaste
        case .pastePlain: .clipboardType
        case .pastePath: .fileSymlink
        case .copy: vm.copiedFeedbackItemId == item.id ? .circleCheck : .copy
        case .copyPlain: vm.copiedFeedbackItemId == item.id ? .circleCheck : .copyCheck
        case .openLink: .externalLink
        case .sendEmail: .mail
        case .reveal: .folderOpen
        case .note: .notebookPen
        case .star: .star
        case .pinItem: .pin
        case .delete: .trash
        }
    }

    private var isImageSurface: Bool {
        if item.kind == .image { return true }
        if item.kind == .files {
            let entries = item.fileEntries
            return entries.count == 1 && entries[0].isImage && entries[0].exists
        }
        return false
    }

    private func tint(for action: ItemActionKind) -> Color {
        switch action {
        case .copy where vm.copiedFeedbackItemId == item.id,
             .copyPlain where vm.copiedFeedbackItemId == item.id: Color(hex: "#52C41A")
        case .star where item.isFavorite: Color(hex: "#F59E0B")
        case .pinItem where item.isPinned: Color(hex: "#1677FF")
        case .note where (item.note?.isEmpty == false): Color(hex: "#1677FF")
        default: Color.primary.opacity(0.45)
        }
    }
    private func hoverTint(for action: ItemActionKind) -> Color {
        switch action {
        case .delete: Color(hex: "#FF4D4F")
        case .copy where vm.copiedFeedbackItemId == item.id,
             .copyPlain where vm.copiedFeedbackItemId == item.id: Color(hex: "#52C41A")
        case .star where item.isFavorite: Color(hex: "#F59E0B")
        case .pinItem where item.isPinned: Color(hex: "#1677FF")
        case .note where (item.note?.isEmpty == false): Color(hex: "#1677FF")
        default: Color.primary.opacity(0.85)
        }
    }
}

private struct CardQuickActionButton: View {
    let glyph: LucideGlyph
    let filled: Bool
    let tint: Color
    let hoverTint: Color
    let helpText: String
    let action: () -> Void
    @StateObject private var hoverState = HoverBoolState()

    var body: some View {
        Button(action: action) {
            LucideIcon(glyph, size: 12, strokeWidth: 2, filled: filled)
                .foregroundStyle(hoverState.hovered ? hoverTint : tint)
                .frame(width: 20, height: 20)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(hoverState.hovered ? Color.primary.opacity(0.06) : Color.clear)
                )
                .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hoverState.hovered = $0 }
        .help(helpText)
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

struct DotGridBackground: View {
    @Environment(\.colorScheme) private var colorScheme
    var body: some View {
        Canvas { ctx, size in
            let step: CGFloat = 10
            let dotColor = colorScheme == .dark ? Color.white.opacity(0.08) : Color(hex: "#E2E8F0")
            var y: CGFloat = 5
            while y < size.height {
                var x: CGFloat = 5
                while x < size.width {
                    ctx.fill(Path(ellipseIn: CGRect(x: x - 0.8, y: y - 0.8, width: 1.6, height: 1.6)), with: .color(dotColor))
                    x += step
                }
                y += step
            }
        }
        .background(colorScheme == .dark ? Color(hex: "#1E1E1E") : Color.white)
    }
}

enum PreviewLayoutHelper {
    static let minWidth: CGFloat = 460
    static let maxWidth: CGFloat = 680
    static let minHeight: CGFloat = 260
    static let maxHeight: CGFloat = 600
    static let headerHeight: CGFloat = 40
    static let footerHeight: CGFloat = 28

    static func preferredCardSize(for item: ClipboardItem, db: Database) -> NSSize {
        switch item.kind {
        case .image:
            guard let w = item.width, let h = item.height, w > 0, h > 0 else {
                return NSSize(width: 560, height: 380)
            }
            let maxImgW = maxWidth - 32
            let maxImgH = min(360, maxHeight - headerHeight - footerHeight - 32)
            let scale = min(1.0, min(maxImgW / CGFloat(w), maxImgH / CGFloat(h)))
            let width = min(maxWidth, max(minWidth, ceil(CGFloat(w) * scale) + 32))
            let height = min(maxHeight, max(minHeight, ceil(CGFloat(h) * scale) + headerHeight + footerHeight + 32))
            return NSSize(width: width, height: height)
        case .files:
            let rows = max(1, item.fileEntries.count)
            let height = min(maxHeight, max(minHeight, headerHeight + footerHeight + 16 + CGFloat(rows) * 44))
            return NSSize(width: maxWidth, height: height)
        case .text:
            if item.subKind == .color {
                return NSSize(width: 480, height: 320)
            }
            if item.subKind == .url {
                return NSSize(width: 560, height: 260)
            }
            let text = db.fetchTextPayload(itemId: item.id)?.plainText ?? item.summary
            let visualRows = estimatedTextLines(text)
            let contentH = visualRows == 0 ? 96 : CGFloat(visualRows) * 28 + 24
            let height = min(maxHeight, max(minHeight, headerHeight + footerHeight + contentH))
            return NSSize(width: maxWidth, height: height)
        }
    }

    static func estimatedTextLines(_ text: String) -> Int {
        guard !text.isEmpty else { return 0 }
        var total = 0
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            var units: Double = 0
            for scalar in line.unicodeScalars {
                units += scalar.isASCII ? 0.56 : 1.0
            }
            total += max(1, Int(ceil(units / 36.0)))
        }
        return total
    }

    static func footerMetaText(for item: ClipboardItem, text: String) -> String {
        switch item.kind {
        case .text:
            let charCount = text.count
            let isCjk = text.unicodeScalars.contains {
                (0x4E00...0x9FA5).contains($0.value) || (0x3040...0x30FF).contains($0.value) || (0x3400...0x4DBF).contains($0.value)
            }
            let lines = max(1, text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).count)
            var parts = ["\(charCount) 个字符"]
            if !isCjk {
                let words = text.split { !$0.isLetter && !$0.isNumber && $0 != "'" }.count
                if words > 1 { parts.append("\(words) 个单词") }
            }
            if lines > 1 { parts.append("\(lines) 行") }
            return parts.joined(separator: " · ")
        case .image:
            if let w = item.width, let h = item.height, w > 0, h > 0 {
                return "\(w) × \(h) 像素"
            }
            return "图片"
        case .files:
            return "\(item.fileEntries.count) 个项目"
        }
    }
}

final class PreviewAnchorState: ObservableObject {
    @Published var arrowOffsetX: CGFloat = 340
}

final class PreviewState: ObservableObject {
    @Published var rendered = false
    @Published var copied = false
}

struct PreviewSheet: View {
    let item: ClipboardItem
    let db: Database
    var cardWidth: CGFloat = 680
    var cardHeight: CGFloat = 260
    @ObservedObject var anchor: PreviewAnchorState
    var redactSecrets: Bool = true
    var onCopy: (() -> Void)? = nil
    var onClose: (() -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @StateObject private var state = PreviewState()

    var body: some View {
        let surface = colorScheme == .dark ? Color(hex: "#1E1E1E") : Color.white
        let borderColor = colorScheme == .dark ? Color.white.opacity(0.14) : Color.black.opacity(0.10)

        ZStack(alignment: .topLeading) {
            ZStack(alignment: .topLeading) {
                VStack(alignment: .leading, spacing: 0) {
                    previewHeader
                    previewBody
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    previewFooter
                }
                .frame(width: cardWidth, height: cardHeight)
                .background(surface)
                .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 22, style: .continuous)
                        .strokeBorder(borderColor, lineWidth: 0.5)
                        .allowsHitTesting(false)
                )

                // 底部指向选中卡片中心的 14×14 菱形箭头（盖住底部细边，与主体无缝融合）
                RoundedRectangle(cornerRadius: 2, style: .continuous)
                    .fill(surface)
                    .frame(width: 14, height: 14)
                    .rotationEffect(.degrees(45))
                    .position(x: anchor.arrowOffsetX, y: cardHeight - 1)
                    .allowsHitTesting(false)
            }
            .compositingGroup()
            .shadow(
                color: Color.black.opacity(colorScheme == .dark ? 0.55 : 0.20),
                radius: 20,
                y: 10
            )
            .shadow(
                color: Color.black.opacity(colorScheme == .dark ? 0.25 : 0.08),
                radius: 6,
                y: 2
            )
            .offset(
                x: FloatingPanelController.previewShadowInsetX,
                y: FloatingPanelController.previewShadowInsetTop
            )
        }
        .frame(
            width: cardWidth + FloatingPanelController.previewShadowInsetX * 2,
            height: cardHeight + FloatingPanelController.previewShadowInsetTop + FloatingPanelController.previewShadowInsetBottom,
            alignment: .topLeading
        )
    }

    private var previewHeader: some View {
        HStack(spacing: 8) {
            Button {
                if let onClose { onClose() } else { dismiss() }
            } label: {
                LucideIcon(.x, size: 10, strokeWidth: 2.2)
                    .foregroundStyle(colorScheme == .dark ? Color(hex: "#D4D4D4") : Color(hex: "#525252"))
                    .frame(width: 20, height: 20)
                    .hoverHighlight(shape: Circle(), opacity: 0.08)
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.cancelAction)
            .help("关闭预览 (Esc)")

            Text(item.displayTypeLabel)
                .font(.system(size: 13.5, weight: .bold))
                .foregroundStyle(colorScheme == .dark ? Color(hex: "#F5F5F5") : Color(hex: "#262626"))

            Spacer()

            if !(item.isSensitive && redactSecrets),
               item.kind == .text,
               item.subKind == .html,
               payload?.richContent != nil {
                Button {
                    state.rendered.toggle()
                } label: {
                    Text(state.rendered ? "纯文本" : "HTML 视图")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.primary.opacity(colorScheme == .dark ? 0.08 : 0.04), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .buttonStyle(.plain)
            }

            if let iconHash = item.sourceAppIconHash {
                AsyncDiskImage(
                    url: db.dataDir.appendingPathComponent("app-icons/\(iconHash).png"),
                    fallbackSystemName: item.fallbackHeaderSymbol,
                    fallbackTint: .secondary,
                    fallbackFontSize: 15
                )
                .frame(width: 20, height: 20)
                .clipShape(RoundedRectangle(cornerRadius: 4.5, style: .continuous))
            } else {
                RoundedRectangle(cornerRadius: 4.5, style: .continuous)
                    .fill(Color(hex: item.sourceAppAccentStart).opacity(0.14))
                    .frame(width: 20, height: 20)
                    .overlay(
                        Image(systemName: item.fallbackHeaderSymbol)
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(Color(hex: item.sourceAppAccentStart))
                    )
            }

            if !item.isRemoteBlobUnready, let onCopy {
                Button {
                    onCopy()
                    state.copied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                        state.copied = false
                    }
                } label: {
                    HStack(spacing: 4) {
                        LucideIcon(state.copied ? .circleCheck : .copy, size: 12, strokeWidth: 2)
                        Text(state.copied ? "已复制" : "复制")
                    }
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(state.copied ? Color(hex: "#16A34A") : (colorScheme == .dark ? Color(hex: "#E5E5E5") : Color(hex: "#404040")))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 3.5)
                    .background(
                        state.copied
                            ? Color(hex: "#22C55E").opacity(0.14)
                            : Color.primary.opacity(colorScheme == .dark ? 0.08 : 0.04),
                        in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                    )
                    .hoverHighlight(enabled: !state.copied, shape: RoundedRectangle(cornerRadius: 6, style: .continuous), opacity: 0.06)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 14)
        .frame(height: 40)
    }

    @ViewBuilder
    private var previewBody: some View {
        if item.isSensitive && redactSecrets {
            VStack(spacing: 10) {
                Image(systemName: "lock.shield")
                    .font(.system(size: 32))
                    .foregroundStyle(.secondary)
                Text("••••••••••••••••（敏感内容已按隐私设置脱敏）")
                    .font(.system(size: 13.5, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if item.subKind == .color {
            let rawColor = plainText.trimmingCharacters(in: .whitespacesAndNewlines)
            VStack(spacing: 14) {
                ZStack {
                    CheckerboardBackground()
                    if let brush = CSSColorParser.parse(rawColor) {
                        switch brush {
                        case .solid(let color): color
                        case .linear(let grad): grad
                        case .radial(let grad): grad
                        case .angular(let grad): grad
                        }
                    } else {
                        Color(hex: rawColor)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: 180)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Color.primary.opacity(0.10), lineWidth: 1))

                Text(rawColor)
                    .font(.system(size: 14, weight: .bold, design: .monospaced))
                    .textSelection(.enabled)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if item.subKind == .url {
            let rawUrl = plainText.trimmingCharacters(in: .whitespacesAndNewlines)
            let normUrl = (rawUrl.lowercased().hasPrefix("http://") || rawUrl.lowercased().hasPrefix("https://")) ? rawUrl : "https://\(rawUrl)"
            let host = URL(string: normUrl)?.host.map { $0.hasPrefix("www.") ? String($0.dropFirst(4)) : $0 } ?? "网页链接"
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text(host)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(colorScheme == .dark ? Color(hex: "#F5F5F5") : Color(hex: "#171717"))
                    HStack(alignment: .top, spacing: 12) {
                        Image(systemName: "link")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(Color(hex: "#1677FF"))
                            .frame(width: 28, height: 28)
                            .background(colorScheme == .dark ? Color(hex: "#262626") : Color.white, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        Text(rawUrl)
                            .font(.system(size: 13.5, design: .monospaced))
                            .lineSpacing(4)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 14)
                    .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(Color.primary.opacity(0.08), lineWidth: 0.75))

                    if let openURL = URL(string: normUrl) {
                        Button("在浏览器中打开") { NSWorkspace.shared.open(openURL) }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                    }
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 16)
            }
        } else if item.kind == .image {
            let natW = item.width.flatMap { $0 > 0 ? CGFloat($0) : nil }
            let natH = item.height.flatMap { $0 > 0 ? CGFloat($0) : nil }
            ZStack {
                DotGridBackground()
                AsyncDiskImage(
                    url: db.dataDir.appendingPathComponent(item.content),
                    fallbackSystemName: "photo",
                    fallbackFontSize: 32
                )
                .frame(maxWidth: natW ?? .infinity, maxHeight: min(360, natH ?? 360))
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .shadow(color: Color.black.opacity(0.14), radius: 8, y: 3)
                .padding(16)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if item.kind == .files {
            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(item.fileEntries) { entry in
                        FilePreviewRow(entry: entry, isRemoteUnready: item.isRemoteBlobUnready)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 8)
            }
        } else if state.rendered, let attributed = renderedRichText {
            AttributedTextView(attributed: attributed)
        } else {
            ScrollView {
                Text(plainText)
                    .font(.system(size: 16.5, weight: .regular))
                    .tracking(-0.2)
                    .lineSpacing(8)
                    .foregroundStyle(colorScheme == .dark ? Color(hex: "#F5F5F5") : Color(hex: "#171717"))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 22)
                    .padding(.top, 16)
                    .padding(.bottom, 12)
            }
        }
    }

    private var previewFooter: some View {
        HStack {
            Text(
                (item.isSensitive && redactSecrets)
                    ? "敏感内容已按隐私设置脱敏"
                    : PreviewLayoutHelper.footerMetaText(for: item, text: plainText)
            )
            Spacer()
        }
        .font(.system(size: 11.5, weight: .medium))
        .foregroundStyle(colorScheme == .dark ? Color(hex: "#737373") : Color(hex: "#A3A3A3"))
        .padding(.horizontal, 16)
        .frame(height: 28)
    }

    private var payload: StoredTextPayload? { db.fetchTextPayload(itemId: item.id) }
    private var plainText: String { payload?.plainText ?? item.content }
    private var renderedRichText: NSAttributedString? {
        guard item.kind == .text, let rich = payload?.richContent else { return nil }
        if item.subKind == .html, let data = rich.data(using: .utf8) {
            return try? NSAttributedString(
                data: data,
                options: [.documentType: NSAttributedString.DocumentType.html,
                          .characterEncoding: String.Encoding.utf8.rawValue],
                documentAttributes: nil
            )
        }
        if item.subKind == .rtf, let data = rich.data(using: .isoLatin1) ?? rich.data(using: .utf8) {
            return NSAttributedString(rtf: data, documentAttributes: nil)
        }
        return nil
    }
}

private struct FilePreviewRow: View {
    let entry: FileEntryInfo
    let isRemoteUnready: Bool
    @Environment(\.colorScheme) private var colorScheme

    private var sizeLabel: String {
        if entry.isDir { return "文件夹" }
        if entry.exists,
           let attrs = try? FileManager.default.attributesOfItem(atPath: entry.path),
           let size = attrs[.size] as? Int64 {
            return ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
        }
        return "文件"
    }

    var body: some View {
        let missingLocal = !entry.exists && !isRemoteUnready
        HStack(spacing: 8) {
            Image(nsImage: NSWorkspace.shared.icon(forFile: entry.path))
                .resizable()
                .frame(width: 24, height: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.name)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(colorScheme == .dark ? Color(hex: "#E5E5E5") : Color(hex: "#262626"))
                    .strikethrough(missingLocal)
                    .lineLimit(1)
                Text(isRemoteUnready ? "远端文件（未下载）" : (entry.exists ? entry.path : "原文件已移动或删除"))
                    .font(.system(size: 11))
                    .foregroundStyle(Color(hex: "#A3A3A3"))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 8)
            Text(sizeLabel)
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(Color(hex: "#A3A3A3"))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .frame(minHeight: 40)
        .opacity(missingLocal ? 0.5 : 1.0)
        .hoverHighlight(shape: RoundedRectangle(cornerRadius: 8, style: .continuous), opacity: 0.04)
        .help(isRemoteUnready ? entry.name : entry.path)
    }
}

struct AttributedTextView: NSViewRepresentable {
    let attributed: NSAttributedString
    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.borderType = .noBorder
        let text = NSTextView()
        text.isEditable = false
        text.isSelectable = true
        text.drawsBackground = false
        text.textContainerInset = NSSize(width: 12, height: 12)
        scroll.documentView = text
        return scroll
    }
    func updateNSView(_ scroll: NSScrollView, context: Context) {
        (scroll.documentView as? NSTextView)?.textStorage?.setAttributedString(attributed)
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

private final class DiskImageCache: @unchecked Sendable {
    static let shared = DiskImageCache()
    private let cache: NSCache<NSString, NSImage> = {
        let c = NSCache<NSString, NSImage>()
        c.countLimit = 256
        c.totalCostLimit = 64 * 1024 * 1024
        return c
    }()

    func image(for path: String) -> NSImage? {
        cache.object(forKey: path as NSString)
    }

    func store(_ image: NSImage, for path: String) {
        let cost = Int(image.size.width * image.size.height * 4)
        cache.setObject(image, forKey: path as NSString, cost: max(1, cost))
    }
}

@MainActor
private final class DiskImageLoader: ObservableObject {
    @Published var image: NSImage?
    private var loadedPath: String?
    private var task: Task<Void, Never>?

    func load(path: String) {
        if loadedPath == path, image != nil { return }
        loadedPath = path
        if let cached = DiskImageCache.shared.image(for: path) {
            image = cached
            return
        }
        image = nil
        task?.cancel()
        task = Task {
            let decoded: NSImage? = await Task.detached(priority: .userInitiated) {
                guard let img = NSImage(contentsOfFile: path) else { return nil }
                DiskImageCache.shared.store(img, for: path)
                return img
            }.value
            guard !Task.isCancelled, self.loadedPath == path else { return }
            self.image = decoded
        }
    }

    deinit {
        task?.cancel()
    }
}

struct AsyncDiskImage: View {
    let url: URL
    var fallbackSystemName: String = "photo"
    var fallbackTint: Color = .secondary
    var fallbackFontSize: CGFloat = 24
    @StateObject private var loader = DiskImageLoader()

    var body: some View {
        let current = loader.image ?? DiskImageCache.shared.image(for: url.path)
        Group {
            if let image = current {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFit()
            } else {
                Image(systemName: fallbackSystemName)
                    .font(.system(size: fallbackFontSize))
                    .foregroundStyle(fallbackTint)
            }
        }
        .onAppear { loader.load(path: url.path) }
        .onChange(of: url.path) { _, newPath in loader.load(path: newPath) }
    }
}

@MainActor
private final class CloudRecordImageState: ObservableObject {
    @Published var previewImageURL: URL?
    @Published var loadingImage = false
}

struct CloudRecordRowView: View {
    let record: DecryptedCloudRecord
    let redactSecrets: Bool
    @ObservedObject var sync: SyncEngine
    @StateObject private var imgState = CloudRecordImageState()

    private static let byteFormatter: ByteCountFormatter = {
        let f = ByteCountFormatter()
        f.countStyle = .file
        return f
    }()

    private var typeLabel: String {
        switch record.kind {
        case "image": return "图片"
        case "files": return "文件"
        default:
            switch record.subKind {
            case "html": return "富文本"
            case "rtf": return "RTF"
            case "url": return "链接"
            default: return "文本"
            }
        }
    }

    private var typeTint: Color {
        switch record.kind {
        case "image": return Color(hex: "#0EA5E9")
        case "files": return Color(hex: "#F59E0B")
        default:
            if record.subKind == "html" || record.subKind == "rtf" { return Color(hex: "#8B5CF6") }
            return Color(hex: "#16A34A")
        }
    }

    private var displayPreview: String {
        if record.isSensitive && redactSecrets {
            return "•••• 敏感内容已脱敏 ••••"
        }
        if !record.summary.isEmpty { return record.summary }
        if let name = record.fileName, !name.isEmpty { return name }
        return record.content
    }

    private var timeText: String {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        guard let date = iso.date(from: record.createdAt) else { return String(record.createdAt.prefix(16)) }
        let sec = Int(Date().timeIntervalSince(date))
        if sec < 60 { return "刚刚" }
        if sec < 3600 { return "\(sec / 60)分钟前" }
        if sec < 86400 { return "\(sec / 3600)小时前" }
        let fmt = DateFormatter()
        fmt.dateFormat = "MM-dd HH:mm"
        return fmt.string(from: date)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(typeLabel)
                    .font(.system(size: 10, weight: .semibold))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(typeTint.opacity(0.14), in: Capsule())
                    .foregroundStyle(typeTint)

                if record.isFavorite {
                    Image(systemName: "star.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(Color(hex: "#F59E0B"))
                }
                if record.isPinned {
                    Image(systemName: "pin.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(Color(hex: "#1677FF"))
                }
                if record.isSensitive {
                    Image(systemName: "lock.shield.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(.orange)
                }

                Spacer()
                Text("#\(record.seq) · \(timeText)")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.tertiary)
            }

            if record.kind == "image", !(record.isSensitive && redactSecrets) {
                HStack(spacing: 8) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(Color.primary.opacity(0.05))
                        if let url = imgState.previewImageURL {
                            AsyncDiskImage(url: url, fallbackSystemName: "photo", fallbackTint: .secondary, fallbackFontSize: 16)
                                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        } else if imgState.loadingImage {
                            ProgressView().controlSize(.mini)
                        } else {
                            Image(systemName: "photo")
                                .font(.system(size: 15))
                                .foregroundStyle(.secondary)
                        }
                    }
                    .frame(width: 48, height: 48)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(displayPreview)
                            .font(.system(size: 11.5))
                            .lineLimit(2)
                        if record.sizeBytes > 0 {
                            Text(Self.byteFormatter.string(fromByteCount: record.sizeBytes))
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .task(id: record.syncKey) {
                    guard imgState.previewImageURL == nil, record.imageBlobId != nil, record.imageBlobAvailable else { return }
                    imgState.loadingImage = true
                    imgState.previewImageURL = await sync.loadCloudRecordImagePreview(record)
                    imgState.loadingImage = false
                }
            } else {
                Text(displayPreview)
                    .font(.system(size: 11.5))
                    .foregroundStyle(record.isSensitive && redactSecrets ? .secondary : .primary)
                    .lineLimit(2)
            }

            if let note = record.note, !note.isEmpty {
                Text("备注：\(note)")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            HStack(spacing: 6) {
                Text(record.contentDeviceName.isEmpty ? "未知设备" : record.contentDeviceName)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                if record.sizeBytes > 0 && record.kind != "image" {
                    Text("· \(Self.byteFormatter.string(fromByteCount: record.sizeBytes))")
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(.tertiary)
                }
                if record.imageBlobId != nil && !record.imageBlobAvailable {
                    Text("· 原图未上传")
                        .font(.system(size: 10))
                        .foregroundStyle(.orange)
                }
                Spacer()
            }
        }
        .padding(8)
        .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
    }
}

/// 精致极细圆角渐变进度条（替代系统粗 ProgressView），带平滑缓动过渡。
private struct SleekTransferBar: View {
    let progress: Double
    var height: CGFloat = 3.5
    var onDark: Bool = false

    var body: some View {
        let clamped = max(0, min(1, progress))
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(onDark ? Color.white.opacity(0.22) : Color(hex: "#0A84FF").opacity(0.14))
                Capsule()
                    .fill(
                        LinearGradient(
                            colors: onDark
                                ? [Color(hex: "#38BDF8"), Color(hex: "#60A5FA")]
                                : [Color(hex: "#0A84FF"), Color(hex: "#38BDF8")],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                    )
                    .frame(width: max(clamped > 0 ? height : 0, geo.size.width * clamped))
                    .animation(.easeOut(duration: 0.22), value: clamped)
            }
        }
        .frame(height: height)
    }
}

/// 文件卡片底部内嵌的紧凑传输条：一行等宽元信息（方向 + 百分比 + 实时速率）+ 3.5pt 渐变细条。
private struct CardTransferInlineStrip: View {
    let label: String
    let isUpload: Bool
    let progress: Double
    let speedText: String?

    var body: some View {
        let pct = Int((max(0, min(1, progress)) * 100).rounded())
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                Image(systemName: isUpload ? "arrow.up.circle.fill" : "arrow.down.circle.fill")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Color(hex: "#0A84FF"))
                Text(label)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text(speedText.map { "\(pct)% · \($0)" } ?? "\(pct)%")
                    .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                    .foregroundStyle(Color(hex: "#0A84FF"))
                    .lineLimit(1)
            }
            SleekTransferBar(progress: progress, height: 3.5)
        }
        .padding(.top, 2)
    }
}

/// 图片卡片底部半透明深色毛玻璃传输浮条，不遮挡图片主体。
private struct CardTransferOverlayStrip: View {
    let label: String
    let isUpload: Bool
    let progress: Double
    let speedText: String?

    var body: some View {
        let pct = Int((max(0, min(1, progress)) * 100).rounded())
        VStack(alignment: .leading, spacing: 3.5) {
            HStack(spacing: 4) {
                Image(systemName: isUpload ? "arrow.up" : "arrow.down")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(Color(hex: "#38BDF8"))
                Text(label)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.white.opacity(0.92))
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text(speedText.map { "\(pct)% · \($0)" } ?? "\(pct)%")
                    .font(.system(size: 10, weight: .semibold).monospacedDigit())
                    .foregroundStyle(.white)
                    .lineLimit(1)
            }
            SleekTransferBar(progress: progress, height: 3, onDark: true)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5.5)
        .background(.black.opacity(0.62), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}
