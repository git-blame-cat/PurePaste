import AppKit
import CoreImage.CIFilterBuiltins
import SwiftUI
import UniformTypeIdentifiers

final class SettingsUIState: ObservableObject {
    @Published var section: SettingsView.SettingsSection = .general
    @Published var deviceNameInput: String = ""
    @Published var hubUrlInput: String = ""
    @Published var hubCertPinInput: String = ""
    @Published var updateManifestURLInput: String = ""
    @Published var accessKeyInput: String = ""
    @Published var storageDetail: StorageBreakdown?
    @Published var accessibilityTrusted: Bool = false
    @Published var newExcludedAppId: String = ""
    @Published var pairingCodeInput: String = ""
    @Published var pairingFeedback: String = ""
    @Published var copiedPairingCode: Bool = false
    @Published var rotationFeedback: String = ""
    @Published var leaveSpaceFeedback: String = ""
    @Published var leaveSpaceBusy: Bool = false
    @Published var hubTestFeedback: String = ""
    @Published var hubTesting: Bool = false
    @Published var cacheCleanupFeedback: String = ""
    @Published var cacheCleanupBusy: Bool = false
    @Published var pairingBusy: Bool = false
    @Published var showResetConfirmation: Bool = false
    @Published var showGroupManager: Bool = false
    @Published var showLeaveSpaceConfirmation: Bool = false
    @Published var showResetCloudSpaceConfirmation: Bool = false
    @Published var resetCloudSpaceBusy: Bool = false
    @Published var resetCloudSpaceFeedback: String = ""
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

// MARK: - Apple System Settings Style Design System

private struct SettingsBadgeIcon: View {
    let systemName: String
    let color: Color
    var size: CGFloat = 24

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

private struct SettingsSectionHeader: View {
    let icon: String
    let color: Color
    let title: String
    let subtitle: String

    var body: some View {
        HStack(spacing: 12) {
            SettingsBadgeIcon(systemName: icon, color: color, size: 34)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 19, weight: .semibold))
                Text(subtitle)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(.bottom, 4)
    }
}

private struct SettingsGroupCard<Content: View>: View {
    let title: String?
    let footer: String?
    @ViewBuilder let content: () -> Content

    init(_ title: String? = nil, footer: String? = nil, @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self.footer = footer
        self.content = content
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let title, !title.isEmpty {
                Text(title)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 4)
            }
            VStack(spacing: 0) {
                content()
            }
            .background(Color(nsColor: .controlBackgroundColor).opacity(0.9))
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75)
            )
            if let footer, !footer.isEmpty {
                Text(footer)
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
                    .padding(.horizontal, 6)
            }
        }
    }
}

private struct SettingsRow<Trailing: View>: View {
    let title: String
    let subtitle: String?
    let showDivider: Bool
    @ViewBuilder let trailing: () -> Trailing

    init(
        _ title: String,
        subtitle: String? = nil,
        divider: Bool = true,
        @ViewBuilder trailing: @escaping () -> Trailing
    ) {
        self.title = title
        self.subtitle = subtitle
        self.showDivider = divider
        self.trailing = trailing
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: 13))
                    if let subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 12)
                trailing()
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            if showDivider {
                Divider().padding(.leading, 14)
            }
        }
    }
}

private struct StatusPill: View {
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

/// macOS 原生偏好设置窗口视图（Apple System Settings 风格，完整覆盖全部设置项与真实控件）。
public struct SettingsView: View {
    @ObservedObject var vm: AppViewModel
    @StateObject private var ui: SettingsUIState
    @ObservedObject private var updater: UpdateClient
    @StateObject private var localNetworkProbe = LocalNetworkPermissionProbe()

    public enum SettingsSection: String, CaseIterable, Identifiable {
        case general = "通用与快捷键"
        case capture = "采集与隐私"
        case content = "内容与交互"
        case window = "窗口与历史"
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

        var subtitle: String {
            switch self {
            case .general: return "启动项、系统权限、全局快捷键与数据目录"
            case .capture: return "剪贴板采集类型、优先级、敏感信息保护与排除应用"
            case .content: return "点击粘贴行为、预览体验、删除保护与快捷动作排序"
            case .window: return "弹出定位、打开状态恢复、历史保留周期与存储管理"
            case .sync: return "局域网满速直连、配对设备管理、Go Hub 中转与密钥安全"
            case .update: return "版本信息、v3 更新清单检查与安装包安全校验"
            }
        }
    }

    public init(vm: AppViewModel, initialSection: SettingsSection = .general) {
        self.vm = vm
        self.updater = vm.updater
        let state = SettingsUIState()
        state.section = initialSection
        self._ui = StateObject(wrappedValue: state)
    }

