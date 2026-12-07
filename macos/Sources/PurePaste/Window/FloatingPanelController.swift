import AppKit
import Carbon
import ServiceManagement
import SwiftUI

/// 单例设置窗口的持久化路由状态，避免重复打开设置窗口时重建视图树或丢失未保存表单输入。
@MainActor
public final class SettingsWindowRouter: ObservableObject {
    @Published public var section: SettingsView.SettingsSection

    public init(section: SettingsView.SettingsSection = .general) {
        self.section = section
    }
}

/// 原生 NSPanel 浮窗控制器（1:1 对齐 EcoPaste macOS 窗口行为）：
/// - 使用物理屏幕边界 `screen.frame`，底部模式下横向铺满（左右各 16pt）且直接覆盖 Dock；
/// - 独立无焦点系统级预览窗（不抢焦点、不截断鼠标事件）；
/// - 动态注册/注销「唤起剪贴板」与「打开偏好设置」双全局快捷键 + LatencyCritical 防休眠保活；
/// - SMAppService 真开机自启 + 辅助功能权限实时检测。
@MainActor
public final class FloatingPanelController: NSObject, NSWindowDelegate, NSPopoverDelegate {
    private static let rememberedFrameKey = "purepaste_remembered_dock_frame_v1"

    private var panel: NSPanel?
    private weak var searchTextField: NSTextField?
    private var searchFieldEditor: SearchFieldEditor?
    private var onSearchEditorChange: ((String, Bool) -> Void)?
    private var previewPanel: NSPanel?
    private var settingsWindow: NSWindow?
    private var onboardingWindow: NSWindow?
    private var statusItem: NSStatusItem?
    private var clipboardHotKeyRef: EventHotKeyRef?
    private var preferenceHotKeyRef: EventHotKeyRef?
    private var eventHandlerRef: EventHandlerRef?
    private var localKeyMonitor: Any?
    private var localScrollMonitor: Any?
    private var localMouseMonitor: Any?
    private var globalMouseMonitor: Any?
    private var hostedPopover: NSPopover?
    private var hostedPopoverId: String?
    private var hostedPopoverOnDismiss: (() -> Void)?
    private var isDismissingPopovers: Bool = false
    public let settingsRouter = SettingsWindowRouter()
    private var pasteTargetPID: pid_t?
    private var latencyActivity: NSObjectProtocol?
    private var currentPositionMode: WindowPositionMode = .followCursor
    private var autoHideSuspendCount: Int = 0
    private var resizeStartMouseY: CGFloat?
    private var resizeStartHeight: CGFloat?

    public var isPinned: Bool = false
    public var hasActiveModal: Bool = false
    public var onDismissPopovers: (() -> Void)?
    public var isClipboardPaused: Bool = false
    public var onTogglePanel: (() -> Void)?
    public var onPanelOpening: (() -> Void)?
    public var onOpenSettings: (() -> Void)?
    public var onTogglePauseClipboard: (() -> Void)?
    public var onCheckUpdate: (() -> Void)?
    public var onQuit: (() -> Void)?
    public var onWakeFromSleep: (() -> Void)?
    public var onPanelKeyDown: ((NSEvent) -> Bool)?
    public var onModifierFlagsChanged: ((NSEvent.ModifierFlags) -> Void)?
    public var onPanelHidden: (() -> Void)?
    public var onPanelHeightChanged: ((Double) -> Void)?

    public func setupPanel<Content: View>(rootView: Content, initialHeight: Double = 340) {
        if latencyActivity == nil {
            latencyActivity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
                reason: "PurePaste Global Hotkey & Clipboard Listener"
            )
        }

        let hosting = FirstMouseHostingView(rootView: rootView)
        hosting.autoresizingMask = [.width, .height]
        hosting.wantsLayer = true
        hosting.layer?.backgroundColor = NSColor.clear.cgColor

