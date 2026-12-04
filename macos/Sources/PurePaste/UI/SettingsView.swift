import AppKit
import CoreImage.CIFilterBuiltins
import SwiftUI

final class SettingsUIState: ObservableObject {
    @Published var section: SettingsView.SettingsSection = .general
    @Published var accessKeyInput: String = ""
    @Published var storageText: String = ""
    @Published var accessibilityTrusted: Bool = false
    @Published var newExcludedAppId: String = ""
    @Published var pairingCodeInput: String = ""
    @Published var pairingFeedback: String = ""
    @Published var copiedPairingCode: Bool = false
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
                refreshStorage()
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
            }
        }
    }

    @ViewBuilder private var contentForm: some View {
        Section("点击与粘贴") {
            Picker("卡片点击动作", selection: $vm.settings.autoPaste) {
                ForEach(AutoPasteMode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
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
            Toggle("空格键快速预览", isOn: $vm.settings.spacePreview)
            Toggle("备注卡片悬停显示原文", isOn: $vm.settings.showOriginalPreview)
            Toggle("卡片快捷动作常驻显示", isOn: $vm.settings.alwaysShowItemActions)
            Stepper("文件卡片显示上限：\(vm.settings.fileMaxCount) 条", value: $vm.settings.fileMaxCount, in: 1...5)
        }
        Section("删除保护") {
            Toggle("删除普通条目需确认", isOn: $vm.settings.deleteConfirm)
            Toggle("允许删除收藏条目", isOn: $vm.settings.deleteFavoriteItems)
            Toggle("删除收藏条目需确认", isOn: $vm.settings.deleteFavoriteConfirm)
            Toggle("允许删除置顶条目", isOn: $vm.settings.deletePinnedItems)
            Toggle("删除置顶条目需确认", isOn: $vm.settings.deletePinnedConfirm)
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
        }
        Section("历史保留与存储") {
            Stepper("保留天数：\(vm.settings.retentionDays == 0 ? "永久" : "\(vm.settings.retentionDays) 天")", value: $vm.settings.retentionDays, in: 0...365)
            Stepper("最大条数：\(vm.settings.maxCount == 0 ? "不限" : "\(vm.settings.maxCount) 条")", value: $vm.settings.maxCount, in: 0...50000, step: 500)
            HStack {
                Text("本地占用：\(ui.storageText)")
                Spacer()
                Button("立即清理过期") {
                    vm.db.runRetentionCleanup(retentionDays: vm.settings.retentionDays, maxCount: vm.settings.maxCount)
                    vm.reloadItems()
                    refreshStorage()
                }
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
                    }
                }
                .padding(.vertical, 4)
            }
        }
        .onAppear {
            vm.sync.refreshNearbyDevices()
        }

        Section("已配对同空间局域网设备") {
            if vm.sync.lanPeers.isEmpty {
                Text("暂无同空间在线局域网设备")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(vm.sync.lanPeers) { peer in
                    HStack {
                        Circle().fill(.green).frame(width: 8, height: 8)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(peer.deviceName).font(.subheadline)
                            Text("\(peer.platform) · 局域网直连")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("重连") { vm.sync.reconnectNow() }
                            .font(.caption)
                    }
                }
            }
        }

        if vm.settings.cloudEnabled {
            Section("Go Hub 连接配置") {
                TextField("Hub 地址", text: $vm.settings.hubUrl)
                TextField("访问凭证（回车保存至 Keychain）", text: $ui.accessKeyInput)
                    .onSubmit {
                        vm.sync.updateHubToken(ui.accessKeyInput)
                        vm.sync.reconnectNow()
                    }
                Stepper("大文件自动上传阈值：\(vm.settings.autoUploadMaxMB) MB", value: $vm.settings.autoUploadMaxMB, in: 0...500, step: 5)
                Stepper("大文件自动下载阈值：\(vm.settings.autoDownloadMaxMB) MB", value: $vm.settings.autoDownloadMaxMB, in: 0...1000, step: 10)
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
                    if let err = vm.sync.importPairingPayload(ui.pairingCodeInput) {
                        ui.pairingFeedback = err
                    } else {
                        ui.pairingCodeInput = ""
                        ui.pairingFeedback = "已加入同步空间并启动局域网自动发现"
                    }
                }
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
            Text("当前版本：PurePaste v2.0.0").foregroundStyle(.secondary)
        }
    }

    private func refreshStorage() {
        let (dbB, mediaB) = vm.db.storageBytesBreakdown()
        let fmt = ByteCountFormatter()
        ui.storageText = "数据库 \(fmt.string(fromByteCount: dbB)) · 媒体 \(fmt.string(fromByteCount: mediaB))"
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
}
