import AppKit
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class OnboardingState: ObservableObject {
    @Published var step = 0
    @Published var accessibilityTrusted = FloatingPanelController.isAccessibilityTrusted()
}

public struct OnboardingView: View {
    @ObservedObject var vm: AppViewModel
    @StateObject private var state = OnboardingState()
    @StateObject private var localNetworkProbe = LocalNetworkPermissionProbe()

    public init(vm: AppViewModel) { self.vm = vm }

    public var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                ForEach(0..<4, id: \.self) { index in
                    Capsule().fill(index <= state.step ? Color.accentColor : Color.secondary.opacity(0.2))
                        .frame(height: 4)
                }
            }
            .padding(24)

            Group {
                switch state.step {
                case 0: welcome
                case 1: permissions
                case 2: shortcuts
                default: exclusions
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.horizontal, 44)

            Divider()
            HStack {
                if state.step > 0 { Button("上一步") { state.step -= 1 } }
                Spacer()
                if state.step < 3 {
                    Button("继续") { state.step += 1 }.buttonStyle(.borderedProminent)
                } else {
                    Button("开始使用 PurePaste") {
                        vm.settings.onboardingCompleted = true
                        vm.saveSettings()
                        vm.panelController.closeOnboardingWindow()
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
            .padding(20)
        }
        .frame(width: 680, height: 500)
        .onAppear { localNetworkProbe.refresh() }
    }

    private var welcome: some View {
        VStack(spacing: 18) {
            Image(systemName: "doc.on.clipboard.fill").font(.system(size: 72)).foregroundStyle(.blue)
            Text("欢迎使用 PurePaste").font(.largeTitle.bold())
            Text("纯原生、本地优先的剪贴板管理器。历史默认只保存在这台 Mac；启用同步后，也始终通过端到端加密传输。")
                .multilineTextAlignment(.center).foregroundStyle(.secondary).frame(maxWidth: 500)
        }
    }

    private var permissions: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("完成系统权限设置").font(.title2.bold())
            permissionRow("辅助功能", detail: "用于把所选内容粘贴回原应用", granted: state.accessibilityTrusted) {
                FloatingPanelController.openAccessibilitySettings()
            }
            permissionRow(
                "本地网络",
                detail: "用于发现附近设备并满速直传 · \(localNetworkProbe.status.title)",
                granted: localNetworkProbe.status.granted
            ) {
                localNetworkProbe.openSystemSettings()
            }
            permissionRow("剪贴板与文件", detail: "首次读取或打开文件时由系统按需提示", granted: true) {}
            Button("刷新权限状态") {
                state.accessibilityTrusted = FloatingPanelController.isAccessibilityTrusted()
                localNetworkProbe.refresh()
            }
        }
    }

    private func permissionRow(
        _ title: String, detail: String, granted: Bool, action: @escaping () -> Void
    ) -> some View {
        HStack {
            Image(systemName: granted ? "checkmark.circle.fill" : "exclamationmark.circle")
                .foregroundStyle(granted ? .green : .orange).font(.title2)
            VStack(alignment: .leading) { Text(title).font(.headline); Text(detail).font(.caption).foregroundStyle(.secondary) }
            Spacer()
            if !granted { Button("前往设置", action: action) }
        }
        .padding(12).background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
    }

    private var shortcuts: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("设置全局快捷键").font(.title2.bold())
            Text("点击右侧按钮后直接按下组合键；录制期间不会触发现有快捷键。")
                .foregroundStyle(.secondary)
            HStack { Text("唤起剪贴板"); Spacer(); ShortcutRecorderButton(shortcut: $vm.settings.openClipboardShortcut).frame(width: 180, height: 28) }
            HStack { Text("打开偏好设置"); Spacer(); ShortcutRecorderButton(shortcut: $vm.settings.openPreferenceShortcut).frame(width: 180, height: 28) }
        }
    }

    private var exclusions: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("排除不应采集的应用").font(.title2.bold())
            Text("密码管理器已默认排除。你也可以选择其他应用，PurePaste 将忽略来自它们的剪贴板变化。")
                .foregroundStyle(.secondary)
            ForEach(vm.settings.excludedAppIds, id: \.self) { id in
                HStack { Text(id).font(.system(.body, design: .monospaced)); Spacer(); Button("移除") { vm.settings.excludedAppIds.removeAll { $0 == id } } }
            }
            Button("选择应用…") { chooseExcludedApplication() }
        }
    }

    private func chooseExcludedApplication() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.allowsMultipleSelection = true
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        guard panel.runModal() == .OK else { return }
        for url in panel.urls {
            if let bundle = Bundle(url: url), let id = bundle.bundleIdentifier,
               !vm.settings.excludedAppIds.contains(id) { vm.settings.excludedAppIds.append(id) }
        }
    }
}