        let clampedHeight = min(680, max(250, initialHeight))
        let p = NonActivatingClipboardPanel(
            contentRect: NSRect(x: 0, y: 0, width: 1280, height: clampedHeight),
            styleMask: [.nonactivatingPanel, .borderless, .resizable],
            backing: .buffered,
            defer: false
        )
        p.isFloatingPanel = true
        p.animationBehavior = .none
        p.level = .popUpMenu
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.hidesOnDeactivate = false
        p.isMovableByWindowBackground = false
        p.minSize = NSSize(width: 680, height: 250)
        p.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: 680)
        p.delegate = self

        let bounds = p.contentRect(forFrameRect: p.frame)
        let glassView = NSGlassEffectView(frame: bounds)
        glassView.style = .regular
        glassView.cornerRadius = 26
        glassView.tintColor = nil
        glassView.autoresizingMask = [.width, .height]
        hosting.frame = glassView.bounds
        glassView.contentView = hosting

        p.contentView = glassView
        let preventsSel = NSSelectorFromString("_setPreventsActivation:")
        if p.responds(to: preventsSel) {
            p.perform(preventsSel, with: NSNumber(value: true))
        }
        self.panel = p

        let wsCenter = NSWorkspace.shared.notificationCenter
        wsCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.onWakeFromSleep?() }
        }
        wsCenter.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.hidePanelIfUnpinned() }
        }
        wsCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            let pid = app.processIdentifier
            let ownPid = NSRunningApplication.current.processIdentifier
            if pid > 0 && pid != ownPid {
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.pasteTargetPID = pid
                    if self.autoHideSuspendCount == 0 && !self.hasActiveModal {
                        self.hidePanelIfUnpinned()
                    }
                }
            }
        }

        // 全局外部点击 0ms 立即收起：点击落在主面板、预览浮窗与托管原生 NSPopover 之外时，一次性关闭悬浮框并缩回主面板。
        globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let panel = self.panel, panel.isVisible,
                      !self.isPinned, self.autoHideSuspendCount == 0, !self.hasActiveModal else { return }
                let loc = NSEvent.mouseLocation
                if !self.isPointInsidePanelOrPopovers(loc, panel: panel) {
                    self.hidePanelIfUnpinned()
                }
            }
        }

        // 应用内其他窗口点击或 NSPopover 捕获外部点击路由到本地事件时，同样按屏幕坐标 0ms 同步收起，且不拦截原点击事件。
        localMouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] event in
            guard let self, let panel = self.panel, panel.isVisible,
                  !self.isPinned, self.autoHideSuspendCount == 0, !self.hasActiveModal else {
                return event
            }
            let loc = NSEvent.mouseLocation
            if !self.isPointInsidePanelOrPopovers(loc, panel: panel) {
                self.hidePanelIfUnpinned()
            } else if let win = event.window, !self.isWindowPanelOrChildPopover(win, panel: panel) {
                self.hidePanelIfUnpinned()
            }
            return event
        }

        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { [weak self] event in
            guard let self, let panel = self.panel, panel.isVisible, panel.isKeyWindow else {
                return event
            }
            if event.type == .flagsChanged {
                self.onModifierFlagsChanged?(event.modifierFlags)
                return event
            }
            if self.onPanelKeyDown?(event) == true {
                return nil
            }
            return event
        }

        // 鼠标垂直滚轮自动映射为卡片列表横向滚动（1:1 对齐 EcoPaste List.tsx 滚轮体验）。
        localScrollMonitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel]) { [weak self] event in
            guard let self, let panel = self.panel, panel.isVisible, event.window === panel else {
                return event
            }
            let dy = event.scrollingDeltaY
            let dx = event.scrollingDeltaX
            guard abs(dy) > 0.01, abs(dx) < 0.01,
                  let scrollView = Self.findHorizontalScrollView(in: panel.contentView) else {
                return event
            }
            let clipView = scrollView.contentView
            let docWidth = scrollView.documentView?.bounds.width ?? 0
            let maxX = max(0, docWidth - clipView.bounds.width)
            guard maxX > 0 else { return event }
            let delta = event.hasPreciseScrollingDeltas ? -dy : -dy * 24.0
            let targetX = min(maxX, max(0, clipView.bounds.origin.x + delta))
            clipView.scroll(to: NSPoint(x: targetX, y: clipView.bounds.origin.y))
            scrollView.reflectScrolledClipView(clipView)
            return nil
        }
    }

    private static func findHorizontalScrollView(in root: NSView?) -> NSScrollView? {
        guard let root else { return nil }
        if let sv = root as? NSScrollView,
           let doc = sv.documentView,
           doc.bounds.width > sv.contentView.bounds.width + 1 {
            return sv
        }
        for child in root.subviews {
            if let found = findHorizontalScrollView(in: child) {
                return found
            }
        }
        return nil
    }

    /// 显式托管原生 NSPopover（保留原生指向箭头、Liquid Glass 与自动贴边翻转，同时 0ms 无动画关闭且零全局通知拦截）。
    public func showNativePopover<Content: View>(
        id: String,
        from anchorView: NSView,
        preferredEdge: NSRectEdge = .maxY,
        onDismiss: @escaping () -> Void,
        @ViewBuilder content: () -> Content
    ) {
        guard anchorView.window != nil else { return }
        if hostedPopoverId == id, let existing = hostedPopover, existing.isShown {
            hostedPopoverOnDismiss = onDismiss
            return
        }
        dismissNativePopover(notifyDismiss: true)

        let popover = NSPopover()
        popover.animates = false
        popover.behavior = .transient
        popover.delegate = self

        let hostingController = NSHostingController(rootView: content())
        hostingController.sizingOptions = .preferredContentSize
        popover.contentViewController = hostingController

        hostedPopover = popover
        hostedPopoverId = id
        hostedPopoverOnDismiss = onDismiss

        popover.show(relativeTo: anchorView.bounds, of: anchorView, preferredEdge: preferredEdge)
        popover.contentViewController?.view.window?.animationBehavior = .none
    }

    public func dismissNativePopover(id: String? = nil, notifyDismiss: Bool = false) {
        if let id, hostedPopoverId != id { return }
        guard let popover = hostedPopover else { return }
        let dismissCallback = hostedPopoverOnDismiss
        hostedPopover = nil
        hostedPopoverId = nil
        hostedPopoverOnDismiss = nil

        let prevDismissing = isDismissingPopovers
        isDismissingPopovers = true
        popover.animates = false
        popover.contentViewController?.view.window?.animationBehavior = .none
        if popover.isShown {
            popover.close()
        }
        isDismissingPopovers = prevDismissing
        if notifyDismiss {
            dismissCallback?()
        }
    }

    public func popoverWillClose(_ notification: Notification) {
        guard let popover = notification.object as? NSPopover, popover === hostedPopover else { return }
        popover.animates = false
        popover.contentViewController?.view.window?.animationBehavior = .none
        let dismissCallback = hostedPopoverOnDismiss
        hostedPopover = nil
        hostedPopoverId = nil
        hostedPopoverOnDismiss = nil
        dismissCallback?()

        guard !isDismissingPopovers, let panel, panel.isVisible,
              !isPinned, autoHideSuspendCount == 0, !hasActiveModal else { return }
        // 若 NSPopover 先行捕获主面板外的鼠标点击并触发关闭（非 Esc 键），0ms 联动收起主面板。
        if NSApp.currentEvent?.type != .keyDown && !panel.frame.contains(NSEvent.mouseLocation) {
            hidePanelIfUnpinned()
        }
    }

    isolated deinit {
        if let localKeyMonitor { NSEvent.removeMonitor(localKeyMonitor) }
        if let localScrollMonitor { NSEvent.removeMonitor(localScrollMonitor) }
        if let localMouseMonitor { NSEvent.removeMonitor(localMouseMonitor) }
        if let globalMouseMonitor { NSEvent.removeMonitor(globalMouseMonitor) }
    }

    private func isPointInsidePanelOrPopovers(_ loc: NSPoint, panel: NSPanel) -> Bool {
        if panel.frame.contains(loc) { return true }
        if let pf = previewPanel, pf.isVisible {
            let visibleCard = NSRect(
                x: pf.frame.minX + Self.previewShadowInsetX,
                y: pf.frame.minY + Self.previewShadowInsetBottom,
                width: max(0, pf.frame.width - Self.previewShadowInsetX * 2),
                height: max(0, pf.frame.height - Self.previewShadowInsetTop - Self.previewShadowInsetBottom)
            )
            if visibleCard.contains(loc) { return true }
        }
        for child in panel.childWindows ?? [] where child.isVisible {
            if child.frame.contains(loc) { return true }
        }
        if let popover = hostedPopover, popover.isShown,
           let popWin = popover.contentViewController?.view.window,
           popWin.isVisible, popWin.frame.contains(loc) {
            return true
        }
        return false
    }

    private func isWindowPanelOrChildPopover(_ win: NSWindow, panel: NSPanel) -> Bool {
        if win === panel || win === previewPanel || win.parent === panel || win.sheetParent === panel {
            return true
        }
        if panel.childWindows?.contains(where: { $0 === win }) == true {
            return true
        }
        if let popover = hostedPopover, popover.isShown,
           popover.contentViewController?.view.window === win {
            return true
        }
        return false
    }

    public func windowDidResignKey(_ notification: Notification) {
        guard autoHideSuspendCount == 0, !hasActiveModal else { return }
        if let keyWin = NSApp.keyWindow, let panel, isWindowPanelOrChildPopover(keyWin, panel: panel) {
            return
        }
        if let panel, !panel.sheets.isEmpty {
            return
        }
        hidePanelIfUnpinned()
    }

    public func windowWillReturnFieldEditor(_ sender: NSWindow, to client: Any?) -> Any? {
        guard sender === panel, let tf = client as? NSTextField, tf === searchTextField else {
            return nil
        }
        if searchFieldEditor == nil {
            let editor = SearchFieldEditor()
            editor.isFieldEditor = true
            editor.isRichText = false
            searchFieldEditor = editor
        }
        searchFieldEditor?.onTextOrMarkedChange = onSearchEditorChange
        return searchFieldEditor
    }

    public func windowDidMove(_ notification: Notification) {
        guard currentPositionMode == .remember, let frame = panel?.frame else { return }
        UserDefaults.standard.set(NSStringFromRect(frame), forKey: Self.rememberedFrameKey)
    }

    public func withAutoHideSuspended<T>(_ body: () -> T) -> T {
        autoHideSuspendCount += 1
        defer { autoHideSuspendCount = max(0, autoHideSuspendCount - 1) }
        return body()
    }

    public func setupTray(
        visible: Bool,
        clipboardShortcut: String = "Alt+C",
        preferenceShortcut: String = "Alt+X",
        paused: Bool = false,
        availableUpdateVersion: String? = nil,
        updateReady: Bool = false
    ) {
        isClipboardPaused = paused
        if !visible {
            if let statusItem {
                NSStatusBar.system.removeStatusItem(statusItem)
                self.statusItem = nil
            }
            return
        }
        let item = statusItem ?? NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = item.button {
            if let trayURL = Bundle.main.url(forResource: "tray-mac", withExtension: "png"),
               let trayImage = NSImage(contentsOf: trayURL) {
                trayImage.isTemplate = true
                trayImage.size = NSSize(width: 18, height: 18)
                button.image = trayImage
            } else {
                button.image = NSImage(systemSymbolName: "doc.on.clipboard", accessibilityDescription: "PurePaste")
            }
            button.appearsDisabled = paused
            button.toolTip = paused ? "PurePaste（剪贴板监听已暂停）" : "PurePaste"
        }
        let menu = NSMenu()
        menu.addItem(withTitle: "显示剪贴板 (\(ShortcutCodec.displayLabel(clipboardShortcut)))", action: #selector(handleToggle), keyEquivalent: "")
        menu.addItem(withTitle: paused ? "恢复剪贴板监听" : "暂停剪贴板监听", action: #selector(handleTogglePause), keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(withTitle: "设置 (\(ShortcutCodec.displayLabel(preferenceShortcut)))", action: #selector(handleSettings), keyEquivalent: ",")
        let updateTitle: String
        if let ver = availableUpdateVersion, !ver.isEmpty {
            updateTitle = updateReady ? "重启更新到 v\(ver)" : "发现新版本 v\(ver)..."
        } else {
            updateTitle = "检查更新..."
        }
        menu.addItem(withTitle: updateTitle, action: #selector(handleCheckUpdate), keyEquivalent: "")
        let versionText = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "3.0.0"
        let versionItem = NSMenuItem(title: "版本 \(versionText)", action: nil, keyEquivalent: "")
        versionItem.isEnabled = false
        menu.addItem(versionItem)
        menu.addItem(.separator())
        menu.addItem(withTitle: "重启 PurePaste", action: #selector(handleRestart), keyEquivalent: "")
        menu.addItem(withTitle: "退出 PurePaste", action: #selector(handleQuit), keyEquivalent: "q")
        for m in menu.items where m.action != nil { m.target = self }
        item.menu = menu
        self.statusItem = item
    }

    @objc private func handleToggle() { onTogglePanel?() }
    @objc private func handleTogglePause() { onTogglePauseClipboard?() }
    @objc private func handleSettings() { onOpenSettings?() }
    @objc private func handleCheckUpdate() { onCheckUpdate?() }
    @objc private func handleRestart() {
        let bundleURL = Bundle.main.bundleURL
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        proc.arguments = ["-n", bundleURL.path]
        try? proc.run()
        NSApp.terminate(nil)
    }
    @objc private func handleQuit() { onQuit?() }

    private func dismissPopoversAndOrderOut(_ panel: NSPanel) {
        guard !isDismissingPopovers else { return }
        isDismissingPopovers = true
        defer { isDismissingPopovers = false }

        FloatingTooltipPresenter.shared.hide()
        dismissNativePopover(notifyDismiss: true)
        for child in panel.childWindows ?? [] where child.isVisible {
            child.animationBehavior = .none
            child.orderOut(nil)
        }
        panel.orderOut(nil)
        onDismissPopovers?()
    }

    public func registerSearchField(_ field: NSTextField, onTextOrMarkedChange: @escaping (String, Bool) -> Void) {
        searchTextField = field
        onSearchEditorChange = onTextOrMarkedChange
        searchFieldEditor?.onTextOrMarkedChange = onTextOrMarkedChange
    }

    public func focusSearchField(selectEnd: Bool = true) {
        guard let panel, panel.isVisible, let tf = searchTextField, tf.window === panel else { return }
        if panel.firstResponder !== tf.currentEditor() {
            panel.makeFirstResponder(tf)
        }
        if selectEnd, let editor = tf.currentEditor(),
           !((editor as? NSTextView)?.hasMarkedText() ?? false) {
            editor.selectedRange = NSRange(location: tf.stringValue.utf16.count, length: 0)
        }
    }

    public func togglePanel(positionMode: WindowPositionMode) {
        guard let panel else { return }
        if panel.isVisible {
            hidePreview()
            dismissPopoversAndOrderOut(panel)
            DispatchQueue.main.async { [weak self] in self?.onPanelHidden?() }
            return
        }
        if let front = NSWorkspace.shared.frontmostApplication,
           front.processIdentifier != NSRunningApplication.current.processIdentifier {
            pasteTargetPID = front.processIdentifier
        }
        currentPositionMode = positionMode
        onPanelOpening?()
        positionPanel(panel, mode: positionMode)
        panel.orderFrontRegardless()
        panel.makeKey()
        if let tf = searchTextField, tf.window === panel {
            panel.makeFirstResponder(tf)
        } else if let cv = panel.contentView {
            panel.makeFirstResponder(cv)
        }
    }

    public func hidePanelIfUnpinned() {
        guard !isPinned else { return }
        hidePreview()
        if let panel, panel.isVisible {
            dismissPopoversAndOrderOut(panel)
            DispatchQueue.main.async { [weak self] in self?.onPanelHidden?() }
        }
    }

    public func forceHidePanel() {
        hidePreview()
        if let panel, panel.isVisible {
            dismissPopoversAndOrderOut(panel)
            DispatchQueue.main.async { [weak self] in self?.onPanelHidden?() }
        }
    }

    /// Dock 顶边拖拽（采用全局屏幕纵坐标，彻底消除视图随窗体缩放引发的抖动）：底边固定，只改变顶边与高度。
    public func updateTopEdgeResize() {
        guard let panel else { return }
        if previewPanel?.isVisible == true { hidePreview() }
        let mouseY = NSEvent.mouseLocation.y
        if resizeStartMouseY == nil || resizeStartHeight == nil {
            resizeStartMouseY = mouseY
            resizeStartHeight = panel.frame.height
            return
        }
        guard let startMouseY = resizeStartMouseY, let startHeight = resizeStartHeight else { return }
        let deltaY = mouseY - startMouseY
        let screenMax = (panel.screen?.frame.height ?? 900) - 24
        let upperBound = min(panel.maxSize.height, screenMax)
        let height = min(upperBound, max(panel.minSize.height, startHeight + deltaY))
        var frame = panel.frame
        if abs(frame.size.height - height) >= 0.5 {
            frame.size.height = height
            panel.setFrame(frame, display: true)
        }
    }

    public func finishPanelResize() {
        resizeStartMouseY = nil
        resizeStartHeight = nil
        guard let panel else { return }
        if currentPositionMode == .remember {
            UserDefaults.standard.set(NSStringFromRect(panel.frame), forKey: Self.rememberedFrameKey)
        }
        onPanelHeightChanged?(Double(panel.frame.height))
    }

    public func resetPanelLayout(defaultHeight: Double = 340) {
        UserDefaults.standard.removeObject(forKey: Self.rememberedFrameKey)
        guard let panel else { return }
        let clamped = min(panel.maxSize.height, max(panel.minSize.height, CGFloat(defaultHeight)))
        var frame = panel.frame
        frame.size.height = clamped
        panel.setFrame(frame, display: panel.isVisible)
    }

    /// 将焦点归还原目标应用并等待其真正成为前台应用后再执行粘贴；置顶模式粘贴后恢复面板键盘焦点。
    public func pasteIntoTarget(isPinnedWindow: Bool, simulate: @escaping @MainActor () -> Void) {
        if !Self.isAccessibilityTrusted() {
            Self.openAccessibilitySettings()
            return
        }
        let targetPID = pasteTargetPID
        panel?.resignKey()
        guard let pid = targetPID,
              let target = NSRunningApplication(processIdentifier: pid),
              !target.isTerminated else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                simulate()
                if isPinnedWindow {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                        self?.panel?.makeKey()
                    }
                }
            }
            return
        }
        target.activate(options: [])
        Task { @MainActor [weak self] in
            let ownPid = NSRunningApplication.current.processIdentifier
            let deadline = Date().addingTimeInterval(0.75)
            while Date() < deadline {
                let frontPid = NSWorkspace.shared.frontmostApplication?.processIdentifier
                if target.isActive || frontPid == pid { break }
                if let frontPid, frontPid != ownPid, frontPid != pid {
                    // 用户手动切到了第 3 个应用，不抢回焦点直接停止自动粘贴
                    return
                }
                try? await Task.sleep(for: .milliseconds(10))
            }
            try? await Task.sleep(for: .milliseconds(25))
            simulate()
            if isPinnedWindow {
                try? await Task.sleep(for: .milliseconds(60))
                self?.panel?.makeKey()
            }
        }
    }

    private func positionPanel(_ panel: NSPanel, mode: WindowPositionMode) {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) }) ?? NSScreen.main
        guard let screenFrame = screen?.frame else { return }
        let fullWidth = max(680, screenFrame.width - 32)
        let height: CGFloat = min(min(panel.maxSize.height, screenFrame.height - 24), max(panel.minSize.height, panel.frame.height))
        panel.isMovableByWindowBackground = (mode == .remember)
        switch mode {
        case .followCursor:
            // 对齐 EcoPaste position.rs：直接使用物理 screen.frame 贴底（minY）全宽铺满，直接覆盖在 Dock 上方！
            panel.setFrame(NSRect(x: screenFrame.minX + 16, y: screenFrame.minY, width: fullWidth, height: height), display: true)
        case .center:
            let w = min(max(900, screenFrame.width - 120), fullWidth)
            let x = screenFrame.midX - w / 2
            let y = screenFrame.midY - height / 2
            panel.setFrame(NSRect(x: x, y: y, width: w, height: height), display: true)
        case .remember:
            if let savedStr = UserDefaults.standard.string(forKey: Self.rememberedFrameKey) {
                let saved = NSRectFromString(savedStr)
                if saved.width >= panel.minSize.width,
                   saved.height >= panel.minSize.height,
                   NSScreen.screens.contains(where: { $0.frame.intersects(saved) }) {
                    panel.setFrame(NSRect(x: saved.minX, y: saved.minY, width: saved.width, height: height), display: true)
                    return
                }
            }
            let x = screenFrame.minX + 16
            let y = screenFrame.minY
            panel.setFrame(NSRect(x: x, y: y, width: fullWidth, height: height), display: true)
        }
    }

    public var panelFrame: NSRect? { panel?.frame }

    // MARK: - 独立无焦点系统级预览浮窗（对齐 EcoPaste PreviewPanel：按内容自适应尺寸 + 指针锚定当前卡片）

    /// 预览透明窗四周留白，避免 SwiftUI 柔和阴影与底部下指箭头被裁切。
    public static let previewShadowInsetX: CGFloat = 28
    public static let previewShadowInsetTop: CGFloat = 22
    public static let previewShadowInsetBottom: CGFloat = 32
    public static let previewPanelGap: CGFloat = 14
    public static let previewHorizontalMargin: CGFloat = 32

    public func computePreviewPlacement(cardSize: NSSize, anchorCenterXInPanel: CGFloat?) -> (windowFrame: NSRect, cardWidth: CGFloat, cardHeight: CGFloat, arrowOffsetX: CGFloat)? {
        guard let parentPanel = panel, parentPanel.isVisible else { return nil }
        let screenFrame = parentPanel.screen?.frame ?? NSScreen.main?.frame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let maxAvailW = max(320, screenFrame.width - Self.previewHorizontalMargin * 2)
        let spaceAbove = screenFrame.maxY - parentPanel.frame.maxY - Self.previewPanelGap - 16
        let maxAvailH = max(220, min(600, spaceAbove))
        let cardW = min(cardSize.width, min(680, maxAvailW))
        let cardH = min(cardSize.height, maxAvailH)

        let anchorScreenX: CGFloat
        if let localX = anchorCenterXInPanel {
            anchorScreenX = parentPanel.frame.minX + localX
        } else {
            anchorScreenX = NSEvent.mouseLocation.x
        }

        let minLeft = screenFrame.minX + Self.previewHorizontalMargin
        let maxLeft = max(minLeft, screenFrame.maxX - Self.previewHorizontalMargin - cardW)
        let cardLeft = min(maxLeft, max(minLeft, anchorScreenX - cardW / 2))

        let cardBottom: CGFloat
        if spaceAbove >= cardH {
            cardBottom = parentPanel.frame.maxY + Self.previewPanelGap
        } else {
            cardBottom = min(screenFrame.maxY - cardH - 16, max(screenFrame.minY + 16, screenFrame.midY - cardH / 2))
        }

        let arrowOffsetX = min(cardW - 24, max(24, anchorScreenX - cardLeft))
        let windowFrame = NSRect(
            x: cardLeft - Self.previewShadowInsetX,
            y: cardBottom - Self.previewShadowInsetBottom,
            width: cardW + Self.previewShadowInsetX * 2,
            height: cardH + Self.previewShadowInsetTop + Self.previewShadowInsetBottom
        )
        return (windowFrame, cardW, cardH, arrowOffsetX)
    }

    public func showPreview<Content: View>(rootView: Content, windowFrame: NSRect) {
        guard let parentPanel = panel, parentPanel.isVisible else { return }
        let preview: NSPanel
        if let existing = previewPanel {
            preview = existing
        } else {
            let p = NonActivatingPreviewPanel(
                contentRect: windowFrame,
                styleMask: [.nonactivatingPanel, .borderless],
                backing: .buffered,
                defer: false
            )
            p.isFloatingPanel = true
            p.animationBehavior = .none
            p.level = NSWindow.Level(rawValue: NSWindow.Level.popUpMenu.rawValue + 2)
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
            p.isOpaque = false
            p.backgroundColor = .clear
            p.hasShadow = false
            p.ignoresMouseEvents = false
            self.previewPanel = p
            preview = p
        }

        let hosting = FirstMouseHostingView(rootView: rootView)
        hosting.autoresizingMask = [.width, .height]
        hosting.wantsLayer = true
        hosting.layer?.backgroundColor = NSColor.clear.cgColor
        hosting.frame = NSRect(origin: .zero, size: windowFrame.size)
        preview.contentView = hosting
        preview.setFrame(windowFrame, display: true)
        preview.orderFrontRegardless()
    }

    public func movePreviewWindow(to windowFrame: NSRect) {
        guard let preview = previewPanel, preview.isVisible else { return }
        preview.setFrame(windowFrame, display: true)
    }

    public func hidePreview() {
        previewPanel?.orderOut(nil)
    }

    public var isSettingsWindowOnSyncSection: Bool {
        guard let w = settingsWindow, w.isVisible else { return false }
        return settingsRouter.section == .sync && (w.isKeyWindow || NSApp.isActive)
    }

    public func openSettingsWindow(vm: AppViewModel, initialSection: SettingsView.SettingsSection? = nil) {
        if let initialSection {
            settingsRouter.section = initialSection
        }
        if let existing = settingsWindow {
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let hosting = NSHostingController(rootView: SettingsView(vm: vm, router: settingsRouter))
        let w = NSWindow(contentViewController: hosting)
        w.title = "PurePaste 设置"
        w.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        w.titlebarAppearsTransparent = true
        w.toolbarStyle = .unified
        w.setContentSize(NSSize(width: 880, height: 640))
        w.minSize = NSSize(width: 760, height: 520)
        w.center()
        w.isReleasedWhenClosed = false
        w.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        self.settingsWindow = w
    }

    public func openOnboardingWindow<Content: View>(rootView: Content) {
        if let existing = onboardingWindow { existing.makeKeyAndOrderFront(nil); return }
        let hosting = NSHostingController(rootView: rootView)
        let window = NSWindow(contentViewController: hosting)
        window.title = "欢迎使用 PurePaste"
        window.styleMask = [.titled, .closable]
        window.setContentSize(NSSize(width: 680, height: 500))
        window.center()
        window.isReleasedWhenClosed = false
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        onboardingWindow = window
    }

    public func closeOnboardingWindow() {
        onboardingWindow?.close()
        onboardingWindow = nil
    }

    // MARK: - 动态全局热键注册（支持随时在设置页录制并立即生效）

    public func suspendHotKeys() {
        if let ref = clipboardHotKeyRef { UnregisterEventHotKey(ref); clipboardHotKeyRef = nil }
        if let ref = preferenceHotKeyRef { UnregisterEventHotKey(ref); preferenceHotKeyRef = nil }
    }

    @discardableResult
    public func registerHotKeys(clipboard: String, preference: String) -> String? {
        suspendHotKeys()

        if eventHandlerRef == nil {
            var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
            let selfPtr = Unmanaged.passUnretained(self).toOpaque()
            InstallEventHandler(GetApplicationEventTarget(), { _, eventRef, userData in
                guard let userData, let eventRef else { return noErr }
                var hotKeyID = EventHotKeyID()
                GetEventParameter(
                    eventRef,
                    EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID),
                    nil,
                    MemoryLayout<EventHotKeyID>.size,
                    nil,
                    &hotKeyID
                )
                let controller = Unmanaged<FloatingPanelController>.fromOpaque(userData).takeUnretainedValue()
                Task { @MainActor in
                    if hotKeyID.id == 1 {
                        controller.onTogglePanel?()
                    } else if hotKeyID.id == 2 {
                        controller.onOpenSettings?()
                    }
                }
                return noErr
            }, 1, &eventType, selfPtr, &eventHandlerRef)
        }

        var conflicts: [String] = []
        let clipNorm = clipboard.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefNorm = preference.trimmingCharacters(in: .whitespacesAndNewlines)
        if !clipNorm.isEmpty && clipNorm.caseInsensitiveCompare(prefNorm) == .orderedSame {
            conflicts.append("「唤起剪贴板」与「打开设置」不能使用同一快捷键")
        }
        if let parsed = ShortcutCodec.parseCarbon(clipNorm) {
            let id = EventHotKeyID(signature: 0x50505354, id: 1)
            let status = RegisterEventHotKey(parsed.keyCode, parsed.modifiers, id, GetApplicationEventTarget(), 0, &clipboardHotKeyRef)
            if status != noErr {
                conflicts.append("唤起剪贴板快捷键 \(ShortcutCodec.displayLabel(clipNorm)) 注册失败（可能已被其他应用占用）")
            }
        }
        if !prefNorm.isEmpty, prefNorm.caseInsensitiveCompare(clipNorm) != .orderedSame,
           let parsed = ShortcutCodec.parseCarbon(prefNorm) {
            let id = EventHotKeyID(signature: 0x50505354, id: 2)
            let status = RegisterEventHotKey(parsed.keyCode, parsed.modifiers, id, GetApplicationEventTarget(), 0, &preferenceHotKeyRef)
            if status != noErr {
                conflicts.append("设置快捷键 \(ShortcutCodec.displayLabel(prefNorm)) 注册失败（可能已被其他应用占用）")
            }
        }
        return conflicts.isEmpty ? nil : conflicts.joined(separator: "；")
    }

    // MARK: - 真开机自启与辅助功能权限

    public static var isAutoStartEnabled: Bool {
        SMAppService.mainApp.status == .enabled
    }

    public static func applyAutoStart(_ enabled: Bool) throws {
        if enabled {
            if SMAppService.mainApp.status != .enabled {
                try SMAppService.mainApp.register()
            }
        } else {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            }
        }
    }

    public static func isAccessibilityTrusted() -> Bool {
        AXIsProcessTrusted()
    }

    public static func openAccessibilitySettings() {
        let promptOptions = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(promptOptions)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    /// 通过读取系统受完全磁盘访问保护的个人数据目录判断授权状态（静默探测，不会触发权限弹窗）。
    public static func isFullDiskAccessGranted() -> Bool {
        let home = NSHomeDirectory()
        let protectedDirs = [
            "\(home)/Library/Safari",
            "\(home)/Library/Messages",
            "\(home)/Library/Mail"
        ]
        let fm = FileManager.default
        for dir in protectedDirs where fm.fileExists(atPath: dir) {
            if (try? fm.contentsOfDirectory(atPath: dir)) != nil {
                return true
            }
        }
        return false
    }

    public static func openFullDiskAccessSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
            NSWorkspace.shared.open(url)
        }
    }
}

