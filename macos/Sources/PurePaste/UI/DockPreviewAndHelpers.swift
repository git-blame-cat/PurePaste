import AppKit
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

// MARK: - 显式原生 NSPopover 桥接（保留 macOS 原生小三角箭头 + Liquid Glass，0ms 无动画关闭）

@MainActor
private final class NativePopoverAnchorBox: ObservableObject {
    weak var view: NSView?
}

private final class NativePopoverAnchorNSView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private struct NativePopoverAnchorRepresentable: NSViewRepresentable {
    let anchorBox: NativePopoverAnchorBox
    let isPresented: Bool
    let id: String
    let edge: NSRectEdge
    let panelController: FloatingPanelController
    let onDismiss: () -> Void
    let content: () -> AnyView

    func makeNSView(context: Context) -> NativePopoverAnchorNSView {
        let view = NativePopoverAnchorNSView()
        anchorBox.view = view
        return view
    }

    func updateNSView(_ nsView: NativePopoverAnchorNSView, context: Context) {
        anchorBox.view = nsView
        if isPresented {
            // 延后到下一 RunLoop 帧确保 anchorView 已挂载至 window 且布局坐标就绪。
            DispatchQueue.main.async {
                guard anchorBox.view === nsView, nsView.window != nil else { return }
                panelController.showNativePopover(
                    id: id,
                    from: nsView,
                    preferredEdge: edge,
                    onDismiss: onDismiss,
                    content: content
                )
            }
        } else {
            panelController.dismissNativePopover(id: id, notifyDismiss: false)
        }
    }
}

private struct NativePopoverModifier<PopoverContent: View>: ViewModifier {
    @Binding var isPresented: Bool
    let id: String
    let panelController: FloatingPanelController
    let edge: NSRectEdge
    @ViewBuilder let popoverContent: () -> PopoverContent
    @StateObject private var anchorBox = NativePopoverAnchorBox()

    func body(content: Content) -> some View {
        content.background(
            NativePopoverAnchorRepresentable(
                anchorBox: anchorBox,
                isPresented: isPresented,
                id: id,
                edge: edge,
                panelController: panelController,
                onDismiss: {
                    if isPresented {
                        isPresented = false
                    }
                },
                content: { AnyView(popoverContent()) }
            )
        )
    }
}

extension View {
    func nativePopover<PopoverContent: View>(
        isPresented: Binding<Bool>,
        id: String,
        panelController: FloatingPanelController,
        edge: NSRectEdge = .minY,
        @ViewBuilder content: @escaping () -> PopoverContent
    ) -> some View {
        modifier(NativePopoverModifier(
            isPresented: isPresented,
            id: id,
            panelController: panelController,
            edge: edge,
            popoverContent: content
        ))
    }
}

// MARK: - 悬浮高亮与顶层非遮挡 Tooltip

final class HoverBoolState: ObservableObject {
    @Published var hovered = false
}

struct HoverHighlightModifier<S: Shape>: ViewModifier {
    let enabled: Bool
    let shape: S
    let opacity: Double
    @StateObject private var state = HoverBoolState()

    func body(content: Content) -> some View {
        content
            .background(
                shape.fill(enabled && state.hovered ? Color.primary.opacity(opacity) : Color.clear)
            )
            .onHover { hovering in
                state.hovered = hovering
            }
    }
}

@MainActor
private final class HoverTooltipAnchorBox {
    weak var view: NSView?
}

private final class HoverTooltipAnchorNSView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private struct HoverTooltipAnchorRepresentable: NSViewRepresentable {
    let anchorBox: HoverTooltipAnchorBox

    func makeNSView(context: Context) -> HoverTooltipAnchorNSView {
        let view = HoverTooltipAnchorNSView()
        anchorBox.view = view
        return view
    }

    func updateNSView(_ nsView: HoverTooltipAnchorNSView, context: Context) {
        anchorBox.view = nsView
    }
}

@MainActor
private final class HoverTooltipState: ObservableObject {
    let id = UUID()
    let anchorBox = HoverTooltipAnchorBox()

