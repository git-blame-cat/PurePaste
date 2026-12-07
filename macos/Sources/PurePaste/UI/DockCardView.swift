import AppKit
import SwiftUI

// MARK: - 剪贴板卡片视图与内联传输条

final class CardHoverState: ObservableObject {
    @Published var isHovered = false
    @Published var isFooterHovered = false
    var lastTapDate: Date = .distantPast
    var previewTask: Task<Void, Never>?
    var closePreviewTask: Task<Void, Never>?
}

struct MiddleClickMonitor: NSViewRepresentable {
    let action: () -> Void
    func makeNSView(context: Context) -> MiddleClickNSView {
        let view = MiddleClickNSView()
        view.action = action
        return view
    }
    func updateNSView(_ nsView: MiddleClickNSView, context: Context) { nsView.action = action }
}

final class MiddleClickNSView: NSView {
    var action: (() -> Void)?
    private var monitor: Any?
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
        guard window != nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .otherMouseDown) { [weak self] event in
            guard let self, event.buttonNumber == 2, event.window === self.window,
                  self.bounds.contains(self.convert(event.locationInWindow, from: nil)) else { return event }
            self.action?()
            return nil
        }
    }
    isolated deinit { if let monitor { NSEvent.removeMonitor(monitor) } }
}

struct SearchHighlightedText: View {
    let value: String
    let keyword: String
    var linkActive = false

    var body: some View {
        if keyword.isEmpty && !linkActive {
            Text(value)
        } else {
            Text(attributed)
        }
    }

    private var attributed: AttributedString {
        var result = AttributedString(value)
        if linkActive {
            result.foregroundColor = Color(hex: "#007AFF")
            result.underlineStyle = .single
        }
        let tokens = keyword.split(whereSeparator: \Character.isWhitespace).map(String.init).filter { !$0.isEmpty }
        for token in tokens {
            var searchRange = result.startIndex..<result.endIndex
            while let found = result[searchRange].range(of: token, options: [.caseInsensitive, .diacriticInsensitive]) {
                result[found].backgroundColor = Color.yellow.opacity(0.42)
                if !linkActive {
                    result[found].foregroundColor = .primary
                }
                searchRange = found.upperBound..<result.endIndex
            }
        }
        return result
    }
}

/// 卡片渲染所需的高频/全局环境值快照：配合 Equatable 隔离单卡重绘，避免 AppViewModel 任意 @Published 变动触发整列 100 张卡片重算。
struct CardRenderEnv: Equatable {
    let deviceId: String
    let onlinePeerCount: Int
    let lanEnabled: Bool
    let hubConfigured: Bool
    let hubConnected: Bool
    let autoUploadMaxMB: Int
    let syncSensitive: Bool
    let keyword: String
    let showOriginalPreview: Bool
    let alwaysShowItemActions: Bool
    let redactSecrets: Bool
    let fileMaxCount: Int
    let groups: [ClipboardGroup]
}

struct ClipboardCardView: View, Equatable {
    let item: ClipboardItem
    let index: Int
    let isSelected: Bool
    let isCopiedFeedback: Bool
    let isCommandLinkActive: Bool
    let cardWidth: CGFloat
    let cardHeight: CGFloat
    let env: CardRenderEnv
    let vm: AppViewModel
    @StateObject private var hover = CardHoverState()
    @Environment(\.colorScheme) private var colorScheme

    nonisolated static func == (lhs: ClipboardCardView, rhs: ClipboardCardView) -> Bool {
        lhs.item == rhs.item
            && lhs.index == rhs.index
            && lhs.isSelected == rhs.isSelected
            && lhs.isCopiedFeedback == rhs.isCopiedFeedback
            && lhs.isCommandLinkActive == rhs.isCommandLinkActive
            && lhs.cardWidth == rhs.cardWidth
            && lhs.cardHeight == rhs.cardHeight
            && lhs.env == rhs.env
    }