private final class NonActivatingClipboardPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }
}

private final class NonActivatingPreviewPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }
}

private final class FirstMouseHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// 专供常驻搜索框使用的 Field Editor：直接拦截 IME 的 `setMarkedText` / `unmarkText` / `didChangeText`，
/// 解决 AppKit 在拼音组合态期间不派发 `controlTextDidChange` 导致搜索栏不展开、不实时检索的问题。
private final class SearchFieldEditor: NSTextView {
    var onTextOrMarkedChange: ((String, Bool) -> Void)?

    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
        onTextOrMarkedChange?(self.string, hasMarkedText())
    }

    override func unmarkText() {
        super.unmarkText()
        onTextOrMarkedChange?(self.string, hasMarkedText())
    }

    override func didChangeText() {
        super.didChangeText()
        onTextOrMarkedChange?(self.string, hasMarkedText())
    }
}

/// 独立顶层悬浮提示面板（免激活、穿透点击、位于主面板与 NSPopover 之上）：
/// 避免 SwiftUI `.overlay` 被下方 NSScrollView 卡片遮挡或被 Popover 边界裁切，
/// 并以 650ms 悬停延迟对齐原生 macOS 提示手感。
@MainActor
public final class FloatingTooltipPresenter {
    public static let shared = FloatingTooltipPresenter()