    isolated deinit {
        FloatingTooltipPresenter.shared.hide(ownerID: id)
    }
}

/// 非激活 NSPanel / NSPopover 中稳定显示的轻量鼠标悬浮提示（借由独立顶层 FloatingTooltipPresenter 渲染，避免被卡片遮挡）。
struct HoverTooltipModifier: ViewModifier {
    let text: String
    let alignment: Alignment
    @StateObject private var state = HoverTooltipState()
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        content
            .background(HoverTooltipAnchorRepresentable(anchorBox: state.anchorBox))
            .accessibilityLabel(text)
            .onHover { hovering in
                if hovering {
                    FloatingTooltipPresenter.shared.scheduleShow(
                        ownerID: state.id,
                        text: text,
                        alignment: alignment,
                        anchorView: state.anchorBox.view,
                        colorScheme: colorScheme
                    )
                } else {
                    FloatingTooltipPresenter.shared.hide(ownerID: state.id)
                }
            }
            .onDisappear {
                FloatingTooltipPresenter.shared.hide(ownerID: state.id)
            }
    }
}

extension View {
    func hoverHighlight<S: Shape>(enabled: Bool = true, shape: S, opacity: Double = 0.06) -> some View {
        modifier(HoverHighlightModifier(enabled: enabled, shape: shape, opacity: opacity))
    }

    func hoverTooltip(_ text: String, alignment: Alignment = .bottom) -> some View {
        modifier(HoverTooltipModifier(text: text, alignment: alignment))
    }
}

// MARK: - 无盘 I/O 文件类型图标缓存（按扩展名/目录 UTType 内存缓存，避免卡片滚动时主线程频繁 stat）

@MainActor
enum FileTypeIconCache {
    private static var cache: [String: NSImage] = [:]

    static func icon(forPath path: String, isDir: Bool) -> NSImage {
        let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
        let key = isDir ? "__dir__" : (ext.isEmpty ? "__data__" : ext)
        if let cached = cache[key] {
            return cached
        }
        let icon: NSImage
        if isDir {
            icon = NSWorkspace.shared.icon(for: .folder)
        } else if !ext.isEmpty, let type = UTType(filenameExtension: ext) {
            icon = NSWorkspace.shared.icon(for: type)
        } else {
            icon = NSWorkspace.shared.icon(for: .data)
        }
        if cache.count > 256 {
            cache.removeAll(keepingCapacity: true)
        }
        cache[key] = icon
        return icon
    }
}

// MARK: - 棋盘格 / 点阵背景与十六进制颜色

struct CheckerboardBackground: View {
    var body: some View {
        Canvas { ctx, size in
            let cell: CGFloat = 8
            let rows = Int(ceil(size.height / cell))
            let cols = Int(ceil(size.width / cell))
            for r in 0..<rows {
                for c in 0..<cols {
                    let isLight = (r + c) % 2 == 0
                    ctx.fill(
                        Path(CGRect(x: CGFloat(c) * cell, y: CGFloat(r) * cell, width: cell, height: cell)),
                        with: .color(isLight ? Color(hex: "#F4F4F5") : Color.white)
                    )
                }
            }
        }
    }
}

struct DotGridBackground: View {
    @Environment(\.colorScheme) private var colorScheme
    var body: some View {
        Canvas { ctx, size in
            let step: CGFloat = 10
            let dotColor = colorScheme == .dark ? Color.white.opacity(0.08) : Color(hex: "#E2E8F0")
            var y: CGFloat = 5
            while y < size.height {
                var x: CGFloat = 5
                while x < size.width {
                    ctx.fill(Path(ellipseIn: CGRect(x: x - 0.8, y: y - 0.8, width: 1.6, height: 1.6)), with: .color(dotColor))
                    x += step
                }
                y += step
            }
        }
        .background(colorScheme == .dark ? Color(hex: "#1E1E1E") : Color.white)
    }
}

