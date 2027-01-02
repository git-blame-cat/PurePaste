import AppKit
import CryptoKit
import Darwin
import Foundation

struct UpdateManifest: Codable, Sendable, Equatable {
    let protocolVersion: Int
    let version: String
    let url: String
    let sha256: String
    let size: Int64?
    let arch: String?
    let channel: String?
    let notes: String?
    let publishedAt: String?

    enum CodingKeys: String, CodingKey {
        case protocolVersion = "protocol_version"
        case version, url, sha256, size, arch, channel, notes
        case publishedAt = "pub_date"
    }
}

private final class RangeDownloadState: @unchecked Sendable {
    private let lock = NSLock()
    private var nextChunkIdx = 0
    private var writtenBytes: Int64 = 0
    private var lastEmitNs: UInt64 = 0
    private var samples: [(UInt64, Int64)] = []
    let totalBytes: Int64

    init(totalBytes: Int64) {
        self.totalBytes = totalBytes
    }

    func takeNextChunk(limit: Int) -> Int? {
        lock.withLock {
            guard nextChunkIdx < limit else { return nil }
            let idx = nextChunkIdx
            nextChunkIdx += 1
            return idx
        }
    }

    func addBytes(_ delta: Int64, forceEmit: Bool = false) -> (Double, Int64)? {
        let nowNs = DispatchTime.now().uptimeNanoseconds
        return lock.withLock {
            writtenBytes = max(0, writtenBytes + delta)
            guard totalBytes > 0 else { return nil }
            if !forceEmit && nowNs &- lastEmitNs < 150_000_000 {
                return nil
            }
            lastEmitNs = nowNs
            samples.append((nowNs, writtenBytes))
            while samples.count >= 2 && nowNs &- samples[1].0 >= 1_500_000_000 {
                samples.removeFirst()
            }
            var bps: Int64 = 0
            if let first = samples.first, nowNs > first.0 {
                let dtNs = nowNs &- first.0
                if dtNs >= 150_000_000 {
                    let dBytes = max(0, writtenBytes - first.1)
                    bps = Int64(Double(dBytes) * 1_000_000_000.0 / Double(dtNs))
                }
            }
            let ratio = min(1.0, max(0.0, Double(writtenBytes) / Double(totalBytes)))
            return (ratio, bps)
        }
    }
}

@MainActor
final class UpdateClient: ObservableObject {
    static var currentAppVersion: String {
        let raw = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        return Self.parseSemanticVersion(raw) != nil ? raw : "3.0.0"
    }

    nonisolated private static let expectedSigningAuthority = "macOS Release"
    nonisolated private static let expectedBundleId = "com.purepaste.app"

    @Published private(set) var status = "尚未检查更新"
    @Published private(set) var available: UpdateManifest?
    @Published private(set) var downloadedFileURL: URL?
    @Published private(set) var progress: Double?
    @Published private(set) var speedBytesPerSecond: Int64?
    @Published private(set) var busy = false
    @Published private(set) var installing = false

    var isReadyToInstall: Bool { available != nil && downloadedFileURL != nil }
    var isDownloading: Bool { progress != nil }
    var onUpdateStateChanged: (() -> Void)?

    private var automaticTask: Task<Void, Never>?
    private var activeDownloadTask: Task<URL, Error>?
    private var activeDownloadToken: UUID?
    private let lastCheckKey = "purepaste_update_last_check_v3"

    nonisolated static func formatSpeed(_ bps: Int64?) -> String {
        guard let bps, bps > 0 else { return "" }
        if bps >= 1_048_576 {
            return String(format: "%.1f MB/s", Double(bps) / 1_048_576.0)
        }
        if bps >= 1_024 {
            return String(format: "%.0f KB/s", Double(bps) / 1_024.0)
        }
        return "\(bps) B/s"
    }

