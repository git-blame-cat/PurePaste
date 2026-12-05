import AppKit
import CryptoKit
import Foundation

public struct UpdateManifest: Codable, Sendable {
    public let protocolVersion: Int
    public let version: String
    public let url: String
    public let sha256: String
    public let size: Int64?
    public let arch: String?
    public let channel: String?
    public let notes: String?
    public let publishedAt: String?

    enum CodingKeys: String, CodingKey {
        case protocolVersion = "protocol_version"
        case version, url, sha256, size, arch, channel, notes
        case publishedAt = "pub_date"
    }
}

@MainActor
public final class UpdateClient: ObservableObject {
    @Published public private(set) var status = "尚未检查更新"
    @Published public private(set) var available: UpdateManifest?
    @Published public private(set) var progress: Double?
    @Published public private(set) var busy = false
    private var automaticTask: Task<Void, Never>?
    private let lastCheckKey = "purepaste_update_last_check_v2"

    public func check(
        manifestURL: String, currentVersion: String,
        includeBeta: Bool, skippedVersion: String = ""
    ) async {
        guard !busy else { return }
        busy = true; defer { busy = false }
        do {
            guard let url = URL(string: manifestURL), url.scheme?.lowercased() == "https" else {
                throw URLError(.badURL)
            }
            let (data, response) = try await URLSession.shared.data(from: url)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                  data.count <= 512 * 1_024 else { throw URLError(.badServerResponse) }
            let manifest = try JSONDecoder().decode(UpdateManifest.self, from: data)
            try validate(manifest, includeBeta: includeBeta)
            UserDefaults.standard.set(Date(), forKey: lastCheckKey)
            if Self.compareVersions(manifest.version, currentVersion) == .orderedDescending {
                if manifest.version == skippedVersion {
                    available = nil
                    status = "版本 \(manifest.version) 已按设置跳过"
                } else {
                    available = manifest
                    status = "发现新版本 \(manifest.version)"
                }
            } else {
                available = nil
                status = "当前已是最新版本"
            }
        } catch {
            available = nil
            status = "检查失败：\(error.localizedDescription)"
        }
    }

    public func configureAutomaticChecks(
        settingsProvider: @escaping @MainActor () -> AppSettings,
        currentVersion: String
    ) {
        automaticTask?.cancel()
        automaticTask = Task { @MainActor [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                let settings = settingsProvider()
                guard settings.autoCheckUpdate, !settings.updateManifestURL.isEmpty else { return }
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
                await self.check(
                    manifestURL: current.updateManifestURL, currentVersion: currentVersion,
                    includeBeta: current.includeBeta, skippedVersion: current.skippedVersion
                )
                if Task.isCancelled { return }
                // 即使网络失败也避免紧密重试；失败后的下一次机会按当前频率调度。
                UserDefaults.standard.set(Date(), forKey: self.lastCheckKey)
            }
        }
    }

    public func applySkippedVersion(_ version: String) {
        guard available?.version == version else { return }
        available = nil
        status = "版本 \(version) 已按设置跳过"
    }

    public func downloadAndOpen() async {
        guard !busy, let manifest = available else { return }
        busy = true; progress = nil
        defer { busy = false; progress = nil }
        var temporary: URL?
        do {
            try validate(manifest, includeBeta: true)
            guard let url = URL(string: manifest.url) else { throw URLError(.badURL) }
            status = "正在下载 \(manifest.version)…"
            let (downloaded, response) = try await URLSession.shared.download(from: url)
            temporary = downloaded
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                throw URLError(.badServerResponse)
            }
            let values = try downloaded.resourceValues(forKeys: [.fileSizeKey])
            let actualSize = Int64(values.fileSize ?? -1)
            if let expected = manifest.size, expected != actualSize { throw UpdateError.sizeMismatch }
            guard try Self.fileSHA256(downloaded) == manifest.sha256 else { throw UpdateError.digestMismatch }

            let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first!
            let expectedFilename = Self.expectedFilename(version: manifest.version)
            let base = String(expectedFilename.dropLast(4))
            var destination = downloads.appendingPathComponent(expectedFilename)
            var suffix = 2
            while FileManager.default.fileExists(atPath: destination.path) {
                destination = downloads.appendingPathComponent("\(base)-\(suffix).dmg")
                suffix += 1
            }
            try FileManager.default.moveItem(at: downloaded, to: destination)
            temporary = nil
            status = "校验完成，正在打开系统安装镜像"
            NSWorkspace.shared.open(destination)
        } catch {
            if let temporary { try? FileManager.default.removeItem(at: temporary) }
            status = "更新失败：\(error.localizedDescription)"
        }
    }

    private func validate(_ manifest: UpdateManifest, includeBeta: Bool) throws {
        guard manifest.protocolVersion == 2,
              !manifest.version.isEmpty, manifest.version.utf8.count <= 32,
              Self.parseSemanticVersion(manifest.version) != nil,
              manifest.sha256.count == 64, manifest.sha256 == manifest.sha256.lowercased(),
              manifest.sha256.utf8.allSatisfy({ ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102) }),
              let url = URL(string: manifest.url), url.scheme?.lowercased() == "https",
              url.lastPathComponent == Self.expectedFilename(version: manifest.version),
              manifest.size.map({ $0 > 0 }) ?? true,
              manifest.arch.map({ $0 == "arm64" || $0 == "arm64-v8a" }) ?? true,
              includeBeta || manifest.channel?.lowercased() != "beta" else {
            throw UpdateError.invalidManifest
        }
    }

    private static func expectedFilename(version: String) -> String {
        "PurePaste-\(version)-arm64.dmg"
    }

    private static func fileSHA256(_ url: URL) throws -> String {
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
}

private enum UpdateError: LocalizedError {
    case invalidManifest
    case sizeMismatch
    case digestMismatch
    var errorDescription: String? {
        switch self {
        case .invalidManifest: "更新清单字段或架构无效"
        case .sizeMismatch: "安装包大小与清单不一致"
        case .digestMismatch: "安装包 SHA-256 校验失败"
        }
    }
}
