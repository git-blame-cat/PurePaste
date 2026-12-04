import AppKit
import AudioToolbox
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// macOS 原生剪贴板引擎：监听、分类、三层防回环（序列号 + 私有 Marker + 5秒 dHash）、来源应用图标提取与 CGEvent 模拟粘贴。
@MainActor
public final class ClipboardEngine: ObservableObject {
    public static let originPasteboardType = NSPasteboard.PasteboardType("com.purepaste.origin")
    private static let concealedType = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")
    private static let transientType = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")

    private let db: Database
    private var timer: Timer?
    private var lastChangeCount: Int = NSPasteboard.general.changeCount
    private var lastWrittenChangeCount: Int = -1
    private var recentSuppressedHashes: [(hash: String, isImage: Bool, expiresAt: Date)] = []

    public let deviceId: String
    public let deviceName: String
    public var onItemCaptured: ((ClipboardItem) -> Void)?
    public var settingsProvider: () -> AppSettings

    public init(db: Database, deviceId: String, settingsProvider: @escaping () -> AppSettings) {
        self.db = db
        self.deviceId = deviceId
        self.deviceName = Host.current().localizedName ?? "Mac"
        self.settingsProvider = settingsProvider
    }

    public func startMonitoring() {
        stopMonitoring()
        lastChangeCount = NSPasteboard.general.changeCount
        timer = Timer.scheduledTimer(withTimeInterval: 0.35, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.pollPasteboard()
            }
        }
    }

    public func stopMonitoring() {
        timer?.invalidate()
        timer = nil
    }

    /// 供远端同步写回前登记第 2 层 5 秒去重指纹（防 RustDesk/RDP 剥离私有 Marker 后回环）。
    public func registerSuppression(hash: String, isImage: Bool) {
        let now = Date()
        recentSuppressedHashes.removeAll { $0.expiresAt < now }
        recentSuppressedHashes.append((hash: hash, isImage: isImage, expiresAt: now.addingTimeInterval(5.0)))
    }

    private func isSuppressed(hash: String, isImage: Bool) -> Bool {
        let now = Date()
        recentSuppressedHashes.removeAll { $0.expiresAt < now }
        for entry in recentSuppressedHashes where entry.isImage == isImage {
            if isImage {
                if SyncCrypto.hammingDistance(entry.hash, hash) <= 2 { return true }
            } else if entry.hash == hash {
                return true
            }
        }
        return false
    }

    private func pollPasteboard() {
        let pb = NSPasteboard.general
        let currentCount = pb.changeCount
        guard currentCount != lastChangeCount else { return }
        lastChangeCount = currentCount

        // 第 1 层防回环：序列号与私有隐藏 Marker（0ms 拦截自身写回）
        if currentCount == lastWrittenChangeCount { return }
        if pb.data(forType: Self.originPasteboardType) != nil { return }

        let settings = settingsProvider()

        // 来源应用过滤（含 macOS 钥匙串与密码 App 默认黑名单）
        let frontApp = NSWorkspace.shared.frontmostApplication
        let bundleId = frontApp?.bundleIdentifier
        if let bundleId, settings.excludedAppIds.contains(bundleId) { return }

        // 系统密码管理器敏感标记检测
        let hasSystemSensitiveMarker = pb.data(forType: Self.concealedType) != nil || pb.data(forType: Self.transientType) != nil
        if hasSystemSensitiveMarker && !settings.collectSecrets { return }

        let appRecord = extractAndSaveSourceApp(frontApp)

        // 按优先级采集：文件 > 图片 > HTML/RTF/文本
        if settings.captureFiles,
           let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
           !urls.isEmpty {
            captureFiles(urls: urls, app: appRecord, settings: settings)
            return
        }

        if settings.captureImage,
           let imgData = pb.data(forType: .png) ?? pb.data(forType: .tiff).flatMap(convertTiffToPng) {
            if settings.maxImageMB == 0 || imgData.count <= settings.maxImageMB * 1024 * 1024 {
                captureImage(pngData: imgData, app: appRecord, settings: settings)
                return
            }
        }

        if settings.captureText, let str = pb.string(forType: .string), !str.isEmpty {
            let bytes = Data(str.utf8)
            if settings.maxTextMB == 0 || bytes.count <= settings.maxTextMB * 1024 * 1024 {
                let hasHtml = settings.captureHtml && pb.data(forType: .html) != nil
                let hasRtf = settings.captureRtf && pb.data(forType: .rtf) != nil
                captureText(
                    text: str,
                    hasHtml: hasHtml,
                    hasRtf: hasRtf,
                    isSystemSensitive: hasSystemSensitiveMarker,
                    app: appRecord,
                    settings: settings
                )
            }
        }
    }

    private func captureText(
        text: String,
        hasHtml: Bool,
        hasRtf: Bool,
        isSystemSensitive: Bool,
        app: ClipboardAppRecord?,
        settings: AppSettings
    ) {
        let hash = SyncCrypto.sha256Hex(Data("text:\(text)".utf8))
        if isSuppressed(hash: hash, isImage: false) { return }

        let isSecret = isSystemSensitive || detectSensitiveSecret(text)
        if isSecret && !settings.collectSecrets { return }

        let subKind = classifyText(text, hasHtml: hasHtml, hasRtf: hasRtf)
        let summary = String(text.prefix(256))
        let now = Date()
        let item = ClipboardItem(
            id: UUID().uuidString.lowercased(),
            syncKey: UUID().uuidString.lowercased(),
            kind: .text,
            subKind: subKind,
            groupId: nil,
            sourceAppId: app?.id,
            sourceAppName: app?.name,
            sourceAppIconHash: app?.iconHash,
            sourceAppAccentStart: app?.accentStart ?? "#2563EB",
            sourceAppAccentEnd: app?.accentEnd ?? "#3B82F6",
            contentDeviceId: deviceId,
            contentDeviceName: deviceName,
            updatedByDeviceId: deviceId,
            content: text,
            contentHash: hash,
            perceptualHash: nil,
            summary: summary,
            textCharCount: text.count,
            fileTypes: nil,
            sizeBytes: Int64(text.utf8.count),
            width: nil,
            height: nil,
            thumbnailFile: nil,
            useCount: 0,
            isFavorite: settings.autoFavorite,
            isPinned: false,
            isSensitive: isSecret,
            note: nil,
            blobId: nil,
            remoteFileState: nil,
            platform: "macos",
            createdAt: now,
            updatedAt: now,
            metaUpdatedAt: now,
            syncFacts: .empty
        )
        db.insertOrBumpItem(item)
        if settings.copySound { playCopySound() }
        onItemCaptured?(item)
    }

    private func captureImage(pngData: Data, app: ClipboardAppRecord?, settings: AppSettings) {
        let dHash = SyncCrypto.computeDHash(imageData: pngData)
        // 第 2 层防回环：5 秒内 dHash 汉明距离 <= 2 抑制 RustDesk/RDP 图片重编码回环
        if let dHash, isSuppressed(hash: dHash, isImage: true) { return }

        let hash = SyncCrypto.sha256Hex(pngData)
        let imgRelPath = "images/\(hash).png"
        let imgUrl = db.dataDir.appendingPathComponent(imgRelPath)
        try? pngData.write(to: imgUrl, options: .atomic)

        let (w, h, thumbRel) = createThumbnailAndDimensions(imageData: pngData, hash: hash)
        let now = Date()
        let item = ClipboardItem(
            id: UUID().uuidString.lowercased(),
            syncKey: UUID().uuidString.lowercased(),
            kind: .image,
            subKind: nil,
            groupId: nil,
            sourceAppId: app?.id,
            sourceAppName: app?.name,
            sourceAppIconHash: app?.iconHash,
            sourceAppAccentStart: app?.accentStart ?? "#0D9488",
            sourceAppAccentEnd: app?.accentEnd ?? "#14B8A6",
            contentDeviceId: deviceId,
            contentDeviceName: deviceName,
            updatedByDeviceId: deviceId,
            content: imgRelPath,
            contentHash: hash,
            perceptualHash: dHash,
            summary: "\(w) × \(h)",
            textCharCount: 0,
            fileTypes: nil,
            sizeBytes: Int64(pngData.count),
            width: w,
            height: h,
            thumbnailFile: thumbRel,
            useCount: 0,
            isFavorite: settings.autoFavorite,
            isPinned: false,
            isSensitive: false,
            note: nil,
            blobId: hash,
            remoteFileState: nil,
            platform: "macos",
            createdAt: now,
            updatedAt: now,
            metaUpdatedAt: now,
            syncFacts: .empty
        )
        db.insertOrBumpItem(item)
        if settings.copySound { playCopySound() }
        onItemCaptured?(item)
    }

    private func captureFiles(urls: [URL], app: ClipboardAppRecord?, settings: AppSettings) {
        let paths = urls.map(\.path)
        guard let jsonData = try? JSONEncoder().encode(paths),
              let jsonStr = String(data: jsonData, encoding: .utf8) else { return }
        let hash = SyncCrypto.sha256Hex(Data("files:\(jsonStr)".utf8))
        if isSuppressed(hash: hash, isImage: false) { return }

        var totalBytes: Int64 = 0
        var typeFlags: [String] = []
        for url in urls {
            var isDir: ObjCBool = false
            FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir)
            typeFlags.append(isDir.boolValue ? "d" : "f")
            if !isDir.boolValue {
                totalBytes += Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            }
        }
        let now = Date()
        let item = ClipboardItem(
            id: UUID().uuidString.lowercased(),
            syncKey: UUID().uuidString.lowercased(),
            kind: .files,
            subKind: nil,
            groupId: nil,
            sourceAppId: app?.id,
            sourceAppName: app?.name,
            sourceAppIconHash: app?.iconHash,
            sourceAppAccentStart: app?.accentStart ?? "#EA580C",
            sourceAppAccentEnd: app?.accentEnd ?? "#F97316",
            contentDeviceId: deviceId,
            contentDeviceName: deviceName,
            updatedByDeviceId: deviceId,
            content: jsonStr,
            contentHash: hash,
            perceptualHash: nil,
            summary: urls.map(\.lastPathComponent).joined(separator: ", "),
            textCharCount: 0,
            fileTypes: typeFlags.joined(separator: ","),
            sizeBytes: totalBytes,
            width: nil,
            height: nil,
            thumbnailFile: nil,
            useCount: 0,
            isFavorite: settings.autoFavorite,
            isPinned: false,
            isSensitive: false,
            note: nil,
            blobId: nil,
            remoteFileState: nil,
            platform: "macos",
            createdAt: now,
            updatedAt: now,
            metaUpdatedAt: now,
            syncFacts: .empty
        )
        db.insertOrBumpItem(item)
        if settings.copySound { playCopySound() }
        onItemCaptured?(item)
    }

    // MARK: - Write Back & Simulated Paste

    public func writeToClipboard(item: ClipboardItem, asPlainText: Bool = false, asFilePath: Bool = false) {
        let pb = NSPasteboard.general
        pb.clearContents()
        let pbItem = NSPasteboardItem()
        let originData = Data("\(deviceId):\(item.syncKey)".utf8)
        pbItem.setData(originData, forType: Self.originPasteboardType)

        switch item.kind {
        case .text:
            let full = db.fetchFullContent(itemId: item.id) ?? item.content
            pbItem.setString(full, forType: .string)
            registerSuppression(hash: item.contentHash, isImage: false)
        case .image:
            let url = db.dataDir.appendingPathComponent(item.content)
            if let data = try? Data(contentsOf: url) {
                pbItem.setData(data, forType: .png)
                if let dHash = item.perceptualHash { registerSuppression(hash: dHash, isImage: true) }
            }
        case .files:
            if asFilePath || asPlainText {
                let paths = item.fileEntries.map(\.path).joined(separator: "\n")
                pbItem.setString(paths, forType: .string)
                registerSuppression(hash: SyncCrypto.sha256Hex(Data("text:\(paths)".utf8)), isImage: false)
            } else {
                let urls = item.fileEntries.filter(\.exists).map { NSURL(fileURLWithPath: $0.path) }
                pb.writeObjects(urls)
                pb.setData(originData, forType: Self.originPasteboardType)
                lastWrittenChangeCount = pb.changeCount
                lastChangeCount = pb.changeCount
                if settingsProvider().updateOnReuse { db.markReused(itemId: item.id) }
                return
            }
        }

        pb.writeObjects([pbItem])
        lastWrittenChangeCount = pb.changeCount
        lastChangeCount = pb.changeCount
        if settingsProvider().updateOnReuse { db.markReused(itemId: item.id) }
    }

    public func simulatePaste() {
        let source = CGEventSource(stateID: .combinedSessionState)
        let keyDown = CGEvent(keyboardEventSource: source, virtualKey: 0x09, keyDown: true) // V
        keyDown?.flags = .maskCommand
        let keyUp = CGEvent(keyboardEventSource: source, virtualKey: 0x09, keyDown: false)
        keyUp?.flags = .maskCommand
        keyDown?.post(tap: .cghidEventTap)
        keyUp?.post(tap: .cghidEventTap)
    }

    // MARK: - Helpers

    private func playCopySound() {
        NSSound(named: NSSound.Name("Pop"))?.play()
    }

    private func convertTiffToPng(_ tiff: Data) -> Data? {
        guard let rep = NSBitmapImageRep(data: tiff) else { return nil }
        return rep.representation(using: .png, properties: [:])
    }

    private func createThumbnailAndDimensions(imageData: Data, hash: String) -> (Int, Int, String?) {
        guard let src = CGImageSourceCreateWithData(imageData as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] else {
            return (0, 0, nil)
        }
        let w = props[kCGImagePropertyPixelWidth] as? Int ?? 0
        let h = props[kCGImagePropertyPixelHeight] as? Int ?? 0
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: 480,
            kCGImageSourceCreateThumbnailWithTransform: true
        ]
        guard let thumb = CGImageSourceCreateThumbnailAtIndex(src, 0, options as CFDictionary) else {
            return (w, h, nil)
        }
        let rel = "thumbnails/\(hash).jpg"
        let dstUrl = db.dataDir.appendingPathComponent(rel)
        if let dest = CGImageDestinationCreateWithURL(dstUrl as CFURL, UTType.jpeg.identifier as CFString, 1, nil) {
            CGImageDestinationAddImage(dest, thumb, [kCGImageDestinationLossyCompressionQuality: 0.78] as CFDictionary)
            CGImageDestinationFinalize(dest)
            return (w, h, rel)
        }
        return (w, h, nil)
    }

    /// 启动时用真实 32×32 像素主色提取算法刷新历史应用记录的渐变色，替代早期旧哈希色。
    public func refreshExistingAppAccents() {
        for app in db.listApps() {
            guard let iconHash = app.iconHash else { continue }
            let iconUrl = db.dataDir.appendingPathComponent("app-icons/\(iconHash).png")
            guard let png = try? Data(contentsOf: iconUrl) else { continue }
            let (start, end) = Self.extractDominantGradient(fromPngData: png)
            if start != app.accentStart || end != app.accentEnd {
                db.upsertApp(ClipboardAppRecord(
                    id: app.id,
                    name: app.name,
                    iconHash: iconHash,
                    accentStart: start,
                    accentEnd: end,
                    platform: app.platform
                ))
            }
        }
    }

    private func extractAndSaveSourceApp(_ app: NSRunningApplication?) -> ClipboardAppRecord? {
        guard let app, let bundleId = app.bundleIdentifier else { return nil }
        let name = app.localizedName ?? bundleId
        var iconHash: String?
        var accentStart = "#2B8FF7"
        var accentEnd = "#1B80F4"
        if let icon = app.icon, let tiff = icon.tiffRepresentation, let png = convertTiffToPng(tiff) {
            let h = SyncCrypto.sha256Hex(png)
            iconHash = h
            let path = db.dataDir.appendingPathComponent("app-icons/\(h).png")
            if !FileManager.default.fileExists(atPath: path.path) {
                try? png.write(to: path, options: .atomic)
            }
            (accentStart, accentEnd) = Self.extractDominantGradient(fromPngData: png)
        }
        let rec = ClipboardAppRecord(
            id: bundleId,
            name: name,
            iconHash: iconHash,
            accentStart: accentStart,
            accentEnd: accentEnd,
            platform: "macos"
        )
        db.upsertApp(rec)
        return rec
    }

    /// 1:1 复刻原 EcoPaste dominantColor.ts：32×32 像素采样 + 12 色相桶加权 + 单色深灰识别 + Apple 渐变协调。
    public static func extractDominantGradient(fromPngData pngData: Data) -> (String, String) {
        let defaultGradient = ("#2B8FF7", "#1B80F4")
        let darkMonochrome = ("#1E293B", "#0F172A")

        guard let src = CGImageSourceCreateWithData(pngData as CFData, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
            return defaultGradient
        }

        let size = 32
        var pixels = [UInt8](repeating: 0, count: size * size * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: &pixels,
            width: size,
            height: size,
            bitsPerComponent: 8,
            bytesPerRow: size * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        ) else {
            return defaultGradient
        }
        ctx.interpolationQuality = .medium
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: size, height: size))

        var buckets = [(r: Double, g: Double, b: Double, weight: Double)](repeating: (0, 0, 0, 0), count: 12)
        var totalSampled = 0
        var totalDarkNeutral = 0
        var totalColored = 0

        for idx in stride(from: 0, to: pixels.count, by: 4) {
            let a = Int(pixels[idx + 3])
            if a < 100 { continue }
            totalSampled += 1

            let alphaF = Double(a) / 255.0
            let r = min(255.0, Double(pixels[idx]) / alphaF)
            let g = min(255.0, Double(pixels[idx + 1]) / alphaF)
            let b = min(255.0, Double(pixels[idx + 2]) / alphaF)

            let maxC = max(r, g, b)
            let minC = min(r, g, b)
            let delta = maxC - minC
            let brightness = (r + g + b) / 3.0

            if delta < 22 && brightness < 120 {
                totalDarkNeutral += 1
            }

            let (h, s, l) = rgbToHsl(r: r, g: g, b: b)
            if delta < 25 || s < 15 || l < 12 || l > 92 { continue }

            totalColored += 1
            let bucketIdx = min(11, Int(floor(h / 30.0)))
            let weight = (s / 100.0) * 2.0 + (delta / 255.0)
            buckets[bucketIdx].r += r * weight
            buckets[bucketIdx].g += g * weight
            buckets[bucketIdx].b += b * weight
            buckets[bucketIdx].weight += weight
        }

        if totalColored < 8 && Double(totalDarkNeutral) > Double(totalSampled) * 0.1 {
            return darkMonochrome
        }

        var bestIdx = -1
        var maxWeight = 0.0
        for i in 0..<buckets.count where buckets[i].weight > maxWeight {
            maxWeight = buckets[i].weight
            bestIdx = i
        }
        guard bestIdx >= 0, maxWeight > 0 else {
            return defaultGradient
        }

        let best = buckets[bestIdx]
        let avgR = best.r / best.weight
        let avgG = best.g / best.weight
        let avgB = best.b / best.weight
        return harmonizeAppleGradient(r: avgR, g: avgG, b: avgB)
    }

    private static func rgbToHsl(r: Double, g: Double, b: Double) -> (h: Double, s: Double, l: Double) {
        let rf = r / 255.0
        let gf = g / 255.0
        let bf = b / 255.0
        let maxV = max(rf, gf, bf)
        let minV = min(rf, gf, bf)
        let l = (maxV + minV) / 2.0
        var h = 0.0
        var s = 0.0
        if maxV != minV {
            let d = maxV - minV
            s = l > 0.5 ? d / (2.0 - maxV - minV) : d / (maxV + minV)
            if maxV == rf {
                h = (gf - bf) / d + (gf < bf ? 6.0 : 0.0)
            } else if maxV == gf {
                h = (bf - rf) / d + 2.0
            } else {
                h = (rf - gf) / d + 4.0
            }
            h /= 6.0
        }
        return (h * 360.0, s * 100.0, l * 100.0)
    }

    private static func hslToHex(h: Double, s: Double, l: Double) -> String {
        let sf = s / 100.0
        let lf = l / 100.0
        let c = (1.0 - abs(2.0 * lf - 1.0)) * sf
        let x = c * (1.0 - abs(((h / 60.0).truncatingRemainder(dividingBy: 2.0)) - 1.0))
        let m = lf - c / 2.0
        let (r1, g1, b1): (Double, Double, Double)
        switch h {
        case 0..<60: (r1, g1, b1) = (c, x, 0)
        case 60..<120: (r1, g1, b1) = (x, c, 0)
        case 120..<180: (r1, g1, b1) = (0, c, x)
        case 180..<240: (r1, g1, b1) = (0, x, c)
        case 240..<300: (r1, g1, b1) = (x, 0, c)
        default: (r1, g1, b1) = (c, 0, x)
        }
        let ri = max(0, min(255, Int(round((r1 + m) * 255.0))))
        let gi = max(0, min(255, Int(round((g1 + m) * 255.0))))
        let bi = max(0, min(255, Int(round((b1 + m) * 255.0))))
        return String(format: "#%02X%02X%02X", ri, gi, bi)
    }

    private static func harmonizeAppleGradient(r: Double, g: Double, b: Double) -> (String, String) {
        var (h, s, _) = rgbToHsl(r: r, g: g, b: b)
        s = max(78.0, min(95.0, s))
        if h >= 38.0 && h <= 65.0 {
            h = 36.0
        }
        return (hslToHex(h: h, s: s, l: 58.0), hslToHex(h: h, s: s, l: 51.0))
    }

    private func classifyText(_ text: String, hasHtml: Bool, hasRtf: Bool) -> ClipboardSubKind? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://") { return .url }
        if trimmed.range(of: #"^#([0-9A-Fa-f]{3}|[0-9A-Fa-f]{6}|[0-9A-Fa-f]{8})$"#, options: .regularExpression) != nil { return .color }
        if trimmed.range(of: #"^[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}$"#, options: .regularExpression) != nil { return .email }
        if trimmed.hasPrefix("/") && FileManager.default.fileExists(atPath: trimmed) { return .path }
        if hasHtml { return .html }
        if hasRtf { return .rtf }
        return nil
    }

    private func detectSensitiveSecret(_ text: String) -> Bool {
        let patterns = [
            #"ghp_[A-Za-z0-9]{30,}"#,
            #"sk-[A-Za-z0-9]{20,}"#,
            #"-----BEGIN (RSA |EC |OPENSSH )?PRIVATE KEY-----"#
        ]
        return patterns.contains { text.range(of: $0, options: .regularExpression) != nil }
    }
}
