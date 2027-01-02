import AppKit
import Combine
import SwiftUI

@MainActor
final class PurePasteAppDelegate: NSObject, NSApplicationDelegate {
    private var viewModel: AppViewModel?
    private var pairCancellable: AnyCancellable?
    private var promptedPairRequestId: String?
    private var pairApprovalPanel: NSPanel?

    func applicationDidFinishLaunching(_ notification: Notification) {
        do {
            let vm = try AppViewModel()
            self.viewModel = vm
            NSApp.setActivationPolicy(vm.settings.dockIcon ? .regular : .accessory)
            vm.panelController.setupPanel(rootView: DockView(vm: vm), initialHeight: vm.settings.windowHeight)
            observeIncomingPairing(vm)
            if !vm.settings.onboardingCompleted {
                vm.panelController.openOnboardingWindow(rootView: OnboardingView(vm: vm))
            } else if !FloatingPanelController.isAccessibilityTrusted() {
                // 重装或换证书导致辅助功能权限失效时，启动即打开引导页并直达权限步骤
                vm.panelController.openOnboardingWindow(rootView: OnboardingView(vm: vm, initialStep: 1))
            }
        } catch {
            let alert = NSAlert()
            alert.messageText = "PurePaste 启动失败"
            alert.informativeText = error.localizedDescription
            alert.runModal()
            NSApp.terminate(nil)
        }
    }

    private func observeIncomingPairing(_ vm: AppViewModel) {
        pairCancellable = vm.sync.$incomingPairRequest
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak vm] request in
                guard let self, let vm else { return }
                guard let request else {
                    self.dismissPairApprovalPanel()
                    return
                }
                guard request.comparisonCode != "------",
                      self.promptedPairRequestId != request.requestId else { return }
                self.promptedPairRequestId = request.requestId
                // 若用户当前已在「设置 -> 多端同步」页面内看到内联审批横幅，则不重复弹出悬浮配对窗避免重叠干扰。
                if vm.panelController.isSettingsWindowOnSyncSection {
                    return
                }
                self.presentPairApprovalPanel(request: request, vm: vm)
            }
    }

    private func presentPairApprovalPanel(request: IncomingPairRequest, vm: AppViewModel) {
        dismissPairApprovalPanel()
        let formattedCode = SyncEngine.formatSASCode(request.comparisonCode)
        let platformLabel = SyncEngine.formatPlatformName(request.platform)
        let content = VStack(spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: "checkmark.shield.fill")
                    .font(.system(size: 24))
                    .foregroundStyle(.blue)
                VStack(alignment: .leading, spacing: 2) {
                    Text("收到局域网配对请求")
                        .font(.system(size: 15, weight: .bold))
                    Text("「\(request.deviceName)」（\(platformLabel)）请求加入同步空间")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                Spacer()
            }
            Text(formattedCode)
                .font(.system(size: 30, weight: .bold, design: .monospaced))
                .foregroundStyle(.blue)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
                .background(Color.blue.opacity(0.1), in: RoundedRectangle(cornerRadius: 12))
            Text("请确认对方设备屏幕上的 6 位安全码与此一致")
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
            HStack(spacing: 10) {
                Button("拒绝", role: .destructive) {
                    vm.sync.rejectIncomingPairRequest()
                    self.dismissPairApprovalPanel()
                }
                .controlSize(.large)
                Button("确认同意") {
                    vm.sync.approveIncomingPairRequest()
                    self.dismissPairApprovalPanel()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
            }
        }
        .padding(20)
        .frame(width: 360)

        let hosting = NSHostingController(rootView: content)
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 360, height: 225),
            styleMask: [.titled, .closable, .nonactivatingPanel, .hudWindow],
            backing: .buffered,
            defer: false
        )
        panel.title = "PurePaste 局域网配对"
        panel.level = .floating
        panel.isFloatingPanel = true
        panel.contentViewController = hosting
        panel.center()
        panel.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        pairApprovalPanel = panel
    }

    private func dismissPairApprovalPanel() {
        pairApprovalPanel?.orderOut(nil)
        pairApprovalPanel = nil
    }

    func applicationWillTerminate(_ notification: Notification) {
        viewModel?.db.flushSettings()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if let vm = viewModel {
            if !vm.settings.onboardingCompleted {
                vm.panelController.openOnboardingWindow(rootView: OnboardingView(vm: vm))
            } else if !flag {
                vm.panelController.openSettingsWindow(vm: vm)
            }
        }
        return true
    }
}

@main
enum PurePasteMain {
    static func main() {
        // 关闭 macOS CoreGraphics 字体平滑加粗，与 EcoPaste（WebKit antialiased）保持完全一致的纤细字重。
        UserDefaults.standard.set(0, forKey: "AppleFontSmoothing")
        UserDefaults.standard.set(true, forKey: "CGFontRenderingFontSmoothingDisabled")
        let app = NSApplication.shared
        let delegate = PurePasteAppDelegate()
        app.delegate = delegate
        app.run()
    }
}
