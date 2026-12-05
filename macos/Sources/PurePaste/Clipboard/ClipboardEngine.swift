import AppKit
import AudioToolbox
import CoreGraphics
import Foundation
import ImageIO
import OSLog
import UniformTypeIdentifiers

/// macOS 原生剪贴板引擎：保真采集、三层防回环、异步缩略图/来源图标回填与 CGEvent 写回。
@MainActor
public final class ClipboardEngine: ObservableObject {
    public static let originPasteboardType = NSPasteboard.PasteboardType("com.purepaste.origin")
    private static let concealedType = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")
    private static let transientType = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")
    nonisolated private static let logger = Logger(subsystem: "com.purepaste.app", category: "clipboard")

    private let db: Database
    private var timer: Timer?
    private var lastChangeCount: Int = NSPasteboard.general.changeCount
    private var writeGeneration: UInt64 = 0
    private var writeTokens: [WriteSuppressionToken] = []
    private var recentCandidates: [RecentCandidate] = []

    private struct WriteSuppressionToken {
        let generation: UInt64
        var changeRange: ClosedRange<Int>?
        let expiresAt: Date
    }

    private struct RecentCandidate {
        let textHash: String?
        let image: ImageFingerprint256?
        let expiresAt: Date
    }

    private struct ImageSnapshot: Sendable {
        let data: Data
    }

    public let deviceId: String
    public let deviceName: String
    public var onItemCaptured: ((ClipboardItem) -> Void)?
    public var onSourceIconCaptured: ((String, String) -> Void)?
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

    /// 远端同步/写回的文本候选。只有显式归因的候选才参与第 2 层抑制。
    public func registerSuppression(hash: String, isImage: Bool) {
        guard !isImage else { return }
        pruneSuppressionState()
        recentCandidates.append(.init(textHash: hash, image: nil, expiresAt: Date().addingTimeInterval(5)))
    }

    public func registerImageSuppression(imageData: Data) {
        guard let fingerprint = SyncCrypto.imageFingerprint256(imageData: imageData) else { return }
        pruneSuppressionState()
        recentCandidates.append(.init(textHash: nil, image: fingerprint, expiresAt: Date().addingTimeInterval(5)))
    }

    private func shouldSuppress(textHash: String) -> Bool {
        pruneSuppressionState()
        return recentCandidates.contains { $0.textHash == textHash }
    }

    private func shouldSuppress(image: ImageFingerprint256) -> Bool {
        pruneSuppressionState()
        return recentCandidates.contains { candidate in
            guard let expected = candidate.image else { return false }
            return SyncCrypto.hammingDistance(expected.hashHex, image.hashHex) <= 8
                && SyncCrypto.normalizedGrayMAE(expected.grayscale, image.grayscale) <= 0.02
        }
    }

    private func pruneSuppressionState() {
        let now = Date()
        writeTokens.removeAll { $0.expiresAt < now }
        recentCandidates.removeAll { $0.expiresAt < now }
    }

    private func beginWriteToken() -> UInt64 {
        pruneSuppressionState()
        writeGeneration &+= 1
        writeTokens.append(.init(generation: writeGeneration, changeRange: nil, expiresAt: Date().addingTimeInterval(5)))
        return writeGeneration
    }

    private func commitWriteToken(_ generation: UInt64, from oldCount: Int, through newCount: Int) {
        guard let index = writeTokens.firstIndex(where: { $0.generation == generation }) else { return }
        guard newCount > oldCount else { writeTokens.remove(at: index); return }
        writeTokens[index].changeRange = (oldCount + 1)...newCount
    }

    private func rollbackWriteToken(_ generation: UInt64) {
        writeTokens.removeAll { $0.generation == generation }
    }

    private func consumeWriteToken(changeCount: Int) -> Bool {
        pruneSuppressionState()
        guard let index = writeTokens.firstIndex(where: { $0.changeRange?.contains(changeCount) == true }) else { return false }
        writeTokens.remove(at: index)
        return true
    }

