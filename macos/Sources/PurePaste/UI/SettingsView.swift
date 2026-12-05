import AppKit
import CoreImage.CIFilterBuiltins
import SwiftUI
import UniformTypeIdentifiers

final class SettingsUIState: ObservableObject {
    @Published var section: SettingsView.SettingsSection = .general
    @Published var accessKeyInput: String = ""
    @Published var storageText: String = ""
    @Published var accessibilityTrusted: Bool = false
    @Published var newExcludedAppId: String = ""
    @Published var pairingCodeInput: String = ""
    @Published var pairingFeedback: String = ""
    @Published var copiedPairingCode: Bool = false
    @Published var rotationFeedback: String = ""
    @Published var hubTestFeedback: String = ""
    @Published var hubTesting: Bool = false
    @Published var cacheCleanupFeedback: String = ""
    @Published var cacheCleanupBusy: Bool = false
    @Published var pairingBusy: Bool = false
    @Published var showResetConfirmation: Bool = false
    var cameraScanner: CameraQRScanner?
}

/// 真实全局快捷键录制控件：点击进入录制态，捕获 NSEvent keyCode + 修饰键，绝不会把 Option+F 打成 ƒ。
struct ShortcutRecorderButton: NSViewRepresentable {
    @Binding var shortcut: String
    var onRecordingChange: ((Bool) -> Void)? = nil

    func makeNSView(context: Context) -> ShortcutRecorderNSButton {
        let btn = ShortcutRecorderNSButton()
        btn.onShortcutRecorded = { recorded in
            shortcut = recorded
        }
        btn.onRecordingChange = onRecordingChange
        btn.currentShortcut = shortcut
        return btn
    }

    func updateNSView(_ nsView: ShortcutRecorderNSButton, context: Context) {
        nsView.onRecordingChange = onRecordingChange
        if !nsView.isRecording {
            nsView.currentShortcut = shortcut
        }
    }
}

final class ShortcutRecorderNSButton: NSButton {
    var onShortcutRecorded: ((String) -> Void)?
    var onRecordingChange: ((Bool) -> Void)?
    var isRecording: Bool = false {
        didSet {
            refreshTitle()
            onRecordingChange?(isRecording)
        }
    }
    var currentShortcut: String = "" {
        didSet { refreshTitle() }
    }
    private var keyMonitor: Any?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        bezelStyle = .rounded
        font = .monospacedSystemFont(ofSize: 12, weight: .medium)
        target = self
        action = #selector(toggleRecording)
        refreshTitle()
    }

    required init?(coder: NSCoder) { fatalError() }

    private func refreshTitle() {
        title = isRecording ? "请按下快捷键 (Esc取消)" : ShortcutCodec.displayLabel(currentShortcut)
    }

    @objc private func toggleRecording() {
        if isRecording {
            stopRecording()
        } else {
            startRecording()
        }
    }

    private func startRecording() {
        isRecording = true
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            if event.keyCode == 53 { // Esc 取消录制
                self.stopRecording()
                return nil
            }
            if event.keyCode == 51 && event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty {
                // 单独按退格清空快捷键
                self.currentShortcut = ""
                self.onShortcutRecorded?("")
                self.stopRecording()
                return nil
            }
            if let encoded = ShortcutCodec.encode(event: event) {
                self.currentShortcut = encoded
                self.onShortcutRecorded?(encoded)
                self.stopRecording()
                return nil
            }
            return nil
        }
    }

    private func stopRecording() {
        isRecording = false
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
    }

    isolated deinit {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
    }
}

/// macOS 原生偏好设置窗口视图（完整覆盖全部设置项与真实控件）。
public struct SettingsView: View {
    @ObservedObject var vm: AppViewModel
    @StateObject private var ui = SettingsUIState()
    @ObservedObject private var updater: UpdateClient
    @StateObject private var localNetworkProbe = LocalNetworkPermissionProbe()

    enum SettingsSection: String, CaseIterable, Identifiable {
        case general = "通用与快捷键"
        case capture = "采集与隐私"
        case content = "内容与交互"
        case window = "窗口与历史"
        case sync = "多端同步"
        case update = "更新与关于"
        var id: String { rawValue }
        var icon: String {
            switch self {
            case .general: return "gearshape"
            case .capture: return "shield.lefthalf.filled"
            case .content: return "doc.on.clipboard"
            case .window: return "macwindow"
            case .sync: return "arrow.triangle.2.circlepath"
            case .update: return "info.circle"
            }
        }
    }

    public init(vm: AppViewModel) {
        self.vm = vm
        self.updater = vm.updater
    }

