import AppKit
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class OnboardingState: ObservableObject {
    @Published var step: Int
    @Published var accessibilityTrusted = FloatingPanelController.isAccessibilityTrusted()

    init(initialStep: Int = 0) {
        self.step = initialStep
    }
}

struct OnboardingView: View {
    @ObservedObject var vm: AppViewModel
    @StateObject private var state: OnboardingState
    @StateObject private var localNetworkProbe = LocalNetworkPermissionProbe()

    init(vm: AppViewModel, initialStep: Int = 0) {
        self.vm = vm
        _state = StateObject(wrappedValue: OnboardingState(initialStep: initialStep))
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                ForEach(0..<5, id: \.self) { index in
                    Capsule()
                        .fill(index <= state.step ? Color.accentColor : Color.secondary.opacity(0.18))
                        .frame(height: 4)
                }
            }
            .padding(.horizontal, 28)
            .padding(.top, 22)
            .padding(.bottom, 12)

            Group {
                switch state.step {
                case 0: welcome
                case 1: permissions
                case 2: shortcuts
                case 3: exclusions
                default: readyStep
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.horizontal, 44)

            Divider()
            HStack {
                if state.step > 0 {
                    Button("上一步") { withAnimation(.easeInOut(duration: 0.16)) { state.step -= 1 } }
                }
                Spacer()
                if state.step < 4 {
                    HStack(spacing: 10) {
                        if vm.settings.onboardingCompleted && state.step == 1 {
                            Button("完成") { vm.panelController.closeOnboardingWindow() }
                                .buttonStyle(.borderedProminent)
                            Button("继续完整引导") { withAnimation(.easeInOut(duration: 0.16)) { state.step += 1 } }
                        } else {
                            Button("继续") { withAnimation(.easeInOut(duration: 0.16)) { state.step += 1 } }
                                .buttonStyle(.borderedProminent)
                        }
                    }
                } else {
                    HStack(spacing: 10) {
                        Button("打开多端同步设置") {
                            vm.settings.onboardingCompleted = true
                            vm.saveSettings()
                            vm.panelController.closeOnboardingWindow()
                            vm.panelController.openSettingsWindow(vm: vm, initialSection: .sync)
                        }
                        Button("开始使用 PurePaste") {
                            vm.settings.onboardingCompleted = true
                            vm.saveSettings()
                            vm.panelController.closeOnboardingWindow()
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 16)
        }
        .frame(width: 680, height: 500)
        .background(Color(nsColor: .windowBackgroundColor))
        .onAppear {
            state.accessibilityTrusted = FloatingPanelController.isAccessibilityTrusted()
            localNetworkProbe.refresh()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            // 从系统设置授权后切回应用，自动刷新权限状态无需手动点刷新
            state.accessibilityTrusted = FloatingPanelController.isAccessibilityTrusted()
            if state.step == 1 && !localNetworkProbe.status.granted {
                localNetworkProbe.refresh()
            }
        }
    }

    private var welcome: some View {
        VStack(spacing: 16) {
            if let icon = NSApp.applicationIconImage {
                Image(nsImage: icon)
                    .resizable()
                    .frame(width: 86, height: 86)
                    .shadow(color: .black.opacity(0.14), radius: 10, y: 4)
            } else {
                Image(systemName: "doc.on.clipboard.fill")
                    .font(.system(size: 64))
                    .foregroundStyle(.blue)
            }
            Text("欢迎使用 PurePaste")
                .font(.system(size: 28, weight: .bold))
            Text("纯原生、本地优先的剪贴板管理器。剪贴板历史默认仅保存在这台 Mac；开启局域网或 Hub 同步后，全程端到端加密传输。")
                .font(.system(size: 13.5))
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .frame(maxWidth: 460)
        }
    }

    private var permissions: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text("完成系统权限设置").font(.system(size: 20, weight: .bold))
                Text("授予必要权限后，即可一键将历史内容粘贴回原应用并在局域网内满速直传。")
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
            }
            permissionRow(
                "辅助功能",
                detail: state.accessibilityTrusted
                    ? "用于把选中的剪贴板条目自动粘贴回当前活跃应用"
                    : "用于自动粘贴回当前活跃应用（重装/换证书后若已有旧开关，请先移除再重新勾选）",
                state: state.accessibilityTrusted ? .granted : .needsAttention
            ) {
                FloatingPanelController.openAccessibilitySettings()
            }
            permissionRow(
                "本地网络",
                detail: "用于发现局域网设备并满速直传 · \(localNetworkProbe.status.title)",
                state: localNetworkRowState
            ) {
                localNetworkProbe.openSystemSettings()
            }
            permissionRow("剪贴板与文件", detail: "首次读取或打开文件时由系统按需提示", state: .granted) {}
            HStack {
                Button("刷新权限状态") {
                    state.accessibilityTrusted = FloatingPanelController.isAccessibilityTrusted()
                    localNetworkProbe.refresh()
                }
                .controlSize(.small)
                Spacer()
            }
        }
    }

    private enum PermissionRowState {
        case granted
        case checking
        case needsAttention
    }

    private var localNetworkRowState: PermissionRowState {
        switch localNetworkProbe.status {
        case .granted: return .granted
        case .unknown, .checking: return .checking
        case .denied, .unavailable: return .needsAttention
        }
    }

    private func permissionRow(
        _ title: String, detail: String, state: PermissionRowState, action: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 12) {
            Group {
                switch state {
                case .granted:
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                        .font(.system(size: 20))
                case .checking:
                    ProgressView()
                        .controlSize(.small)
                        .frame(width: 20, height: 20)
                case .needsAttention:
                    Image(systemName: "exclamationmark.circle.fill")
                        .foregroundStyle(.orange)
                        .font(.system(size: 20))
                }
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 13.5, weight: .semibold))
                Text(detail).font(.system(size: 11.5)).foregroundStyle(.secondary)
            }
            Spacer()
            if state == .needsAttention {
                Button("前往设置", action: action)
                    .controlSize(.small)
            }
        }
        .padding(12)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75)
        )
    }

    private var shortcuts: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text("设置全局快捷键").font(.system(size: 20, weight: .bold))
                Text("点击右侧按钮后直接按下组合键；录制期间不会触发现有快捷键。")
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
            }
            VStack(spacing: 0) {
                HStack {
                    Text("唤起剪贴板窗口").font(.system(size: 13.5))
                    Spacer()
                    ShortcutRecorderButton(shortcut: $vm.settings.openClipboardShortcut) { recording in
                        if recording {
                            vm.panelController.suspendHotKeys()
                        } else {
                            vm.resumeHotKeysAfterRecording()
                        }
                    }
                    .frame(width: 180, height: 28)
                }
                .padding(14)
                Divider().padding(.leading, 14)
                HStack {
                    Text("打开设置").font(.system(size: 13.5))
                    Spacer()
                    ShortcutRecorderButton(shortcut: $vm.settings.openPreferenceShortcut) { recording in
                        if recording {
                            vm.panelController.suspendHotKeys()
                        } else {
                            vm.resumeHotKeysAfterRecording()
                        }
                    }
                    .frame(width: 180, height: 28)
                }
                .padding(14)
            }
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75)
            )
            if let conflict = vm.hotKeyConflictMessage {
                Text(conflict)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.red)
            }
        }
    }

    private var exclusions: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text("排除不应采集的应用").font(.system(size: 20, weight: .bold))
                Text("密码管理器已默认排除。你也可以添加其他敏感应用，PurePaste 将忽略它们的剪贴板变化。")
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
            }
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(Array(vm.settings.excludedAppIds.enumerated()), id: \.element) { idx, id in
                        let appMeta = excludedAppMeta(bundleId: id)
                        HStack(spacing: 10) {
                            if let icon = appMeta.icon {
                                Image(nsImage: icon)
                                    .resizable()
                                    .frame(width: 22, height: 22)
                                    .clipShape(RoundedRectangle(cornerRadius: 5))
                            } else {
                                Image(systemName: "lock.app.dashed")
                                    .font(.system(size: 16))
                                    .foregroundStyle(.secondary)
                                    .frame(width: 22, height: 22)
                            }
                            VStack(alignment: .leading, spacing: 1) {
                                Text(appMeta.name).font(.system(size: 12.5, weight: .medium))
                                Text(id).font(.system(size: 10.5, design: .monospaced)).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("移除", role: .destructive) {
                                vm.settings.excludedAppIds.removeAll { $0 == id }
                                vm.saveSettings()
                            }
                            .buttonStyle(.borderless)
                            .font(.system(size: 12))
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        if idx < vm.settings.excludedAppIds.count - 1 {
                            Divider().padding(.leading, 46)
                        }
                    }
                }
            }
            .frame(maxHeight: 165)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75)
            )
            Button("选择应用…") {
                let added = pickExcludedApplicationBundleIds(existing: vm.settings.excludedAppIds)
                if !added.isEmpty {
                    vm.settings.excludedAppIds.append(contentsOf: added)
                    vm.saveSettings()
                }
            }
            .controlSize(.small)
        }
    }

    private var readyStep: some View {
        VStack(spacing: 16) {
            Image(systemName: "checkmark.seal.fill")
                .font(.system(size: 56))
                .foregroundStyle(.green)
            Text("一切准备就绪")
                .font(.system(size: 24, weight: .bold))
            Text("随时按下 \(ShortcutCodec.displayLabel(vm.settings.openClipboardShortcut)) 唤出剪贴板，或前往设置页开启局域网与 Go Hub 多端端到端同步。")
                .font(.system(size: 13.5))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 460)
        }
    }
}
