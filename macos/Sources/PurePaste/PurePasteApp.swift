import AppKit
import SwiftUI

@MainActor
final class PurePasteAppDelegate: NSObject, NSApplicationDelegate {
    private var viewModel: AppViewModel?

    func applicationDidFinishLaunching(_ notification: Notification) {
        do {
            let vm = try AppViewModel()
            self.viewModel = vm
            NSApp.setActivationPolicy(vm.settings.dockIcon ? .regular : .accessory)
            vm.panelController.setupPanel(rootView: DockView(vm: vm), initialHeight: vm.settings.windowHeight)
            if !vm.settings.onboardingCompleted {
                vm.panelController.openOnboardingWindow(rootView: OnboardingView(vm: vm))
            }
        } catch {
            let alert = NSAlert()
            alert.messageText = "PurePaste 启动失败"
            alert.informativeText = error.localizedDescription
            alert.runModal()
            NSApp.terminate(nil)
        }
    }
}

@main
enum PurePasteMain {
    static func main() {
        let app = NSApplication.shared
        let delegate = PurePasteAppDelegate()
        app.delegate = delegate
        app.run()
    }
}