    public var body: some View {
        NavigationSplitView {
            List(SettingsSection.allCases, selection: $ui.section) { s in
                Label(s.rawValue, systemImage: s.icon).tag(s)
            }
            .listStyle(.sidebar)
            .frame(minWidth: 165)
        } detail: {
            Form {
                switch ui.section {
                case .general: generalForm
                case .capture: captureForm
                case .content: contentForm
                case .window: windowAndHistoryForm
                case .sync: syncForm
                case .update: updateForm
                }
            }
            .formStyle(.grouped)
            .onChange(of: vm.settings) { _, _ in vm.saveSettings() }
            .onAppear {
                ui.accessKeyInput = vm.sync.currentHubToken()
                ui.accessibilityTrusted = FloatingPanelController.isAccessibilityTrusted()
                localNetworkProbe.refresh()
                refreshStorage()
            }
            .alert("重置偏好设置", isPresented: $ui.showResetConfirmation) {
                Button("取消", role: .cancel) {}
                Button("重置", role: .destructive) {
                    var defaults = AppSettings()
                    defaults.onboardingCompleted = true
                    vm.settings = defaults
                    vm.saveSettings()
                }
            } message: {
                Text("仅恢复偏好设置，不删除剪贴板历史、同步收据或密钥。")
            }
        }
    }

    @ViewBuilder private var generalForm: some View {
        Section("系统集成与权限") {
            Toggle("开机自动启动", isOn: $vm.settings.autoStart)
            Toggle("显示菜单栏托盘图标", isOn: $vm.settings.trayIcon)
            Toggle("显示 Dock 图标", isOn: $vm.settings.dockIcon)
            HStack {
                Text("辅助功能权限（模拟粘贴必需）")
                Spacer()
                Text(ui.accessibilityTrusted ? "已授权" : "未授权")
                    .foregroundStyle(ui.accessibilityTrusted ? .green : .orange)
                    .font(.caption)
                Button("前往设置") {
                    FloatingPanelController.openAccessibilitySettings()
                }
                Button("刷新") {
                    ui.accessibilityTrusted = FloatingPanelController.isAccessibilityTrusted()
                }
            }
            HStack {
                Text("本地网络权限")
                Spacer()
                Text(localNetworkProbe.status.title)
                    .font(.caption)
                    .foregroundStyle(localNetworkProbe.status.granted ? .green : .orange)
                Button("刷新") { localNetworkProbe.refresh() }
                Button("前往设置") { localNetworkProbe.openSystemSettings() }
            }
        }
        Section("全局快捷键（点击按钮后按下组合键录制，退格清空）") {
            HStack {
                Text("唤起剪贴板窗口")
                Spacer()
                ShortcutRecorderButton(shortcut: $vm.settings.openClipboardShortcut) { recording in
                    if recording {
                        vm.panelController.suspendHotKeys()
                    } else {
                        vm.panelController.registerHotKeys(
                            clipboard: vm.settings.openClipboardShortcut,
                            preference: vm.settings.openPreferenceShortcut
                        )
                    }
                }
                .frame(width: 170, height: 26)
            }
            HStack {
                Text("打开偏好设置")
                Spacer()
                ShortcutRecorderButton(shortcut: $vm.settings.openPreferenceShortcut) { recording in
                    if recording {
                        vm.panelController.suspendHotKeys()
                    } else {
                        vm.panelController.registerHotKeys(
                            clipboard: vm.settings.openClipboardShortcut,
                            preference: vm.settings.openPreferenceShortcut
                        )
                    }
                }
                .frame(width: 170, height: 26)
            }
        }
        Section("数据、日志与偏好") {
            HStack {
                Button("打开数据目录") { NSWorkspace.shared.open(vm.db.dataDir) }
                Button("打开日志目录") {
                    let url = vm.db.dataDir.appendingPathComponent("logs", isDirectory: true)
                    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
                    NSWorkspace.shared.open(url)
                }
                Button("重新打开首次引导") {
                    vm.panelController.openOnboardingWindow(rootView: OnboardingView(vm: vm))
                }
                Button("重置偏好设置…", role: .destructive) { ui.showResetConfirmation = true }
            }
        }
    }