    private static let hoverDelayMs: Int64 = 650
    private static let shadowInsetHorizontal: CGFloat = 10
    private static let shadowInsetTop: CGFloat = 8
    private static let shadowInsetBottom: CGFloat = 12
    private static let anchorGap: CGFloat = 6

    private var panel: NSPanel?
    private var showTask: Task<Void, Never>?
    private var activeOwnerID: UUID?
    private var eventMonitor: Any?

    private init() {}

    public func scheduleShow(
        ownerID: UUID,
        text: String,
        alignment: Alignment,
        anchorView: NSView?,
        colorScheme: ColorScheme
    ) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let anchorView else {
            hide(ownerID: ownerID)
            return
        }

        showTask?.cancel()
        showTask = nil
        if activeOwnerID != ownerID {
            hidePanelOnly()
        }
        activeOwnerID = ownerID
        installDismissMonitorIfNeeded()

        showTask = Task { [weak self, weak anchorView] in
            try? await Task.sleep(for: .milliseconds(Self.hoverDelayMs))
            guard !Task.isCancelled, let self, self.activeOwnerID == ownerID else { return }
            guard let anchorView, let window = anchorView.window, window.isVisible else {
                self.hide(ownerID: ownerID)
                return
            }
            let rectInWindow = anchorView.convert(anchorView.bounds, to: nil)
            let anchorScreenRect = window.convertToScreen(rectInWindow)
            // 延迟结束后再次确认鼠标仍停留在按钮上，避免快速划过或窗口收起后误弹。
            guard anchorScreenRect.insetBy(dx: -4, dy: -4).contains(NSEvent.mouseLocation) else {
                self.hide(ownerID: ownerID)
                return
            }
            self.present(
                text: trimmed,
                alignment: alignment,
                anchorScreenRect: anchorScreenRect,
                hostWindow: window,
                colorScheme: colorScheme
            )
        }
    }

    public func hide(ownerID: UUID? = nil) {
        if let ownerID, activeOwnerID != ownerID {
            return
        }
        showTask?.cancel()
        showTask = nil
        activeOwnerID = nil
        hidePanelOnly()
        removeDismissMonitor()
    }

    private func hidePanelOnly() {
        panel?.orderOut(nil)
    }

    private func installDismissMonitorIfNeeded() {
        guard eventMonitor == nil else { return }
        eventMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel, .keyDown]
        ) { [weak self] event in
            self?.hide()
            return event
        }
    }

    private func removeDismissMonitor() {
        if let eventMonitor {
            NSEvent.removeMonitor(eventMonitor)
            self.eventMonitor = nil
        }
    }

    private func ensurePanel() -> NSPanel {
        if let panel { return panel }
        let p = NonActivatingPreviewPanel(
            contentRect: NSRect(x: 0, y: 0, width: 120, height: 40),
            styleMask: [.nonactivatingPanel, .borderless],
            backing: .buffered,
            defer: false
        )
        p.isFloatingPanel = true
        p.animationBehavior = .none
        p.level = NSWindow.Level(rawValue: NSWindow.Level.popUpMenu.rawValue + 20)
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.ignoresMouseEvents = true
        p.hidesOnDeactivate = false
        let preventsSel = NSSelectorFromString("_setPreventsActivation:")
        if p.responds(to: preventsSel) {
            p.perform(preventsSel, with: NSNumber(value: true))
        }
        self.panel = p
        return p
    }

    private func present(
        text: String,
        alignment: Alignment,
        anchorScreenRect: NSRect,
        hostWindow: NSWindow,
        colorScheme: ColorScheme
    ) {
        let p = ensurePanel()
        p.appearance = hostWindow.effectiveAppearance

        let isDark = colorScheme == .dark
        let bubble = Text(text)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(isDark ? Color.white : Color.primary)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(isDark ? Color(hex: "#2B2D30") : Color(hex: "#FFFFFF"))
                    .shadow(color: Color.black.opacity(isDark ? 0.45 : 0.16), radius: 6, y: 2)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(Color.primary.opacity(isDark ? 0.16 : 0.10), lineWidth: 0.5)
            )
            .fixedSize()
            .padding(.horizontal, Self.shadowInsetHorizontal)
            .padding(.top, Self.shadowInsetTop)
            .padding(.bottom, Self.shadowInsetBottom)

        let hosting = NSHostingView(rootView: bubble)
        hosting.wantsLayer = true
        hosting.layer?.backgroundColor = NSColor.clear.cgColor
        let totalSize = hosting.fittingSize
        hosting.frame = NSRect(origin: .zero, size: totalSize)
        p.contentView = hosting

        let pillWidth = max(1, totalSize.width - Self.shadowInsetHorizontal * 2)
        let pillHeight = max(1, totalSize.height - Self.shadowInsetTop - Self.shadowInsetBottom)
        let visibleFrame = (hostWindow.screen ?? NSScreen.main)?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

        let preferTop = alignment == .top || alignment == .topLeading || alignment == .topTrailing
        let belowY = anchorScreenRect.minY - Self.anchorGap - pillHeight
        let aboveY = anchorScreenRect.maxY + Self.anchorGap
        let pillY: CGFloat
        if preferTop {
            pillY = (aboveY + pillHeight <= visibleFrame.maxY - 4) ? aboveY : belowY
        } else {
            pillY = (belowY >= visibleFrame.minY + 4) ? belowY : aboveY
        }

        let rawPillX: CGFloat
        if alignment == .bottomLeading || alignment == .topLeading {
            rawPillX = anchorScreenRect.minX
        } else if alignment == .bottomTrailing || alignment == .topTrailing {
            rawPillX = anchorScreenRect.maxX - pillWidth
        } else {
            rawPillX = anchorScreenRect.midX - pillWidth / 2
        }
        let minPillX = visibleFrame.minX + 6
        let maxPillX = max(minPillX, visibleFrame.maxX - 6 - pillWidth)
        let pillX = min(maxPillX, max(minPillX, rawPillX))

        let panelFrame = NSRect(
            x: round(pillX - Self.shadowInsetHorizontal),
            y: round(pillY - Self.shadowInsetBottom),
            width: ceil(totalSize.width),
            height: ceil(totalSize.height)
        )
        p.setFrame(panelFrame, display: true)
        p.alphaValue = 0
        p.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.12
            p.animator().alphaValue = 1
        }
    }
}