extension Color {
    init(hex: String) {
        let cleaned = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        var int: UInt64 = 0
        Scanner(string: cleaned).scanHexInt64(&int)
        let r = Double((int >> 16) & 0xFF) / 255.0
        let g = Double((int >> 8) & 0xFF) / 255.0
        let b = Double(int & 0xFF) / 255.0
        self.init(red: r, green: g, blue: b)
    }
}

// MARK: - 异步降采样图片加载与像素级 NSCache

final class DiskImageCache: @unchecked Sendable {
    static let shared = DiskImageCache()
    private let cache: NSCache<NSString, NSImage> = {
        let c = NSCache<NSString, NSImage>()
        c.countLimit = 256
        c.totalCostLimit = 64 * 1024 * 1024
        return c
    }()

    static func cacheKey(path: String, maxPixelSize: CGFloat?) -> String {
        if let maxPx = maxPixelSize {
            return "\(path)|\(Int(maxPx.rounded()))"
        }
        return "\(path)|full"
    }

    func image(forKey key: String) -> NSImage? {
        cache.object(forKey: key as NSString)
    }

    func store(_ image: NSImage, pixelWidth: Int, pixelHeight: Int, forKey key: String) {
        let cost = max(1, pixelWidth * pixelHeight * 4)
        cache.setObject(image, forKey: key as NSString, cost: cost)
    }
}

@MainActor
private final class DiskImageLoader: ObservableObject {
    @Published var image: NSImage?
    private var loadedKey: String?
    private var task: Task<Void, Never>?

    func load(path: String, maxPixelSize: CGFloat?) {
        let key = DiskImageCache.cacheKey(path: path, maxPixelSize: maxPixelSize)
        if loadedKey == key, image != nil { return }
        loadedKey = key
        if let cached = DiskImageCache.shared.image(forKey: key) {
            image = cached
            return
        }
        image = nil
        task?.cancel()
        task = Task {
            let decoded: NSImage? = await Task.detached(priority: .userInitiated) {
                let url = URL(fileURLWithPath: path)
                if let maxPx = maxPixelSize, maxPx > 0,
                   let source = CGImageSourceCreateWithURL(url as CFURL, nil) {
                    let options: [CFString: Any] = [
                        kCGImageSourceCreateThumbnailFromImageAlways: true,
                        kCGImageSourceCreateThumbnailWithTransform: true,
                        kCGImageSourceShouldCacheImmediately: true,
                        kCGImageSourceThumbnailMaxPixelSize: Int(maxPx.rounded())
                    ]
                    if let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) {
                        let img = NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
                        DiskImageCache.shared.store(img, pixelWidth: cgImage.width, pixelHeight: cgImage.height, forKey: key)
                        return img
                    }
                }
                guard let img = NSImage(contentsOfFile: path) else { return nil }
                let rep = img.representations.first
                let pxW = max(1, rep?.pixelsWide ?? Int(img.size.width))
                let pxH = max(1, rep?.pixelsHigh ?? Int(img.size.height))
                DiskImageCache.shared.store(img, pixelWidth: pxW, pixelHeight: pxH, forKey: key)
                return img
            }.value
            guard !Task.isCancelled, self.loadedKey == key else { return }
            self.image = decoded
        }
    }

    deinit {
        task?.cancel()
    }
}

struct AsyncDiskImage: View {
    let url: URL
    var maxPixelSize: CGFloat? = 480
    var fallbackSystemName: String = "photo"
    var fallbackTint: Color = .secondary
    var fallbackFontSize: CGFloat = 24
    @StateObject private var loader = DiskImageLoader()

    var body: some View {
        let key = DiskImageCache.cacheKey(path: url.path, maxPixelSize: maxPixelSize)
        let current = loader.image ?? DiskImageCache.shared.image(forKey: key)
        Group {
            if let image = current {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFit()
            } else {
                Image(systemName: fallbackSystemName)
                    .font(.system(size: fallbackFontSize))
                    .foregroundStyle(fallbackTint)
            }
        }
        .onAppear { loader.load(path: url.path, maxPixelSize: maxPixelSize) }
        .onChange(of: url.path) { _, newPath in loader.load(path: newPath, maxPixelSize: maxPixelSize) }
    }
}