    @ViewBuilder private var captureForm: some View {
        Section("采集类型") {
            Toggle("纯文本", isOn: $vm.settings.captureText)
            Toggle("HTML 富文本", isOn: $vm.settings.captureHtml)
            Toggle("RTF 富文本", isOn: $vm.settings.captureRtf)
            Toggle("图片", isOn: $vm.settings.captureImage)
            Toggle("文件", isOn: $vm.settings.captureFiles)
            Stepper("文本最大收录：\(vm.settings.maxTextMB == 0 ? "不限" : "\(vm.settings.maxTextMB) MB")", value: $vm.settings.maxTextMB, in: 0...100)
            Stepper("图片最大收录：\(vm.settings.maxImageMB == 0 ? "不限" : "\(vm.settings.maxImageMB) MB")", value: $vm.settings.maxImageMB, in: 0...500, step: 10)
        }
        Section("采集优先级（同一剪贴板含多种表示时按此顺序选择）") {
            ForEach(Array(vm.settings.captureOrder.enumerated()), id: \.element) { index, kind in
                HStack {
                    Text("\(index + 1). \(kind.title)")
                    Spacer()
                    Button { moveCaptureKind(from: index, offset: -1) } label: { Image(systemName: "chevron.up") }
                        .disabled(index == 0)
                    Button { moveCaptureKind(from: index, offset: 1) } label: { Image(systemName: "chevron.down") }
                        .disabled(index == vm.settings.captureOrder.count - 1)
                }
            }
        }
        Section("隐私与密码管理器保护") {
            Toggle("收录高置信密钥 / 敏感内容", isOn: $vm.settings.collectSecrets)
            Toggle("敏感内容脱敏展示", isOn: $vm.settings.redactSecrets)
        }
        Section("排除来源应用（Bundle ID）") {
            ForEach(vm.settings.excludedAppIds, id: \.self) { appId in
                HStack {
                    Text(appId).font(.system(size: 12, design: .monospaced))
                    Spacer()
                    Button("移除") {
                        vm.settings.excludedAppIds.removeAll { $0 == appId }
                    }
                    .font(.caption)
                }
            }
            HStack {
                TextField("添加 Bundle ID（如 com.1password.1password）", text: $ui.newExcludedAppId)
                Button("添加") {
                    let trimmed = ui.newExcludedAppId.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty && !vm.settings.excludedAppIds.contains(trimmed) {
                        vm.settings.excludedAppIds.append(trimmed)
                        ui.newExcludedAppId = ""
                    }
                }
                Button("选择应用…") { chooseExcludedApplications() }
            }
        }
    }