/// 全局快捷键编解码器：统一转换 NSEvent ↔ 规范串（如 "Alt+C" / "Cmd+Shift+V"）↔ 展示符号（"⌥C" / "⌘⇧V"）↔ Carbon 键码。
public enum ShortcutCodec {
    private static let keyNameToCode: [String: UInt32] = [
        "A": 0x00, "S": 0x01, "D": 0x02, "F": 0x03, "H": 0x04, "G": 0x05, "Z": 0x06, "X": 0x07,
        "C": 0x08, "V": 0x09, "B": 0x0B, "Q": 0x0C, "W": 0x0D, "E": 0x0E, "R": 0x0F, "Y": 0x10,
        "T": 0x11, "1": 0x12, "2": 0x13, "3": 0x14, "4": 0x15, "6": 0x16, "5": 0x17, "=": 0x18,
        "9": 0x19, "7": 0x1A, "-": 0x1B, "8": 0x1C, "0": 0x1D, "]": 0x1E, "O": 0x1F, "U": 0x20,
        "[": 0x21, "I": 0x22, "P": 0x23, "L": 0x25, "J": 0x26, "'": 0x27, "K": 0x28, ";": 0x29,
        "\\": 0x2A, ",": 0x2B, "/": 0x2C, "N": 0x2D, "M": 0x2E, ".": 0x2F, "SPACE": 0x31, "`": 0x32,
        "F1": 0x7A, "F2": 0x78, "F3": 0x63, "F4": 0x76, "F5": 0x60, "F6": 0x61,
        "F7": 0x62, "F8": 0x64, "F9": 0x65, "F10": 0x6D, "F11": 0x67, "F12": 0x6F
    ]

