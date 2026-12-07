import AppKit
import CoreImage.CIFilterBuiltins
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class SettingsUIState: ObservableObject {
    @Published var spaceNameInput: String = ""
    @Published var deviceNameInput: String = ""
    @Published var hubUrlInput: String = ""
    @Published var hubCertPinInput: String = ""
    @Published var updateManifestURLInput: String = ""
    @Published var accessKeyInput: String = ""
    @Published var copiedSpaceId: Bool = false
    @Published var copiedHubToken: Bool = false
    @Published var storageDetail: StorageBreakdown?
    @Published var accessibilityTrusted: Bool = false
    @Published var fullDiskAccessGranted: Bool = false
    @Published var newExcludedAppId: String = ""
    @Published var peerActionFeedback: String = ""
    @Published var peerActionIsError: Bool = false
    @Published var rotationFeedback: String = ""
    @Published var rotationBusy: Bool = false
    @Published var leaveSpaceFeedback: String = ""
    @Published var leaveSpaceBusy: Bool = false
    @Published var hubTestFeedback: String = ""
    @Published var hubTesting: Bool = false
    @Published var cacheCleanupFeedback: String = ""
    @Published var cacheCleanupBusy: Bool = false
    @Published var showResetConfirmation: Bool = false
    @Published var showGroupManager: Bool = false
    @Published var showPairingSheet: Bool = false
    @Published var pairingSheetTab: PairingSheetTab = .showQR
    @Published var showCloudInspectorSheet: Bool = false
    @Published var showKeyRotationConfirmation: Bool = false
    @Published var showLeaveSpaceConfirmation: Bool = false
    @Published var showResetCloudSpaceConfirmation: Bool = false
    @Published var resetCloudSpaceBusy: Bool = false
    @Published var resetCloudSpaceFeedback: String = ""
    @Published var advancedCleanupExpanded: Bool = false
    @Published var advancedUpdateSourceExpanded: Bool = false
}

enum PairingSheetTab: Int, Hashable {
    case showQR = 0
    case join = 1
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
        title = isRecording ? "按下快捷键 (Esc取消)" : ShortcutCodec.displayLabel(currentShortcut)
        contentTintColor = isRecording ? .controlAccentColor : nil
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
            if event.keyCode == 53 {
                self.stopRecording()
                return nil
            }
            if event.keyCode == 51 && event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty {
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

// MARK: - Native macOS 26 System Settings Helpers

struct SettingsBadgeIcon: View {
    let systemName: String
    let color: Color
    var size: CGFloat = 22

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.27, style: .continuous)
                .fill(color.gradient)
            Image(systemName: systemName)
                .font(.system(size: size * 0.54, weight: .semibold))
                .foregroundStyle(.white)
        }
        .frame(width: size, height: size)
    }
}

struct StatusPill: View {
    let text: String
    let color: Color

    var body: some View {
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text(text)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(color)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(color.opacity(0.12), in: Capsule())
    }
}

struct EditableIntStepper: View {
    @Binding var value: Int
    let range: ClosedRange<Int>
    let step: Int
    let unit: String
    var zeroLabel: String? = nil
    var presets: [Int] = []

    var body: some View {
        HStack(spacing: 6) {
            TextField("", value: $value, format: .number)
                .textFieldStyle(.roundedBorder)
                .multilineTextAlignment(.trailing)
                .font(.system(size: 12, design: .monospaced))
                .frame(width: 72)
                .onChange(of: value) { _, newVal in
                    let clamped = min(range.upperBound, max(range.lowerBound, newVal))
                    if clamped != newVal { value = clamped }
                }
            Text(value == 0 && zeroLabel != nil ? (zeroLabel ?? unit) : unit)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .frame(minWidth: 26, alignment: .leading)
            Stepper("", value: $value, in: range, step: step)
                .labelsHidden()
            if !presets.isEmpty {
                Menu {
                    ForEach(presets, id: \.self) { preset in
                        Button(preset == 0 ? (zeroLabel ?? "0 \(unit)") : "\(preset) \(unit)") {
                            value = preset
                        }
                    }
                } label: {
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 10))
                }
                .menuStyle(.borderlessButton)
                .frame(width: 18)
                .help("快速选择常用值")
            }
        }
    }
}

/// macOS 26 原生 System Settings 风格设置窗口（原生 grouped Form + Liquid Glass 工具栏 + 实时 SyncEngine 观察）。
public struct SettingsView: View {
    @ObservedObject var vm: AppViewModel
    @ObservedObject var sync: SyncEngine
    @ObservedObject var router: SettingsWindowRouter
    @ObservedObject var updater: UpdateClient
    @StateObject var ui = SettingsUIState()
    @StateObject private var localNetworkProbe = LocalNetworkPermissionProbe()

    public enum SettingsSection: String, CaseIterable, Identifiable {
        case general = "通用与快捷键"
        case capture = "采集与隐私"
        case content = "内容与交互"
        case window = "窗口与存储"
        case sync = "多端同步"
        case update = "更新与关于"

        public var id: String { rawValue }

        var icon: String {
            switch self {
            case .general: return "gearshape.fill"
            case .capture: return "hand.raised.fill"
            case .content: return "doc.on.clipboard.fill"
            case .window: return "macwindow"
            case .sync: return "arrow.triangle.2.circlepath"
            case .update: return "sparkles"
            }
        }