    var body: some View {
        let lanPres = item.lanPresentation(
            localDeviceId: env.deviceId,
            onlinePeerCount: env.onlinePeerCount,
            lanEnabled: env.lanEnabled,
            autoUploadMaxMB: env.autoUploadMaxMB,
            syncSensitive: env.syncSensitive
        )
        let cloudPres = item.cloudPresentation(
            localDeviceId: env.deviceId,
            hubConfigured: env.hubConfigured,
            hubConnected: env.hubConnected,
            autoUploadMaxMB: env.autoUploadMaxMB,
            syncSensitive: env.syncSensitive
        )
        let deviceLabel = item.isLocalOrigin(localDeviceId: env.deviceId) ? "本机" : item.contentDeviceName
        let sourceDesc = "\(item.sourceAppName ?? "未知应用") · \(deviceLabel)"

        VStack(spacing: 0) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 4) {
                        Text(item.displayTypeLabel)
                            .font(.system(size: 12, weight: .bold))
                            .tracking(-0.2)
                            .foregroundStyle(.white)
                            .lineLimit(1)
                        if item.isPinned {
                            LucideIcon(.pin, size: 12, strokeWidth: 2)
                                .rotationEffect(.degrees(45))
                                .foregroundStyle(.white.opacity(0.9))
                        }
                        if item.isFavorite {
                            LucideIcon(.star, size: 12, strokeWidth: 2, filled: true)
                                .foregroundStyle(Color(hex: "#FCD34D"))
                        }
                    }
                    Text("\(item.displayCreatedAt) · \(deviceLabel)")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.white.opacity(0.85))
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                Button {
                    // 消费来源图标点击，避免误触卡片粘贴
                } label: {
                    if let iconHash = item.sourceAppIconHash {
                        AsyncDiskImage(
                            url: vm.db.dataDir.appendingPathComponent("app-icons/\(iconHash).png"),
                            maxPixelSize: 120,
                            fallbackSystemName: item.fallbackHeaderSymbol,
                            fallbackTint: Color(hex: item.sourceAppAccentStart),
                            fallbackFontSize: 18
                        )
                        .frame(width: 38, height: 38)
                    } else {
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .fill(Color.white.opacity(0.94))
                            .frame(width: 34, height: 34)
                            .overlay(
                                Image(systemName: item.fallbackHeaderSymbol)
                                    .font(.system(size: 16, weight: .semibold))
                                    .foregroundStyle(Color(hex: item.sourceAppAccentStart))
                            )
                            .shadow(color: .black.opacity(0.10), radius: 2, y: 1)
                            .frame(width: 38, height: 38)
                    }
                }
                .buttonStyle(.plain)
                .help(sourceDesc)
            }
            .padding(.leading, 14)
            .padding(.trailing, 10)
            .frame(height: 46)
            .background(
                LinearGradient(
                    colors: [Color(hex: item.sourceAppAccentStart), Color(hex: item.sourceAppAccentEnd)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            )

            VStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 6) {
                    if let note = item.note, !note.isEmpty, !(hover.isHovered && env.showOriginalPreview) {
                        HStack(alignment: .top, spacing: 5) {
                            LucideIcon(.notebookPen, size: 14, strokeWidth: 1.85)
                                .foregroundStyle(Color(hex: "#1677FF"))
                                .padding(.top, 2)
                            SearchHighlightedText(value: note, keyword: env.keyword)
                                .font(.system(size: 14, weight: .regular))
                                .tracking(-0.2)
                                .lineSpacing(4)
                                .foregroundStyle(colorScheme == .dark ? Color(hex: "#F5F5F5") : Color(hex: "#171717"))
                                .lineLimit(8)
                        }
                    } else {
                        cardBody
                    }
                    Spacer(minLength: 0)
                }
                .padding(10)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)

                HStack(spacing: 4) {
                    HStack(spacing: 4) {
                        if let meta = compactMetaText {
                            Text("\(meta) ·").lineLimit(1).help(fullMetaTooltip)
                        }
                        HStack(spacing: 4) {
                            LucideIcon(.copy, size: 12, strokeWidth: 1.9)
                            Text("\(item.useCount) ·")
                        }
                        .fixedSize()
                        .help("已使用 \(item.useCount) 次")

                        HStack(spacing: 2) {
                            Button {
                                if lanPres.action != .none {
                                    vm.sync.syncSingleItemNow(item: item, targetChannel: "lan")
                                }
                            } label: {
                                LucideIcon(.wifi, size: 14, strokeWidth: 1.95)
                                    .foregroundStyle(syncColor(for: lanPres.state))
                                    .frame(width: 20, height: 20)
                                    .hoverHighlight(
                                        enabled: lanPres.action != .none,
                                        shape: RoundedRectangle(cornerRadius: 6, style: .continuous),
                                        opacity: 0.06
                                    )
                                    .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                            }
                            .buttonStyle(.plain)
                            .help(lanPres.tooltip)

                            Button {
                                if cloudPres.action != .none {
                                    vm.sync.syncSingleItemNow(item: item, targetChannel: "hub")
                                }
                            } label: {
                                LucideIcon(.cloud, size: 14, strokeWidth: 1.95)
                                    .foregroundStyle(syncColor(for: cloudPres.state))
                                    .frame(width: 20, height: 20)
                                    .hoverHighlight(
                                        enabled: cloudPres.action != .none,
                                        shape: RoundedRectangle(cornerRadius: 6, style: .continuous),
                                        opacity: 0.06
                                    )
                                    .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                            }
                            .buttonStyle(.plain)
                            .help(cloudPres.tooltip)
                        }
                    }
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Color(hex: "#A3A3A3"))

                    Spacer(minLength: 4)

                    HStack(spacing: 4) {
                        if hover.isFooterHovered || env.alwaysShowItemActions {
                            HStack(spacing: 2) {
                                ForEach(visibleActions) { action in
                                    CardQuickActionButton(
                                        glyph: lucideGlyph(for: action),
                                        filled: action == .star && item.isFavorite,
                                        tint: tint(for: action),
                                        hoverTint: hoverTint(for: action),
                                        helpText: action.rawValue
                                    ) {
                                        perform(action)
                                    }
                                }
                            }
                        }
                        if index < 10 && (!hover.isFooterHovered || env.alwaysShowItemActions) {
                            HStack(spacing: 2) {
                                Text("≡").font(.system(size: 9)).opacity(0.75)
                                Text(index == 9 ? "0" : "\(index + 1)").font(.system(size: 10.5, design: .monospaced))
                            }
                            .foregroundStyle(Color(hex: "#A3A3A3"))
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 4)
                .frame(height: 28)
                .contentShape(Rectangle())
                .onHover { hovering in
                    withAnimation(.easeOut(duration: 0.14)) {
                        hover.isFooterHovered = hovering
                    }
                }
            }
            .background(
                Group {
                    if isImageSurface { CheckerboardBackground() }
                    else { colorScheme == .dark ? Color(hex: "#262626") : Color.white }
                }
            )
        }
        .frame(width: cardWidth, height: cardHeight)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .padding(2)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(isSelected ? Color(hex: "#007AFF") : Color.clear)
        )
        .onGeometryChange(for: CGRect.self) { proxy in
            proxy.frame(in: .named("dockPanel"))
        } action: { rect in
            vm.updatePreviewAnchorIfNeeded(itemId: item.id, rect: rect)
        }
        .overlay(MiddleClickMonitor { vm.performMiddleClick(item) }.allowsHitTesting(false))
        .shadow(
            color: isSelected
                ? Color(hex: "#007AFF").opacity(0.22)
                : (hover.isHovered ? Color.black.opacity(0.10) : Color.clear),
            radius: isSelected ? 8 : (hover.isHovered ? 6 : 0),
            y: isSelected ? 3 : (hover.isHovered ? 2 : 0)
        )
        .onHover { hovering in
            hover.isHovered = hovering
            hover.previewTask?.cancel()
            hover.previewTask = nil
            hover.closePreviewTask?.cancel()
            hover.closePreviewTask = nil
            if hovering {
                guard vm.settings.hoverPreview else { return }
                hover.previewTask = Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(vm.settings.hoverDelayMs))
                    guard !Task.isCancelled, hover.isHovered else { return }
                    vm.selectedItemId = item.id
                    vm.presentPreview(item)
                }
            } else if vm.settings.hoverPreview, vm.previewItem?.id == item.id {
                hover.closePreviewTask = Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(180))
                    guard !Task.isCancelled, !hover.isHovered else { return }
                    if vm.previewItem?.id == item.id {
                        vm.presentPreview(nil)
                    }
                }
            }
        }
        .onTapGesture(count: 1) {
            vm.selectedItemId = item.id
            if vm.previewItem != nil {
                vm.presentPreview(item)
            }
            let now = Date()
            let isDouble = now.timeIntervalSince(hover.lastTapDate) < 0.35
            hover.lastTapDate = now
            switch vm.settings.autoPaste {
            case .disabled:
                break
            case .singleClickPaste:
                vm.pasteItem(item)
            case .singleClickCopy:
                vm.copyItem(item)
            case .doubleClickPaste:
                if isDouble { vm.pasteItem(item) }
            case .doubleClickCopy:
                if isDouble { vm.copyItem(item) }
            }
        }
        .contextMenu {
            Button("粘贴 (Enter)") { vm.pasteItem(item) }
            if item.kind == .text {
                Button("粘贴为纯文本 (⌘Enter)") { vm.pasteItem(item, asPlainText: true) }
            }
            if item.kind == .files {
                Button("粘贴为路径") { vm.pasteItem(item, asFilePath: true) }
            }
            Button("复制 (⌘C)") { vm.copyItem(item) }
            if item.kind == .image {
                Button("另存图片...") { vm.saveImageToDisk(item) }
            }
            Button("预览详情 (Space)") { vm.presentPreview(item) }
            Divider()
            if item.subKind == .url {
                Button("在浏览器中打开 (⌘O)") { vm.openItemExternal(item) }
            }
            if item.subKind == .email {
                Button("发送邮件 (⌘O)") { vm.openItemExternal(item) }
            }
            if item.subKind == .path || (item.kind == .files && !item.fileEntries.isEmpty) {
                Button("在访达中显示 (⌘O)") { vm.openItemExternal(item) }
            }
            Button(item.isFavorite ? "取消收藏 (⌘D)" : "收藏 (⌘D)") { vm.toggleFavorite(item) }
            Button(item.isPinned ? "取消置顶 (⌘T)" : "置顶 (⌘T)") { vm.togglePinned(item) }
            Button((item.note?.isEmpty == false) ? "编辑备注 (⌘M)" : "添加备注 (⌘M)") { vm.beginEditNote(item) }
            if !env.groups.isEmpty {
                Menu("移动到分组") {
                    Button {
                        vm.assignItem(item, toGroup: nil)
                    } label: {
                        if item.groupId == nil {
                            Label("移出分组（仅保留在剪贴板）", systemImage: "checkmark")
                        } else {
                            Text("移出分组（仅保留在剪贴板）")
                        }
                    }
                    Divider()
                    ForEach(env.groups.filter { !$0.isHidden }) { grp in
                        Button {
                            vm.assignItem(item, toGroup: grp.id)
                        } label: {
                            if item.groupId == grp.id {
                                Label(grp.name, systemImage: "checkmark")
                            } else {
                                Text(grp.name)
                            }
                        }
                    }
                }
            }
            if vm.canDelete(item) {
                Divider()
                Button("删除 (⌘⌫)", role: .destructive) { vm.deleteItemWithGuard(item) }
            }
        }
    }

    @ViewBuilder
    private var cardBody: some View {
        switch item.kind {
        case .text:
            if item.isSensitive && env.redactSecrets {
                Text("••••••••••••••••（敏感内容已脱敏）")
                    .font(.system(size: 13.5, design: .monospaced))
                    .foregroundStyle(.secondary)
            } else if item.subKind == .color {
                let rawColor = item.summary.trimmingCharacters(in: .whitespacesAndNewlines)
                VStack(alignment: .leading, spacing: 10) {
                    ZStack {
                        CheckerboardBackground()
                        if let brush = CSSColorParser.parse(rawColor) {
                            switch brush {
                            case .solid(let color): color
                            case .linear(let grad): grad
                            case .radial(let grad): grad
                            case .angular(let grad): grad
                            }
                        } else {
                            Color(hex: rawColor)
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: 80)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(Color.black.opacity(0.1), lineWidth: 1))

                    Text(rawColor)
                        .font(.system(size: 12, weight: .bold, design: .monospaced))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                }
            } else {
                let actionableLink = isCommandLinkActive
                Group {
                    if actionableLink {
                        Button { perform(item.subKind == .email ? .sendEmail : .openLink) } label: {
                            SearchHighlightedText(value: item.summary, keyword: env.keyword, linkActive: true)
                        }
                        .buttonStyle(.plain)
                        .help(item.subKind == .email ? "按住 ⌘ 点击写邮件" : "按住 ⌘ 点击打开链接")
                    } else {
                        SearchHighlightedText(value: item.summary, keyword: env.keyword)
                            .foregroundStyle(colorScheme == .dark ? Color(hex: "#F5F5F5") : Color(hex: "#171717"))
                    }
                }
                .font(.system(size: 14, weight: .regular))
                .tracking(-0.2)
                .lineSpacing(4)
                .multilineTextAlignment(.leading)
                .lineLimit(20)
            }
        case .image:
            let path = item.thumbnailFile ?? item.content
            ZStack(alignment: .bottom) {
                AsyncDiskImage(
                    url: vm.db.dataDir.appendingPathComponent(path),
                    maxPixelSize: 480,
                    fallbackSystemName: "photo"
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                if let active = activeTransferDisplay {
                    CardTransferOverlayStrip(
                        label: active.label,
                        isUpload: active.isUpload,
                        progress: active.progress,
                        speedText: active.speedText
                    )
                    .padding(6)
                }
            }
        case .files:
            let entries = item.fileEntries
            VStack(alignment: .leading, spacing: 6) {
                if item.isRemoteBlobUnready && activeTransferDisplay == nil {
                    Button {
                        vm.sync.syncSingleItemNow(
                            item: item,
                            targetChannel: item.syncFacts.cloudBlobAvailable ? "hub" : "lan"
                        )
                    } label: {
                        HStack(spacing: 6) {
                            if item.remoteFileState == "failed" {
                                Image(systemName: "exclamationmark.arrow.circlepath")
                                Text("下载失败 · 点击重试")
                            } else {
                                Image(systemName: "arrow.down.circle")
                                Text("远端文件 · 点击下载 (\(ByteCountFormatter.string(fromByteCount: item.sizeBytes, countStyle: .file)))")
                            }
                        }
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(item.remoteFileState == "failed" ? Color.red : Color(hex: "#007AFF"))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background((item.remoteFileState == "failed" ? Color.red : Color(hex: "#007AFF")).opacity(0.10), in: Capsule())
                    }
                    .buttonStyle(.plain)
                }

                if entries.count == 1, entries[0].isImage, entries[0].exists {
                    ZStack(alignment: .bottom) {
                        AsyncDiskImage(
                            url: URL(fileURLWithPath: entries[0].path),
                            maxPixelSize: 480,
                            fallbackSystemName: "photo"
                        )
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        if let active = activeTransferDisplay {
                            CardTransferOverlayStrip(
                                label: active.label,
                                isUpload: active.isUpload,
                                progress: active.progress,
                                speedText: active.speedText
                            )
                            .padding(6)
                        }
                    }
                } else {
                    ForEach(Array(entries.prefix(env.fileMaxCount))) { entry in
                        let missingLocal = !entry.exists && !item.isRemoteBlobUnready
                        HStack(spacing: 6) {
                            Image(nsImage: FileTypeIconCache.icon(forPath: entry.path, isDir: entry.isDir))
                                .resizable()
                                .frame(width: 20, height: 20)
                            SearchHighlightedText(value: entry.name, keyword: env.keyword)
                                .font(.system(size: 13))
                                .strikethrough(missingLocal)
                                .foregroundStyle((entry.exists || item.isRemoteBlobUnready) ? .primary : .secondary)
                                .lineLimit(1)
                        }
                    }
                    if entries.count > env.fileMaxCount {
                        Text("+\(entries.count - env.fileMaxCount) 项更多文件")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    if let active = activeTransferDisplay {
                        Spacer(minLength: 2)
                        CardTransferInlineStrip(
                            label: active.label,
                            isUpload: active.isUpload,
                            progress: active.progress,
                            speedText: active.speedText
                        )
                    }
                }
            }
        }
    }

    private var activeTransferDisplay: (label: String, isUpload: Bool, progress: Double, speedText: String?)? {
        if let dir = item.syncFacts.activeLanDirection {
            let isUp = dir == "upload"
            return (
                label: isUp ? "局域网发送" : "局域网下载",
                isUpload: isUp,
                progress: item.syncFacts.activeLanProgress ?? 0,
                speedText: TransferTask.formatSpeed(item.syncFacts.activeLanBytesPerSecond)
            )
        }
        if let dir = item.syncFacts.activeHubDirection {
            let isUp = dir == "upload"
            return (
                label: isUp ? "云端上传" : "云端下载",
                isUpload: isUp,
                progress: item.syncFacts.activeHubProgress ?? 0,
                speedText: TransferTask.formatSpeed(item.syncFacts.activeHubBytesPerSecond)
            )
        }
        return nil
    }

    private func syncColor(for state: SyncChannelVisualState) -> Color {
        switch state {
        case .complete: Color(hex: colorScheme == .dark ? "#49AA19" : "#52C41A")
        case .metadataOnly, .manualUpload, .syncing: Color(hex: "#1677FF")
        case .queued: Color.primary.opacity(0.65)
        case .error: Color(hex: "#FF4D4F")
        case .idle: Color.primary.opacity(0.45)
        }
    }

    private var compactMetaText: String? {
        if item.subKind == .color { return nil }
        switch item.kind {
        case .text:
            if item.subKind == .url {
                let raw = item.summary.trimmingCharacters(in: .whitespacesAndNewlines)
                let normalized = (raw.lowercased().hasPrefix("http://") || raw.lowercased().hasPrefix("https://")) ? raw : "https://\(raw)"
                if let host = URL(string: normalized)?.host {
                    return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
                }
            }
            return "\(item.textCharCount) 字"
        case .image:
            if let w = item.width, let h = item.height, w > 0, h > 0 { return "\(w) × \(h)" }
            return "图片"
        case .files:
            let count = item.fileEntries.count
            let sizeStr = item.sizeBytes > 0 ? ByteCountFormatter.string(fromByteCount: item.sizeBytes, countStyle: .file) : nil
            if count == 1, let sizeStr { return sizeStr }
            return sizeStr.map { "\(count) 项 · \($0)" } ?? "\(count) 项"
        }
    }

    private var fullMetaTooltip: String {
        let base = compactMetaText ?? item.displayTypeLabel
        if item.sizeBytes > 0 {
            return "\(base) · \(ByteCountFormatter.string(fromByteCount: item.sizeBytes, countStyle: .file))"
        }
        return base
    }

    private var visibleActions: [ItemActionKind] {
        let fixed: [ItemActionKind] = [.copy, .star, .pinItem, .delete]
        return fixed.filter { action in
            action != .delete || vm.canDelete(item)
        }
    }

    private func perform(_ action: ItemActionKind) {
        switch action {
        case .paste: vm.pasteItem(item)
        case .pastePlain: vm.pasteItem(item, asPlainText: true)
        case .pastePath: vm.pasteItem(item, asFilePath: true)
        case .copy: vm.copyItem(item)
        case .copyPlain: vm.copyItem(item, asPlainText: true)
        case .openLink, .reveal: vm.openItemExternal(item)
        case .sendEmail:
            let value = item.content.trimmingCharacters(in: .whitespacesAndNewlines)
            if let url = URL(string: "mailto:\(value)") { NSWorkspace.shared.open(url) }
        case .note: vm.beginEditNote(item)
        case .star: vm.toggleFavorite(item)
        case .pinItem: vm.togglePinned(item)
        case .delete: vm.deleteItemWithGuard(item)
        }
    }

    private func lucideGlyph(for action: ItemActionKind) -> LucideGlyph {
        switch action {
        case .paste: .clipboardPaste
        case .pastePlain: .clipboardType
        case .pastePath: .fileSymlink
        case .copy: vm.copiedFeedbackItemId == item.id ? .circleCheck : .copy
        case .copyPlain: vm.copiedFeedbackItemId == item.id ? .circleCheck : .copyCheck
        case .openLink: .externalLink
        case .sendEmail: .mail
        case .reveal: .folderOpen
        case .note: .notebookPen
        case .star: .star
        case .pinItem: .pin
        case .delete: .trash
        }
    }

    private var isImageSurface: Bool {
        if item.kind == .image { return true }
        if item.kind == .files {
            let entries = item.fileEntries
            return entries.count == 1 && entries[0].isImage && entries[0].exists
        }
        return false
    }

    private func tint(for action: ItemActionKind) -> Color {
        switch action {
        case .copy where isCopiedFeedback,
             .copyPlain where isCopiedFeedback: Color(hex: "#52C41A")
        case .star where item.isFavorite: Color(hex: "#F59E0B")
        case .pinItem where item.isPinned: Color(hex: "#1677FF")
        case .note where (item.note?.isEmpty == false): Color(hex: "#1677FF")
        default: Color.primary.opacity(0.45)
        }
    }
    private func hoverTint(for action: ItemActionKind) -> Color {
        switch action {
        case .delete: Color(hex: "#FF4D4F")
        case .copy where isCopiedFeedback,
             .copyPlain where isCopiedFeedback: Color(hex: "#52C41A")
        case .star where item.isFavorite: Color(hex: "#F59E0B")
        case .pinItem where item.isPinned: Color(hex: "#1677FF")
        case .note where (item.note?.isEmpty == false): Color(hex: "#1677FF")
        default: Color.primary.opacity(0.85)
        }
    }
}

private struct CardQuickActionButton: View {
    let glyph: LucideGlyph
    let filled: Bool
    let tint: Color
    let hoverTint: Color
    let helpText: String
    let action: () -> Void
    @StateObject private var hoverState = HoverBoolState()

    var body: some View {
        Button(action: action) {
            LucideIcon(glyph, size: 12, strokeWidth: 2, filled: filled)
                .foregroundStyle(hoverState.hovered ? hoverTint : tint)
                .frame(width: 20, height: 20)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(hoverState.hovered ? Color.primary.opacity(0.06) : Color.clear)
                )
                .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hoverState.hovered = $0 }
        .help(helpText)
    }
}