// MARK: - 独立预览浮窗

enum PreviewLayoutHelper {
    static let minWidth: CGFloat = 460
    static let maxWidth: CGFloat = 680
    static let minHeight: CGFloat = 260
    static let maxHeight: CGFloat = 600
    static let headerHeight: CGFloat = 40
    static let footerHeight: CGFloat = 28

    static func preferredCardSize(for item: ClipboardItem, db: Database) -> NSSize {
        switch item.kind {
        case .image:
            guard let w = item.width, let h = item.height, w > 0, h > 0 else {
                return NSSize(width: 560, height: 380)
            }
            let maxImgW = maxWidth - 32
            let maxImgH = min(360, maxHeight - headerHeight - footerHeight - 32)
            let scale = min(1.0, min(maxImgW / CGFloat(w), maxImgH / CGFloat(h)))
            let width = min(maxWidth, max(minWidth, ceil(CGFloat(w) * scale) + 32))
            let height = min(maxHeight, max(minHeight, ceil(CGFloat(h) * scale) + headerHeight + footerHeight + 32))
            return NSSize(width: width, height: height)
        case .files:
            let rows = max(1, item.fileEntries.count)
            let height = min(maxHeight, max(minHeight, headerHeight + footerHeight + 16 + CGFloat(rows) * 44))
            return NSSize(width: maxWidth, height: height)
        case .text:
            if item.subKind == .color {
                return NSSize(width: 480, height: 320)
            }
            if item.subKind == .url {
                return NSSize(width: 560, height: 260)
            }
            let text = db.fetchTextPayload(itemId: item.id)?.plainText ?? item.summary
            let visualRows = estimatedTextLines(text)
            let contentH = visualRows == 0 ? 96 : CGFloat(visualRows) * 28 + 24
            let height = min(maxHeight, max(minHeight, headerHeight + footerHeight + contentH))
            return NSSize(width: maxWidth, height: height)
        }
    }

    static func estimatedTextLines(_ text: String) -> Int {
        guard !text.isEmpty else { return 0 }
        var total = 0
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            var units: Double = 0
            for scalar in line.unicodeScalars {
                units += scalar.isASCII ? 0.56 : 1.0
            }
            total += max(1, Int(ceil(units / 36.0)))
        }
        return total
    }

    static func footerMetaText(for item: ClipboardItem, text: String) -> String {
        switch item.kind {
        case .text:
            let charCount = text.count
            let isCjk = text.unicodeScalars.contains {
                (0x4E00...0x9FA5).contains($0.value) || (0x3040...0x30FF).contains($0.value) || (0x3400...0x4DBF).contains($0.value)
            }
            let lines = max(1, text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).count)
            var parts = ["\(charCount) 个字符"]
            if !isCjk {
                let words = text.split { !$0.isLetter && !$0.isNumber && $0 != "'" }.count
                if words > 1 { parts.append("\(words) 个单词") }
            }
            if lines > 1 { parts.append("\(lines) 行") }
            return parts.joined(separator: " · ")
        case .image:
            if let w = item.width, let h = item.height, w > 0, h > 0 {
                return "\(w) × \(h) 像素"
            }
            return "图片"
        case .files:
            return "\(item.fileEntries.count) 个项目"
        }
    }
}

final class PreviewAnchorState: ObservableObject {
    @Published var arrowOffsetX: CGFloat = 340
}

final class PreviewState: ObservableObject {
    @Published var rendered = false
    @Published var copied = false
    @Published var payload: StoredTextPayload?
}