    private static var cacheDirectory: URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = base.appendingPathComponent("com.purepaste.app/updates", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func check(
        currentVersion: String = UpdateClient.currentAppVersion,
        skippedVersion: String = "",
        autoDownload: Bool = false
    ) async {
        guard !busy, !installing else { return }
        busy = true
        var pendingAutoDownload = false
        defer {
            busy = false
            onUpdateStateChanged?()
            if pendingAutoDownload {
                Task { @MainActor [weak self] in
                    await self?.downloadIfNeeded()
                }
            }
        }
        status = "正在检查更新…"
        do {
            guard let url = URL(string: AppSettings.defaultUpdateManifestURL),
                  url.scheme?.lowercased() == "https" else {
                throw URLError(.badURL)
            }
            let (data, response) = try await URLSession.shared.data(from: url)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                  data.count <= 512 * 1_024 else { throw URLError(.badServerResponse) }
            let manifest = try JSONDecoder().decode(UpdateManifest.self, from: data)
            try validate(manifest)
            UserDefaults.standard.set(Date(), forKey: lastCheckKey)
            if Self.compareVersions(manifest.version, currentVersion) == .orderedDescending {
                if manifest.version == skippedVersion {
                    available = nil
                    downloadedFileURL = nil
                    status = "版本 \(manifest.version) 已按设置跳过"
                } else {
                    available = manifest
                    cleanupOldCachedInstallers(keepingVersion: manifest.version)
                    if let cached = await verifiedCachedDMG(for: manifest) {
                        downloadedFileURL = cached
                        status = "新版本 \(manifest.version) 已就绪，点击即可重启更新"
                    } else {
                        downloadedFileURL = nil
                        status = "发现新版本 \(manifest.version)"
                        pendingAutoDownload = autoDownload
                    }
                }
            } else {
                available = nil
                downloadedFileURL = nil
                cleanupOldCachedInstallers(keepingVersion: nil)
                status = "当前已是最新版本"
            }
        } catch {
            if available == nil {
                status = "检查失败：\(error.localizedDescription)"
            }
        }
    }

    func configureAutomaticChecks(
        settingsProvider: @escaping @MainActor () -> AppSettings,
        currentVersion: String
    ) {
        automaticTask?.cancel()
        automaticTask = Task { @MainActor [weak self] in
            guard let self else { return }
            // 启动延迟 5 秒，避免抢占冷启动网络与 I/O
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            while !Task.isCancelled {
                let settings = settingsProvider()
                guard settings.autoCheckUpdate else { return }
                let interval: TimeInterval
                switch settings.updateFrequency {
                case .daily: interval = 86_400
                case .weekly: interval = 604_800
                case .monthly: interval = 2_592_000
                }
                let last = UserDefaults.standard.object(forKey: self.lastCheckKey) as? Date ?? .distantPast
                let delay = max(0, last.addingTimeInterval(interval).timeIntervalSinceNow)
                if delay > 0 {
                    do { try await Task.sleep(for: .seconds(delay)) }
                    catch { return }
                }
                guard !Task.isCancelled else { return }
                let current = settingsProvider()
                guard current.autoCheckUpdate else { return }
                let beforeCheck = UserDefaults.standard.object(forKey: self.lastCheckKey) as? Date
                await self.check(
                    currentVersion: currentVersion,
                    skippedVersion: current.skippedVersion,
                    autoDownload: current.autoDownloadUpdate
                )
                if Task.isCancelled { return }
                // 检查失败时避免锁死整个周期，1 小时后重试
                let afterCheck = UserDefaults.standard.object(forKey: self.lastCheckKey) as? Date
                if afterCheck == beforeCheck {
                    do { try await Task.sleep(for: .seconds(3_600)) }
                    catch { return }
                }
            }
        }
    }

    func applySkippedVersion(_ version: String) {
        guard available?.version == version else { return }
        // 先清空当前目标与状态再中止下载，防止下载取消/完成分支覆写“已跳过”文案或回填安装包
        available = nil
        downloadedFileURL = nil
        busy = false
        progress = nil
        speedBytesPerSecond = nil
        status = "版本 \(version) 已按设置跳过"
        activeDownloadToken = nil
        activeDownloadTask?.cancel()
        activeDownloadTask = nil
        cleanupOldCachedInstallers(keepingVersion: nil)
        onUpdateStateChanged?()
    }

    /// 取消当前进行中的更新下载，立即断开全部并发连接并允许随时重试。
    func cancelDownload() {
        activeDownloadTask?.cancel()
        activeDownloadTask = nil
    }

    nonisolated private static func makeWorkerSession() -> URLSession {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 20
        cfg.timeoutIntervalForResource = 180
        cfg.httpMaximumConnectionsPerHost = 1
        return URLSession(configuration: cfg)
    }

    nonisolated private static func pwriteAll(fd: Int32, data: Data, offset: Int64) throws {
        var remaining = data.count
        var written = 0
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            while remaining > 0 {
                let res = Darwin.pwrite(fd, base.advanced(by: written), remaining, off_t(offset + Int64(written)))
                if res < 0 {
                    if errno == EINTR { continue }
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                written += res
                remaining -= res
            }
        }
    }

    nonisolated private static func probeRange(
        url: URL,
        fallbackSize: Int64?
    ) async throws -> (finalURL: URL, totalBytes: Int64, supportsRange: Bool) {
        let session = makeWorkerSession()
        defer { session.invalidateAndCancel() }
        var req = URLRequest(url: url)
        req.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        let (_, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        let finalURL = http.url ?? url
        guard finalURL.scheme?.lowercased() == "https" else { throw URLError(.unsupportedURL) }
        if http.statusCode == 206 {
            if let cr = http.value(forHTTPHeaderField: "Content-Range"),
               let slash = cr.lastIndex(of: "/"),
               let parsed = Int64(cr[cr.index(after: slash)...]),
               parsed > 0 {
                return (finalURL, parsed, true)
            }
            let total = fallbackSize ?? -1
            return (finalURL, total, total > 0)
        }
        guard (200...299).contains(http.statusCode) else { throw URLError(.badServerResponse) }
        let total = fallbackSize ?? (http.expectedContentLength > 0 ? http.expectedContentLength : -1)
        return (finalURL, total, false)
    }

    nonisolated private static func downloadPackageOffMain(
        manifest: UpdateManifest,
        url: URL,
        tempFile: URL,
        onProgress: @escaping @Sendable (Double, Int64) -> Void
    ) async throws {
        let probe = try await probeRange(url: url, fallbackSize: manifest.size)
        let total = probe.totalBytes > 0 ? probe.totalBytes : (manifest.size ?? -1)
        let rangeMinBytes: Int64 = 2 * 1024 * 1024
        let chunkSize: Int64 = 2 * 1024 * 1024
        let workerCount = 4
        let maxAttempts = 3
        let slowCheckMinNs: UInt64 = 10_000_000_000
        let slowThresholdBps: Int64 = 48 * 1024

        if probe.supportsRange && total >= rangeMinBytes {
            let fd = Darwin.open(tempFile.path, O_CREAT | O_RDWR | O_TRUNC, 0o600)
            guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            defer { Darwin.close(fd) }
            guard Darwin.ftruncate(fd, off_t(total)) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }

            var builtChunks: [(Int64, Int64)] = []
            var pos: Int64 = 0
            while pos < total {
                let end = min(total - 1, pos + chunkSize - 1)
                builtChunks.append((pos, end))
                pos = end + 1
            }
            let chunks = builtChunks
            let state = RangeDownloadState(totalBytes: total)
            let actualWorkers = min(workerCount, chunks.count)
            let finalURL = probe.finalURL

            try await withThrowingTaskGroup(of: Void.self) { group in
                for _ in 0..<actualWorkers {
                    group.addTask {
                        // 每个 worker 独占独立 URLSession，避免 HTTP/2 多路复用挤在同一条慢速跨境 TCP 上
                        var session = makeWorkerSession()
                        defer { session.invalidateAndCancel() }
                        while let idx = state.takeNextChunk(limit: chunks.count) {
                            try Task.checkCancellation()
                            let (start, end) = chunks[idx]
                            let expectedLen = end - start + 1
                            var lastError: Error?
                            var ok = false
                            for attempt in 0..<maxAttempts {
                                try Task.checkCancellation()
                                if attempt > 0 {
                                    session.invalidateAndCancel()
                                    session = makeWorkerSession()
                                }
                                var attemptWritten: Int64 = 0
                                do {
                                    var req = URLRequest(url: finalURL)
                                    req.setValue("bytes=\(start)-\(end)", forHTTPHeaderField: "Range")
                                    let startNs = DispatchTime.now().uptimeNanoseconds
                                    let (bytes, response) = try await session.bytes(for: req)
                                    guard let http = response as? HTTPURLResponse, http.statusCode == 206 else {
                                        throw URLError(.badServerResponse)
                                    }
                                    var buffer = Data()
                                    buffer.reserveCapacity(131_072)
                                    for try await byte in bytes {
                                        try Task.checkCancellation()
                                        buffer.append(byte)
                                        if buffer.count >= 131_072 {
                                            try pwriteAll(fd: fd, data: buffer, offset: start + attemptWritten)
                                            let n = Int64(buffer.count)
                                            attemptWritten += n
                                            buffer.removeAll(keepingCapacity: true)
                                            if let (ratio, bps) = state.addBytes(n) {
                                                onProgress(ratio, bps)
                                            }
                                            if attempt + 1 < maxAttempts && attemptWritten < expectedLen / 2 {
                                                let elapsedNs = DispatchTime.now().uptimeNanoseconds &- startNs
                                                if elapsedNs >= slowCheckMinNs {
                                                    let avgBps = Int64(Double(attemptWritten) * 1_000_000_000.0 / Double(elapsedNs))
                                                    if avgBps < slowThresholdBps {
                                                        throw URLError(.timedOut)
                                                    }
                                                }
                                            }
                                        }
                                    }
                                    if !buffer.isEmpty {
                                        try pwriteAll(fd: fd, data: buffer, offset: start + attemptWritten)
                                        let n = Int64(buffer.count)
                                        attemptWritten += n
                                        if let (ratio, bps) = state.addBytes(n) {
                                            onProgress(ratio, bps)
                                        }
                                    }
                                    guard attemptWritten == expectedLen else {
                                        throw URLError(.networkConnectionLost)
                                    }
                                    ok = true
                                    break
                                } catch is CancellationError {
                                    throw CancellationError()
                                } catch {
                                    if attemptWritten > 0 {
                                        _ = state.addBytes(-attemptWritten)
                                    }
                                    lastError = error
                                }
                            }
                            if !ok {
                                throw lastError ?? URLError(.cannotLoadFromNetwork)
                            }
                        }
                    }
                }
                try await group.waitForAll()
            }
            _ = Darwin.fsync(fd)
            if let (ratio, bps) = state.addBytes(0, forceEmit: true) {
                onProgress(ratio, bps)
            }
        } else {
            let session = makeWorkerSession()
            defer { session.invalidateAndCancel() }
            let (bytes, response) = try await session.bytes(from: probe.finalURL)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                throw URLError(.badServerResponse)
            }
            let expectedBytes = total > 0 ? total : (response.expectedContentLength > 0 ? response.expectedContentLength : 0)
            FileManager.default.createFile(atPath: tempFile.path, contents: nil)
            let handle = try FileHandle(forWritingTo: tempFile)
            let state = RangeDownloadState(totalBytes: expectedBytes)
            var buffer = Data()
            buffer.reserveCapacity(131_072)
            do {
                for try await byte in bytes {
                    try Task.checkCancellation()
                    buffer.append(byte)
                    if buffer.count >= 131_072 {
                        try handle.write(contentsOf: buffer)
                        let n = Int64(buffer.count)
                        buffer.removeAll(keepingCapacity: true)
                        if let (ratio, bps) = state.addBytes(n) {
                            onProgress(ratio, bps)
                        }
                    }
                }
                if !buffer.isEmpty {
                    try handle.write(contentsOf: buffer)
                    if let (ratio, bps) = state.addBytes(Int64(buffer.count), forceEmit: true) {
                        onProgress(ratio, bps)
                    }
                }
                try handle.close()
            } catch {
                try? handle.close()
                throw error
            }
        }
    }

