import AppKit
import CoreImage.CIFilterBuiltins
import SwiftUI
import UniformTypeIdentifiers

// MARK: - 独立配对弹窗（二维码展示 + 扫码/粘贴导入 + 空间冲突确认 + 6 位安全码核对）

@MainActor
private final class PairingSheetState: ObservableObject {
    @Published var tab: PairingSheetTab
    @Published var pairingCodeInput: String = ""
    @Published var feedback: String = ""
    @Published var busy: Bool = false
    @Published var copiedCode: Bool = false
    var cameraScanner: CameraQRScanner?

    init(initialTab: PairingSheetTab) {
        self.tab = initialTab
    }
}

struct PairingSheetView: View {
    @ObservedObject var vm: AppViewModel
    @ObservedObject var sync: SyncEngine
    @StateObject private var state: PairingSheetState
    @Environment(\.dismiss) private var dismiss

    init(vm: AppViewModel, sync: SyncEngine, initialTab: PairingSheetTab) {
        self.vm = vm
        self.sync = sync
        self._state = StateObject(wrappedValue: PairingSheetState(initialTab: initialTab))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("局域网设备配对")
                    .font(.headline)
                Spacer()
                Button("完成") { dismiss() }
                    .controlSize(.small)
            }

            Picker("配对方式", selection: $state.tab) {
                Text("出示本机二维码").tag(PairingSheetTab.showQR)
                Text("扫码或输入配对码加入").tag(PairingSheetTab.join)
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            if state.tab == .showQR {
                showQRContent
            } else {
                joinContent
            }

            if let attempt = sync.joinAttempt {
                Divider()
                joinAttemptPanel(attempt)
            }
        }
        .padding(20)
        .frame(width: 480)
        .onChange(of: sync.joinAttempt?.state) { _, newState in
            if newState == .approved {
                dismiss()
            }
        }
    }

    @ViewBuilder private var showQRContent: some View {
        let payload = sync.pairingQrPayload()
        HStack(alignment: .center, spacing: 18) {
            if let qr = generateQrImage(from: payload) {
                Image(nsImage: qr)
                    .interpolation(.none)
                    .resizable()
                    .frame(width: 156, height: 156)
                    .padding(10)
                    .background(Color.white, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .shadow(color: .black.opacity(0.08), radius: 6, y: 2)
            }
            VStack(alignment: .leading, spacing: 8) {
                Text("使用另一台设备扫码加入")
                    .font(.system(size: 14, weight: .semibold))
                Text("支持 macOS / Windows / Android 局域网安全配对，端到端加密密钥仅通过配对通道直接交换。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Text("空间 #\(sync.currentSpaceIdShort()) · 端口 \(String(sync.localLanPort))")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
                Button(state.copiedCode ? "已复制配对码" : "复制配对码") {
                    vm.clipboard.copyIgnoringCapture(payload)
                    state.copiedCode = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2) { state.copiedCode = false }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .padding(.top, 2)
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    @ViewBuilder private var joinContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("粘贴或扫描目标设备的配对二维码，加入后本机历史记录会完整保留。")
                .font(.caption)
                .foregroundStyle(.secondary)

            HStack(spacing: 8) {
                TextField("", text: $state.pairingCodeInput, prompt: Text("粘贴另一台设备的配对码（purepaste://pair?...）"))
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                Button(state.busy ? "验证中…" : "导入加入") {
                    submitPairingCode()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(state.busy || state.pairingCodeInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }

            HStack(spacing: 8) {
                Button("从剪贴板读取") { importPairingCodeFromPasteboard() }
                    .controlSize(.small)
                Button("从二维码图片读取…") { importPairingCodeFromImage() }
                    .controlSize(.small)
                Button("摄像头扫码…") { importPairingCodeFromCamera() }
                    .controlSize(.small)
                Spacer()
            }

            if !state.feedback.isEmpty {
                Text(state.feedback)
                    .font(.caption)
                    .foregroundStyle(
                        state.feedback.contains("已验证") || state.feedback.contains("成功") || state.feedback.contains("已从")
                            ? .green : .red
                    )
            }
        }
    }

    @ViewBuilder private func joinAttemptPanel(_ attempt: NearbyJoinAttempt) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: attempt.state == .failed ? "exclamationmark.triangle.fill" : "checkmark.shield.fill")
                    .foregroundStyle(attempt.state == .failed ? .red : .blue)
                Text("目标设备：\(attempt.targetDeviceName)")
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                if attempt.state == .pending {
                    ProgressView().controlSize(.small)
                }
            }

            if attempt.state == .sasVerify {
                Text("请确认目标设备屏幕上显示的 6 位安全码与此一致：")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(SyncEngine.formatSASCode(attempt.comparisonCode))
                    .font(.system(size: 28, weight: .bold, design: .monospaced))
                    .foregroundStyle(.blue)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
                    .background(Color.blue.opacity(0.09), in: RoundedRectangle(cornerRadius: 10))
                HStack(spacing: 8) {
                    Spacer()
                    Button("不一致，取消", role: .destructive) { sync.confirmJoinAttempt(false) }
                    Button("安全码一致，确认加入") { sync.confirmJoinAttempt(true) }
                        .buttonStyle(.borderedProminent)
                }
            } else if attempt.state == .spaceConflict {
                Text(attempt.lastError ?? "切换至目标同步空间仅重建同步关系，本机已有剪贴板历史将完整保留。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                HStack(spacing: 8) {
                    Spacer()
                    Button("取消") { sync.cancelPendingSpaceSwitch() }
                    Button("保留本地历史并切换加入") { sync.confirmPendingSpaceSwitch() }
                        .buttonStyle(.borderedProminent)
                }
            } else {
                Text(attemptStatusText(state: attempt.state, lastError: attempt.lastError))
                    .font(.caption)
                    .foregroundStyle(attempt.state == .approved ? .green : (attempt.state == .pending ? .secondary : .red))
                if attempt.state == .failed {
                    HStack {
                        Spacer()
                        Button("清除状态") { sync.cancelPendingSpaceSwitch() }
                            .controlSize(.small)
                    }
                }
            }
        }
        .padding(12)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func submitPairingCode() {
        let trimmed = state.pairingCodeInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        state.busy = true
        state.feedback = ""
        Task {
            do {
                try await sync.importPairingPayload(trimmed)
                state.pairingCodeInput = ""
                state.feedback = "配对码已验证，请在下方确认加入"
            } catch {
                state.feedback = error.localizedDescription
            }
            state.busy = false
        }
    }

    private func attemptStatusText(state: PairingJoinState, lastError: String?) -> String {
        switch state {
        case .pending: return "正在建立安全会话并等待对方确认…"
        case .sasVerify: return "请核对本机与对方显示的 6 位安全码"
        case .approved: return "已成功加入该同步空间"
        case .spaceConflict: return lastError ?? "确认切换至目标同步空间"
        case .failed: return lastError ?? "加入未完成"
        }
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

    private func importPairingCodeFromPasteboard() {
        let pasteboard = NSPasteboard.general
        if let text = pasteboard.string(forType: .string), !text.isEmpty {
            state.pairingCodeInput = text
            state.feedback = "已从剪贴板读取配对码"
            return
        }
        if let data = pasteboard.data(forType: .png) ?? pasteboard.data(forType: .tiff),
           let code = decodeQRCode(data: data) {
            state.pairingCodeInput = code
            state.feedback = "已从剪贴板二维码读取配对码"
        } else {
            state.feedback = "剪贴板中没有可解析的配对码或二维码"
        }
    }

    private func importPairingCodeFromImage() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        guard panel.runModal() == .OK, let url = panel.url,
              let data = try? Data(contentsOf: url), let code = decodeQRCode(data: data) else {
            state.feedback = "未能从所选图片解析二维码"
            return
        }
        state.pairingCodeInput = code
        state.feedback = "二维码解析成功"
    }

    private func importPairingCodeFromCamera() {
        let scanner = CameraQRScanner()
        state.cameraScanner = scanner
        state.feedback = "正在申请摄像头权限…"
        scanner.start { result in
            state.cameraScanner = nil
            switch result {
            case .success(let code):
                state.pairingCodeInput = code
                state.feedback = "摄像头二维码解析成功"
            case .failure(let error):
                state.feedback = error.localizedDescription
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

// MARK: - 设置页内嵌「云端剪贴板记录与设备」只读端到端解密视图

@MainActor
private final class CloudInspectorState: ObservableObject {
    @Published var tab: Int = 0
    @Published var loading: Bool = false
    @Published var errorMessage: String?
    @Published var status: HubStatusSnapshot?
    @Published var devices: [HubDeviceSnapshot] = []
    @Published var records: [DecryptedCloudRecord] = []
    @Published var nextBefore: Int64?
    @Published var hasMore: Bool = false
    @Published var totalRecords: Int64 = 0
}

struct CloudInspectorSheetView: View {
    @ObservedObject var vm: AppViewModel
    @ObservedObject var sync: SyncEngine
    @StateObject private var state = CloudInspectorState()
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Text("云端记录与设备")
                    .font(.headline)
                StatusPill(
                    text: sync.hubConnected
                        ? (sync.hubServerVersion.map { "已连接 · 服务端 v\($0)" } ?? "已连接")
                        : "未连接",
                    color: sync.hubConnected ? .green : .orange
                )
                Spacer()
                if state.loading {
                    ProgressView().controlSize(.small)
                }
                Button {
                    Task { await reload(reset: true) }
                } label: {
                    Label("刷新", systemImage: "arrow.clockwise")
                }
                .controlSize(.small)
                .disabled(state.loading)

                Button("关闭") { dismiss() }
                    .controlSize(.small)
            }

            if let status = state.status {
                let formatter = ByteCountFormatter()
                let ratio = status.maxBytes > 0 ? min(1.0, Double(status.usedBytes) / Double(status.maxBytes)) : 0
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("云端存储")
                            .font(.system(size: 12, weight: .semibold))
                        Spacer()
                        Text("\(Int((ratio * 100).rounded()))%")
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                    ProgressView(value: ratio)
                    let retentionText = status.retentionDays > 0 ? "保留 \(status.retentionDays) 天" : "永久保留"
                    Text("已用 \(formatter.string(fromByteCount: status.usedBytes)) / \(formatter.string(fromByteCount: status.maxBytes)) · 记录 \(status.itemCount)/\(status.maxItems > 0 ? "\(status.maxItems)" : "不限") · 附件 \(status.blobCount) · \(retentionText)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(10)
                .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }

            Picker("视图", selection: $state.tab) {
                Text("云端剪贴板记录 (\(state.totalRecords))").tag(0)
                Text("云端设备 (\(state.devices.count))").tag(1)
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            if let err = state.errorMessage {
                Label(err, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            if state.tab == 0 {
                if state.loading && state.records.isEmpty {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("正在端到端解密云端记录…").font(.caption).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if state.records.isEmpty {
                    Text("当前无云端剪贴板记录")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 8) {
                            ForEach(state.records) { record in
                                CloudRecordRowView(record: record, redactSecrets: vm.settings.redactSecrets, sync: sync)
                            }
                            if state.hasMore {
                                Button(state.loading ? "加载中…" : "加载更多") {
                                    Task { await reload(reset: false) }
                                }
                                .controlSize(.small)
                                .disabled(state.loading)
                                .padding(.vertical, 6)
                            }
                        }
                    }
                }
            } else {
                if state.loading && state.devices.isEmpty {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("正在加载云端设备…").font(.caption).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if state.devices.isEmpty {
                    Text("Hub 暂未返回设备记录")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 8) {
                            ForEach(state.devices) { device in
                                HStack(spacing: 10) {
                                    Image(systemName: platformSymbol(device.platform))
                                        .font(.system(size: 14))
                                        .foregroundStyle(device.online ? .green : .secondary)
                                        .frame(width: 22)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(device.deviceName).font(.system(size: 13, weight: .medium))
                                        Text("\(SyncEngine.formatPlatformName(device.platform)) · ID \(device.deviceId.prefix(8))")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    StatusPill(text: device.online ? "在线" : "离线", color: device.online ? .green : .secondary)
                                }
                                .padding(10)
                                .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            }
                        }
                    }
                }
            }
        }
        .padding(18)
        .frame(width: 560, height: 480)
        .onAppear {
            Task { await reload(reset: true) }
        }
    }

    private func reload(reset: Bool) async {
        guard !state.loading else { return }
        state.loading = true
        state.errorMessage = nil
        defer { state.loading = false }
        do {
            let before = reset ? nil : state.nextBefore
            async let devSnap = sync.hubDeviceSnapshot()
            async let recPage = sync.fetchDecryptedCloudRecords(before: before, limit: 30)
            let (devicesValue, recordsValue) = try await (devSnap, recPage)
            state.devices = devicesValue.devices
            state.status = devicesValue.hubStatus
            state.records = reset ? recordsValue.records : state.records + recordsValue.records
            state.nextBefore = recordsValue.nextBeforeSequence
            state.hasMore = recordsValue.hasMore
            state.totalRecords = recordsValue.total
        } catch {
            state.errorMessage = "读取云端快照失败：\(error.localizedDescription)"
        }
    }

    private func platformSymbol(_ platform: String) -> String {
        let lower = platform.lowercased()
        if lower.contains("mac") { return "laptopcomputer" }
        if lower.contains("win") { return "desktopcomputer" }
        if lower.contains("android") { return "smartphone" }
        return "display"
    }
}