    public var body: some View {
        NavigationSplitView {
            VStack(spacing: 0) {
                List(SettingsSection.allCases, selection: $ui.section) { s in
                    HStack(spacing: 9) {
                        SettingsBadgeIcon(systemName: s.icon, color: s.tint, size: 22)
                        Text(s.rawValue)
                            .font(.system(size: 13, weight: ui.section == s ? .medium : .regular))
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
                        Text("v\(appVersionText)")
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
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    SettingsSectionHeader(
                        icon: ui.section.icon,
                        color: ui.section.tint,
                        title: ui.section.rawValue,
                        subtitle: ui.section.subtitle
                    )
                    switch ui.section {
                    case .general: generalPage
                    case .capture: capturePage
                    case .content: contentPage
                    case .window: windowAndHistoryPage
                    case .sync: syncPage
                    case .update: updatePage
                    }
                }
                .frame(maxWidth: 630, alignment: .leading)
                .padding(.horizontal, 28)
                .padding(.vertical, 24)
                .frame(maxWidth: .infinity, alignment: .center)
            }
            .background(Color(nsColor: .windowBackgroundColor))
            .onChange(of: vm.settings) { _, newSettings in
                vm.saveSettings()
                if ui.hubUrlInput != newSettings.hubUrl { ui.hubUrlInput = newSettings.hubUrl }
                if ui.hubCertPinInput != newSettings.resolvedHubTlsSpkiPin { ui.hubCertPinInput = newSettings.resolvedHubTlsSpkiPin }
            }
            .onAppear {
                vm.syncAutoStartFromSystem()
                ui.deviceNameInput = vm.settings.resolvedDeviceName
                ui.hubUrlInput = vm.settings.hubUrl
                ui.hubCertPinInput = vm.settings.resolvedHubTlsSpkiPin
                ui.updateManifestURLInput = vm.settings.updateManifestURL
                ui.accessKeyInput = vm.sync.currentHubToken()
                ui.accessibilityTrusted = FloatingPanelController.isAccessibilityTrusted()
                localNetworkProbe.refresh()
                refreshStorage()
            }
            .sheet(isPresented: $ui.showGroupManager) {
                GroupManagerView(vm: vm)
            }
            .alert("重置偏好设置", isPresented: $ui.showResetConfirmation) {
                Button("取消", role: .cancel) {}
                Button("重置", role: .destructive) {
                    vm.resetPreferences()
                    ui.deviceNameInput = vm.settings.resolvedDeviceName
                    ui.hubUrlInput = vm.settings.hubUrl
                    ui.hubCertPinInput = vm.settings.resolvedHubTlsSpkiPin
                    ui.updateManifestURLInput = vm.settings.updateManifestURL
                }
            } message: {
                Text("仅恢复偏好设置与窗口高度，不删除剪贴板历史、同步收据或密钥。")
            }
            .alert("离开当前同步空间", isPresented: $ui.showLeaveSpaceConfirmation) {
                Button("取消", role: .cancel) {}
                Button("离开并新建本地空间", role: .destructive) {
                    ui.leaveSpaceBusy = true
                    ui.leaveSpaceFeedback = ""
                    Task {
                        do {
                            try await vm.sync.leaveCurrentSpace()
                            ui.leaveSpaceFeedback = "已离开旧空间并创建全新本地空间 #\(vm.sync.currentSpaceIdShort())，本地剪贴板历史已完整保留"
                        } catch {
                            ui.leaveSpaceFeedback = "离开空间失败：\(error.localizedDescription)"
                        }
                        ui.leaveSpaceBusy = false
                    }
                }
            } message: {
                Text("将断开当前同步空间与所有已配对设备，并自动生成新的独立同步空间；本地已收录的剪贴板历史不会被删除。")
            }
            .alert("清空云端空间数据", isPresented: $ui.showResetCloudSpaceConfirmation) {
                Button("取消", role: .cancel) {}
                Button("确认清空云端数据", role: .destructive) {
                    ui.resetCloudSpaceBusy = true
                    ui.resetCloudSpaceFeedback = ""
                    Task {
                        do {
                            try await vm.sync.resetCloudSpace()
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
        }
    }

    private var appVersionText: String {
        UpdateClient.currentAppVersion
    }

    // MARK: - 通用与快捷键

    @ViewBuilder private var generalPage: some View {
        SettingsGroupCard("系统集成") {
            SettingsRow("开机自动启动", subtitle: "登录 macOS 后自动在后台运行 PurePaste", divider: vm.autoStartError == nil) {
                Toggle("", isOn: $vm.settings.autoStart).labelsHidden().toggleStyle(.switch)
            }
            if let autoStartError = vm.autoStartError {
                Text(autoStartError)
                    .font(.system(size: 11))
                    .foregroundStyle(.red)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14)
                    .padding(.bottom, 8)
                Divider().padding(.leading, 14)
            }
            SettingsRow("显示菜单栏托盘图标", subtitle: "在顶部状态栏显示快捷入口") {
                Toggle("", isOn: $vm.settings.trayIcon).labelsHidden().toggleStyle(.switch)
            }
            SettingsRow("显示 Dock 图标", subtitle: "在程序坞显示应用图标，点击无窗口时可打开偏好设置", divider: false) {
                Toggle("", isOn: $vm.settings.dockIcon).labelsHidden().toggleStyle(.switch)
            }
        }

        SettingsGroupCard("系统权限") {
            SettingsRow("辅助功能权限", subtitle: "用于将选中历史自动粘贴回当前活跃应用") {
                HStack(spacing: 8) {
                    StatusPill(
                        text: ui.accessibilityTrusted ? "已授权" : "未授权",
                        color: ui.accessibilityTrusted ? .green : .orange
                    )
                    Button("前往设置") {
                        FloatingPanelController.openAccessibilitySettings()
                    }
                    .controlSize(.small)
                    Button {
                        ui.accessibilityTrusted = FloatingPanelController.isAccessibilityTrusted()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .controlSize(.small)
                    .help("刷新权限状态")
                }
            }
            SettingsRow("本地网络权限", subtitle: "用于局域网 mDNS 设备发现与满速加密直传", divider: false) {
                HStack(spacing: 8) {
                    StatusPill(
                        text: localNetworkProbe.status.title,
                        color: localNetworkProbe.status.granted ? .green : .orange
                    )
                    Button("前往设置") {
                        localNetworkProbe.openSystemSettings()
                    }
                    .controlSize(.small)
                    Button {
                        localNetworkProbe.refresh()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .controlSize(.small)
                    .help("刷新权限状态")
                }
            }
        }

        SettingsGroupCard("全局快捷键", footer: "点击录制按钮后直接按下组合键，按 Esc 取消，单独按退格键清空。") {
            SettingsRow("唤起剪贴板窗口", subtitle: "随时在屏幕底部唤出或收起剪贴板面板") {
                ShortcutRecorderButton(shortcut: $vm.settings.openClipboardShortcut) { recording in
                    if recording {
                        vm.panelController.suspendHotKeys()
                    } else {
                        vm.resumeHotKeysAfterRecording()
                    }
                }
                .frame(width: 176, height: 26)
            }
            SettingsRow("打开偏好设置", subtitle: "快速打开当前设置窗口", divider: vm.hotKeyConflictMessage != nil) {
                ShortcutRecorderButton(shortcut: $vm.settings.openPreferenceShortcut) { recording in
                    if recording {
                        vm.panelController.suspendHotKeys()
                    } else {
                        vm.resumeHotKeysAfterRecording()
                    }
                }
                .frame(width: 176, height: 26)
            }
            if let conflict = vm.hotKeyConflictMessage {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 11))
                    Text(conflict)
                        .font(.system(size: 11.5))
                }
                .foregroundStyle(.red)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
            }
        }

        SettingsGroupCard("数据、日志与维护") {
            SettingsRow("数据与日志目录", subtitle: vm.db.dataDir.path) {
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
            }
            SettingsRow("首次使用引导与重置", subtitle: "重温权限/快捷键引导，或将偏好恢复为默认值", divider: false) {
                HStack(spacing: 8) {
                    Button("打开首次引导") {
                        vm.panelController.openOnboardingWindow(rootView: OnboardingView(vm: vm))
                    }
                    .controlSize(.small)
                    Button("重置偏好设置…", role: .destructive) {
                        ui.showResetConfirmation = true
                    }
                    .controlSize(.small)
                }
            }
        }
    }

    // MARK: - 采集与隐私

    @ViewBuilder private var capturePage: some View {
        SettingsGroupCard("采集类型与大小限制") {
            SettingsRow("纯文本") { Toggle("", isOn: $vm.settings.captureText).labelsHidden().toggleStyle(.switch) }
            SettingsRow("HTML 富文本") { Toggle("", isOn: $vm.settings.captureHtml).labelsHidden().toggleStyle(.switch) }
            SettingsRow("RTF 富文本") { Toggle("", isOn: $vm.settings.captureRtf).labelsHidden().toggleStyle(.switch) }
            SettingsRow("图片") { Toggle("", isOn: $vm.settings.captureImage).labelsHidden().toggleStyle(.switch) }
            SettingsRow("文件") { Toggle("", isOn: $vm.settings.captureFiles).labelsHidden().toggleStyle(.switch) }
            SettingsRow("文本最大收录体积", subtitle: "设为 0 表示不限制单条文本大小") {
                Stepper(
                    vm.settings.maxTextMB == 0 ? "不限" : "\(vm.settings.maxTextMB) MB",
                    value: $vm.settings.maxTextMB,
                    in: 0...100
                )
                .fixedSize()
            }
            SettingsRow("图片最大收录体积", subtitle: "设为 0 表示不限制单张图片大小", divider: false) {
                Stepper(
                    vm.settings.maxImageMB == 0 ? "不限" : "\(vm.settings.maxImageMB) MB",
                    value: $vm.settings.maxImageMB,
                    in: 0...500,
                    step: 10
                )
                .fixedSize()
            }
        }

        SettingsGroupCard("采集优先级", footer: "当一次复制同时包含多种剪贴板表示形式时，按从上到下的顺序优先识别。") {
            ForEach(Array(vm.settings.captureOrder.enumerated()), id: \.element) { index, kind in
                SettingsRow(kind.title, divider: index < vm.settings.captureOrder.count - 1) {
                    HStack(spacing: 6) {
                        Text("#\(index + 1)")
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .frame(width: 24)
                        Button { moveCaptureKind(from: index, offset: -1) } label: {
                            Image(systemName: "chevron.up")
                        }
                        .controlSize(.small)
                        .disabled(index == 0)
                        Button { moveCaptureKind(from: index, offset: 1) } label: {
                            Image(systemName: "chevron.down")
                        }
                        .controlSize(.small)
                        .disabled(index == vm.settings.captureOrder.count - 1)
                    }
                }
            }
        }

        SettingsGroupCard("隐私与敏感内容保护") {
            SettingsRow("收录高置信密钥 / 敏感内容", subtitle: "关闭后自动忽略系统隐秘标记与高置信密钥内容") {
                Toggle("", isOn: $vm.settings.collectSecrets).labelsHidden().toggleStyle(.switch)
            }
            SettingsRow("敏感内容脱敏展示", subtitle: "在卡片列表中默认遮罩密码、Token 等敏感文本", divider: false) {
                Toggle("", isOn: $vm.settings.redactSecrets).labelsHidden().toggleStyle(.switch)
            }
        }

        SettingsGroupCard("排除来源应用", footer: "来自以下 Bundle ID 的剪贴板复制操作将被静默忽略。") {
            if vm.settings.excludedAppIds.isEmpty {
                HStack {
                    Text("暂无排除应用")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                Divider().padding(.leading, 14)
            } else {
                ForEach(Array(vm.settings.excludedAppIds.enumerated()), id: \.element) { index, appId in
                    HStack(spacing: 10) {
                        if let appIcon = iconForBundleId(appId) {
                            Image(nsImage: appIcon).resizable().frame(width: 20, height: 20)
                        } else {
                            Image(systemName: "app.dashed")
                                .font(.system(size: 15))
                                .foregroundStyle(.secondary)
                                .frame(width: 20, height: 20)
                        }
                        Text(appId)
                            .font(.system(size: 12, design: .monospaced))
                        Spacer()
                        Button("移除", role: .destructive) {
                            vm.settings.excludedAppIds.removeAll { $0 == appId }
                        }
                        .buttonStyle(.borderless)
                        .font(.system(size: 12))
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    Divider().padding(.leading, 14)
                }
            }
            HStack(spacing: 8) {
                TextField("输入 Bundle ID（如 com.1password.1password）", text: $ui.newExcludedAppId)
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
            .padding(.horizontal, 14)
            .padding(.vertical, 10)

            let recentApps = Array(
                vm.sourceApps.filter {
                    $0.platform == "macos"
                        && !$0.id.isEmpty
                        && $0.id != Bundle.main.bundleIdentifier
                        && !vm.settings.excludedAppIds.contains($0.id)
                }.prefix(8)
            )
            if !recentApps.isEmpty {
                Divider().padding(.leading, 14)
                VStack(alignment: .leading, spacing: 6) {
                    Text("从最近收录的应用快速添加")
                        .font(.system(size: 11))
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
                                        if let appIcon = iconForBundleId(app.id) {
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
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            }
        }
    }

    // MARK: - 内容与交互

    @ViewBuilder private var contentPage: some View {
        SettingsGroupCard("点击与粘贴行为") {
            SettingsRow("卡片点击动作") {
                Picker("", selection: $vm.settings.autoPaste) {
                    ForEach(AutoPasteMode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .labelsHidden()
                .frame(width: 160)
            }
            SettingsRow("鼠标中键点击动作") {
                Picker("", selection: $vm.settings.middleClick) {
                    ForEach(MiddleClickAction.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .labelsHidden()
                .frame(width: 160)
            }
            SettingsRow("复制时去除富文本格式") {
                Toggle("", isOn: $vm.settings.copyPlain).labelsHidden().toggleStyle(.switch)
            }
            SettingsRow("复制后自动隐藏窗口") {
                Toggle("", isOn: $vm.settings.copyThenHideWindow).labelsHidden().toggleStyle(.switch)
            }
            SettingsRow("粘贴时去除富文本格式") {
                Toggle("", isOn: $vm.settings.pastePlain).labelsHidden().toggleStyle(.switch)
            }
            SettingsRow("文件默认粘贴为路径") {
                Toggle("", isOn: $vm.settings.pasteFilesAsPath).labelsHidden().toggleStyle(.switch)
            }
            SettingsRow("有备注时自动收藏", subtitle: "保存非空备注后自动将该条目设为收藏") {
                Toggle("", isOn: $vm.settings.autoFavorite).labelsHidden().toggleStyle(.switch)
            }
            SettingsRow("复用历史时刷新时间与计数") {
                Toggle("", isOn: $vm.settings.updateOnReuse).labelsHidden().toggleStyle(.switch)
            }
            SettingsRow("复制音效", divider: false) {
                Toggle("", isOn: $vm.settings.copySound)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .onChange(of: vm.settings.copySound) { _, enabled in
                        if enabled { vm.clipboard.playCopySound() }
                    }
            }
        }

        SettingsGroupCard("预览与卡片外观") {
            SettingsRow("悬停预览") {
                Toggle("", isOn: $vm.settings.hoverPreview).labelsHidden().toggleStyle(.switch)
            }
            SettingsRow("悬停触发延迟") {
                Picker("", selection: $vm.settings.hoverDelayMs) {
                    Text("300 毫秒").tag(300)
                    Text("500 毫秒").tag(500)
                    Text("1000 毫秒").tag(1_000)
                }
                .labelsHidden()
                .frame(width: 140)
                .disabled(!vm.settings.hoverPreview)
            }
            SettingsRow("空格键快速预览") {
                Toggle("", isOn: $vm.settings.spacePreview).labelsHidden().toggleStyle(.switch)
            }
            SettingsRow("备注卡片悬停显示原文") {
                Toggle("", isOn: $vm.settings.showOriginalPreview).labelsHidden().toggleStyle(.switch)
            }
            SettingsRow("卡片快捷动作常驻显示", subtitle: "关闭时仅在鼠标悬停到底部状态栏时浮现") {
                Toggle("", isOn: $vm.settings.alwaysShowItemActions).labelsHidden().toggleStyle(.switch)
            }
            SettingsRow("文件卡片展示条目上限", divider: false) {
                Stepper("\(vm.settings.fileMaxCount) 条", value: $vm.settings.fileMaxCount, in: 1...5)
                    .fixedSize()
            }
        }

        SettingsGroupCard("删除保护") {
            SettingsRow("删除普通条目需确认") {
                Toggle("", isOn: $vm.settings.deleteConfirm).labelsHidden().toggleStyle(.switch)
            }
            SettingsRow("允许删除收藏条目") {
                Toggle("", isOn: $vm.settings.deleteFavoriteItems).labelsHidden().toggleStyle(.switch)
            }
            SettingsRow("删除收藏条目需确认") {
                Toggle("", isOn: $vm.settings.deleteFavoriteConfirm).labelsHidden().toggleStyle(.switch)
            }
            .disabled(!vm.settings.deleteFavoriteItems)
            .opacity(vm.settings.deleteFavoriteItems ? 1 : 0.5)
            SettingsRow("收藏项仅在收藏分组内可删除") {
                Toggle("", isOn: $vm.settings.deleteFavoriteItemsOnlyInFavoriteGroup).labelsHidden().toggleStyle(.switch)
            }
            .disabled(!vm.settings.deleteFavoriteItems)
            .opacity(vm.settings.deleteFavoriteItems ? 1 : 0.5)
            SettingsRow("允许删除置顶条目") {
                Toggle("", isOn: $vm.settings.deletePinnedItems).labelsHidden().toggleStyle(.switch)
            }
            SettingsRow("删除置顶条目需确认", divider: false) {
                Toggle("", isOn: $vm.settings.deletePinnedConfirm).labelsHidden().toggleStyle(.switch)
            }
            .disabled(!vm.settings.deletePinnedItems)
            .opacity(vm.settings.deletePinnedItems ? 1 : 0.5)
        }

        SettingsGroupCard("自定义画板") {
            SettingsRow(
                "画板列表",
                subtitle: vm.groups.isEmpty
                    ? "当前无自定义画板，可创建并按主题归类剪贴板内容"
                    : "当前共 \(vm.groups.count) 个画板（\(vm.groups.filter { !$0.isHidden }.count) 个显示中）",
                divider: false
            ) {
                Button("管理画板…") { ui.showGroupManager = true }
                    .controlSize(.small)
            }
        }

        SettingsGroupCard("卡片快捷动作排序") {
            ForEach(Array(vm.settings.itemActionOrder.enumerated()), id: \.element) { index, action in
                SettingsRow(action.rawValue, divider: index < vm.settings.itemActionOrder.count - 1) {
                    HStack(spacing: 8) {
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
    }

    // MARK: - 窗口与历史

    @ViewBuilder private var windowAndHistoryPage: some View {
        SettingsGroupCard("窗口弹出与搜索状态") {
            SettingsRow("窗口弹出位置") {
                Picker("", selection: $vm.settings.windowPosition) {
                    ForEach(WindowPositionMode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .labelsHidden()
                .frame(width: 170)
            }
            SettingsRow("打开窗口自动滚回首条") {
                Toggle("", isOn: $vm.settings.scrollToTopOnOpen).labelsHidden().toggleStyle(.switch)
            }
            SettingsRow("打开窗口自动聚焦搜索框") {
                Toggle("", isOn: $vm.settings.searchDefaultFocus).labelsHidden().toggleStyle(.switch)
            }
            SettingsRow("隐藏窗口时清空搜索词") {
                Toggle("", isOn: $vm.settings.searchClearOnHide).labelsHidden().toggleStyle(.switch)
            }
            SettingsRow("默认排序方式") {
                Picker("", selection: $vm.settings.defaultSort) {
                    ForEach(ClipboardSort.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .labelsHidden()
                .frame(width: 170)
            }
            SettingsRow("打开时默认范围") {
                Picker("", selection: $vm.settings.selectRangeOnOpen) {
                    ForEach(WindowOpenRangeSelection.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .labelsHidden()
                .frame(width: 170)
            }
            SettingsRow("打开时默认分类") {
                Picker("", selection: $vm.settings.selectCategoryOnOpen) {
                    ForEach(WindowOpenCategorySelection.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .labelsHidden()
                .frame(width: 170)
                .disabled(vm.settings.selectRangeOnOpen == .favorite)
            }
            SettingsRow("打开时默认画板", divider: false) {
                let visibleGroups = vm.groups.filter { !$0.isHidden }
                let hasUnknownGroup = vm.settings.selectGroupOnOpen != "preserve"
                    && vm.settings.selectGroupOnOpen != "all"
                    && !visibleGroups.contains(where: { $0.id == vm.settings.selectGroupOnOpen })
                Picker("", selection: $vm.settings.selectGroupOnOpen) {
                    Text("保持上次画板").tag("preserve")
                    Text("不指定画板").tag("all")
                    ForEach(visibleGroups) { group in Text(group.name).tag(group.id) }
                    if hasUnknownGroup {
                        Text("已删除或已隐藏的画板").tag(vm.settings.selectGroupOnOpen)
                    }
                }
                .labelsHidden()
                .frame(width: 170)
                .disabled(vm.settings.selectRangeOnOpen == .favorite)
            }
        }

        SettingsGroupCard("历史保留策略") {
            SettingsRow("保留周期单位") {
                Picker("", selection: Binding(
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
                .labelsHidden()
                .frame(width: 150)
            }
            if vm.settings.retention.unit != .forever {
                SettingsRow("保留时长") {
                    Stepper(
                        "\(vm.settings.retention.value) \(vm.settings.retention.unit.title)",
                        value: $vm.settings.retention.value,
                        in: 1...1000
                    )
                    .fixedSize()
                }
            }
            SettingsRow("历史最大条数", subtitle: "设为 0 表示不限制条数") {
                Stepper(
                    vm.settings.maxCount == 0 ? "不限" : "\(vm.settings.maxCount) 条",
                    value: $vm.settings.maxCount,
                    in: 0...50000,
                    step: 500
                )
                .fixedSize()
            }
            SettingsRow("最大本地存储", subtitle: "设为 0 表示不限制磁盘空间") {
                Stepper(
                    vm.settings.maxStorageMB == 0 ? "不限" : "\(vm.settings.maxStorageMB) MB",
                    value: $vm.settings.maxStorageMB,
                    in: 0...102400,
                    step: 256
                )
                .fixedSize()
            }
            SettingsRow("触发自动清理水位") {
                Stepper("达到上限 \(vm.settings.storageCleanupTriggerPercent)%", value: $vm.settings.storageCleanupTriggerPercent, in: 50...100)
                    .fixedSize()
            }
            .disabled(vm.settings.maxStorageMB == 0)
            .opacity(vm.settings.maxStorageMB == 0 ? 0.5 : 1)
            SettingsRow("自动清理目标水位") {
                Stepper(
                    "降至上限 \(vm.settings.storageCleanupTargetPercent)%",
                    value: $vm.settings.storageCleanupTargetPercent,
                    in: 10...max(10, vm.settings.storageCleanupTriggerPercent - 1)
                )
                .fixedSize()
            }
            .disabled(vm.settings.maxStorageMB == 0)
            .opacity(vm.settings.maxStorageMB == 0 ? 0.5 : 1)
            SettingsRow("存储检查最短间隔") {
                Stepper("\(vm.settings.storageCheckMinIntervalMinutes) 分钟", value: $vm.settings.storageCheckMinIntervalMinutes, in: 1...1440)
                    .fixedSize()
            }
            SettingsRow("兜底巡检周期", divider: false) {
                Stepper("\(vm.settings.storageFallbackIntervalMinutes) 分钟", value: $vm.settings.storageFallbackIntervalMinutes, in: 5...10080, step: 5)
                    .fixedSize()
            }
        }

        SettingsGroupCard("本地存储占用与清理") {
            VStack(alignment: .leading, spacing: 12) {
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
                            let result = await vm.sync.clearRegenerableCaches()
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
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(14)
        }
    }

    @ViewBuilder private var storageBreakdownView: some View {
        let detail = ui.storageDetail ?? StorageBreakdown(databaseBytes: 0, imageBytes: 0, thumbnailBytes: 0, fileCacheBytes: 0, appIconBytes: 0)
        let total = max(1, detail.databaseBytes + detail.imageBytes + detail.thumbnailBytes + detail.fileCacheBytes + detail.appIconBytes)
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
                Text(fmt.string(fromByteCount: detail.databaseBytes + detail.imageBytes + detail.thumbnailBytes + detail.fileCacheBytes + detail.appIconBytes))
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
                    if detail.databaseBytes + detail.imageBytes + detail.thumbnailBytes + detail.fileCacheBytes + detail.appIconBytes == 0 {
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
    }

    // MARK: - 多端同步

    @ViewBuilder private var syncPage: some View {
        // 状态概览 Hero Card
        SettingsGroupCard {
            HStack(spacing: 14) {
                SettingsBadgeIcon(
                    systemName: vm.settings.syncEnabled ? "wifi" : "wifi.slash",
                    color: vm.settings.syncEnabled ? .blue : .gray,
                    size: 40
                )
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        Text("同步空间 #\(vm.sync.currentSpaceIdShort())")
                            .font(.system(size: 14, weight: .semibold))
                        StatusPill(
                            text: vm.settings.syncEnabled ? (vm.sync.lanPeers.isEmpty ? "待机就绪" : "局域网 \(vm.sync.lanPeers.count) 台在线") : "已关闭",
                            color: vm.settings.syncEnabled ? (vm.sync.lanPeers.isEmpty ? .blue : .green) : .secondary
                        )
                    }
                    Text("\(vm.sync.lanStatusText) · 本机端口 \(vm.sync.localLanPort)")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                Spacer()
                Button("立即重连") { vm.sync.reconnectNow() }
                    .controlSize(.small)
                    .disabled(!vm.settings.syncEnabled)
            }
            .padding(14)
            Divider().padding(.leading, 14)
            SettingsRow("本机设备名称", subtitle: "用于局域网发现、配对确认及来源显示；留空恢复系统名称") {
                HStack(spacing: 6) {
                    TextField(Host.current().localizedName ?? "Mac", text: $ui.deviceNameInput)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 156)
                        .onSubmit { commitDeviceName() }
                    Button("保存") { commitDeviceName() }
                        .controlSize(.small)
                        .disabled(ui.deviceNameInput.trimmingCharacters(in: .whitespacesAndNewlines) == vm.settings.resolvedDeviceName)
                }
            }
            SettingsRow("启用多端同步", subtitle: "纯局域网模式下无需配置 Go Hub 即可完整使用") {
                Toggle("", isOn: $vm.settings.syncEnabled).labelsHidden().toggleStyle(.switch)
            }
            SettingsRow("局域网直连与 mDNS 自动发现", subtitle: "同一 Wi-Fi / 热点下满速 TLS 加密直传大文件") {
                Toggle("", isOn: $vm.settings.lanEnabled).labelsHidden().toggleStyle(.switch)
            }
            .disabled(!vm.settings.syncEnabled)
            .opacity(vm.settings.syncEnabled ? 1 : 0.5)
            SettingsRow("自建 Go Hub（跨公网与离线中转）", subtitle: "开启后叠加端到端加密的云端离线中转通道") {
                Toggle("", isOn: $vm.settings.cloudEnabled).labelsHidden().toggleStyle(.switch)
            }
            .disabled(!vm.settings.syncEnabled)
            .opacity(vm.settings.syncEnabled ? 1 : 0.5)
            SettingsRow("收到远端内容自动写回剪贴板") {
                Toggle("", isOn: $vm.settings.autoWriteClipboard).labelsHidden().toggleStyle(.switch)
            }
            .disabled(!vm.settings.syncEnabled)
            .opacity(vm.settings.syncEnabled ? 1 : 0.5)
            SettingsRow("允许同步敏感内容", subtitle: "默认关闭以保护密码、私钥等敏感文本不出本机", divider: false) {
                Toggle("", isOn: $vm.settings.syncSensitive).labelsHidden().toggleStyle(.switch)
            }
            .disabled(!vm.settings.syncEnabled)
            .opacity(vm.settings.syncEnabled ? 1 : 0.5)
        }

        if let incoming = vm.sync.incomingPairRequest {
            SettingsGroupCard("收到局域网加入申请") {
                VStack(alignment: .leading, spacing: 10) {
                    Text("「\(incoming.deviceName)」（\(incoming.platform)）请求加入本同步空间")
                        .font(.system(size: 13.5, weight: .semibold))
                    HStack(spacing: 10) {
                        Text("核对双方 6 位比对码")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                        Text(incoming.comparisonCode)
                            .font(.system(size: 20, weight: .bold, design: .monospaced))
                            .foregroundStyle(.blue)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 3)
                            .background(Color.blue.opacity(0.1), in: RoundedRectangle(cornerRadius: 7))
                    }
                    HStack(spacing: 10) {
                        Button("同意加入") { vm.sync.approveIncomingPairRequest() }
                            .buttonStyle(.borderedProminent)
                        Button("拒绝", role: .destructive) { vm.sync.rejectIncomingPairRequest() }
                    }
                }
                .padding(14)
            }
        }

        SettingsGroupCard("局域网附近设备", footer: "仅扫描当前局域网内 _purepaste._tcp 服务，绝不经过云端，也不会自动加入未配对空间。") {
            HStack {
                HStack(spacing: 6) {
                    if vm.sync.lanScanning { ProgressView().controlSize(.small) }
                    Text(vm.sync.lanScanning ? "正在扫描局域网设备…" : "发现 \(vm.sync.nearbyDevices.count) 台附近设备")
                        .font(.system(size: 12.5))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button(vm.sync.lanScanning ? "扫描中…" : "重新扫描") {
                    vm.sync.refreshNearbyDevices()
                }
                .controlSize(.small)
                .disabled(!vm.settings.syncEnabled || !vm.settings.lanEnabled)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)

            if !vm.sync.nearbyDevices.isEmpty {
                Divider().padding(.leading, 14)
                ForEach(Array(vm.sync.nearbyDevices.enumerated()), id: \.element.id) { index, dev in
                    HStack(spacing: 10) {
                        Image(systemName: platformSymbol(dev.platform))
                            .font(.system(size: 15))
                            .foregroundStyle(.secondary)
                            .frame(width: 24)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(dev.deviceName).font(.system(size: 13, weight: .medium))
                            Text("\(dev.platform) · 端口 \(dev.port) · \(dev.isSameSpace ? "同空间已直连" : "其他同步空间")")
                                .font(.system(size: 11))
                                .foregroundStyle(dev.isSameSpace ? .green : .secondary)
                        }
                        Spacer()
                        if dev.isSameSpace {
                            StatusPill(text: "已配对", color: .green)
                        } else {
                            Button("切换并加入") {
                                vm.sync.requestJoinNearbyDevice(dev, replaceExistingSpace: true)
                            }
                            .controlSize(.small)
                            .disabled(vm.sync.joinAttempt?.state == .pending)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    if index < vm.sync.nearbyDevices.count - 1 {
                        Divider().padding(.leading, 48)
                    }
                }
            }

            if let attempt = vm.sync.joinAttempt {
                Divider().padding(.leading, 14)
                VStack(alignment: .leading, spacing: 8) {
                    Text("正在向「\(attempt.targetDeviceName)」申请加入，请核对 6 位比对码：")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                    Text(attempt.comparisonCode)
                        .font(.system(size: 22, weight: .bold, design: .monospaced))
                        .foregroundStyle(.blue)
                    Text(attemptStatusText(state: attempt.state, lastError: attempt.lastError))
                        .font(.system(size: 11.5))
                        .foregroundStyle(attempt.state == .approved ? .green : ((attempt.state == .pending || attempt.state == .sasVerify) ? .secondary : .red))
                    if attempt.state == .sasVerify {
                        HStack(spacing: 8) {
                            Button("比对码一致，继续") { vm.sync.confirmJoinAttempt(true) }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                            Button("不一致，取消", role: .destructive) { vm.sync.confirmJoinAttempt(false) }
                                .controlSize(.small)
                        }
                    } else if attempt.state == .spaceConflict {
                        HStack(spacing: 8) {
                            Button("保留本地历史并切换加入") { vm.sync.confirmPendingSpaceSwitch() }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                            Button("取消") { vm.sync.cancelPendingSpaceSwitch() }
                                .controlSize(.small)
                        }
                    }
                }
                .padding(14)
            }
        }
        .onAppear {
            if vm.settings.syncEnabled && vm.settings.lanEnabled {
                vm.sync.refreshNearbyDevices()
            }
        }

        SettingsGroupCard("已配对同空间设备") {
            let paired = vm.sync.pairedDevices(includeRevoked: true)
            if paired.isEmpty {
                HStack {
                    Text("暂无已配对设备，可通过下方二维码或附近设备快速配对")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(14)
            } else {
                ForEach(Array(paired.enumerated()), id: \.element.deviceId) { index, peer in
                    let online = vm.sync.lanPeers.contains { $0.deviceId == peer.deviceId }
                    HStack(spacing: 10) {
                        Image(systemName: platformSymbol(peer.platform))
                            .font(.system(size: 15))
                            .foregroundStyle(peer.isActivelyRevoked ? .red : (online ? .green : .secondary))
                            .frame(width: 24)
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(peer.deviceName).font(.system(size: 13, weight: .medium))
                                StatusPill(
                                    text: peer.isActivelyRevoked ? "已撤销" : (online ? "在线" : "离线"),
                                    color: peer.isActivelyRevoked ? .red : (online ? .green : .secondary)
                                )
                            }
                            Text(peer.platform)
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if !peer.isActivelyRevoked {
                            Button("重连") { vm.sync.reconnectPeer(peer.deviceId) }
                                .controlSize(.small)
                            Button("撤销", role: .destructive) {
                                do {
                                    try vm.sync.revokePeer(peer.deviceId)
                                    ui.rotationFeedback = "已撤销 \(peer.deviceName)，建议立即轮换安全密钥"
                                } catch {
                                    ui.rotationFeedback = error.localizedDescription
                                }
                            }
                            .controlSize(.small)
                        } else {
                            Button("重新批准") {
                                do { try vm.sync.restorePeer(peer.deviceId) }
                                catch { ui.rotationFeedback = "请先让该设备出现在附近列表，再重新批准" }
                            }
                            .controlSize(.small)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    if index < paired.count - 1 {
                        Divider().padding(.leading, 48)
                    }
                }
            }
        }

        SettingsGroupCard("二维码与配对码（空间 #\(vm.sync.currentSpaceIdShort())）") {
            VStack(alignment: .leading, spacing: 14) {
                if let qr = generateQrImage(from: vm.sync.pairingQrPayload()) {
                    HStack(alignment: .center, spacing: 18) {
                        Image(nsImage: qr)
                            .interpolation(.none)
                            .resizable()
                            .frame(width: 136, height: 136)
                            .padding(8)
                            .background(Color.white, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .shadow(color: .black.opacity(0.08), radius: 6, y: 2)

                        VStack(alignment: .leading, spacing: 8) {
                            Text("扫码或复制配对码加入本同步空间")
                                .font(.system(size: 13.5, weight: .semibold))
                            Text("支持 Android / Windows / macOS 扫码一键加入，端到端加密密钥仅通过配对通道安全交换。")
                                .font(.system(size: 11.5))
                                .foregroundStyle(.secondary)
                            Text("本机局域网端口：\(vm.sync.localLanPort)")
                                .font(.system(size: 11.5, design: .monospaced))
                                .foregroundStyle(.secondary)
                            HStack(spacing: 8) {
                                Button(ui.copiedPairingCode ? "已复制配对码" : "复制配对码") {
                                    vm.clipboard.copyIgnoringCapture(vm.sync.pairingQrPayload())
                                    ui.copiedPairingCode = true
                                    DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                                        ui.copiedPairingCode = false
                                    }
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                            }
                        }
                    }
                }

                Divider()

                VStack(alignment: .leading, spacing: 8) {
                    Text("加入已有同步空间")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.secondary)
                    HStack(spacing: 8) {
                        TextField("粘贴另一台设备的配对码", text: $ui.pairingCodeInput)
                            .textFieldStyle(.roundedBorder)
                        Button(ui.pairingBusy ? "验证中…" : "导入加入") {
                            ui.pairingBusy = true
                            Task {
                                do {
                                    try await vm.sync.importPairingPayload(ui.pairingCodeInput)
                                    ui.pairingCodeInput = ""
                                    ui.pairingFeedback = "配对码已验证，请确认是否切换同步空间；本地历史会保留"
                                } catch {
                                    ui.pairingFeedback = error.localizedDescription
                                }
                                ui.pairingBusy = false
                            }
                        }
                        .controlSize(.small)
                        .disabled(ui.pairingBusy || ui.pairingCodeInput.isEmpty)
                    }
                    HStack(spacing: 8) {
                        Button("从剪贴板读取") { importPairingCodeFromPasteboard() }.controlSize(.small)
                        Button("从二维码图片读取…") { importPairingCodeFromImage() }.controlSize(.small)
                        Button("摄像头扫码…") { importPairingCodeFromCamera() }.controlSize(.small)
                    }
                    if !ui.pairingFeedback.isEmpty {
                        Text(ui.pairingFeedback)
                            .font(.system(size: 11.5))
                            .foregroundStyle(ui.pairingFeedback.contains("已验证") || ui.pairingFeedback.contains("成功") || ui.pairingFeedback.contains("已从") ? .green : .red)
                    }
                }
            }
            .padding(14)
        }

        if vm.settings.syncEnabled && vm.settings.cloudEnabled {
            SettingsGroupCard("自建 Go Hub 连接配置") {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("Hub 地址").font(.system(size: 12.5)).frame(width: 80, alignment: .leading)
                        TextField("https://sync.example.com", text: $ui.hubUrlInput)
                            .textFieldStyle(.roundedBorder)
                            .onSubmit { commitHubConfigAndReconnect() }
                    }
                    HStack {
                        Text("访问凭证").font(.system(size: 12.5)).frame(width: 80, alignment: .leading)
                        SecureField("输入 hub_token（回车加密保存至本机密钥库）", text: $ui.accessKeyInput)
                            .textFieldStyle(.roundedBorder)
                            .onSubmit { commitHubConfigAndReconnect() }
                    }
                    HStack {
                        Text("证书指纹").font(.system(size: 12.5)).frame(width: 80, alignment: .leading)
                        TextField("可选：自签 Hub 的 SPKI 指纹（正规域名证书留空）", text: $ui.hubCertPinInput)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 11.5, design: .monospaced))
                            .onSubmit { commitHubConfigAndReconnect() }
                    }
                    HStack(spacing: 8) {
                        Button(ui.hubTesting ? "正在测试…" : "保存并测试连接") {
                            commitHubConfigAndReconnect()
                            ui.hubTesting = true
                            ui.hubTestFeedback = "正在校验 Hub Protocol v3，并验证当前空间凭证…"
                            Task {
                                do {
                                    let result = try await vm.sync.testHubCredentials()
                                    let health = result.health
                                    let formatter = ByteCountFormatter()
                                    let used = formatter.string(fromByteCount: result.devices.hubStatus.usedBytes)
                                    let maxBytes = formatter.string(fromByteCount: max(health.quota.maxBytes, result.devices.hubStatus.maxBytes))
                                    ui.hubTestFeedback = "当前空间凭证连接成功：Protocol v\(health.protocolVersion) · TLS ≥ 1.2 · 已登记设备 \(result.devices.devices.count) 台 · 当前空间占用 \(used) · 配额 \(maxBytes)"
                                } catch {
                                    ui.hubTestFeedback = "连接失败：\(error.localizedDescription)"
                                }
                                ui.hubTesting = false
                            }
                        }
                        .controlSize(.small)
                        .disabled(
                            ui.hubTesting
                                || ui.hubUrlInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                || ui.accessKeyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        )
                        if ui.hubTesting { ProgressView().controlSize(.small) }
                        Spacer()
                        Button(ui.resetCloudSpaceBusy ? "正在清空…" : "清空云端空间数据…", role: .destructive) {
                            ui.showResetCloudSpaceConfirmation = true
                        }
                        .controlSize(.small)
                        .disabled(
                            ui.resetCloudSpaceBusy
                                || vm.settings.hubUrl.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        )
                    }
                    if !ui.hubTestFeedback.isEmpty {
                        Text(ui.hubTestFeedback)
                            .font(.system(size: 11.5))
                            .foregroundStyle(ui.hubTestFeedback.hasPrefix("当前空间凭证连接成功") ? .green : .secondary)
                            .textSelection(.enabled)
                    }
                    if !ui.resetCloudSpaceFeedback.isEmpty {
                        Text(ui.resetCloudSpaceFeedback)
                            .font(.system(size: 11.5))
                            .foregroundStyle(ui.resetCloudSpaceFeedback.contains("失败") ? .red : .green)
                            .textSelection(.enabled)
                    }
                }
                .padding(14)
            }
        }

        SettingsGroupCard("大文件自动传输阈值", footer: "设为 0 表示不自动传输，手动点击仍可通过局域网满速传输。") {
            SettingsRow("自动上传阈值") {
                Stepper("\(vm.settings.autoUploadMaxMB) MB", value: $vm.settings.autoUploadMaxMB, in: 0...500, step: 5)
                    .fixedSize()
            }
            SettingsRow("自动下载阈值", divider: false) {
                Stepper("\(vm.settings.autoDownloadMaxMB) MB", value: $vm.settings.autoDownloadMaxMB, in: 0...1000, step: 10)
                    .fixedSize()
            }
        }
        .disabled(!vm.settings.syncEnabled)
        .opacity(vm.settings.syncEnabled ? 1 : 0.55)

        SettingsGroupCard("空间与密钥安全") {
            VStack(alignment: .leading, spacing: 10) {
                Text("新密钥仅经由固定 SPKI 与旧 epoch HMAC 认证的局域网会话分发。轮换时未在线的设备需要重新配对。")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                Button("轮换 group key / key epoch", role: .destructive) {
                    ui.rotationFeedback = "正在向已授权设备分发新密钥…"
                    Task {
                        do { ui.rotationFeedback = try await vm.sync.prepareKeyRotation().summary }
                        catch { ui.rotationFeedback = "轮换失败：\(error.localizedDescription)" }
                    }
                }
                .controlSize(.small)
                if !ui.rotationFeedback.isEmpty {
                    Text(ui.rotationFeedback)
                        .font(.system(size: 11.5))
                        .textSelection(.enabled)
                        .foregroundStyle(ui.rotationFeedback.contains("失败") ? .red : .secondary)
                }

                Divider()

                Text("离开当前同步空间将断开全部已配对设备并新建全新独立空间，本地已收录的剪贴板历史会完整保留。")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                Button(ui.leaveSpaceBusy ? "正在离开…" : "离开当前同步空间…", role: .destructive) {
                    ui.showLeaveSpaceConfirmation = true
                }
                .controlSize(.small)
                .disabled(ui.leaveSpaceBusy)
                if !ui.leaveSpaceFeedback.isEmpty {
                    Text(ui.leaveSpaceFeedback)
                        .font(.system(size: 11.5))
                        .foregroundStyle(ui.leaveSpaceFeedback.contains("失败") ? .red : .green)
                }
            }
            .padding(14)
        }
    }

    // MARK: - 更新与关于

    @ViewBuilder private var updatePage: some View {
        SettingsGroupCard {
            HStack(spacing: 16) {
                if let icon = NSApp.applicationIconImage {
                    Image(nsImage: icon)
                        .resizable()
                        .frame(width: 60, height: 60)
                        .shadow(color: .black.opacity(0.12), radius: 6, y: 2)
                }
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Text("PurePaste")
                            .font(.system(size: 18, weight: .bold))
                        StatusPill(text: "v\(appVersionText) · Apple Silicon", color: .blue)
                    }
                    Text("纯原生、本地优先、支持局域网满速直连与端到端加密的跨端剪贴板")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(16)
        }

        SettingsGroupCard("软件更新", footer: "下载安装包时强制校验 manifest v3、HTTPS、arm64 架构、文件大小与 SHA-256，校验通过后直接打开 .dmg。") {
            SettingsRow("自动检查更新") {
                Toggle("", isOn: $vm.settings.autoCheckUpdate).labelsHidden().toggleStyle(.switch)
            }
            SettingsRow("接收测试版本") {
                Toggle("", isOn: $vm.settings.includeBeta).labelsHidden().toggleStyle(.switch)
            }
            SettingsRow("自动检查频率") {
                Picker("", selection: $vm.settings.updateFrequency) {
                    Text("每天").tag(UpdateFrequency.daily)
                    Text("每周").tag(UpdateFrequency.weekly)
                    Text("每月").tag(UpdateFrequency.monthly)
                }
                .labelsHidden()
                .frame(width: 120)
            }
            .disabled(!vm.settings.autoCheckUpdate)
            .opacity(vm.settings.autoCheckUpdate ? 1 : 0.5)
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Text("更新清单").font(.system(size: 12.5)).frame(width: 68, alignment: .leading)
                    TextField(AppSettings.defaultUpdateManifestURL, text: $ui.updateManifestURLInput)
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
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                }
                if !updater.status.isEmpty {
                    Text(updater.status)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
                if let notes = updater.available?.notes, !notes.isEmpty {
                    Text(notes)
                        .font(.system(size: 11.5))
                        .textSelection(.enabled)
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
                }
                if !vm.settings.skippedVersion.isEmpty {
                    HStack {
                        Text("已跳过版本：\(vm.settings.skippedVersion)")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                        Button("取消跳过") { vm.settings.skippedVersion = "" }
                            .buttonStyle(.borderless)
                            .font(.system(size: 11.5))
                    }
                }
            }
            .padding(14)
        }

        SettingsGroupCard("项目与开源") {
            SettingsRow("GitHub 仓库", subtitle: AppSettings.githubRepositoryURL, divider: false) {
                Button("前往 GitHub") {
                    if let url = URL(string: AppSettings.githubRepositoryURL) {
                        NSWorkspace.shared.open(url)
                    }
                }
                .controlSize(.small)
            }
        }
    }

    // MARK: - Helpers

    private func commitDeviceName() {
        let trimmed = ui.deviceNameInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let hostDefault = Host.current().localizedName ?? "Mac"
        vm.settings.customDeviceName = (trimmed.isEmpty || trimmed == hostDefault) ? "" : trimmed
        ui.deviceNameInput = vm.settings.resolvedDeviceName
        vm.saveSettings()
    }

    private func commitHubConfigAndReconnect() {
        let trimmedUrl = ui.hubUrlInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedPin = ui.hubCertPinInput.trimmingCharacters(in: .whitespacesAndNewlines)
        ui.hubUrlInput = trimmedUrl
        ui.hubCertPinInput = trimmedPin
        vm.settings.hubUrl = trimmedUrl
        vm.settings.hubTlsSpkiPin = trimmedPin.isEmpty ? nil : trimmedPin
        vm.saveSettings()
        vm.sync.updateHubToken(ui.accessKeyInput)
        vm.sync.reconnectNow()
    }

    private func commitManifestURL() {
        let trimmed = ui.updateManifestURLInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalUrl = trimmed.isEmpty ? AppSettings.defaultUpdateManifestURL : trimmed
        ui.updateManifestURLInput = finalUrl
        vm.settings.updateManifestURL = finalUrl
        vm.saveSettings()
    }

    private func platformSymbol(_ platform: String) -> String {
        let lower = platform.lowercased()
        if lower.contains("mac") { return "laptopcomputer" }
        if lower.contains("win") { return "desktopcomputer" }
        if lower.contains("android") { return "smartphone" }
        return "display"
    }

    private func attemptStatusText(state: PairingJoinState, lastError: String?) -> String {
        switch state {
        case .pending: return "正在建立安全会话…"
        case .sasVerify: return "请核对本机与对方显示的比对码"
        case .approved: return "已成功加入该同步空间"
        case .spaceConflict: return lastError ?? "确认切换至目标同步空间"
        case .failed: return lastError ?? "加入未完成"
        }
    }

    private func iconForBundleId(_ bundleId: String) -> NSImage? {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleId) else { return nil }
        return NSWorkspace.shared.icon(forFile: url.path)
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