    /// 后台下载并校验安装包到缓存目录；若缓存已就绪直接复用。
    @discardableResult
    func downloadIfNeeded() async -> URL? {
        guard !busy, !installing, let manifest = available else { return downloadedFileURL }
        if let cached = await verifiedCachedDMG(for: manifest) {
            downloadedFileURL = cached
            status = "新版本 \(manifest.version) 已就绪，点击即可重启更新"
            onUpdateStateChanged?()
            return cached
        }
        let token = UUID()
        activeDownloadToken = token
        busy = true
        progress = 0
        speedBytesPerSecond = nil
        defer {
            if activeDownloadToken == token {
                activeDownloadToken = nil
                activeDownloadTask = nil
                busy = false
                progress = nil
                speedBytesPerSecond = nil
                onUpdateStateChanged?()
            }
        }
        var temporary: URL?
        do {
            try validate(manifest)
            guard let url = URL(string: manifest.url) else { throw URLError(.badURL) }
            status = "正在后台下载 \(manifest.version)…"
            let cacheDir = Self.cacheDirectory
            let tempFile = cacheDir.appendingPathComponent(".PurePaste-\(UUID().uuidString).dmg.part")
            temporary = tempFile
            let version = manifest.version

            let task = Task.detached(priority: .userInitiated) { [weak self] () -> URL in
                try await Self.downloadPackageOffMain(manifest: manifest, url: url, tempFile: tempFile) { ratio, bps in
                    Task { @MainActor in
                        guard let strongSelf = self,
                              strongSelf.activeDownloadToken == token,
                              strongSelf.available?.version == version else { return }
                        strongSelf.progress = ratio
                        strongSelf.speedBytesPerSecond = bps > 0 ? bps : nil
                        let speedStr = Self.formatSpeed(bps > 0 ? bps : nil)
                        let suffix = speedStr.isEmpty ? "" : " · \(speedStr)"
                        strongSelf.status = "正在下载 v\(version)… \(Int((ratio * 100).rounded()))%\(suffix)"
                    }
                }
                let values = try tempFile.resourceValues(forKeys: [.fileSizeKey])
                let actualSize = Int64(values.fileSize ?? -1)
                if let expected = manifest.size, expected != actualSize { throw UpdateError.sizeMismatch }
                let digest = try Self.fileSHA256(tempFile)
                guard digest == manifest.sha256 else { throw UpdateError.digestMismatch }
                return tempFile
            }
            activeDownloadTask = task
            _ = try await task.value

            guard activeDownloadToken == token, available?.version == manifest.version else {
                try? FileManager.default.removeItem(at: tempFile)
                temporary = nil
                return nil
            }
            progress = 1.0
            let destination = cacheDir.appendingPathComponent(Self.expectedFilename(version: manifest.version))
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: tempFile, to: destination)
            temporary = nil
            downloadedFileURL = destination
            status = "新版本 \(manifest.version) 已就绪，点击即可重启更新"
            return destination
        } catch is CancellationError {
            if let temporary { try? FileManager.default.removeItem(at: temporary) }
            if activeDownloadToken == token, available?.version == manifest.version {
                status = "已取消下载 v\(manifest.version)，可随时重试"
            }
            return nil
        } catch {
            if let temporary { try? FileManager.default.removeItem(at: temporary) }
            if activeDownloadToken == token, available?.version == manifest.version {
                status = "下载失败：\(error.localizedDescription)"
            }
            return nil
        }
    }

    /// 一键原地更新：复用缓存 DMG → 静默只读挂载 → 校验固定证书签名 → 脱离脚本原子替换当前 .app 并重启；只读位置自动降级打开 DMG。
    func installAndRelaunch() async {
        guard !installing, let manifest = available else { return }
        guard let dmgURL = await downloadIfNeeded() else { return }

        let currentAppURL = Bundle.main.bundleURL
        let appPath = currentAppURL.path
        let parentPath = currentAppURL.deletingLastPathComponent().path
        let canReplaceInPlace = currentAppURL.pathExtension == "app"
            && !appPath.hasPrefix("/Volumes/")
            && !appPath.contains("/AppTranslocation/")
            && FileManager.default.isWritableFile(atPath: parentPath)

        guard canReplaceInPlace else {
            status = "当前安装目录只读，已打开安装镜像，请手动拖入「应用程序」"
            NSWorkspace.shared.open(dmgURL)
            return
        }

        installing = true
        status = "正在校验新版本签名并准备重启安装…"
        onUpdateStateChanged?()

        let currentPID = ProcessInfo.processInfo.processIdentifier
        let result: Result<Void, Error> = await Task.detached(priority: .userInitiated) {
            Self.prepareAndLaunchInPlaceReplacement(
                dmgURL: dmgURL,
                targetAppURL: currentAppURL,
                currentPID: currentPID
            )
        }.value

        switch result {
        case .success:
            status = "校验通过，正在重启切换到 v\(manifest.version)…"
            NSApp.terminate(nil)
        case .failure(let error):
            installing = false
            status = "自动替换失败（\(error.localizedDescription)），已为您打开安装镜像"
            onUpdateStateChanged?()
            NSWorkspace.shared.open(dmgURL)
        }
    }

    nonisolated private static func prepareAndLaunchInPlaceReplacement(
        dmgURL: URL,
        targetAppURL: URL,
        currentPID: Int32
    ) -> Result<Void, Error> {
        let fm = FileManager.default
        let mountDir = fm.temporaryDirectory.appendingPathComponent("purepaste-update-mnt-\(UUID().uuidString)", isDirectory: true)
        do {
            try fm.createDirectory(at: mountDir, withIntermediateDirectories: true)
        } catch {
            return .failure(error)
        }

        var mounted = false
        func cleanupMount() {
            if mounted {
                _ = runProcess("/usr/bin/hdiutil", ["detach", mountDir.path, "-force"])
            }
            try? fm.removeItem(at: mountDir)
        }

        // 1. 静默只读挂载已校验过 SHA-256 的 DMG
        let attach = runProcess("/usr/bin/hdiutil", ["attach", "-nobrowse", "-readonly", "-mountpoint", mountDir.path, dmgURL.path])
        guard attach.exitCode == 0 else {
            cleanupMount()
            return .failure(UpdateError.mountFailed)
        }
        mounted = true

        let sourceAppURL = mountDir.appendingPathComponent("PurePaste.app", isDirectory: true)
        guard fm.fileExists(atPath: sourceAppURL.path) else {
            cleanupMount()
            return .failure(UpdateError.invalidBundle)
        }

        // 2. 强校验新包完整代码签名与固定证书身份（防止替换后掉辅助功能权限或被篡改）
        let verify = runProcess("/usr/bin/codesign", ["--verify", "--deep", "--strict", sourceAppURL.path])
        guard verify.exitCode == 0 else {
            cleanupMount()
            return .failure(UpdateError.signatureMismatch)
        }
        let info = runProcess("/usr/bin/codesign", ["-dvv", sourceAppURL.path])
        let detailLines = Set((info.stderr + "\n" + info.stdout).components(separatedBy: .newlines))
        guard !detailLines.contains("Signature=adhoc"),
              detailLines.contains("Identifier=\(expectedBundleId)"),
              detailLines.contains("Authority=\(expectedSigningAuthority)") else {
            cleanupMount()
            return .failure(UpdateError.signatureMismatch)
        }

        // 3. 写出脱离进程的原地原子替换脚本（等待主进程退出 → 备份旧包 → ditto 替换 → 失败回滚 → 卸载 DMG → 拉起新版）
        let scriptURL = fm.temporaryDirectory.appendingPathComponent("purepaste-handoff-\(UUID().uuidString).sh")
        let script = """
        #!/bin/sh
        PID="$1"
        SRC="$2"
        DST="$3"
        MNT="$4"
        DMG="$5"
        BACKUP="${DST}.previous"
        i=0
        while kill -0 "$PID" 2>/dev/null && [ "$i" -lt 120 ]; do
          sleep 0.1
          i=$((i + 1))
        done
        rm -rf "$BACKUP"
        if mv "$DST" "$BACKUP" 2>/dev/null; then
          if /usr/bin/ditto "$SRC" "$DST" 2>/dev/null; then
            rm -rf "$BACKUP"
            /usr/bin/hdiutil detach "$MNT" -force >/dev/null 2>&1 || true
            rmdir "$MNT" >/dev/null 2>&1 || true
            rm -f "$DMG" >/dev/null 2>&1 || true
            /usr/bin/open -n "$DST"
          else
            rm -rf "$DST" 2>/dev/null || true
            mv "$BACKUP" "$DST" 2>/dev/null || true
            /usr/bin/hdiutil detach "$MNT" -force >/dev/null 2>&1 || true
            rmdir "$MNT" >/dev/null 2>&1 || true
            /usr/bin/open -n "$DST"
          fi
        else
          /usr/bin/hdiutil detach "$MNT" -force >/dev/null 2>&1 || true
          rmdir "$MNT" >/dev/null 2>&1 || true
          /usr/bin/open "$DMG"
        fi
        rm -f "$0"
        """
        do {
            try script.write(to: scriptURL, atomically: true, encoding: .utf8)
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: scriptURL.path)
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/bin/sh")
            proc.arguments = [scriptURL.path, "\(currentPID)", sourceAppURL.path, targetAppURL.path, mountDir.path, dmgURL.path]
            proc.standardInput = FileHandle.nullDevice
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice
            try proc.run()
            return .success(())
        } catch {
            try? fm.removeItem(at: scriptURL)
            cleanupMount()
            return .failure(error)
        }
    }

    nonisolated private static func runProcess(_ path: String, _ args: [String]) -> (exitCode: Int32, stdout: String, stderr: String) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: path)
        proc.arguments = args
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        do {
            try proc.run()
            proc.waitUntilExit()
            let outStr = String(data: outPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            let errStr = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            return (proc.terminationStatus, outStr, errStr)
        } catch {
            return (-1, "", error.localizedDescription)
        }
    }

    private func verifiedCachedDMG(for manifest: UpdateManifest) async -> URL? {
        let candidate = Self.cacheDirectory.appendingPathComponent(Self.expectedFilename(version: manifest.version))
        guard FileManager.default.fileExists(atPath: candidate.path) else { return nil }
        let expectedSize = manifest.size
        let expectedSHA = manifest.sha256
        let valid = await Task.detached(priority: .utility) { () -> Bool in
            if let expectedSize {
                let actual = Int64((try? candidate.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? -1)
                guard actual == expectedSize else { return false }
            }
            return (try? Self.fileSHA256(candidate)) == expectedSHA
        }.value
        if !valid {
            try? FileManager.default.removeItem(at: candidate)
            return nil
        }
        return candidate
    }

    private func cleanupOldCachedInstallers(keepingVersion: String?) {
        let dir = Self.cacheDirectory
        let keepName = keepingVersion.map(Self.expectedFilename(version:))
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return }
        for name in entries where name != keepName {
            try? FileManager.default.removeItem(at: dir.appendingPathComponent(name))
        }
    }

    private func validate(_ manifest: UpdateManifest) throws {
        guard manifest.protocolVersion == 3,
              !manifest.version.isEmpty, manifest.version.utf8.count <= 32,
              Self.parseSemanticVersion(manifest.version) != nil,
              manifest.sha256.count == 64, manifest.sha256 == manifest.sha256.lowercased(),
              manifest.sha256.utf8.allSatisfy({ ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102) }),
              let url = URL(string: manifest.url), url.scheme?.lowercased() == "https",
              url.lastPathComponent == Self.expectedFilename(version: manifest.version),
              manifest.size.map({ $0 > 0 }) ?? true,
              manifest.arch.map({ $0 == "arm64" }) ?? true,
              manifest.channel?.lowercased() != "beta" else {
            throw UpdateError.invalidManifest
        }
    }

    private static func expectedFilename(version: String) -> String {
        "PurePaste-\(version)-arm64.dmg"
    }

    nonisolated private static func fileSHA256(_ url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var digest = SHA256()
        while true {
            let chunk = try handle.read(upToCount: 1_048_576) ?? Data()
            if chunk.isEmpty { break }
            digest.update(data: chunk)
        }
        return digest.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func compareVersions(_ lhs: String, _ rhs: String) -> ComparisonResult {
        guard let left = parseSemanticVersion(lhs), let right = parseSemanticVersion(rhs) else {
            return .orderedSame
        }
        for index in 0..<3 where left.core[index] != right.core[index] {
            return left.core[index] < right.core[index] ? .orderedAscending : .orderedDescending
        }
        switch (left.prerelease, right.prerelease) {
        case (nil, nil):
            return .orderedSame
        case (nil, _):
            return .orderedDescending
        case (_, nil):
            return .orderedAscending
        case (.some(let leftParts), .some(let rightParts)):
            for index in 0..<min(leftParts.count, rightParts.count) {
                let leftPart = leftParts[index]
                let rightPart = rightParts[index]
                if leftPart == rightPart { continue }
                let leftNumeric = leftPart.allSatisfy(\.isNumber)
                let rightNumeric = rightPart.allSatisfy(\.isNumber)
                if leftNumeric && rightNumeric {
                    if leftPart.count != rightPart.count {
                        return leftPart.count < rightPart.count ? .orderedAscending : .orderedDescending
                    }
                    return leftPart < rightPart ? .orderedAscending : .orderedDescending
                }
                if leftNumeric != rightNumeric { return leftNumeric ? .orderedAscending : .orderedDescending }
                return leftPart < rightPart ? .orderedAscending : .orderedDescending
            }
            if leftParts.count == rightParts.count { return .orderedSame }
            return leftParts.count < rightParts.count ? .orderedAscending : .orderedDescending
        }
    }

    private static func parseSemanticVersion(_ raw: String) -> SemanticVersion? {
        let buildSplit = raw.split(separator: "+", maxSplits: 1, omittingEmptySubsequences: false)
        guard !buildSplit[0].isEmpty,
              buildSplit.count == 1 || validIdentifiers(buildSplit[1], rejectNumericLeadingZero: false) else {
            return nil
        }
        let precedenceSplit = buildSplit[0].split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        let coreParts = precedenceSplit[0].split(separator: ".", omittingEmptySubsequences: false)
        guard coreParts.count == 3 else { return nil }
        var core: [UInt64] = []
        for part in coreParts {
            guard !part.isEmpty, (part.count == 1 || part.first != "0"), let value = UInt64(part) else { return nil }
            core.append(value)
        }
        let prerelease: [String]?
        if precedenceSplit.count == 2 {
            guard validIdentifiers(precedenceSplit[1], rejectNumericLeadingZero: true) else { return nil }
            prerelease = precedenceSplit[1].split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        } else {
            prerelease = nil
        }
        return SemanticVersion(core: core, prerelease: prerelease)
    }

    private static func validIdentifiers(_ raw: Substring, rejectNumericLeadingZero: Bool) -> Bool {
        let parts = raw.split(separator: ".", omittingEmptySubsequences: false)
        guard !parts.isEmpty else { return false }
        return parts.allSatisfy { part in
            guard !part.isEmpty,
                  part.utf8.allSatisfy({ byte in
                      (byte >= 48 && byte <= 57) || (byte >= 65 && byte <= 90)
                        || (byte >= 97 && byte <= 122) || byte == 45
                  }) else { return false }
            return !rejectNumericLeadingZero
                || !part.allSatisfy(\.isNumber)
                || part.count == 1
                || part.first != "0"
        }
    }

    private struct SemanticVersion {
        let core: [UInt64]
        let prerelease: [String]?
    }

    enum UpdateError: LocalizedError {
        case invalidManifest
        case sizeMismatch
        case digestMismatch
        case mountFailed
        case invalidBundle
        case signatureMismatch

        var errorDescription: String? {
            switch self {
            case .invalidManifest: "更新清单格式、协议版本、架构或渠道不合法"
            case .sizeMismatch: "安装包文件大小与清单声明不一致"
            case .digestMismatch: "安装包 SHA-256 校验失败"
            case .mountFailed: "无法静默挂载更新镜像"
            case .invalidBundle: "更新镜像中未找到 PurePaste.app"
            case .signatureMismatch: "更新包代码签名未通过固定证书校验"
            }
        }
    }
}