        var tint: Color {
            switch self {
            case .general: return Color(red: 0.56, green: 0.56, blue: 0.58)
            case .capture: return Color(red: 0.20, green: 0.48, blue: 0.96)
            case .content: return Color(red: 0.20, green: 0.78, blue: 0.35)
            case .window: return Color(red: 0.69, green: 0.32, blue: 0.87)
            case .sync: return Color(red: 0.04, green: 0.52, blue: 1.0)
            case .update: return Color(red: 1.0, green: 0.58, blue: 0.0)
            }
        }
    }

    public init(vm: AppViewModel, router: SettingsWindowRouter) {
        self.vm = vm
        self.sync = vm.sync
        self.router = router
        self.updater = vm.updater
    }

    public init(vm: AppViewModel, initialSection: SettingsSection = .general) {
        self.init(vm: vm, router: SettingsWindowRouter(section: initialSection))
    }

    public var body: some View {
        NavigationSplitView {
            VStack(spacing: 0) {
                List(SettingsSection.allCases, selection: $router.section) { s in
                    HStack(spacing: 9) {
                        SettingsBadgeIcon(systemName: s.icon, color: s.tint, size: 22)
                        Text(s.rawValue)
                            .font(.system(size: 13, weight: router.section == s ? .medium : .regular))
                    }
                    .padding(.vertical, 2)
                    .tag(s)
                }
                .listStyle(.sidebar)

                Divider()
                HStack(spacing: 9) {
                    if let icon = NSApp.applicationIconImage {
                        Image(nsImage: icon)
                            .resizable()
                            .frame(width: 26, height: 26)
                    }
                    VStack(alignment: .leading, spacing: 1) {
                        Text("PurePaste")
                            .font(.system(size: 12, weight: .semibold))
                        Text("v\(UpdateClient.currentAppVersion)")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            }
            .navigationSplitViewColumnWidth(min: 196, ideal: 210, max: 230)
        } detail: {
            Form {
                switch router.section {
                case .general: generalSections
                case .capture: captureSections
                case .content: contentSections
                case .window: windowAndStorageSections
                case .sync: syncSections
                case .update: updateSections
                }
            }
            .formStyle(.grouped)
            .navigationTitle(router.section.rawValue)
            .toolbar {
                if router.section == .sync {
                    ToolbarItemGroup(placement: .primaryAction) {
                        Button {
                            sync.refreshNearbyDevices()
                        } label: {
                            Label(sync.lanScanning ? "扫描中…" : "扫描附近设备", systemImage: "dot.radiowaves.left.and.right")
                        }
                        .disabled(!vm.settings.syncEnabled || !vm.settings.lanEnabled)
                        .help("重新扫描局域网附近设备")

                        Button {
                            sync.reconnectNow()
                        } label: {
                            Label("立即重连", systemImage: "arrow.clockwise")
                        }
                        .disabled(!vm.settings.syncEnabled)
                        .help("重建局域网与 Go Hub 同步连接")
                    }
                }
            }
            .onChange(of: vm.settings) { _, newSettings in
                vm.saveSettings()
                if ui.hubUrlInput != newSettings.hubUrl { ui.hubUrlInput = newSettings.hubUrl }
                if ui.hubCertPinInput != newSettings.resolvedHubTlsSpkiPin { ui.hubCertPinInput = newSettings.resolvedHubTlsSpkiPin }
            }
            .onChange(of: sync.activeSpaceId) { _, _ in
                ui.accessKeyInput = sync.currentHubToken()
            }
            .onChange(of: sync.activeKeyEpoch) { _, _ in
                let latestToken = sync.currentHubToken()
                if !latestToken.isEmpty { ui.accessKeyInput = latestToken }
            }
            .onChange(of: router.section) { _, newSection in
                if newSection == .sync, vm.settings.syncEnabled, vm.settings.lanEnabled {
                    sync.refreshNearbyDevices()
                } else if newSection == .window {
                    refreshStorage()
                }
            }
            .onChange(of: sync.activeSpaceName) { _, newName in
                ui.spaceNameInput = newName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "我的同步空间" : newName
            }
            .onAppear {
                vm.syncAutoStartFromSystem()
                ui.spaceNameInput = sync.activeSpaceName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "我的同步空间" : sync.activeSpaceName
                ui.deviceNameInput = vm.settings.resolvedDeviceName
                ui.hubUrlInput = vm.settings.hubUrl
                ui.hubCertPinInput = vm.settings.resolvedHubTlsSpkiPin
                ui.updateManifestURLInput = vm.settings.updateManifestURL
                ui.accessKeyInput = sync.currentHubToken()
                ui.accessibilityTrusted = FloatingPanelController.isAccessibilityTrusted()
                ui.fullDiskAccessGranted = FloatingPanelController.isFullDiskAccessGranted()
                localNetworkProbe.refresh()
                refreshStorage()
                if router.section == .sync, vm.settings.syncEnabled, vm.settings.lanEnabled {
                    sync.refreshNearbyDevices()
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                ui.accessibilityTrusted = FloatingPanelController.isAccessibilityTrusted()
                ui.fullDiskAccessGranted = FloatingPanelController.isFullDiskAccessGranted()
            }
            .sheet(isPresented: $ui.showGroupManager) {
                GroupManagerView(vm: vm)
            }
            .sheet(isPresented: $ui.showPairingSheet) {
                PairingSheetView(vm: vm, sync: sync, initialTab: ui.pairingSheetTab)
            }
            .sheet(isPresented: $ui.showCloudInspectorSheet) {
                CloudInspectorSheetView(vm: vm, sync: sync)
            }
            .alert("重置设置", isPresented: $ui.showResetConfirmation) {
                Button("取消", role: .cancel) {}
                Button("重置", role: .destructive) {
                    vm.resetPreferences()
                    ui.deviceNameInput = vm.settings.resolvedDeviceName
                    ui.hubUrlInput = vm.settings.hubUrl
                    ui.hubCertPinInput = vm.settings.resolvedHubTlsSpkiPin
                    ui.updateManifestURLInput = vm.settings.updateManifestURL
                }
            } message: {
                Text("仅恢复设置项与窗口高度，不删除剪贴板历史、同步收据或密钥。")
            }
            .alert("确认轮换空间密钥", isPresented: $ui.showKeyRotationConfirmation) {
                Button("取消", role: .cancel) {}
                Button("确认轮换至 Epoch #\(sync.activeKeyEpoch + 1)", role: .destructive) {
                    ui.rotationBusy = true
                    ui.rotationFeedback = "正在执行 Epoch Cutover 并向在线设备分发新密钥…"
                    Task {
                        do {
                            ui.rotationFeedback = try await sync.prepareKeyRotation().summary
                        } catch {
                            ui.rotationFeedback = "轮换失败：\(error.localizedDescription)"
                        }
                        ui.rotationBusy = false
                    }
                }
            } message: {
                Text("将把当前同步空间密钥从 Epoch #\(sync.activeKeyEpoch) 升级至 Epoch #\(sync.activeKeyEpoch + 1)。\n\n若已配置 Go Hub，将先原子清空云端旧代次密文再提交本机；在线局域网设备会立即接收新密钥，离线设备重新上线后将自动补发（若长期离线或补发失败可重新配对）。")
            }
            .alert("清空云端空间数据", isPresented: $ui.showResetCloudSpaceConfirmation) {
                Button("取消", role: .cancel) {}
                Button("确认清空云端数据", role: .destructive) {
                    ui.resetCloudSpaceBusy = true
                    ui.resetCloudSpaceFeedback = ""
                    Task {
                        do {
                            _ = try await sync.resetCloudSpace()
                            ui.resetCloudSpaceFeedback = "已清空云端历史与附件；本机及同空间设备不会自动回传旧历史，后续新复制内容将正常同步。"
                        } catch {
                            ui.resetCloudSpaceFeedback = "清空云端空间失败：\(error.localizedDescription)"
                        }
                        ui.resetCloudSpaceBusy = false
                    }
                }
            } message: {
                Text("此操作会立即物理删除 Go Hub 上当前空间的全部云端记录与附件密文。本机已保存的本地历史不会被删除，且旧历史不会自动重新上传到云端。")
            }
            .alert("离开当前同步空间", isPresented: $ui.showLeaveSpaceConfirmation) {
                Button("取消", role: .cancel) {}
                Button("离开并新建本地空间", role: .destructive) {
                    ui.leaveSpaceBusy = true
                    ui.leaveSpaceFeedback = ""
                    Task {
                        do {
                            try await sync.leaveCurrentSpace()
                            ui.leaveSpaceFeedback = "已离开旧空间并创建全新本地空间 #\(sync.currentSpaceIdShort())，本地剪贴板历史已完整保留"
                        } catch {
                            ui.leaveSpaceFeedback = "离开空间失败：\(error.localizedDescription)"
                        }
                        ui.leaveSpaceBusy = false
                    }
                }
            } message: {
                Text("将断开当前同步空间与所有已配对设备，并自动生成新的独立同步空间；本地已收录的剪贴板历史不会被删除。")
            }
        }
    }

    // MARK: - 1. 通用与快捷键

    @ViewBuilder private var generalSections: some View {
        Section("系统集成") {
            Toggle(isOn: $vm.settings.autoStart) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("开机自动启动")
                    Text("登录 macOS 后自动在后台运行 PurePaste")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            if let autoStartError = vm.autoStartError {
                Text(autoStartError)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
            Toggle(isOn: $vm.settings.trayIcon) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("显示菜单栏托盘图标")
                    Text("在顶部状态栏显示快捷入口")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Toggle(isOn: $vm.settings.dockIcon) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("显示 Dock 图标")
                    Text("在程序坞显示应用图标，点击无窗口时可打开设置")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }

        Section("系统权限") {
            LabeledContent {
                HStack(spacing: 8) {
                    StatusPill(
                        text: ui.accessibilityTrusted ? "已授权" : "未授权",
                        color: ui.accessibilityTrusted ? .green : .orange
                    )
                    Button("前往设置") { FloatingPanelController.openAccessibilitySettings() }
                        .controlSize(.small)
                    Button { ui.accessibilityTrusted = FloatingPanelController.isAccessibilityTrusted() } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .controlSize(.small)
                    .help("刷新权限状态")
                }
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text("辅助功能权限")
                    Text("用于将选中历史自动粘贴回当前活跃应用")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            LabeledContent {
                HStack(spacing: 8) {
                    localNetworkStatusView
                    Button("前往设置") { localNetworkProbe.openSystemSettings() }
                        .controlSize(.small)
                    Button { localNetworkProbe.refresh() } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .controlSize(.small)
                    .help("刷新权限状态")
                }
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text("本地网络权限")
                    Text("用于局域网 mDNS 设备发现与满速加密直传")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            LabeledContent {
                HStack(spacing: 8) {
                    StatusPill(
                        text: ui.fullDiskAccessGranted ? "已授权" : "未授权",
                        color: ui.fullDiskAccessGranted ? .green : .secondary
                    )
                    Button("前往设置") { FloatingPanelController.openFullDiskAccessSettings() }
                        .controlSize(.small)
                    Button { ui.fullDiskAccessGranted = FloatingPanelController.isFullDiskAccessGranted() } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .controlSize(.small)
                    .help("刷新权限状态")
                }
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text("完全磁盘访问权限（可选）")
                    Text("用于直接读取微信等沙盒容器或受保护目录中的复制文件")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }

        Section {
            LabeledContent {
                ShortcutRecorderButton(shortcut: $vm.settings.openClipboardShortcut) { recording in
                    if recording { vm.panelController.suspendHotKeys() }
                    else { vm.resumeHotKeysAfterRecording() }
                }
                .frame(width: 176, height: 26)
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text("唤起剪贴板窗口")
                    Text("随时在屏幕底部唤出或收起剪贴板面板")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            LabeledContent {
                ShortcutRecorderButton(shortcut: $vm.settings.openPreferenceShortcut) { recording in
                    if recording { vm.panelController.suspendHotKeys() }
                    else { vm.resumeHotKeysAfterRecording() }
                }
                .frame(width: 176, height: 26)
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text("打开设置")
                    Text("快速打开当前设置窗口")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if let conflict = vm.hotKeyConflictMessage {
                Label(conflict, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        } header: {
            Text("全局快捷键")
        } footer: {
            Text("点击录制按钮后直接按下组合键，按 Esc 取消，单独按退格键清空。")
        }

        Section("数据、日志与维护") {
            LabeledContent {
                HStack(spacing: 8) {
                    Button("打开数据目录") { NSWorkspace.shared.open(vm.db.dataDir) }
                        .controlSize(.small)
                    Button("打开日志目录") {
                        let url = vm.db.dataDir.appendingPathComponent("logs", isDirectory: true)
                        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
                        NSWorkspace.shared.open(url)
                    }
                    .controlSize(.small)
                }
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text("数据与日志目录")
                    Text(vm.db.dataDir.path)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }

            LabeledContent {
                HStack(spacing: 8) {
                    Button("打开首次引导") {
                        vm.panelController.openOnboardingWindow(rootView: OnboardingView(vm: vm))
                    }
                    .controlSize(.small)
                    Button("重置设置…", role: .destructive) {
                        ui.showResetConfirmation = true
                    }
                    .controlSize(.small)
                }
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text("首次使用引导与重置")
                    Text("重温权限与快捷键引导，或将设置恢复为默认值")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    @ViewBuilder private var localNetworkStatusView: some View {
        switch localNetworkProbe.status {
        case .granted:
            StatusPill(text: "已授权", color: .green)
        case .unknown, .checking:
            HStack(spacing: 5) {
                ProgressView().controlSize(.mini)
                Text("检测中…")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Color.secondary.opacity(0.1), in: Capsule())
        case .denied, .unavailable:
            StatusPill(text: localNetworkProbe.status.title, color: .orange)
        }
    }

    // MARK: - 2. 采集与隐私

    @ViewBuilder private var captureSections: some View {
        Section("采集类型与大小限制") {
            Toggle("纯文本", isOn: $vm.settings.captureText)
            Toggle("HTML 富文本", isOn: $vm.settings.captureHtml)
            Toggle("RTF 富文本", isOn: $vm.settings.captureRtf)
            Toggle("图片", isOn: $vm.settings.captureImage)
            Toggle("文件", isOn: $vm.settings.captureFiles)

            LabeledContent {
                Stepper(
                    vm.settings.maxTextMB == 0 ? "不限" : "\(vm.settings.maxTextMB) MB",
                    value: $vm.settings.maxTextMB,
                    in: 0...100
                )
                .fixedSize()
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text("文本最大收录体积")
                    Text("设为 0 表示不限制单条文本大小")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            LabeledContent {
                Stepper(
                    vm.settings.maxImageMB == 0 ? "不限" : "\(vm.settings.maxImageMB) MB",
                    value: $vm.settings.maxImageMB,
                    in: 0...500,
                    step: 10
                )
                .fixedSize()
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text("图片最大收录体积")
                    Text("设为 0 表示不限制单张图片大小")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }

        Section {
            ForEach(Array(vm.settings.captureOrder.enumerated()), id: \.element) { index, kind in
                HStack(spacing: 8) {
                    Text("#\(index + 1)")
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .frame(width: 24, alignment: .leading)
                    Text(kind.title)
                    Spacer()
                    Button { moveCaptureKind(from: index, offset: -1) } label: { Image(systemName: "chevron.up") }
                        .controlSize(.small)
                        .disabled(index == 0)
                    Button { moveCaptureKind(from: index, offset: 1) } label: { Image(systemName: "chevron.down") }
                        .controlSize(.small)
                        .disabled(index == vm.settings.captureOrder.count - 1)
                }
            }
        } header: {
            Text("采集优先级")
        } footer: {
            Text("当一次复制同时包含多种剪贴板表示形式时，按从上到下的顺序优先识别。")
        }

        Section("隐私与敏感内容保护") {
            Toggle(isOn: $vm.settings.collectSecrets) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("收录高置信密钥 / 敏感内容")
                    Text("关闭后自动忽略系统隐秘标记与高置信密钥内容")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Toggle(isOn: $vm.settings.redactSecrets) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("敏感内容脱敏展示")
                    Text("在卡片列表中默认遮罩密码、Token 等敏感文本")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }

        Section {
            if vm.settings.excludedAppIds.isEmpty {
                Text("暂无排除应用")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(vm.settings.excludedAppIds, id: \.self) { appId in
                    let meta = excludedAppMeta(bundleId: appId)
                    HStack(spacing: 10) {
                        if let icon = meta.icon {
                            Image(nsImage: icon)
                                .resizable()
                                .frame(width: 22, height: 22)
                                .clipShape(RoundedRectangle(cornerRadius: 5))
                        } else {
                            Image(systemName: "app.dashed")
                                .font(.system(size: 16))
                                .foregroundStyle(.secondary)
                                .frame(width: 22, height: 22)
                        }
                        VStack(alignment: .leading, spacing: 1) {
                            Text(meta.name)
                                .font(.system(size: 12.5, weight: .medium))
                            Text(appId)
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("移除", role: .destructive) {
                            vm.settings.excludedAppIds.removeAll { $0 == appId }
                        }
                        .buttonStyle(.borderless)
                        .font(.system(size: 12))
                    }
                }
            }

            HStack(spacing: 8) {
                TextField("", text: $ui.newExcludedAppId, prompt: Text("输入 Bundle ID（如 com.1password.1password）"))
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                Button("添加") {
                    let trimmed = ui.newExcludedAppId.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty && !vm.settings.excludedAppIds.contains(trimmed) {
                        vm.settings.excludedAppIds.append(trimmed)
                        ui.newExcludedAppId = ""
                    }
                }
                .controlSize(.small)
                .disabled(ui.newExcludedAppId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Button("选择应用…") { chooseExcludedApplications() }
                    .controlSize(.small)
            }

            let recentApps = Array(
                vm.sourceApps.filter {
                    $0.platform == "macos"
                        && !$0.id.isEmpty
                        && $0.id != Bundle.main.bundleIdentifier
                        && !vm.settings.excludedAppIds.contains($0.id)
                }.prefix(8)
            )
            if !recentApps.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("从最近收录的应用快速添加")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(recentApps) { app in
                                Button {
                                    if !vm.settings.excludedAppIds.contains(app.id) {
                                        vm.settings.excludedAppIds.append(app.id)
                                    }
                                } label: {
                                    HStack(spacing: 4) {
                                        if let appIcon = excludedAppMeta(bundleId: app.id).icon {
                                            Image(nsImage: appIcon).resizable().frame(width: 14, height: 14)
                                        }
                                        Text("+ \(app.name)")
                                            .font(.system(size: 11.5))
                                    }
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 4)
                                    .background(Color.primary.opacity(0.06), in: Capsule())
                                }
                                .buttonStyle(.plain)
                                .help(app.id)
                            }
                        }
                    }
                }
            }
        } header: {
            Text("排除来源应用")
        } footer: {
            Text("来自以下应用的剪贴板复制操作将被静默忽略。")
        }
    }

    // MARK: - 3. 内容与交互

    @ViewBuilder private var contentSections: some View {
        Section("点击与粘贴行为") {
            Picker("卡片点击动作", selection: $vm.settings.autoPaste) {
                ForEach(AutoPasteMode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            Picker("鼠标中键点击动作", selection: $vm.settings.middleClick) {
                ForEach(MiddleClickAction.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            Toggle("复制时去除富文本格式", isOn: $vm.settings.copyPlain)
            Toggle("复制后自动隐藏窗口", isOn: $vm.settings.copyThenHideWindow)
            Toggle("粘贴时去除富文本格式", isOn: $vm.settings.pastePlain)
            Toggle("文件默认粘贴为路径", isOn: $vm.settings.pasteFilesAsPath)
            Toggle(isOn: $vm.settings.autoFavorite) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("有备注时自动收藏")
                    Text("保存非空备注后自动将该条目设为收藏")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Toggle("复用历史时刷新时间与计数", isOn: $vm.settings.updateOnReuse)
            Toggle("复制音效", isOn: $vm.settings.copySound)
                .onChange(of: vm.settings.copySound) { _, enabled in
                    if enabled { vm.clipboard.playCopySound() }
                }
        }

        Section("预览与卡片外观") {
            Toggle("悬停预览", isOn: $vm.settings.hoverPreview)
            Picker("悬停触发延迟", selection: $vm.settings.hoverDelayMs) {
                Text("300 毫秒").tag(300)
                Text("500 毫秒").tag(500)
                Text("1000 毫秒").tag(1_000)
            }
            .disabled(!vm.settings.hoverPreview)
            Toggle("空格键快速预览", isOn: $vm.settings.spacePreview)
            Toggle("备注卡片悬停显示原文", isOn: $vm.settings.showOriginalPreview)
            Toggle(isOn: $vm.settings.alwaysShowItemActions) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("卡片快捷动作常驻显示")
                    Text("关闭时仅在鼠标悬停到底部状态栏时浮现")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            LabeledContent("文件卡片展示条目上限") {
                Stepper("\(vm.settings.fileMaxCount) 条", value: $vm.settings.fileMaxCount, in: 1...5)
                    .fixedSize()
            }
        }

        Section("删除保护") {
            Toggle("删除普通条目需确认", isOn: $vm.settings.deleteConfirm)
            Toggle("允许删除收藏条目", isOn: $vm.settings.deleteFavoriteItems)
            Toggle("删除收藏条目需确认", isOn: $vm.settings.deleteFavoriteConfirm)
                .disabled(!vm.settings.deleteFavoriteItems)
            Toggle("收藏项仅在「收藏」内可删除", isOn: $vm.settings.deleteFavoriteItemsOnlyInFavoriteGroup)
                .disabled(!vm.settings.deleteFavoriteItems)
            Toggle("允许删除置顶条目", isOn: $vm.settings.deletePinnedItems)
            Toggle("删除置顶条目需确认", isOn: $vm.settings.deletePinnedConfirm)
                .disabled(!vm.settings.deletePinnedItems)
        }

        Section("自定义画板") {
            LabeledContent {
                Button("管理画板…") { ui.showGroupManager = true }
                    .controlSize(.small)
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text("画板列表")
                    Text(
                        vm.groups.isEmpty
                            ? "当前无自定义画板，可创建并按主题归类剪贴板内容"
                            : "当前共 \(vm.groups.count) 个画板（\(vm.groups.filter { !$0.isHidden }.count) 个显示中）"
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }
        }

        Section("卡片快捷动作排序") {
            ForEach(Array(vm.settings.itemActionOrder.enumerated()), id: \.element) { index, action in
                HStack(spacing: 8) {
                    Text(action.rawValue)
                    Spacer()
                    Toggle("", isOn: Binding(
                        get: { vm.settings.enabledItemActions.contains(action) },
                        set: { enabled in
                            if enabled {
                                if !vm.settings.enabledItemActions.contains(action) {
                                    vm.settings.enabledItemActions.append(action)
                                }
                            } else {
                                vm.settings.enabledItemActions.removeAll { $0 == action }
                            }
                        }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)

                    Button { moveAction(from: index, offset: -1) } label: { Image(systemName: "chevron.up") }
                        .controlSize(.small)
                        .disabled(index == 0)
                    Button { moveAction(from: index, offset: 1) } label: { Image(systemName: "chevron.down") }
                        .controlSize(.small)
                        .disabled(index == vm.settings.itemActionOrder.count - 1)
                }
            }
        }
    }

    // MARK: - 4. 窗口与存储

    @ViewBuilder private var windowAndStorageSections: some View {
        Section("窗口弹出与搜索状态") {
            Picker("窗口弹出位置", selection: $vm.settings.windowPosition) {
                ForEach(WindowPositionMode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            Toggle("打开窗口自动滚回首条", isOn: $vm.settings.scrollToTopOnOpen)
            Toggle("打开窗口自动聚焦搜索框", isOn: $vm.settings.searchDefaultFocus)
            Toggle("隐藏窗口时清空搜索词", isOn: $vm.settings.searchClearOnHide)
            Picker("默认排序方式", selection: $vm.settings.defaultSort) {
                ForEach(ClipboardSort.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            Picker("打开时默认范围", selection: $vm.settings.selectRangeOnOpen) {
                ForEach(WindowOpenRangeSelection.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            Picker("打开时默认分类", selection: $vm.settings.selectCategoryOnOpen) {
                ForEach(WindowOpenCategorySelection.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .disabled(vm.settings.selectRangeOnOpen == .favorite)

            let visibleGroups = vm.groups.filter { !$0.isHidden }
            let hasUnknownGroup = vm.settings.selectGroupOnOpen != "preserve"
                && vm.settings.selectGroupOnOpen != "all"
                && !visibleGroups.contains(where: { $0.id == vm.settings.selectGroupOnOpen })
            Picker("打开时默认画板", selection: $vm.settings.selectGroupOnOpen) {
                Text("保持上次画板").tag("preserve")
                Text("不指定画板").tag("all")
                ForEach(visibleGroups) { group in Text(group.name).tag(group.id) }
                if hasUnknownGroup {
                    Text("已删除或已隐藏的画板").tag(vm.settings.selectGroupOnOpen)
                }
            }
            .disabled(vm.settings.selectRangeOnOpen == .favorite)
        }

        Section("历史保留与配额") {
            Picker("保留周期单位", selection: Binding(
                get: { vm.settings.retention.unit },
                set: { newUnit in
                    vm.settings.retentionDays = 0
                    vm.settings.retention.unit = newUnit
                    if newUnit != .forever && vm.settings.retention.value <= 0 {
                        switch newUnit {
                        case .hours: vm.settings.retention.value = 24
                        case .days: vm.settings.retention.value = 30
                        case .weeks: vm.settings.retention.value = 4
                        case .months: vm.settings.retention.value = 3
                        case .forever: break
                        }
                    }
                }
            )) {
                ForEach(RetentionUnit.allCases, id: \.self) { Text($0.title).tag($0) }
            }

            if vm.settings.retention.unit != .forever {
                LabeledContent("保留时长") {
                    Stepper(
                        "\(vm.settings.retention.value) \(vm.settings.retention.unit.title)",
                        value: $vm.settings.retention.value,
                        in: 1...1000
                    )
                    .fixedSize()
                }
            }

            LabeledContent {
                EditableIntStepper(
                    value: $vm.settings.maxCount,
                    range: 0...50_000,
                    step: 500,
                    unit: "条",
                    zeroLabel: "不限",
                    presets: [0, 500, 2000, 5000, 10000]
                )
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text("历史最大条数")
                    Text("设为 0 表示不限制条数")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            LabeledContent {
                EditableIntStepper(
                    value: $vm.settings.maxStorageMB,
                    range: 0...102_400,
                    step: 256,
                    unit: "MB",
                    zeroLabel: "不限",
                    presets: [0, 512, 1024, 2048, 5120]
                )
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text("最大本地存储")
                    Text("设为 0 表示不限制磁盘空间")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            DisclosureGroup("高级清理策略", isExpanded: $ui.advancedCleanupExpanded) {
                LabeledContent("触发自动清理水位") {
                    Stepper("达到上限 \(vm.settings.storageCleanupTriggerPercent)%", value: $vm.settings.storageCleanupTriggerPercent, in: 50...100)
                        .fixedSize()
                }
                .disabled(vm.settings.maxStorageMB == 0)

                LabeledContent("自动清理目标水位") {
                    Stepper(
                        "降至上限 \(vm.settings.storageCleanupTargetPercent)%",
                        value: $vm.settings.storageCleanupTargetPercent,
                        in: 10...max(10, vm.settings.storageCleanupTriggerPercent - 1)
                    )
                    .fixedSize()
                }
                .disabled(vm.settings.maxStorageMB == 0)

                LabeledContent("存储检查最短间隔") {
                    Stepper("\(vm.settings.storageCheckMinIntervalMinutes) 分钟", value: $vm.settings.storageCheckMinIntervalMinutes, in: 1...1440)
                        .fixedSize()
                }

                LabeledContent("兜底巡检周期") {
                    Stepper("\(vm.settings.storageFallbackIntervalMinutes) 分钟", value: $vm.settings.storageFallbackIntervalMinutes, in: 5...10080, step: 5)
                        .fixedSize()
                }
            }
        }

        Section("本地存储占用与清理") {
            storageBreakdownView
            HStack(spacing: 8) {
                Button("立即清理过期") {
                    _ = vm.db.runCleanup(settings: vm.settings)
                    vm.reloadItems()
                    refreshStorage()
                }
                .controlSize(.small)
                Button(ui.cacheCleanupBusy ? "正在清理…" : "清理可再生成缓存") {
                    ui.cacheCleanupBusy = true
                    Task {
                        let result = await sync.clearRegenerableCaches()
                        refreshStorage()
                        let reclaimed = ByteCountFormatter.string(fromByteCount: result.reclaimedBytes, countStyle: .file)
                        ui.cacheCleanupFeedback = "已清理 \(result.removedFiles) 个缓存文件（释放 \(reclaimed)）；原图、文件与数据库保持完整"
                        ui.cacheCleanupBusy = false
                        vm.reloadItems()
                    }
                }
                .controlSize(.small)
                .disabled(ui.cacheCleanupBusy)
                Spacer()
            }
            if !ui.cacheCleanupFeedback.isEmpty {
                Text(ui.cacheCleanupFeedback)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder private var storageBreakdownView: some View {
        let detail = ui.storageDetail ?? StorageBreakdown(databaseBytes: 0, imageBytes: 0, thumbnailBytes: 0, fileCacheBytes: 0, appIconBytes: 0)
        let rawTotal = detail.databaseBytes + detail.imageBytes + detail.thumbnailBytes + detail.fileCacheBytes + detail.appIconBytes
        let total = max(1, rawTotal)
        let segments: [(String, Int64, Color)] = [
            ("数据库", detail.databaseBytes, .blue),
            ("图片", detail.imageBytes, .green),
            ("缩略图", detail.thumbnailBytes, .teal),
            ("文件缓存", detail.fileCacheBytes, .orange),
            ("应用图标", detail.appIconBytes, .purple),
        ]
        let fmt = ByteCountFormatter()

        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("总占用空间")
                    .font(.system(size: 12.5, weight: .medium))
                Spacer()
                Text(fmt.string(fromByteCount: rawTotal))
                    .font(.system(size: 13, weight: .semibold, design: .monospaced))
            }

            GeometryReader { geo in
                HStack(spacing: 1.5) {
                    ForEach(segments, id: \.0) { seg in
                        if seg.1 > 0 {
                            let ratio = CGFloat(seg.1) / CGFloat(total)
                            RoundedRectangle(cornerRadius: 3)
                                .fill(seg.2)
                                .frame(width: max(4, geo.size.width * ratio))
                        }
                    }
                    if rawTotal == 0 {
                        RoundedRectangle(cornerRadius: 3)
                            .fill(Color.secondary.opacity(0.18))
                    }
                }
            }
            .frame(height: 9)
            .clipShape(Capsule())

            LazyVGrid(columns: [GridItem(.adaptive(minimum: 120), spacing: 8)], alignment: .leading, spacing: 6) {
                ForEach(segments, id: \.0) { seg in
                    HStack(spacing: 5) {
                        Circle().fill(seg.2).frame(width: 7, height: 7)
                        Text("\(seg.0) \(fmt.string(fromByteCount: seg.1))")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .padding(.vertical, 4)
    }

    // 5. 多端同步见 SettingsSyncSection.swift

    // MARK: - 6. 更新与关于

    @ViewBuilder private var updateSections: some View {
        Section {
            HStack(spacing: 14) {
                if let icon = NSApp.applicationIconImage {
                    Image(nsImage: icon)
                        .resizable()
                        .frame(width: 56, height: 56)
                        .shadow(color: .black.opacity(0.12), radius: 6, y: 2)
                }
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Text("PurePaste")
                            .font(.system(size: 17, weight: .bold))
                        StatusPill(text: "v\(UpdateClient.currentAppVersion) · Apple Silicon", color: .blue)
                    }
                    Text("纯原生、本地优先、支持局域网满速直连与端到端加密的跨端剪贴板")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(.vertical, 4)
        }

        Section {
            Toggle("自动检查更新", isOn: $vm.settings.autoCheckUpdate)
            Toggle("接收测试版本", isOn: $vm.settings.includeBeta)
            Picker("自动检查频率", selection: $vm.settings.updateFrequency) {
                Text("每天").tag(UpdateFrequency.daily)
                Text("每周").tag(UpdateFrequency.weekly)
                Text("每月").tag(UpdateFrequency.monthly)
            }
            .disabled(!vm.settings.autoCheckUpdate)

            HStack(spacing: 8) {
                Button("立即检查更新") {
                    commitManifestURL()
                    Task {
                        await updater.check(
                            manifestURL: vm.settings.updateManifestURL,
                            currentVersion: UpdateClient.currentAppVersion,
                            includeBeta: vm.settings.includeBeta,
                            skippedVersion: vm.settings.skippedVersion
                        )
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(updater.busy || ui.updateManifestURLInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                if updater.available != nil {
                    Button("下载并打开 .dmg") { Task { await updater.downloadAndOpen() } }
                        .controlSize(.small)
                        .disabled(updater.busy)
                    Button("跳过此版本") {
                        vm.settings.skippedVersion = updater.available?.version ?? ""
                        updater.applySkippedVersion(vm.settings.skippedVersion)
                    }
                    .controlSize(.small)
                }
                if updater.busy && updater.progress == nil { ProgressView().controlSize(.small) }
                Spacer()
            }

            if let progress = updater.progress {
                VStack(alignment: .leading, spacing: 4) {
                    ProgressView(value: progress, total: 1.0)
                        .progressViewStyle(.linear)
                    Text("正在下载安装包… \(Int((progress * 100).rounded()))%")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            if !updater.status.isEmpty {
                Text(updater.status)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let notes = updater.available?.notes, !notes.isEmpty {
                Text(notes)
                    .font(.caption)
                    .textSelection(.enabled)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
            }
            if !vm.settings.skippedVersion.isEmpty {
                HStack {
                    Text("已跳过版本：\(vm.settings.skippedVersion)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Button("取消跳过") { vm.settings.skippedVersion = "" }
                        .buttonStyle(.borderless)
                        .font(.caption)
                }
            }

            DisclosureGroup("高级更新源", isExpanded: $ui.advancedUpdateSourceExpanded) {
                HStack(spacing: 8) {
                    TextField("", text: $ui.updateManifestURLInput, prompt: Text(AppSettings.defaultUpdateManifestURL))
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { commitManifestURL() }
                    if ui.updateManifestURLInput.trimmingCharacters(in: .whitespacesAndNewlines) != vm.settings.updateManifestURL {
                        Button("保存") { commitManifestURL() }
                            .controlSize(.small)
                    }
                    if ui.updateManifestURLInput.trimmingCharacters(in: .whitespacesAndNewlines) != AppSettings.defaultUpdateManifestURL {
                        Button("恢复默认") {
                            ui.updateManifestURLInput = AppSettings.defaultUpdateManifestURL
                            commitManifestURL()
                        }
                        .controlSize(.small)
                    }
                }
            }
        } header: {
            Text("软件更新")
        } footer: {
            Text("下载安装包时强制校验 manifest v3、HTTPS、arm64 架构、文件大小与 SHA-256，校验通过后直接打开 .dmg。")
        }

        Section("项目与开源") {
            LabeledContent {
                Button("前往 GitHub") {
                    if let url = URL(string: AppSettings.githubRepositoryURL) {
                        NSWorkspace.shared.open(url)
                    }
                }
                .controlSize(.small)
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text("GitHub 仓库")
                    Text(AppSettings.githubRepositoryURL)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    // MARK: - Helpers

    private func commitManifestURL() {
        let trimmed = ui.updateManifestURLInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalUrl = trimmed.isEmpty ? AppSettings.defaultUpdateManifestURL : trimmed
        ui.updateManifestURLInput = finalUrl
        vm.settings.updateManifestURL = finalUrl
        vm.saveSettings()
    }

    func platformSymbol(_ platform: String) -> String {
        let lower = platform.lowercased()
        if lower.contains("mac") { return "laptopcomputer" }
        if lower.contains("win") { return "desktopcomputer" }
        if lower.contains("android") { return "smartphone" }
        return "display"
    }

    private func excludedAppMeta(bundleId: String) -> (name: String, icon: NSImage?) {
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleId) {
            let name = Bundle(url: url)?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
                ?? Bundle(url: url)?.object(forInfoDictionaryKey: "CFBundleName") as? String
                ?? url.deletingPathExtension().lastPathComponent
            let icon = NSWorkspace.shared.icon(forFile: url.path)
            return (name, icon)
        }
        return (bundleId, nil)
    }

    private func refreshStorage(_ breakdown: StorageBreakdown? = nil) {
        ui.storageDetail = breakdown ?? vm.db.storageBreakdown()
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
}