struct PreviewSheet: View {
    let item: ClipboardItem
    let db: Database
    var cardWidth: CGFloat = 680
    var cardHeight: CGFloat = 260
    @ObservedObject var anchor: PreviewAnchorState
    var redactSecrets: Bool = true
    var onCopy: (() -> Void)? = nil
    var onClose: (() -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @StateObject private var state = PreviewState()

    var body: some View {
        let surface = colorScheme == .dark ? Color(hex: "#1E1E1E") : Color.white
        let borderColor = colorScheme == .dark ? Color.white.opacity(0.14) : Color.black.opacity(0.10)

        ZStack(alignment: .topLeading) {
            ZStack(alignment: .topLeading) {
                VStack(alignment: .leading, spacing: 0) {
                    previewHeader
                    previewBody
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    previewFooter
                }
                .frame(width: cardWidth, height: cardHeight)
                .background(surface)
                .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 22, style: .continuous)
                        .strokeBorder(borderColor, lineWidth: 0.5)
                        .allowsHitTesting(false)
                )

                // 底部指向选中卡片中心的 14×14 菱形箭头（盖住底部细边，与主体无缝融合）
                RoundedRectangle(cornerRadius: 2, style: .continuous)
                    .fill(surface)
                    .frame(width: 14, height: 14)
                    .rotationEffect(.degrees(45))
                    .position(x: anchor.arrowOffsetX, y: cardHeight - 1)
                    .allowsHitTesting(false)
            }
            .compositingGroup()
            .shadow(
                color: Color.black.opacity(colorScheme == .dark ? 0.55 : 0.20),
                radius: 20,
                y: 10
            )
            .shadow(
                color: Color.black.opacity(colorScheme == .dark ? 0.25 : 0.08),
                radius: 6,
                y: 2
            )
            .offset(
                x: FloatingPanelController.previewShadowInsetX,
                y: FloatingPanelController.previewShadowInsetTop
            )
        }
        .frame(
            width: cardWidth + FloatingPanelController.previewShadowInsetX * 2,
            height: cardHeight + FloatingPanelController.previewShadowInsetTop + FloatingPanelController.previewShadowInsetBottom,
            alignment: .topLeading
        )
        .task(id: item.id) {
            guard item.kind == .text else {
                state.payload = nil
                return
            }
            let database = db
            let itemId = item.id
            state.payload = await Task.detached(priority: .userInitiated) {
                database.fetchTextPayload(itemId: itemId)
            }.value
        }
    }

    private var previewHeader: some View {
        HStack(spacing: 8) {
            Button {
                if let onClose { onClose() } else { dismiss() }
            } label: {
                LucideIcon(.x, size: 10, strokeWidth: 2.2)
                    .foregroundStyle(colorScheme == .dark ? Color(hex: "#D4D4D4") : Color(hex: "#525252"))
                    .frame(width: 20, height: 20)
                    .hoverHighlight(shape: Circle(), opacity: 0.08)
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.cancelAction)
            .help("关闭预览 (Esc)")

            Text(item.displayTypeLabel)
                .font(.system(size: 13.5, weight: .bold))
                .foregroundStyle(colorScheme == .dark ? Color(hex: "#F5F5F5") : Color(hex: "#262626"))

            Spacer()

            if !(item.isSensitive && redactSecrets),
               item.kind == .text,
               item.subKind == .html,
               state.payload?.richContent != nil {
                Button {
                    state.rendered.toggle()
                } label: {
                    Text(state.rendered ? "纯文本" : "HTML 视图")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.primary.opacity(colorScheme == .dark ? 0.08 : 0.04), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .buttonStyle(.plain)
            }

            if let iconHash = item.sourceAppIconHash {
                AsyncDiskImage(
                    url: db.dataDir.appendingPathComponent("app-icons/\(iconHash).png"),
                    maxPixelSize: 80,
                    fallbackSystemName: item.fallbackHeaderSymbol,
                    fallbackTint: .secondary,
                    fallbackFontSize: 15
                )
                .frame(width: 20, height: 20)
                .clipShape(RoundedRectangle(cornerRadius: 4.5, style: .continuous))
            } else {
                RoundedRectangle(cornerRadius: 4.5, style: .continuous)
                    .fill(Color(hex: item.sourceAppAccentStart).opacity(0.14))
                    .frame(width: 20, height: 20)
                    .overlay(
                        Image(systemName: item.fallbackHeaderSymbol)
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(Color(hex: item.sourceAppAccentStart))
                    )
            }

            if !item.isRemoteBlobUnready, let onCopy {
                Button {
                    onCopy()
                    state.copied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                        state.copied = false
                    }
                } label: {
                    HStack(spacing: 4) {
                        LucideIcon(state.copied ? .circleCheck : .copy, size: 12, strokeWidth: 2)
                        Text(state.copied ? "已复制" : "复制")
                    }
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(state.copied ? Color(hex: "#16A34A") : (colorScheme == .dark ? Color(hex: "#E5E5E5") : Color(hex: "#404040")))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 3.5)
                    .background(
                        state.copied
                            ? Color(hex: "#22C55E").opacity(0.14)
                            : Color.primary.opacity(colorScheme == .dark ? 0.08 : 0.04),
                        in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                    )
                    .hoverHighlight(enabled: !state.copied, shape: RoundedRectangle(cornerRadius: 6, style: .continuous), opacity: 0.06)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 14)
        .frame(height: 40)
    }

    @ViewBuilder
    private var previewBody: some View {
        if item.isSensitive && redactSecrets {
            VStack(spacing: 10) {
                Image(systemName: "lock.shield")
                    .font(.system(size: 32))
                    .foregroundStyle(.secondary)
                Text("••••••••••••••••（敏感内容已按隐私设置脱敏）")
                    .font(.system(size: 13.5, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if item.subKind == .color {
            let rawColor = plainText.trimmingCharacters(in: .whitespacesAndNewlines)
            VStack(spacing: 14) {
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
                .frame(maxWidth: .infinity, maxHeight: 180)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Color.primary.opacity(0.10), lineWidth: 1))

                Text(rawColor)
                    .font(.system(size: 14, weight: .bold, design: .monospaced))
                    .textSelection(.enabled)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if item.subKind == .url {
            let rawUrl = plainText.trimmingCharacters(in: .whitespacesAndNewlines)
            let normUrl = (rawUrl.lowercased().hasPrefix("http://") || rawUrl.lowercased().hasPrefix("https://")) ? rawUrl : "https://\(rawUrl)"
            let host = URL(string: normUrl)?.host.map { $0.hasPrefix("www.") ? String($0.dropFirst(4)) : $0 } ?? "网页链接"
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text(host)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(colorScheme == .dark ? Color(hex: "#F5F5F5") : Color(hex: "#171717"))
                    HStack(alignment: .top, spacing: 12) {
                        Image(systemName: "link")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(Color(hex: "#1677FF"))
                            .frame(width: 28, height: 28)
                            .background(colorScheme == .dark ? Color(hex: "#262626") : Color.white, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        Text(rawUrl)
                            .font(.system(size: 13.5, design: .monospaced))
                            .lineSpacing(4)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 14)
                    .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(Color.primary.opacity(0.08), lineWidth: 0.75))

                    if let openURL = URL(string: normUrl) {
                        Button("在浏览器中打开") { NSWorkspace.shared.open(openURL) }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                    }
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 16)
            }
        } else if item.kind == .image {
            let natW = item.width.flatMap { $0 > 0 ? CGFloat($0) : nil }
            let natH = item.height.flatMap { $0 > 0 ? CGFloat($0) : nil }
            ZStack {
                DotGridBackground()
                AsyncDiskImage(
                    url: db.dataDir.appendingPathComponent(item.content),
                    maxPixelSize: nil,
                    fallbackSystemName: "photo",
                    fallbackFontSize: 32
                )
                .frame(maxWidth: natW ?? .infinity, maxHeight: min(360, natH ?? 360))
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .shadow(color: Color.black.opacity(0.14), radius: 8, y: 3)
                .padding(16)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if item.kind == .files {
            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(item.fileEntries) { entry in
                        FilePreviewRow(entry: entry, isRemoteUnready: item.isRemoteBlobUnready)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 8)
            }
        } else if state.rendered, let attributed = renderedRichText {
            AttributedTextView(attributed: attributed)
        } else {
            ScrollView {
                Text(plainText)
                    .font(.system(size: 16.5, weight: .regular))
                    .tracking(-0.2)
                    .lineSpacing(8)
                    .foregroundStyle(colorScheme == .dark ? Color(hex: "#F5F5F5") : Color(hex: "#171717"))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 22)
                    .padding(.top, 16)
                    .padding(.bottom, 12)
            }
        }
    }

    private var previewFooter: some View {
        HStack {
            Text(
                (item.isSensitive && redactSecrets)
                    ? "敏感内容已按隐私设置脱敏"
                    : PreviewLayoutHelper.footerMetaText(for: item, text: plainText)
            )
            Spacer()
        }
        .font(.system(size: 11.5, weight: .medium))
        .foregroundStyle(colorScheme == .dark ? Color(hex: "#737373") : Color(hex: "#A3A3A3"))
        .padding(.horizontal, 16)
        .frame(height: 28)
    }

    private var plainText: String { state.payload?.plainText ?? item.content }
    private var renderedRichText: NSAttributedString? {
        guard item.kind == .text, let rich = state.payload?.richContent else { return nil }
        if item.subKind == .html, let data = rich.data(using: .utf8) {
            return try? NSAttributedString(
                data: data,
                options: [.documentType: NSAttributedString.DocumentType.html,
                          .characterEncoding: String.Encoding.utf8.rawValue],
                documentAttributes: nil
            )
        }
        if item.subKind == .rtf, let data = rich.data(using: .isoLatin1) ?? rich.data(using: .utf8) {
            return NSAttributedString(rtf: data, documentAttributes: nil)
        }
        return nil
    }
}

@MainActor
private final class FileSizeLabelState: ObservableObject {
    @Published var text: String = ""
}

private struct FilePreviewRow: View {
    let entry: FileEntryInfo
    let isRemoteUnready: Bool
    @Environment(\.colorScheme) private var colorScheme
    @StateObject private var sizeState = FileSizeLabelState()

    var body: some View {
        let missingLocal = !entry.exists && !isRemoteUnready
        HStack(spacing: 8) {
            Image(nsImage: FileTypeIconCache.icon(forPath: entry.path, isDir: entry.isDir))
                .resizable()
                .frame(width: 24, height: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.name)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(colorScheme == .dark ? Color(hex: "#E5E5E5") : Color(hex: "#262626"))
                    .strikethrough(missingLocal)
                    .lineLimit(1)
                Text(isRemoteUnready ? "远端文件（未下载）" : (entry.exists ? entry.path : "原文件已移动或删除"))
                    .font(.system(size: 11))
                    .foregroundStyle(Color(hex: "#A3A3A3"))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 8)
            Text(sizeState.text.isEmpty ? (entry.isDir ? "文件夹" : "文件") : sizeState.text)
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(Color(hex: "#A3A3A3"))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .frame(minHeight: 40)
        .opacity(missingLocal ? 0.5 : 1.0)
        .hoverHighlight(shape: RoundedRectangle(cornerRadius: 8, style: .continuous), opacity: 0.04)
        .help(isRemoteUnready ? entry.name : entry.path)
        .task(id: entry.path) {
            if entry.isDir {
                sizeState.text = "文件夹"
                return
            }
            guard entry.exists else {
                sizeState.text = "文件"
                return
            }
            let path = entry.path
            sizeState.text = await Task.detached(priority: .utility) {
                if let attrs = try? FileManager.default.attributesOfItem(atPath: path),
                   let size = attrs[.size] as? Int64 {
                    return ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
                }
                return "文件"
            }.value
        }
    }
}

struct AttributedTextView: NSViewRepresentable {
    let attributed: NSAttributedString
    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.borderType = .noBorder
        let text = NSTextView()
        text.isEditable = false
        text.isSelectable = true
        text.drawsBackground = false
        text.textContainerInset = NSSize(width: 12, height: 12)
        scroll.documentView = text
        return scroll
    }
    func updateNSView(_ scroll: NSScrollView, context: Context) {
        (scroll.documentView as? NSTextView)?.textStorage?.setAttributedString(attributed)
    }
}
