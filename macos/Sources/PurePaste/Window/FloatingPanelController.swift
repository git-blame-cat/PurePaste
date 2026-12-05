import AppKit
import Carbon
import ServiceManagement
import SwiftUI

/// 原生 NSPanel 浮窗控制器（1:1 对齐原 EcoPaste macOS 窗口行为）：
/// - 卡片滚动区保持原生实色表面，Glass 仅由 SwiftUI 顶栏/弹层按需使用；
/// - 动态注册/注销「唤起剪贴板」与「打开偏好设置」双全局快捷键；
/// - 面板本地键盘监控（支撑直接打字搜索、←/→/↑/↓/Enter/Space/Esc/⌘1~9 全套快捷键）；
/// - SMAppService 真开机自启 + 辅助功能权限实时检测。
@MainActor
public final class FloatingPanelController: NSObject, NSWindowDelegate {
    private var panel: NSPanel?
    private var settingsWindow: NSWindow?
    private var onboardingWindow: NSWindow?
    private var statusItem: NSStatusItem?
    private var clipboardHotKeyRef: EventHotKeyRef?
    private var preferenceHotKeyRef: EventHotKeyRef?
    private var eventHandlerRef: EventHandlerRef?
    private var localKeyMonitor: Any?
    private var pasteTargetPID: pid_t?

    public var isPinned: Bool = false
    public var onTogglePanel: (() -> Void)?
    public var onOpenSettings: (() -> Void)?
    public var onQuit: (() -> Void)?
    public var onWakeFromSleep: (() -> Void)?
    public var onPanelKeyDown: ((NSEvent) -> Bool)?
    public var onModifierFlagsChanged: ((NSEvent.ModifierFlags) -> Void)?
    public var onPanelHidden: (() -> Void)?
    public var onPanelHeightChanged: ((Double) -> Void)?