    private func pollPasteboard() {
        let pb = NSPasteboard.general
        let currentCount = pb.changeCount
        guard currentCount != lastChangeCount else { return }
        lastChangeCount = currentCount

        // 第 1 层防回环：有界 changeCount 令牌成功消费，失败写入会回滚；Marker 作同轮兜底。
        if consumeWriteToken(changeCount: currentCount) { return }
        if pb.data(forType: Self.originPasteboardType) != nil { return }

        let settings = settingsProvider()

        // 来源应用过滤（含 macOS 钥匙串与密码 App 默认黑名单）
        let frontApp = NSWorkspace.shared.frontmostApplication
        let bundleId = frontApp?.bundleIdentifier
        if let bundleId, settings.excludedAppIds.contains(bundleId) { return }

        // 系统密码管理器敏感标记检测
        let hasSystemSensitiveMarker = pb.data(forType: Self.concealedType) != nil || pb.data(forType: Self.transientType) != nil
        if hasSystemSensitiveMarker && !settings.collectSecrets { return }

        let appRecord = captureSourceApp(frontApp)

        // 同一 changeCount 只做一次快照，之后严格按 capture.order 选择唯一表示。
        let fileURLs = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]
        let imageSnapshot = pb.data(forType: .png).map { ImageSnapshot(data: $0) }
            ?? pb.data(forType: .tiff).map { ImageSnapshot(data: $0) }
        let plainText = pb.string(forType: .string)
        let htmlData = pb.data(forType: .html)
        let rtfData = pb.data(forType: .rtf)