/// 精致极细圆角渐变进度条（替代系统粗 ProgressView），带平滑缓动过渡。
struct SleekTransferBar: View {
    let progress: Double
    var height: CGFloat = 3.5
    var onDark: Bool = false

    var body: some View {
        let clamped = max(0, min(1, progress))
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(onDark ? Color.white.opacity(0.22) : Color(hex: "#0A84FF").opacity(0.14))
                Capsule()
                    .fill(
                        LinearGradient(
                            colors: onDark
                                ? [Color(hex: "#38BDF8"), Color(hex: "#60A5FA")]
                                : [Color(hex: "#0A84FF"), Color(hex: "#38BDF8")],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                    )
                    .frame(width: max(clamped > 0 ? height : 0, geo.size.width * clamped))
                    .animation(.easeOut(duration: 0.22), value: clamped)
            }
        }
        .frame(height: height)
    }
}

/// 文件卡片底部内嵌的紧凑传输条：一行等宽元信息（方向 + 百分比 + 实时速率）+ 3.5pt 渐变细条。
struct CardTransferInlineStrip: View {
    let label: String
    let isUpload: Bool
    let progress: Double
    let speedText: String?

    var body: some View {
        let pct = Int((max(0, min(1, progress)) * 100).rounded())
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                Image(systemName: isUpload ? "arrow.up.circle.fill" : "arrow.down.circle.fill")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Color(hex: "#0A84FF"))
                Text(label)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text(speedText.map { "\(pct)% · \($0)" } ?? "\(pct)%")
                    .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                    .foregroundStyle(Color(hex: "#0A84FF"))
                    .lineLimit(1)
            }
            SleekTransferBar(progress: progress, height: 3.5)
        }
        .padding(.top, 2)
    }
}

/// 图片卡片底部半透明深色毛玻璃传输浮条，不遮挡图片主体。
struct CardTransferOverlayStrip: View {
    let label: String
    let isUpload: Bool
    let progress: Double
    let speedText: String?

    var body: some View {
        let pct = Int((max(0, min(1, progress)) * 100).rounded())
        VStack(alignment: .leading, spacing: 3.5) {
            HStack(spacing: 4) {
                Image(systemName: isUpload ? "arrow.up" : "arrow.down")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(Color(hex: "#38BDF8"))
                Text(label)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.white.opacity(0.92))
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text(speedText.map { "\(pct)% · \($0)" } ?? "\(pct)%")
                    .font(.system(size: 10, weight: .semibold).monospacedDigit())
                    .foregroundStyle(.white)
                    .lineLimit(1)
            }
            SleekTransferBar(progress: progress, height: 3, onDark: true)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5.5)
        .background(.black.opacity(0.62), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}