    public func setupPanel<Content: View>(rootView: Content, initialHeight: Double = 560) {
        let hosting = NSHostingView(rootView: rootView)
        hosting.autoresizingMask = [.width, .height]

        let p = NonActivatingClipboardPanel(
            contentRect: NSRect(x: 0, y: 0, width: 1280, height: min(680, max(260, initialHeight))),
            styleMask: [.nonactivatingPanel, .borderless, .resizable],
            backing: .buffered,
            defer: false
        )
        p.isFloatingPanel = true
        p.level = .popUpMenu
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        p.isOpaque = true
        p.backgroundColor = .windowBackgroundColor
        p.hasShadow = true
        p.hidesOnDeactivate = false
        p.isMovableByWindowBackground = true
        p.minSize = NSSize(width: 800, height: 260)
        p.maxSize = NSSize(width: 2400, height: 680)
        p.delegate = self

        let container = NSView(frame: p.contentRect(forFrameRect: p.frame))
        container.wantsLayer = true
        container.layer?.cornerRadius = 26
        container.layer?.masksToBounds = true
        hosting.frame = container.bounds

        container.addSubview(hosting)

        p.contentView = container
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
                Task { @MainActor in self?.pasteTargetPID = pid }
            }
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
    }

    public func windowDidResignKey(_ notification: Notification) {
        hidePanelIfUnpinned()
    }

    public func setupTray(visible: Bool, clipboardShortcut: String = "Alt+C", preferenceShortcut: String = "Alt+X") {
        if !visible {
            if let statusItem {
                NSStatusBar.system.removeStatusItem(statusItem)
                self.statusItem = nil
            }
            return
        }
        let item = statusItem ?? NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = item.button {
            button.image = NSImage(systemSymbolName: "doc.on.clipboard", accessibilityDescription: "PurePaste")
        }
        let menu = NSMenu()
        menu.addItem(withTitle: "显示剪贴板 (\(ShortcutCodec.displayLabel(clipboardShortcut)))", action: #selector(handleToggle), keyEquivalent: "")
        menu.addItem(withTitle: "偏好设置 (\(ShortcutCodec.displayLabel(preferenceShortcut)))", action: #selector(handleSettings), keyEquivalent: ",")
        menu.addItem(.separator())
        menu.addItem(withTitle: "退出 PurePaste", action: #selector(handleQuit), keyEquivalent: "q")
        for m in menu.items { m.target = self }
        item.menu = menu
        self.statusItem = item
    }

    @objc private func handleToggle() { onTogglePanel?() }
    @objc private func handleSettings() { onOpenSettings?() }
    @objc private func handleQuit() { onQuit?() }

    public func togglePanel(positionMode: WindowPositionMode) {
        guard let panel else { return }
        if panel.isVisible {
            panel.orderOut(nil)
            onPanelHidden?()
            return
        }
        if let front = NSWorkspace.shared.frontmostApplication,
           front.processIdentifier != NSRunningApplication.current.processIdentifier {
            pasteTargetPID = front.processIdentifier
        }
        positionPanel(panel, mode: positionMode)
        panel.orderFrontRegardless()
        panel.makeKey()
    }

    public func hidePanelIfUnpinned() {
        guard !isPinned else { return }
        if panel?.isVisible == true {
            panel?.orderOut(nil)
            onPanelHidden?()
        }
    }

    public func forceHidePanel() {
        if panel?.isVisible == true {
            panel?.orderOut(nil)
            onPanelHidden?()
        }
    }

    /// Dock 顶边拖拽：底边固定，只改变顶边与高度。
    public func resizePanelFromTop(translationY: CGFloat, startingHeight: CGFloat) {
        guard let panel else { return }
        let height = min(panel.maxSize.height, max(panel.minSize.height, startingHeight - translationY))
        var frame = panel.frame
        frame.size.height = height
        panel.setFrame(frame, display: true)
    }

    public func finishPanelResize() {
        guard let panel else { return }
        onPanelHeightChanged?(Double(panel.frame.height))
    }

    public func restorePasteTargetFocus() {
        panel?.resignKey()
        if let pid = pasteTargetPID,
           let target = NSRunningApplication(processIdentifier: pid),
           !target.isTerminated {
            target.activate(options: [])
        }
    }

    private func positionPanel(_ panel: NSPanel, mode: WindowPositionMode) {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) }) ?? NSScreen.main
        guard let visible = screen?.visibleFrame else { return }
        let width = visible.width - 24
        let height: CGFloat = min(visible.height - 24, max(panel.minSize.height, panel.frame.height))
        let x: CGFloat
        let y: CGFloat
        switch mode {
        case .center, .followCursor:
            x = visible.minX + 12
            y = visible.minY + 12
        case .remember:
            x = panel.frame.origin.x == 0 ? (visible.minX + 12) : panel.frame.origin.x
            y = panel.frame.origin.y == 0 ? (visible.minY + 12) : panel.frame.origin.y
        }
        panel.setFrame(NSRect(x: x, y: y, width: width, height: height), display: true)
    }

    public func openSettingsWindow<Content: View>(rootView: Content) {
        if let existing = settingsWindow {
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let hosting = NSHostingController(rootView: rootView)
        let w = NSWindow(contentViewController: hosting)
        w.title = "PurePaste 偏好设置"
        w.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        w.setContentSize(NSSize(width: 780, height: 580))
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

    public func registerHotKeys(clipboard: String, preference: String) {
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

        if let parsed = ShortcutCodec.parseCarbon(clipboard) {
            let id = EventHotKeyID(signature: 0x50505354, id: 1)
            RegisterEventHotKey(parsed.keyCode, parsed.modifiers, id, GetApplicationEventTarget(), 0, &clipboardHotKeyRef)
        }
        if let parsed = ShortcutCodec.parseCarbon(preference) {
            let id = EventHotKeyID(signature: 0x50505354, id: 2)
            RegisterEventHotKey(parsed.keyCode, parsed.modifiers, id, GetApplicationEventTarget(), 0, &preferenceHotKeyRef)
        }
    }

    // MARK: - 真开机自启与辅助功能权限

    public static func applyAutoStart(_ enabled: Bool) {
        if enabled {
            try? SMAppService.mainApp.register()
        } else {
            try? SMAppService.mainApp.unregister()
        }
    }

    public static func isAccessibilityTrusted() -> Bool {
        AXIsProcessTrusted()
    }

    public static func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }
}

private final class NonActivatingClipboardPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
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