    private static let codeToKeyName: [UInt16: String] = {
        var map: [UInt16: String] = [:]
        for (k, v) in keyNameToCode { map[UInt16(v)] = k }
        return map
    }()

    public static func encode(event: NSEvent) -> String? {
        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
        guard !mods.isEmpty else { return nil }
        guard let keyName = codeToKeyName[event.keyCode] else { return nil }
        var parts: [String] = []
        if mods.contains(.control) { parts.append("Ctrl") }
        if mods.contains(.option) { parts.append("Alt") }
        if mods.contains(.shift) { parts.append("Shift") }
        if mods.contains(.command) { parts.append("Cmd") }
        parts.append(keyName)
        return parts.joined(separator: "+")
    }

    public static func displayLabel(_ raw: String) -> String {
        if raw.trimmingCharacters(in: .whitespaces).isEmpty { return "未设置" }
        let parts = raw.split(separator: "+").map { $0.trimmingCharacters(in: .whitespaces) }
        var out = ""
        for p in parts {
            switch p.lowercased() {
            case "ctrl", "control": out += "⌃"
            case "alt", "option", "opt": out += "⌥"
            case "shift": out += "⇧"
            case "cmd", "command", "meta", "super": out += "⌘"
            case "space": out += "Space"
            default: out += p.uppercased()
            }
        }
        return out
    }

    public static func parseCarbon(_ raw: String) -> (keyCode: UInt32, modifiers: UInt32)? {
        let parts = raw.split(separator: "+").map { $0.trimmingCharacters(in: .whitespaces).uppercased() }
        guard let last = parts.last, let code = keyNameToCode[last] else { return nil }
        var mods: UInt32 = 0
        for p in parts.dropLast() {
            switch p {
            case "CTRL", "CONTROL": mods |= UInt32(controlKey)
            case "ALT", "OPTION", "OPT": mods |= UInt32(optionKey)
            case "SHIFT": mods |= UInt32(shiftKey)
            case "CMD", "COMMAND", "META", "SUPER": mods |= UInt32(cmdKey)
            default: break
            }
        }
        guard mods != 0 else { return nil }
        return (code, mods)
    }
}