    @ViewBuilder private var contentForm: some View {
        Section("点击与粘贴") {
            Picker("卡片点击动作", selection: $vm.settings.autoPaste) {
                ForEach(AutoPasteMode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            Picker("中键点击动作", selection: $vm.settings.middleClick) {
                ForEach(MiddleClickAction.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            Toggle("复制时去除格式", isOn: $vm.settings.copyPlain)
            Toggle("复制后自动隐藏窗口", isOn: $vm.settings.copyThenHideWindow)
            Toggle("粘贴时去除格式", isOn: $vm.settings.pastePlain)
            Toggle("文件默认粘贴为路径", isOn: $vm.settings.pasteFilesAsPath)
            Toggle("自动收藏新复制条目", isOn: $vm.settings.autoFavorite)
            Toggle("复用历史时刷新时间与计数", isOn: $vm.settings.updateOnReuse)
            Toggle("复制音效", isOn: $vm.settings.copySound)
        }
        Section("预览与列表显示") {
            Toggle("悬停预览", isOn: $vm.settings.hoverPreview)
            Picker("悬停延迟", selection: $vm.settings.hoverDelayMs) {
                Text("300 毫秒").tag(300)
                Text("500 毫秒").tag(500)
                Text("1000 毫秒").tag(1_000)
            }
            .disabled(!vm.settings.hoverPreview)
            Toggle("空格键快速预览", isOn: $vm.settings.spacePreview)
            Toggle("备注卡片悬停显示原文", isOn: $vm.settings.showOriginalPreview)
            Toggle("卡片快捷动作常驻显示", isOn: $vm.settings.alwaysShowItemActions)
            Stepper("文件卡片显示上限：\(vm.settings.fileMaxCount) 条", value: $vm.settings.fileMaxCount, in: 1...5)
        }
        Section("删除保护") {
            Toggle("删除普通条目需确认", isOn: $vm.settings.deleteConfirm)
            Toggle("允许删除收藏条目", isOn: $vm.settings.deleteFavoriteItems)
            Toggle("删除收藏条目需确认", isOn: $vm.settings.deleteFavoriteConfirm)
            Toggle("收藏项仅在收藏分组内可删除", isOn: $vm.settings.deleteFavoriteItemsOnlyInFavoriteGroup)
            Toggle("允许删除置顶条目", isOn: $vm.settings.deletePinnedItems)
            Toggle("删除置顶条目需确认", isOn: $vm.settings.deletePinnedConfirm)
        }
        Section("卡片快捷动作（启用并调整显示顺序）") {
            ForEach(Array(vm.settings.itemActionOrder.enumerated()), id: \.element) { index, action in
                HStack {
                    Toggle(action.rawValue, isOn: Binding(
                        get: { vm.settings.enabledItemActions.contains(action) },
                        set: { enabled in
                            if enabled {
                                if !vm.settings.enabledItemActions.contains(action) { vm.settings.enabledItemActions.append(action) }
                            } else { vm.settings.enabledItemActions.removeAll { $0 == action } }
                        }
                    ))
                    Spacer()
                    Button { moveAction(from: index, offset: -1) } label: { Image(systemName: "chevron.up") }
                        .disabled(index == 0)
                    Button { moveAction(from: index, offset: 1) } label: { Image(systemName: "chevron.down") }
                        .disabled(index == vm.settings.itemActionOrder.count - 1)
                }
            }
        }
    }

    @ViewBuilder private var windowAndHistoryForm: some View {
        Section("窗口与搜索") {
            Picker("窗口弹出位置", selection: $vm.settings.windowPosition) {
                ForEach(WindowPositionMode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            Toggle("打开窗口自动滚回顶部", isOn: $vm.settings.scrollToTopOnOpen)
            Toggle("打开窗口自动聚焦搜索框", isOn: $vm.settings.searchDefaultFocus)
            Toggle("隐藏窗口时清空搜索词", isOn: $vm.settings.searchClearOnHide)
            Picker("默认排序", selection: $vm.settings.defaultSort) {
                ForEach(ClipboardSort.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            Picker("打开时范围", selection: $vm.settings.selectRangeOnOpen) {
                ForEach(WindowOpenRangeSelection.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            Picker("打开时分类", selection: $vm.settings.selectCategoryOnOpen) {
                ForEach(WindowOpenCategorySelection.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .disabled(vm.settings.selectRangeOnOpen == .favorite)
            Picker("打开时画板", selection: $vm.settings.selectGroupOnOpen) {
                Text("保持上次画板").tag("preserve")
                Text("不指定画板").tag("all")
                ForEach(vm.groups.filter { !$0.isHidden }) { group in Text(group.name).tag(group.id) }
            }
            .disabled(vm.settings.selectRangeOnOpen == .favorite)
        }
        Section("历史保留与存储") {
            Picker("保留单位", selection: $vm.settings.retention.unit) {
                ForEach(RetentionUnit.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            if vm.settings.retention.unit != .forever {
                Stepper("保留时长：\(vm.settings.retention.value) \(vm.settings.retention.unit.title)", value: $vm.settings.retention.value, in: 1...1000)
            }
            Stepper("最大条数：\(vm.settings.maxCount == 0 ? "不限" : "\(vm.settings.maxCount) 条")", value: $vm.settings.maxCount, in: 0...50000, step: 500)
            Stepper("最大存储：\(vm.settings.maxStorageMB == 0 ? "不限" : "\(vm.settings.maxStorageMB) MB")", value: $vm.settings.maxStorageMB, in: 0...102400, step: 256)
            Stepper("达到上限的 \(vm.settings.storageCleanupTriggerPercent)% 时触发清理", value: $vm.settings.storageCleanupTriggerPercent, in: 50...100)
            Stepper(
                "清理目标：降至上限的 \(vm.settings.storageCleanupTargetPercent)%",
                value: $vm.settings.storageCleanupTargetPercent,
                in: 10...max(10, vm.settings.storageCleanupTriggerPercent - 1)
            )
            Stepper("存储检查最短间隔：\(vm.settings.storageCheckMinIntervalMinutes) 分钟", value: $vm.settings.storageCheckMinIntervalMinutes, in: 1...1440)
            Stepper("无新采集时兜底检查周期：\(vm.settings.storageFallbackIntervalMinutes) 分钟", value: $vm.settings.storageFallbackIntervalMinutes, in: 5...10080, step: 5)
            HStack {
                Text("本地占用：\(ui.storageText)")
                Spacer()
                Button("立即清理过期") {
                    _ = vm.db.runCleanup(settings: vm.settings)
                    vm.reloadItems()
                    refreshStorage()
                }
                Button("清理可再生成缓存") {
                    ui.cacheCleanupBusy = true
                    Task {
                        let result = await vm.sync.clearRegenerableCaches()
                        refreshStorage(result)
                        ui.cacheCleanupFeedback = "已清理缩略图与应用图标缓存；原图、文件和数据库未删除"
                        ui.cacheCleanupBusy = false
                        vm.reloadItems()
                    }
                }
                .disabled(ui.cacheCleanupBusy)
            }
            if !ui.cacheCleanupFeedback.isEmpty {
                Text(ui.cacheCleanupFeedback).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder private var syncForm: some View {
        Section("同步总控（纯局域网可不填 Hub）") {
            Toggle("启用多端同步", isOn: $vm.settings.syncEnabled)
            Toggle("启用局域网直连与 mDNS 自动发现", isOn: $vm.settings.lanEnabled)
            Toggle("启用自建 Go Hub（跨公网与离线中转）", isOn: $vm.settings.cloudEnabled)
            Toggle("收到远端内容自动写回剪贴板", isOn: $vm.settings.autoWriteClipboard)
            Toggle("允许同步敏感内容", isOn: $vm.settings.syncSensitive)
            HStack {
                Text("当前状态")
                Spacer()
                Text(vm.sync.lanStatusText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.trailing)
            }
        }

        if let incoming = vm.sync.incomingPairRequest {
            Section("收到局域网加入申请") {
                VStack(alignment: .leading, spacing: 8) {
                    Text("「\(incoming.deviceName)」（\(incoming.platform)）请求加入本同步空间")
                        .font(.subheadline.weight(.medium))
                    HStack {
                        Text("请核对双方 6 位比对码：")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(incoming.comparisonCode)
                            .font(.system(size: 18, weight: .bold, design: .monospaced))
                            .foregroundStyle(.blue)
                    }
                    HStack(spacing: 10) {
                        Button("同意加入") { vm.sync.approveIncomingPairRequest() }
                            .buttonStyle(.borderedProminent)
                        Button("拒绝", role: .destructive) { vm.sync.rejectIncomingPairRequest() }
                    }
                }
                .padding(.vertical, 4)
            }
        }

        Section("局域网自动发现（附近设备）") {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("扫描当前局域网内的 PurePaste 设备（_purepaste._tcp）")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text("仅扫描当前局域网，不经过云端，也不会自动加入未配对空间")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
                Spacer()
                Button(vm.sync.lanScanning ? "扫描中..." : "重新扫描") {
                    vm.sync.refreshNearbyDevices()
                }
            }

            if vm.sync.nearbyDevices.isEmpty {
                Text(vm.sync.lanScanning ? "正在扫描局域网设备..." : "暂未发现附近设备（请确保另一台设备在同一局域网且已开启 PurePaste 局域网同步）")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(vm.sync.nearbyDevices) { dev in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(dev.deviceName).font(.subheadline)
                            Text("\(dev.platform) · 端口 \(dev.port)\(dev.isSameSpace ? " · 同空间已直连" : " · 其他同步空间")")
                                .font(.caption)
                                .foregroundStyle(dev.isSameSpace ? .green : .secondary)
                        }
                        Spacer()
                        if dev.isSameSpace {
                            Text("已配对")
                                .font(.caption)
                                .foregroundStyle(.green)
                        } else {
                            Button("切换并加入") {
                                vm.sync.requestJoinNearbyDevice(dev, replaceExistingSpace: true)
                            }
                            .disabled(vm.sync.joinAttempt?.state == "pending")
                        }
                    }
                }
            }

            if let attempt = vm.sync.joinAttempt {
                VStack(alignment: .leading, spacing: 6) {
                    Text("正在向「\(attempt.targetDeviceName)」申请加入，请在对方设备核对比对码：")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(attempt.comparisonCode)
                        .font(.system(size: 22, weight: .bold, design: .monospaced))
                    Text(attempt.state == "pending" ? "正在建立安全会话..." : (attempt.state == "awaiting_confirmation" ? "请核对本机与对方显示的比对码" : (attempt.state == "approved" ? "已成功加入该同步空间" : (attempt.lastError ?? "加入未完成"))))
                        .font(.caption)
                        .foregroundStyle(attempt.state == "approved" ? .green : ((attempt.state == "pending" || attempt.state == "awaiting_confirmation") ? .secondary : .red))
                    if attempt.state == "awaiting_confirmation" {
                        HStack {
                            Button("比对码一致，继续") { vm.sync.confirmJoinAttempt(true) }
                                .buttonStyle(.borderedProminent)
                            Button("不一致，取消", role: .destructive) { vm.sync.confirmJoinAttempt(false) }
                        }
                    } else if attempt.state == "space_conflict" {
                        HStack {
                            Button("保留本地历史并切换加入") { vm.sync.confirmPendingSpaceSwitch() }
                                .buttonStyle(.borderedProminent)
                            Button("取消") { vm.sync.cancelPendingSpaceSwitch() }
                        }
                    }
                }
                .padding(.vertical, 4)
            }
        }
        .onAppear {
            vm.sync.refreshNearbyDevices()
        }

        Section("已配对同空间局域网设备") {
            let paired = vm.sync.pairedDevices(includeRevoked: true)
            if paired.isEmpty {
                Text("暂无已配对设备")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(paired, id: \.deviceId) { peer in
                    HStack {
                        let online = vm.sync.lanPeers.contains { $0.deviceId == peer.deviceId }
                        Circle().fill(peer.revokedAt != nil ? .red : (online ? .green : .secondary)).frame(width: 8, height: 8)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(peer.deviceName).font(.subheadline)
                            Text("\(peer.platform) · \(peer.revokedAt != nil ? "已撤销" : (online ? "局域网在线" : "离线"))")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if peer.revokedAt == nil {
                            Button("重连") { vm.sync.reconnectPeer(peer.deviceId) }.font(.caption)
                            Button("撤销移除", role: .destructive) {
                                do { try vm.sync.revokePeer(peer.deviceId); ui.rotationFeedback = "已撤销 \(peer.deviceName)，建议立即轮换安全密钥" }
                                catch { ui.rotationFeedback = error.localizedDescription }
                            }.font(.caption)
                        } else {
                            Button("重新批准") {
                                do { try vm.sync.restorePeer(peer.deviceId) }
                                catch { ui.rotationFeedback = "请先让该设备出现在附近列表，再重新批准" }
                            }.font(.caption)
                        }
                    }
                }
            }
        }

        Section("安全密钥轮换") {
            Text("新密钥只会经固定 SPKI 与旧 epoch HMAC 认证的局域网会话分发。未在线设备轮换后必须重新配对。")
                .font(.caption).foregroundStyle(.secondary)
            Button("轮换 group key / key epoch", role: .destructive) {
                ui.rotationFeedback = "正在向已授权设备分发新密钥…"
                Task {
                    do { ui.rotationFeedback = try await vm.sync.prepareKeyRotation().summary }
                    catch { ui.rotationFeedback = "轮换失败：\(error.localizedDescription)" }
                }
            }
            if !ui.rotationFeedback.isEmpty {
                Text(ui.rotationFeedback).font(.caption).textSelection(.enabled)
                    .foregroundStyle(ui.rotationFeedback.contains("失败") ? .red : .secondary)
            }
        }

        Section("大文件自动传输（纯局域网与 Hub 共用）") {
            Stepper("自动上传阈值：\(vm.settings.autoUploadMaxMB) MB", value: $vm.settings.autoUploadMaxMB, in: 0...500, step: 5)
            Stepper("自动下载阈值：\(vm.settings.autoDownloadMaxMB) MB", value: $vm.settings.autoDownloadMaxMB, in: 0...1000, step: 10)
            Text("设为 0 表示不自动传输，手动触发仍可使用局域网满速传输。")
                .font(.caption2).foregroundStyle(.secondary)
        }

        if vm.settings.cloudEnabled {
            Section("Go Hub 连接配置") {
                TextField("Hub 地址", text: $vm.settings.hubUrl)
                TextField("访问凭证（回车保存至 Keychain）", text: $ui.accessKeyInput)
                    .onSubmit {
                        vm.sync.updateHubToken(ui.accessKeyInput)
                        vm.sync.reconnectNow()
                    }
                HStack {
                    Button(ui.hubTesting ? "正在测试…" : "测试 Hub 连接") {
                        vm.sync.updateHubToken(ui.accessKeyInput)
                        ui.hubTesting = true
                        ui.hubTestFeedback = "正在校验 Hub Protocol v2，并验证当前空间凭证…"
                        Task {
                            do {
                                let result = try await vm.sync.testHubCredentials()
                                let health = result.health
                                let formatter = ByteCountFormatter()
                                let used = health.spaceStats.map { formatter.string(fromByteCount: $0.usedBytes) } ?? "未知"
                                ui.hubTestFeedback = "当前空间凭证连接成功：Protocol v\(health.protocolVersion) · TLS ≥ \(health.tlsMin) · 已登记设备 \(result.devices.devices.count) 台 · 当前空间占用 \(used) · 配额 \(formatter.string(fromByteCount: health.quota.maxBytes))"
                            } catch {
                                ui.hubTestFeedback = "连接失败：\(error.localizedDescription)"
                            }
                            ui.hubTesting = false
                        }
                    }
                    .disabled(ui.hubTesting || vm.settings.hubUrl.isEmpty || ui.accessKeyInput.isEmpty)
                    if ui.hubTesting { ProgressView().controlSize(.small) }
                }
                if !ui.hubTestFeedback.isEmpty {
                    Text(ui.hubTestFeedback)
                        .font(.caption)
                        .foregroundStyle(ui.hubTestFeedback.hasPrefix("当前空间凭证连接成功") ? .green : .secondary)
                        .textSelection(.enabled)
                }
            }
        }

        Section("二维码与配对码（空间 #\(vm.sync.currentSpaceIdShort())）") {
            if let qr = generateQrImage(from: vm.sync.pairingQrPayload()) {
                HStack(alignment: .top, spacing: 14) {
                    Image(nsImage: qr).interpolation(.none).resizable().frame(width: 140, height: 140)
                    VStack(alignment: .leading, spacing: 8) {
                        Text("其他设备扫码或粘贴配对码即可加入本空间").font(.subheadline)
                        Text("本机局域网端口：\(vm.sync.localLanPort)").font(.caption).foregroundStyle(.secondary)
                        HStack(spacing: 8) {
                            Button(ui.copiedPairingCode ? "已复制配对码" : "复制配对码") {
                                let pb = NSPasteboard.general
                                pb.clearContents()
                                pb.setString(vm.sync.pairingQrPayload(), forType: .string)
                                ui.copiedPairingCode = true
                                DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                                    ui.copiedPairingCode = false
                                }
                            }
                            Button("立即重新连接") { vm.sync.reconnectNow() }
                        }
                    }
                }
            }
            HStack {
                TextField("粘贴另一台设备的配对码以加入空间", text: $ui.pairingCodeInput)
                Button("导入加入") {
                    ui.pairingBusy = true
                    Task {
                        do {
                            try await vm.sync.importPairingPayload(ui.pairingCodeInput)
                            ui.pairingCodeInput = ""
                            ui.pairingFeedback = "配对码已验证，请确认是否切换同步空间；本地历史会保留"
                        } catch { ui.pairingFeedback = error.localizedDescription }
                        ui.pairingBusy = false
                    }
                }
                .disabled(ui.pairingBusy || ui.pairingCodeInput.isEmpty)
            }
            HStack {
                Button("从剪贴板读取") { importPairingCodeFromPasteboard() }
                Button("从二维码图片读取…") { importPairingCodeFromImage() }
                Button("使用摄像头扫码…") { importPairingCodeFromCamera() }
            }
            if !ui.pairingFeedback.isEmpty {
                Text(ui.pairingFeedback)
                    .font(.caption)
                    .foregroundStyle(ui.pairingFeedback.contains("已加入") ? .green : .red)
            }
        }
    }

    @ViewBuilder private var updateForm: some View {
        Section("软件更新（下载安装包后直接打开 .dmg）") {
            Toggle("自动检查更新", isOn: $vm.settings.autoCheckUpdate)
            Toggle("接收测试版本", isOn: $vm.settings.includeBeta)
            Picker("检查频率", selection: $vm.settings.updateFrequency) {
                Text("每天").tag(UpdateFrequency.daily)
                Text("每周").tag(UpdateFrequency.weekly)
                Text("每月").tag(UpdateFrequency.monthly)
            }
            TextField("v2 更新清单 HTTPS 地址", text: $vm.settings.updateManifestURL)
            HStack {
                Button("立即检查") {
                    Task {
                        await updater.check(
                            manifestURL: vm.settings.updateManifestURL,
                            currentVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0.0",
                            includeBeta: vm.settings.includeBeta,
                            skippedVersion: vm.settings.skippedVersion
                        )
                    }
                }
                .disabled(updater.busy || vm.settings.updateManifestURL.isEmpty)
                if updater.available != nil {
                    Button("下载、校验并打开 .dmg") { Task { await updater.downloadAndOpen() } }
                        .buttonStyle(.borderedProminent)
                        .disabled(updater.busy)
                    Button("跳过此版本") {
                        vm.settings.skippedVersion = updater.available?.version ?? ""
                        updater.applySkippedVersion(vm.settings.skippedVersion)
                    }
                }
                if updater.busy { ProgressView().controlSize(.small) }
            }
            Text(updater.status).font(.caption).foregroundStyle(.secondary)
            if let notes = updater.available?.notes, !notes.isEmpty {
                Text(notes).font(.caption).textSelection(.enabled)
            }
            Text("当前版本：\(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "开发版") · Apple Silicon")
                .foregroundStyle(.secondary)
            Text("客户端强制校验 manifest v2、HTTPS、arm64、文件名、大小（若提供）与 SHA-256；失败的临时文件不会复用。")
                .font(.caption2).foregroundStyle(.tertiary)
            if !vm.settings.skippedVersion.isEmpty {
                HStack {
                    Text("已跳过版本：\(vm.settings.skippedVersion)").font(.caption)
                    Button("取消跳过") { vm.settings.skippedVersion = "" }.font(.caption)
                }
            }
        }
    }

    private func refreshStorage(_ breakdown: StorageBreakdown? = nil) {
        let detail = breakdown ?? vm.db.storageBreakdown()
        let fmt = ByteCountFormatter()
        ui.storageText = [
            "数据库 \(fmt.string(fromByteCount: detail.databaseBytes))",
            "图片 \(fmt.string(fromByteCount: detail.imageBytes))",
            "缩略图 \(fmt.string(fromByteCount: detail.thumbnailBytes))",
            "文件缓存 \(fmt.string(fromByteCount: detail.fileCacheBytes))",
            "应用图标 \(fmt.string(fromByteCount: detail.appIconBytes))"
        ].joined(separator: " · ")
    }

    private func moveAction(from index: Int, offset: Int) {
        let target = index + offset
        guard vm.settings.itemActionOrder.indices.contains(index),
              vm.settings.itemActionOrder.indices.contains(target) else { return }
        vm.settings.itemActionOrder.swapAt(index, target)
    }

    private func moveCaptureKind(from index: Int, offset: Int) {
        let target = index + offset
        guard vm.settings.captureOrder.indices.contains(index),
              vm.settings.captureOrder.indices.contains(target) else { return }
        vm.settings.captureOrder.swapAt(index, target)
    }

    private func generateQrImage(from text: String) -> NSImage? {
        guard !text.isEmpty else { return nil }
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        guard let output = filter.outputImage else { return nil }
        let rep = NSCIImageRep(ciImage: output.transformed(by: CGAffineTransform(scaleX: 6, y: 6)))
        let img = NSImage(size: rep.size)
        img.addRepresentation(rep)
        return img
    }

    private func chooseExcludedApplications() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.allowsMultipleSelection = true
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        guard panel.runModal() == .OK else { return }
        for url in panel.urls {
            guard let id = Bundle(url: url)?.bundleIdentifier,
                  !vm.settings.excludedAppIds.contains(id) else { continue }
            vm.settings.excludedAppIds.append(id)
        }
    }

    private func importPairingCodeFromPasteboard() {
        let pasteboard = NSPasteboard.general
        if let text = pasteboard.string(forType: .string), !text.isEmpty {
            ui.pairingCodeInput = text
            ui.pairingFeedback = "已从剪贴板读取配对码"
            return
        }
        if let data = pasteboard.data(forType: .png) ?? pasteboard.data(forType: .tiff),
           let code = decodeQRCode(data: data) {
            ui.pairingCodeInput = code
            ui.pairingFeedback = "已从剪贴板二维码读取配对码"
        } else {
            ui.pairingFeedback = "剪贴板中没有可解析的配对码或二维码"
        }
    }

    private func importPairingCodeFromImage() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        guard panel.runModal() == .OK, let url = panel.url,
              let data = try? Data(contentsOf: url), let code = decodeQRCode(data: data) else {
            ui.pairingFeedback = "未能从所选图片解析二维码"
            return
        }
        ui.pairingCodeInput = code
        ui.pairingFeedback = "二维码解析成功"
    }

    private func importPairingCodeFromCamera() {
        let scanner = CameraQRScanner()
        ui.cameraScanner = scanner
        ui.pairingFeedback = "正在申请摄像头权限…"
        scanner.start { result in
            ui.cameraScanner = nil
            switch result {
            case .success(let code):
                ui.pairingCodeInput = code
                ui.pairingFeedback = "摄像头二维码解析成功"
            case .failure(let error):
                ui.pairingFeedback = error.localizedDescription
            }
        }
    }

    private func decodeQRCode(data: Data) -> String? {
        guard let image = CIImage(data: data),
              let detector = CIDetector(
                ofType: CIDetectorTypeQRCode,
                context: CIContext(),
                options: [CIDetectorAccuracy: CIDetectorAccuracyHigh]
              ) else { return nil }
        return detector.features(in: image).compactMap { ($0 as? CIQRCodeFeature)?.messageString }.first
    }
}