        for kind in settings.orderedCaptureKinds {
            switch kind {
            case .files where settings.captureFiles:
                if let fileURLs, !fileURLs.isEmpty { captureFiles(urls: fileURLs, app: appRecord, settings: settings); return }
            case .image where settings.captureImage:
                if let imageSnapshot,
                   settings.maxImageMB == 0 || imageSnapshot.data.count <= settings.maxImageMB * 1_048_576 {
                    captureImage(snapshot: imageSnapshot, app: appRecord, settings: settings); return
                }
            case .html where settings.captureHtml:
                if let htmlData, let rich = Self.decodeRichText(htmlData),
                   let plain = Self.plainText(htmlData: htmlData, fallback: plainText),
                   captureTextIfAllowed(plain: plain, requestedRichKind: .html, richContent: rich,
                                        isSystemSensitive: hasSystemSensitiveMarker, app: appRecord, settings: settings) { return }
            case .rtf where settings.captureRtf:
                if let rtfData, let rich = Self.decodeRichText(rtfData),
                   let plain = Self.plainText(rtfData: rtfData, fallback: plainText),
                   captureTextIfAllowed(plain: plain, requestedRichKind: .rtf, richContent: rich,
                                        isSystemSensitive: hasSystemSensitiveMarker, app: appRecord, settings: settings) { return }
            case .text where settings.captureText:
                if let plainText,
                   captureTextIfAllowed(plain: plainText, requestedRichKind: nil, richContent: nil,
                                        isSystemSensitive: hasSystemSensitiveMarker, app: appRecord, settings: settings) { return }
            default: break
            }
        }
    }

    @discardableResult
    private func captureTextIfAllowed(
        plain text: String,
        requestedRichKind: ClipboardSubKind?,
        richContent: String?,
        isSystemSensitive: Bool,
        app: ClipboardAppRecord?,
        settings: AppSettings
    ) -> Bool {
        guard !text.isEmpty else { return false }
        let payloadBytes = text.utf8.count + (richContent?.utf8.count ?? 0)
        guard settings.maxTextMB == 0 || payloadBytes <= settings.maxTextMB * 1_048_576 else { return false }
        let hash = SyncCrypto.sha256Hex(Data("text:\(text)".utf8))
        if shouldSuppress(textHash: hash) { return true }

        let isSecret = isSystemSensitive || detectSensitiveSecret(text)
        if isSecret && !settings.collectSecrets { return true }

        // capture.order 已选择 HTML/RTF 时必须保留该表示；URL/邮箱/颜色/路径只属于纯文本分支。
        let subKind = requestedRichKind ?? classifyPlainText(text)
        let storedRich = (subKind == .html || subKind == .rtf) ? richContent : nil
        let summary = String(text.prefix(256))
        let now = Date()
        let id = SyncCrypto.uuidV7(now: now)
        let item = ClipboardItem(
            id: id,
            syncKey: id,
            kind: .text,
            subKind: subKind,
            groupId: nil,
            sourceAppId: app?.id,
            sourceAppName: app?.name,
            sourceAppIconHash: app?.iconHash,
            sourceAppAccentStart: app?.accentStart ?? "#2563EB",
            sourceAppAccentEnd: app?.accentEnd ?? "#3B82F6",
            sourceRevision: SyncCrypto.uuidV7(),
            contentDeviceId: deviceId,
            contentDeviceName: deviceName,
            updatedByDeviceId: deviceId,
            content: text,
            richContent: storedRich,
            contentHash: hash,
            perceptualHash: nil,
            summary: summary,
            textCharCount: text.count,
            searchText: text,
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
            deletedAt: nil,
            syncFacts: .empty
        )
        do {
            guard try db.insertLocalCapture(item) else {
                onItemCaptured?(item) // 复用事件已在同一事务进入 Outbox；通知调度器立即投递。
                return true
            }
        } catch {
            Self.logger.error("文本记录提交失败：\(String(describing: error), privacy: .public)")
            return true
        }
        db.scheduleCleanupIfNeeded(settings: settings)
        if settings.copySound { playCopySound() }
        onItemCaptured?(item)
        return true
    }

    private func captureImage(snapshot: ImageSnapshot, app: ClipboardAppRecord?, settings: AppSettings) {
        let database = db
        let dataDirectory = db.dataDir
        let captureDeviceId = deviceId
        let captureDeviceName = deviceName
        Task.detached(priority: .userInitiated) { [weak self] in
            // 统一在后台解码并应用容器/EXIF orientation，再进入哈希、落盘和缩略图阶段。
            guard let pngData = Self.convertImageToPng(snapshot.data) else { return }
            guard let fingerprint = SyncCrypto.imageFingerprint256(imageData: pngData) else { return }
            let suppressed = await MainActor.run { self?.shouldSuppress(image: fingerprint) ?? true }
            guard !suppressed else { return }

            let hash = SyncCrypto.sha256Hex(pngData)
            let imageRelativePath = "images/\(hash).png"
            let imageURL = dataDirectory.appendingPathComponent(imageRelativePath)
            let imageAlreadyExisted = FileManager.default.fileExists(atPath: imageURL.path)
            do {
                if !imageAlreadyExisted { try pngData.write(to: imageURL, options: .atomic) }
            } catch {
                Self.logger.error("原图原子落盘失败：\(error.localizedDescription, privacy: .public)")
                return
            }

            let dimensions = Self.orientedDimensions(imageData: pngData)
            let now = Date()
            let id = SyncCrypto.uuidV7(now: now)
            let revision = SyncCrypto.uuidV7()
            var item = ClipboardItem(
                id: id, syncKey: id, kind: .image, subKind: nil, groupId: nil,
                sourceAppId: app?.id, sourceAppName: app?.name, sourceAppIconHash: app?.iconHash,
                sourceAppAccentStart: app?.accentStart ?? "#0D9488",
                sourceAppAccentEnd: app?.accentEnd ?? "#14B8A6", sourceRevision: revision,
                contentDeviceId: captureDeviceId, contentDeviceName: captureDeviceName,
                updatedByDeviceId: captureDeviceId, content: imageRelativePath, richContent: nil,
                contentHash: hash, perceptualHash: fingerprint.hashHex,
                summary: "\(dimensions.0) × \(dimensions.1)", textCharCount: 0, searchText: nil,
                fileTypes: nil, sizeBytes: Int64(pngData.count), width: dimensions.0, height: dimensions.1,
                thumbnailFile: nil, useCount: 0, isFavorite: settings.autoFavorite,
                isPinned: false, isSensitive: false, note: nil, blobId: nil, remoteFileState: nil,
                platform: "macos", createdAt: now, updatedAt: now, metaUpdatedAt: now,
                deletedAt: nil, syncFacts: .empty
            )
            do {
                guard try database.insertLocalCapture(item) else {
                    await MainActor.run { self?.onItemCaptured?(item) }
                    return
                }
            } catch {
                if !imageAlreadyExisted { try? FileManager.default.removeItem(at: imageURL) }
                Self.logger.error("图片记录提交失败：\(String(describing: error), privacy: .public)")
                return
            }

            if let thumbnail = Self.makeThumbnail(
                imageData: pngData,
                sourceRevision: revision,
                dataDirectory: dataDirectory
            ) {
                if database.updateThumbnail(
                    syncKey: id, sourceRevision: revision,
                    width: thumbnail.width, height: thumbnail.height,
                    thumbnailFile: thumbnail.relativePath, perceptualHash: thumbnail.perceptualHash
                ) {
                    item.width = thumbnail.width
                    item.height = thumbnail.height
                    item.thumbnailFile = thumbnail.relativePath
                } else {
                    try? FileManager.default.removeItem(at: dataDirectory.appendingPathComponent(thumbnail.relativePath))
                    Self.logger.error("缩略图 revision 原子回填失败：\(revision, privacy: .public)")
                }
            }
            database.scheduleCleanupIfNeeded(settings: settings)
            await MainActor.run {
                guard let self else { return }
                if settings.copySound { self.playCopySound() }
                self.onItemCaptured?(item)
            }
        }
    }

    private func captureFiles(urls: [URL], app: ClipboardAppRecord?, settings: AppSettings) {
        let paths = urls.map(\.path)
        guard let jsonData = try? JSONEncoder().encode(paths),
              let jsonStr = String(data: jsonData, encoding: .utf8) else { return }
        let hash = SyncCrypto.sha256Hex(Data("files:\(jsonStr)".utf8))
        if shouldSuppress(textHash: hash) { return }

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
        let id = SyncCrypto.uuidV7(now: now)
        let item = ClipboardItem(
            id: id,
            syncKey: id,
            kind: .files,
            subKind: nil,
            groupId: nil,
            sourceAppId: app?.id,
            sourceAppName: app?.name,
            sourceAppIconHash: app?.iconHash,
            sourceAppAccentStart: app?.accentStart ?? "#EA580C",
            sourceAppAccentEnd: app?.accentEnd ?? "#F97316",
            sourceRevision: SyncCrypto.uuidV7(),
            contentDeviceId: deviceId,
            contentDeviceName: deviceName,
            updatedByDeviceId: deviceId,
            content: jsonStr,
            richContent: nil,
            contentHash: hash,
            perceptualHash: nil,
            summary: urls.map(\.lastPathComponent).joined(separator: ", "),
            textCharCount: 0,
            searchText: urls.map(\.lastPathComponent).joined(separator: " "),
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
            deletedAt: nil,
            syncFacts: .empty
        )
        do {
            guard try db.insertLocalCapture(item) else {
                onItemCaptured?(item)
                return
            }
        } catch {
            Self.logger.error("文件记录提交失败：\(String(describing: error), privacy: .public)")
            return
        }
        db.scheduleCleanupIfNeeded(settings: settings)
        if settings.copySound { playCopySound() }
        onItemCaptured?(item)
    }

    // MARK: - Write Back & Simulated Paste

    public func writeToClipboard(
        item: ClipboardItem,
        asPlainText: Bool = false,
        asFilePath: Bool = false,
        recordReuse: Bool = true
    ) {
        let pb = NSPasteboard.general
        let oldCount = pb.changeCount
        let generation = beginWriteToken()
        pb.clearContents()
        let pbItem = NSPasteboardItem()
        let originData = Data("\(deviceId):\(item.syncKey)".utf8)
        pbItem.setData(originData, forType: Self.originPasteboardType)

        switch item.kind {
        case .text:
            let payload = db.fetchTextPayload(itemId: item.id)
            let plain = payload?.plainText ?? item.content
            pbItem.setString(plain, forType: .string)
            if !asPlainText, let rich = payload?.richContent {
                switch payload?.subKind {
                case .html: pbItem.setData(Data(rich.utf8), forType: .html)
                case .rtf: pbItem.setData(Data(rich.utf8), forType: .rtf)
                default: break
                }
            }
        case .image:
            let url = db.dataDir.appendingPathComponent(item.content)
            if let data = try? Data(contentsOf: url) {
                pbItem.setData(data, forType: .png)
            } else {
                rollbackWriteToken(generation)
                return
            }
        case .files:
            if asFilePath || asPlainText {
                let paths = item.fileEntries.map(\.path).joined(separator: "\n")
                pbItem.setString(paths, forType: .string)
                registerSuppression(hash: SyncCrypto.sha256Hex(Data("text:\(paths)".utf8)), isImage: false)
            } else {
                let entries = item.fileEntries.filter(\.exists)
                let urls = entries.map { NSURL(fileURLWithPath: $0.path) }
                if let json = try? JSONEncoder().encode(entries.map(\.path)),
                   let value = String(data: json, encoding: .utf8) {
                    registerSuppression(
                        hash: SyncCrypto.sha256Hex(Data("files:\(value)".utf8)), isImage: false
                    )
                }
                guard pb.writeObjects(urls) else { rollbackWriteToken(generation); return }
                pb.setData(originData, forType: Self.originPasteboardType)
                commitWriteToken(generation, from: oldCount, through: pb.changeCount)
                lastChangeCount = pb.changeCount
                if recordReuse && settingsProvider().updateOnReuse { db.markReused(itemId: item.id); onItemCaptured?(item) }
                return
            }
        }

        guard pb.writeObjects([pbItem]) else { rollbackWriteToken(generation); return }
        commitWriteToken(generation, from: oldCount, through: pb.changeCount)
        lastChangeCount = pb.changeCount
        switch item.kind {
        case .text:
            let plain = db.fetchFullContent(itemId: item.id) ?? item.content
            registerSuppression(hash: SyncCrypto.sha256Hex(Data("text:\(plain)".utf8)), isImage: false)
        case .image:
            let url = db.dataDir.appendingPathComponent(item.content)
            if let data = try? Data(contentsOf: url) { registerImageSuppression(imageData: data) }
        case .files: break
        }
        if recordReuse && settingsProvider().updateOnReuse { db.markReused(itemId: item.id); onItemCaptured?(item) }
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

    nonisolated private static func convertImageToPng(_ data: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let width = properties?[kCGImagePropertyPixelWidth] as? Int ?? 0
        let height = properties?[kCGImagePropertyPixelHeight] as? Int ?? 0
        let maxDimension = max(1, max(width, height))
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxDimension,
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let mutable = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(mutable, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination) ? mutable as Data : nil
    }

    nonisolated private static func decodeRichText(_ data: Data) -> String? {
        String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1)
    }

    nonisolated private static func plainText(htmlData: Data, fallback: String?) -> String? {
        if let fallback, !fallback.isEmpty { return fallback }
        return try? NSAttributedString(
            data: htmlData,
            options: [
                .documentType: NSAttributedString.DocumentType.html,
                .characterEncoding: String.Encoding.utf8.rawValue
            ],
            documentAttributes: nil
        ).string
    }

    nonisolated private static func plainText(rtfData: Data, fallback: String?) -> String? {
        if let fallback, !fallback.isEmpty { return fallback }
        return NSAttributedString(rtf: rtfData, documentAttributes: nil)?.string
    }

    nonisolated private static func orientedDimensions(imageData: Data) -> (Int, Int) {
        guard let source = CGImageSourceCreateWithData(imageData as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else {
            return (0, 0)
        }
        let width = properties[kCGImagePropertyPixelWidth] as? Int ?? 0
        let height = properties[kCGImagePropertyPixelHeight] as? Int ?? 0
        let orientation = properties[kCGImagePropertyOrientation] as? Int ?? 1
        return (5...8).contains(orientation) ? (height, width) : (width, height)
    }

    nonisolated private static func makeThumbnail(
        imageData: Data,
        sourceRevision: String,
        dataDirectory: URL
    ) -> (width: Int, height: Int, relativePath: String, perceptualHash: String?)? {
        guard let source = CGImageSourceCreateWithData(imageData as CFData, nil) else { return nil }
        let dimensions = orientedDimensions(imageData: imageData)
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: 480,
            kCGImageSourceCreateThumbnailWithTransform: true
        ]
        guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let hasAlpha: Bool
        switch thumbnail.alphaInfo {
        case .first, .last, .premultipliedFirst, .premultipliedLast, .alphaOnly: hasAlpha = true
        default: hasAlpha = false
        }
        let fileExtension = hasAlpha ? "png" : "jpg"
        let type = hasAlpha ? UTType.png.identifier : UTType.jpeg.identifier
        let relative = "thumbnails/\(sourceRevision).\(fileExtension)"
        let destinationURL = dataDirectory.appendingPathComponent(relative)
        let temporaryURL = destinationURL.deletingLastPathComponent()
            .appendingPathComponent(".\(sourceRevision)-\(UUID().uuidString).tmp")
        guard let destination = CGImageDestinationCreateWithURL(temporaryURL as CFURL, type as CFString, 1, nil) else { return nil }
        let properties: [CFString: Any] = hasAlpha ? [:] : [kCGImageDestinationLossyCompressionQuality: 0.82]
        CGImageDestinationAddImage(destination, thumbnail, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            try? FileManager.default.removeItem(at: temporaryURL)
            return nil
        }
        do {
            try FileManager.default.moveItem(at: temporaryURL, to: destinationURL)
        } catch {
            try? FileManager.default.removeItem(at: temporaryURL)
            return nil
        }
        return (
            dimensions.0,
            dimensions.1,
            relative,
            SyncCrypto.imageFingerprint256(imageData: imageData)?.hashHex
        )
    }

    /// 启动时用真实 32×32 像素主色提取算法刷新历史应用记录的渐变色，替代早期旧哈希色。
    public func refreshExistingAppAccents() {
        let database = db
        let directory = db.dataDir
        Task.detached(priority: .utility) {
            for app in database.listApps() {
                guard let iconHash = app.iconHash else { continue }
                let iconURL = directory.appendingPathComponent("app-icons/\(iconHash).png")
                guard let png = try? Data(contentsOf: iconURL) else { continue }
                let (start, end) = Self.extractDominantGradient(fromPngData: png)
                if start != app.accentStart || end != app.accentEnd {
                    database.upsertApp(.init(
                        id: app.id, name: app.name, iconHash: iconHash,
                        accentStart: start, accentEnd: end, platform: app.platform
                    ))
                }
            }
        }
    }

    private func captureSourceApp(_ app: NSRunningApplication?) -> ClipboardAppRecord? {
        guard let app, let bundleId = app.bundleIdentifier else { return nil }
        let name = app.localizedName ?? bundleId
        let rec = ClipboardAppRecord(
            id: bundleId, name: name, iconHash: nil,
            accentStart: "#2B8FF7", accentEnd: "#1B80F4", platform: "macos"
        )
        guard let bundleURL = app.bundleURL else { return rec }
        let database = db
        let directory = db.dataDir
        Task.detached(priority: .utility) { [weak self] in
            guard let iconData = Self.loadBundleIconData(bundleURL: bundleURL),
                  let png = Self.convertImageToPng(iconData) else { return }
            let hash = SyncCrypto.sha256Hex(png)
            let path = directory.appendingPathComponent("app-icons/\(hash).png")
            do {
                if !FileManager.default.fileExists(atPath: path.path) {
                    try png.write(to: path, options: .atomic)
                }
            } catch {
                Self.logger.error("来源应用图标原子落盘失败：\(error.localizedDescription, privacy: .public)")
                return
            }
            let (start, end) = Self.extractDominantGradient(fromPngData: png)
            database.upsertApp(.init(
                id: bundleId, name: name, iconHash: hash,
                accentStart: start, accentEnd: end, platform: "macos"
            ))
            await MainActor.run {
                self?.onSourceIconCaptured?(hash, "app-icons/\(hash).png")
            }
        }
        return rec
    }

    /// 只在线程安全的 URL/Data 层读取 bundle 图标，避免把 NSImage/TIFF 编码留在采集主线程。
    nonisolated private static func loadBundleIconData(bundleURL: URL) -> Data? {
        guard let bundle = Bundle(url: bundleURL),
              var iconName = bundle.object(forInfoDictionaryKey: "CFBundleIconFile") as? String,
              !iconName.isEmpty else { return nil }
        if (iconName as NSString).pathExtension.isEmpty { iconName += ".icns" }
        guard let resourceURL = bundle.resourceURL?.appendingPathComponent(iconName) else { return nil }
        return try? Data(contentsOf: resourceURL, options: [.mappedIfSafe])
    }

    /// 1:1 复刻原 EcoPaste dominantColor.ts：32×32 像素采样 + 12 色相桶加权 + 单色深灰识别 + Apple 渐变协调。
    nonisolated public static func extractDominantGradient(fromPngData pngData: Data) -> (String, String) {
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

    nonisolated private static func rgbToHsl(r: Double, g: Double, b: Double) -> (h: Double, s: Double, l: Double) {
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

    nonisolated private static func hslToHex(h: Double, s: Double, l: Double) -> String {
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

    nonisolated private static func harmonizeAppleGradient(r: Double, g: Double, b: Double) -> (String, String) {
        var (h, s, _) = rgbToHsl(r: r, g: g, b: b)
        s = max(78.0, min(95.0, s))
        if h >= 38.0 && h <= 65.0 {
            h = 36.0
        }
        return (hslToHex(h: h, s: s, l: 58.0), hslToHex(h: h, s: s, l: 51.0))
    }

    private func classifyPlainText(_ text: String) -> ClipboardSubKind? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if Self.matches(#"^(?:(?:https?|ftp|file)://[^\s]+|www\.[^\s]+\.[^\s]+)$"#, trimmed, caseInsensitive: true) {
            return .url
        }
        if Self.matches(#"^[A-Za-z0-9._%+\-一-龥]+@[A-Za-z0-9_-]+(?:\.[A-Za-z0-9_-]+)+$"#, trimmed) {
            return .email
        }
        if Self.isCSSColorOrGradient(trimmed) { return .color }
        if (trimmed as NSString).isAbsolutePath && FileManager.default.fileExists(atPath: trimmed) { return .path }
        return nil
    }

    private func detectSensitiveSecret(_ text: String) -> Bool {
        let exactPatterns = [
            #"-----BEGIN (?:[A-Z0-9 ]+ )?PRIVATE KEY-----"#,
            #"\b(?:AKIA|ASIA)[A-Z0-9]{16}\b"#,
            #"\beyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\b"#
        ]
        if exactPatterns.contains(where: { Self.matches($0, text) }) { return true }

        let caseInsensitivePatterns = [
            #"\bgh[pousr]_[A-Za-z0-9_]{36,}\b"#,
            #"\bgithub_pat_[A-Za-z0-9_]{40,}\b"#,
            #"\bsk-(?:proj-)?[A-Za-z0-9_-]{32,}\b"#,
            #"\bxox[baprs]-[A-Za-z0-9-]{20,}\b"#,
            #"\b(?:api|access|refresh|secret)[_-]?token_[A-Za-z0-9_-]{24,}\b"#,
            #"\b(?:api[_-]?key|secret[_-]?key|client[_-]?secret|access[_-]?token|refresh[_-]?token|auth[_-]?token|bearer)\b['\"]?\s*[:=]\s*['\"]?[A-Za-z0-9][A-Za-z0-9._~+/=-]{23,}['\"]?"#
        ]
        return caseInsensitivePatterns.contains { Self.matches($0, text, caseInsensitive: true) }
    }

    nonisolated private static func isCSSColorOrGradient(_ value: String) -> Bool {
        if matches(#"^#(?:[0-9a-f]{3}|[0-9a-f]{4}|[0-9a-f]{6}|[0-9a-f]{8})$"#, value, caseInsensitive: true) {
            return true
        }
        let colorFunction = matches(
            #"^(?:rgba?|hsla?|hwb|lab|lch|oklab|oklch|color|color-mix)\(.+\)$"#,
            value,
            caseInsensitive: true
        )
        let gradient = matches(
            #"^(?:repeating-)?(?:linear|radial|conic)-gradient\(.+\)$"#,
            value,
            caseInsensitive: true
        )
        return (colorFunction || gradient) && isSafeCSSValue(value)
    }

    nonisolated private static func isSafeCSSValue(_ value: String) -> Bool {
        if value.contains(";") || value.contains("<") || value.contains(">") { return false }
        let lowercased = value.lowercased()
        if ["url(", "expression(", "javascript:", "@import"].contains(where: lowercased.contains) { return false }
        var depth = 0
        for character in value {
            if character == "(" { depth += 1 }
            if character == ")" {
                depth -= 1
                if depth < 0 { return false }
            }
        }
        return depth == 0
    }

    nonisolated private static func matches(_ pattern: String, _ value: String, caseInsensitive: Bool = false) -> Bool {
        let options: NSRegularExpression.Options = caseInsensitive ? [.caseInsensitive] : []
        guard let expression = try? NSRegularExpression(pattern: pattern, options: options) else { return false }
        let range = NSRange(value.startIndex..<value.endIndex, in: value)
        return expression.firstMatch(in: value, options: [], range: range) != nil
    }
}
