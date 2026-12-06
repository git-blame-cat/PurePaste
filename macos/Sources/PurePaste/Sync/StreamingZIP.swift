import Foundation
import zlib

public enum StreamingZIPError: LocalizedError {
    case unsafePath(String)
    case symbolicLink(String)
    case duplicatePath(String)
    case quotaExceeded
    case sourceChanged(String)
    case malformedArchive

    public var errorDescription: String? {
        switch self {
        case .unsafePath(let path): "ZIP 路径不安全：\(path)"
        case .symbolicLink(let path): "不允许归档符号链接：\(path)"
        case .duplicatePath(let path): "ZIP 内存在重复路径：\(path)"
        case .quotaExceeded: "临时 ZIP 超过可用配额"
        case .sourceChanged(let path): "归档期间源文件发生变化：\(path)"
        case .malformedArchive: "ZIP64 目录结构无效"
        }
    }
}

public struct ZIPSnapshot: Sendable {
    public let url: URL
    public let byteCount: Int64
    public let entryCount: Int
}

/// 流式 ZIP64 生成器。可压缩内容使用 raw Deflate，已压缩格式使用 STORED；文件内容不整块载入内存。
public enum StreamingZIP {
    private struct CentralEntry {
        let name: String
        let method: UInt16
        let flags: UInt16
        let crc32: UInt32
        let compressedSize: UInt64
        let uncompressedSize: UInt64
        let localOffset: UInt64
        let dataLimit: UInt64
        let isDirectory: Bool
    }
    private struct Entry {
        let source: URL?
        let name: String
        let isDirectory: Bool
        let size: UInt64
        let compressedSize: UInt64
        let method: UInt16
        let crc32: UInt32
        let modification: Date?
        var offset: UInt64 = 0
        var zip64: Bool {
            size > UInt64(UInt32.max) || compressedSize > UInt64(UInt32.max) || offset > UInt64(UInt32.max)
        }
    }
    private struct ExtractionPlan {
        let entries: [CentralEntry]
        let totalBytes: UInt64
    }

    public static func createSnapshot(from roots: [URL], destination: URL, quotaBytes: Int64) throws -> ZIPSnapshot {
        guard quotaBytes > 0 else { throw StreamingZIPError.quotaExceeded }
        var entries: [Entry] = []
        var names = Set<String>()
        for root in roots {
            try enumerate(root: root, archiveRoot: root.lastPathComponent, entries: &entries, names: &names)
        }
        try preflight(entries: entries, destination: destination, quotaBytes: quotaBytes)
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: destination.path, contents: nil)
        let file = try FileHandle(forWritingTo: destination)
        try file.truncate(atOffset: 0)
        defer { try? file.close() }
        do {
            for index in entries.indices {
                entries[index].offset = try file.offset()
                try writeLocalHeader(entries[index], to: file)
                if let source = entries[index].source, !entries[index].isDirectory {
                    if entries[index].method == 8 {
                        try streamDeflatedFile(source, expected: entries[index], to: file, quotaBytes: quotaBytes)
                    } else {
                        try streamFile(source, expected: entries[index], to: file, quotaBytes: quotaBytes)
                    }
                }
                guard Int64(try file.offset()) <= quotaBytes else { throw StreamingZIPError.quotaExceeded }
            }
            let centralOffset = try file.offset()
            for entry in entries { try writeCentralHeader(entry, to: file) }
            let centralEnd = try file.offset()
            try writeEndRecords(
                count: entries.count, centralOffset: centralOffset,
                centralSize: centralEnd - centralOffset, to: file
            )
            try file.synchronize()
            let total = Int64(try file.offset())
            guard total <= quotaBytes else { throw StreamingZIPError.quotaExceeded }
            return .init(url: destination, byteCount: total, entryCount: entries.count)
        } catch {
            try? file.close()
            try? FileManager.default.removeItem(at: destination)
            throw error
        }
    }

    public static func safeExtractionURL(entryName: String, root: URL) throws -> URL {
        let normalized = try normalize(entryName)
        let destination = root.appendingPathComponent(normalized).standardizedFileURL
        let rootPath = root.standardizedFileURL.path.hasSuffix("/") ? root.standardizedFileURL.path : root.standardizedFileURL.path + "/"
        guard destination.path == root.standardizedFileURL.path || destination.path.hasPrefix(rootPath) else {
            throw StreamingZIPError.unsafePath(entryName)
        }
        return destination
    }

    /// 只读校验 ZIP/ZIP64 中央目录与全部本地头，返回解压后的精确总字节数。
    public static func preflightExtraction(
        archive: URL,
        quotaBytes: Int64 = .max,
        maxEntryBytes: Int64? = nil,
        maxCompressionRatio: UInt64 = 1_000
    ) throws -> Int64 {
        let handle = try FileHandle(forReadingFrom: archive)
        defer { try? handle.close() }
        let plan = try validatedExtractionPlan(
            handle, quotaBytes: quotaBytes,
            maxEntryBytes: maxEntryBytes, maxCompressionRatio: maxCompressionRatio
        )
        guard plan.totalBytes <= UInt64(Int64.max) else { throw StreamingZIPError.quotaExceeded }
        return Int64(plan.totalBytes)
    }

    /// 严格解析中央目录并解到同级临时目录，全部条目验证后才原子发布。
    @discardableResult
    public static func extractSnapshot(
        archive: URL,
        destination: URL,
        quotaBytes: Int64,
        maxEntryBytes: Int64? = nil,
        maxCompressionRatio: UInt64 = 1_000
    ) throws -> ZIPSnapshot {
        guard quotaBytes >= 0, maxCompressionRatio > 0 else { throw StreamingZIPError.quotaExceeded }
        let temporary = destination.deletingLastPathComponent()
            .appendingPathComponent(".\(destination.lastPathComponent).extract-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
        do {
            let handle = try FileHandle(forReadingFrom: archive)
            defer { try? handle.close() }
            let plan = try validatedExtractionPlan(
                handle, quotaBytes: quotaBytes,
                maxEntryBytes: maxEntryBytes, maxCompressionRatio: maxCompressionRatio
            )
            let entries = plan.entries
            var written: UInt64 = 0
            let available = (try? temporary.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
                .volumeAvailableCapacityForImportantUsage ?? 0
            guard available >= Int64(plan.totalBytes) else { throw StreamingZIPError.quotaExceeded }
            for entry in entries {
                let baseName = try normalize(entry.name)
                let normalized = baseName + (entry.isDirectory ? "/" : "")
                let target = try safeExtractionURL(entryName: normalized, root: temporary)
                if entry.isDirectory {
                    try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
                    continue
                }
                try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                let local = try readLocalHeader(handle, entry: entry)
                try handle.seek(toOffset: local.dataOffset)
                FileManager.default.createFile(atPath: target.path, contents: nil)
                let output = try FileHandle(forWritingTo: target)
                do {
                    let actualCRC = try extractEntry(entry, input: handle, output: output, quotaRemaining: UInt64(quotaBytes) - written)
                    try output.synchronize(); try output.close()
                    guard actualCRC == entry.crc32 else { throw StreamingZIPError.malformedArchive }
                } catch {
                    try? output.close(); throw error
                }
                written += entry.uncompressedSize
            }
            guard written <= UInt64(quotaBytes) else { throw StreamingZIPError.quotaExceeded }
            if FileManager.default.fileExists(atPath: destination.path) { throw StreamingZIPError.duplicatePath(destination.path) }
            try FileManager.default.moveItem(at: temporary, to: destination)
            return .init(url: destination, byteCount: Int64(written), entryCount: entries.count)
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            throw error
        }
    }

    private static func enumerate(
        root: URL, archiveRoot: String, entries: inout [Entry], names: inout Set<String>
    ) throws {
        let values = try root.resourceValues(forKeys: [
            .isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey
        ])
        if values.isSymbolicLink == true { throw StreamingZIPError.symbolicLink(root.path) }
        let base = try normalize(archiveRoot)
        if values.isDirectory == true {
            try appendDirectory(base + "/", entries: &entries, names: &names)
            guard let enumerator = FileManager.default.enumerator(
                at: root, includingPropertiesForKeys: [
                    .isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey
                ],
                options: []
            ) else { return }
            let resolvedRootPath = root.standardizedFileURL.resolvingSymlinksInPath().path
            let prefix = resolvedRootPath.hasSuffix("/") ? resolvedRootPath : resolvedRootPath + "/"
            for case let url as URL in enumerator {
                let value = try url.resourceValues(forKeys: [
                    .isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey
                ])
                if value.isSymbolicLink == true { enumerator.skipDescendants(); throw StreamingZIPError.symbolicLink(url.path) }
                let resolvedPath = url.standardizedFileURL.resolvingSymlinksInPath().path
                guard resolvedPath.hasPrefix(prefix) else { throw StreamingZIPError.unsafePath(url.path) }
                let relative = String(resolvedPath.dropFirst(prefix.count))
                let name = try normalize(base + "/" + relative) + (value.isDirectory == true ? "/" : "")
                if value.isDirectory == true {
                    try appendDirectory(name, entries: &entries, names: &names)
                } else {
                    try appendFile(url, name: name, values: value, entries: &entries, names: &names)
                }
            }
        } else {
            try appendFile(root, name: base, values: values, entries: &entries, names: &names)
        }
    }

    private static func appendDirectory(_ name: String, entries: inout [Entry], names: inout Set<String>) throws {
        guard names.insert(name).inserted else { throw StreamingZIPError.duplicatePath(name) }
        entries.append(.init(
            source: nil, name: name, isDirectory: true, size: 0, compressedSize: 0,
            method: 0, crc32: 0, modification: nil
        ))
    }

    private static func appendFile(
        _ url: URL, name: String, values: URLResourceValues,
        entries: inout [Entry], names: inout Set<String>
    ) throws {
        guard names.insert(name).inserted else { throw StreamingZIPError.duplicatePath(name) }
        guard values.isRegularFile == true, let fileSize = values.fileSize, fileSize >= 0 else {
            throw StreamingZIPError.sourceChanged(url.path)
        }
        let size = UInt64(fileSize)
        let method: UInt16 = size > 0 && shouldDeflate(url) ? 8 : 0
        let compressedSize: UInt64
        let crc: UInt32
        if method == 8 {
            let prepared = try deflateFile(
                url, expectedSize: size, modification: values.contentModificationDate
            ) { _ in }
            compressedSize = prepared.byteCount
            crc = prepared.crc32
        } else {
            compressedSize = size
            crc = try checksum(url)
        }
        entries.append(.init(
            source: url, name: name, isDirectory: false, size: size, compressedSize: compressedSize,
            method: method, crc32: crc, modification: values.contentModificationDate
        ))
    }

    private static func normalize(_ path: String) throws -> String {
        guard !path.isEmpty, !path.contains("\0"), !path.hasPrefix("/"), !path.hasPrefix("\\"),
              !(path.count >= 2 && path[path.index(after: path.startIndex)] == ":") else {
            throw StreamingZIPError.unsafePath(path)
        }
        var parts: [String] = []
        for component in path.replacingOccurrences(of: "\\", with: "/").split(separator: "/") {
            if component == "." { continue }
            guard component != ".." else { throw StreamingZIPError.unsafePath(path) }
            parts.append(String(component))
        }
        guard !parts.isEmpty else { throw StreamingZIPError.unsafePath(path) }
        return parts.joined(separator: "/")
    }

    private static func validatedExtractionPlan(
        _ handle: FileHandle,
        quotaBytes: Int64,
        maxEntryBytes: Int64?,
        maxCompressionRatio: UInt64
    ) throws -> ExtractionPlan {
        guard quotaBytes >= 0, maxCompressionRatio > 0 else { throw StreamingZIPError.quotaExceeded }
        let configuredEntryLimit = maxEntryBytes ?? quotaBytes
        guard configuredEntryLimit >= 0 else { throw StreamingZIPError.quotaExceeded }
        let entryLimit = UInt64(configuredEntryLimit)
        let entries = try readCentralDirectory(handle)
        var pathKinds: [String: Bool] = [:]
        var total: UInt64 = 0
        var localRegions: [(start: UInt64, end: UInt64)] = []
        localRegions.reserveCapacity(entries.count)

        for entry in entries {
            let baseName = try normalize(entry.name)
            guard pathKinds[baseName] == nil else { throw StreamingZIPError.duplicatePath(entry.name) }
            let components = baseName.split(separator: "/")
            if components.count > 1 {
                for length in 1..<components.count {
                    let ancestor = components.prefix(length).joined(separator: "/")
                    if pathKinds[ancestor] == false { throw StreamingZIPError.duplicatePath(entry.name) }
                }
            }
            if !entry.isDirectory, pathKinds.keys.contains(where: { $0.hasPrefix(baseName + "/") }) {
                throw StreamingZIPError.duplicatePath(entry.name)
            }
            pathKinds[baseName] = entry.isDirectory

            guard entry.uncompressedSize <= entryLimit else { throw StreamingZIPError.quotaExceeded }
            let (nextTotal, totalOverflow) = total.addingReportingOverflow(entry.uncompressedSize)
            guard !totalOverflow, nextTotal <= UInt64(quotaBytes) else {
                throw StreamingZIPError.quotaExceeded
            }
            total = nextTotal
            if entry.compressedSize == 0 {
                guard entry.uncompressedSize == 0 else { throw StreamingZIPError.malformedArchive }
            } else {
                let quotient = entry.uncompressedSize / entry.compressedSize
                let remainder = entry.uncompressedSize % entry.compressedSize
                guard quotient < maxCompressionRatio ||
                        (quotient == maxCompressionRatio && remainder == 0) else {
                    throw StreamingZIPError.quotaExceeded
                }
            }

            let local = try readLocalHeader(handle, entry: entry)
            let (dataEnd, regionOverflow) = local.dataOffset.addingReportingOverflow(entry.compressedSize)
            guard !regionOverflow, dataEnd <= entry.dataLimit else {
                throw StreamingZIPError.malformedArchive
            }
            localRegions.append((entry.localOffset, dataEnd))
        }

        localRegions.sort { lhs, rhs in
            lhs.start == rhs.start ? lhs.end < rhs.end : lhs.start < rhs.start
        }
        var previousEnd: UInt64 = 0
        for (index, region) in localRegions.enumerated() {
            guard region.start < region.end,
                  index == 0 || region.start >= previousEnd else {
                throw StreamingZIPError.malformedArchive
            }
            previousEnd = region.end
        }
        return .init(entries: entries, totalBytes: total)
    }

    private static func readCentralDirectory(_ handle: FileHandle) throws -> [CentralEntry] {
        let size = try handle.seekToEnd()
        let tailCount = Int(min(size, 65_557))
        try handle.seek(toOffset: size - UInt64(tailCount))
        let tail = try handle.read(upToCount: tailCount) ?? Data()
        guard let eocd = tail.lastRange(ofLE: UInt32(0x06054b50)), eocd + 22 <= tail.count else {
            throw StreamingZIPError.malformedArchive
        }
        guard eocd + 22 + Int(tail.leUInt16(eocd + 20)) == tail.count else { throw StreamingZIPError.malformedArchive }
        let disk = tail.leUInt16(eocd + 4), centralDisk = tail.leUInt16(eocd + 6)
        guard disk == 0, centralDisk == 0,
              tail.leUInt16(eocd + 8) == tail.leUInt16(eocd + 10) else {
            throw StreamingZIPError.malformedArchive
        }
        var count = UInt64(tail.leUInt16(eocd + 10))
        var centralSize = UInt64(tail.leUInt32(eocd + 12))
        var centralOffset = UInt64(tail.leUInt32(eocd + 16))
        let absoluteEOCD = size - UInt64(tailCount) + UInt64(eocd)
        var expectedCentralEnd = absoluteEOCD
        if count == UInt64(UInt16.max) || centralSize == UInt64(UInt32.max) || centralOffset == UInt64(UInt32.max) {
            guard eocd >= 20, tail.leUInt32(eocd - 20) == 0x07064b50,
                  tail.leUInt32(eocd - 16) == 0, tail.leUInt32(eocd - 4) == 1 else {
                throw StreamingZIPError.malformedArchive
            }
            let recordOffset = tail.leUInt64(eocd - 12)
            expectedCentralEnd = recordOffset
            let locatorOffset = size - UInt64(tailCount) + UInt64(eocd - 20)
            let (recordEnd, recordOverflow) = recordOffset.addingReportingOverflow(56)
            guard !recordOverflow, recordEnd == locatorOffset else { throw StreamingZIPError.malformedArchive }
            try handle.seek(toOffset: recordOffset)
            let record = try handle.read(upToCount: 56) ?? Data()
            guard record.count == 56, record.leUInt32(0) == 0x06064b50, record.leUInt64(4) == 44,
                  record.leUInt32(16) == 0, record.leUInt32(20) == 0 else { throw StreamingZIPError.malformedArchive }
            count = record.leUInt64(32); centralSize = record.leUInt64(40); centralOffset = record.leUInt64(48)
        }
        guard centralOffset <= size, centralSize <= size - centralOffset, count <= 1_000_000 else {
            throw StreamingZIPError.malformedArchive
        }
        guard centralOffset + centralSize == expectedCentralEnd else { throw StreamingZIPError.malformedArchive }
        try handle.seek(toOffset: centralOffset)
        let end = centralOffset + centralSize
        var entries: [CentralEntry] = []
        while try handle.offset() < end {
            let fixed = try handle.read(upToCount: 46) ?? Data()
            guard fixed.count == 46, fixed.leUInt32(0) == 0x02014b50 else { throw StreamingZIPError.malformedArchive }
            let flags = fixed.leUInt16(8), method = fixed.leUInt16(10)
            guard flags & 0x0001 == 0,
                  flags & ~UInt16(0x080E) == 0,
                  (method == 8 || flags & 0x0006 == 0),
                  method == 0 || method == 8, fixed.leUInt16(34) == 0 else {
                throw StreamingZIPError.malformedArchive
            }
            let nameLength = Int(fixed.leUInt16(28)), extraLength = Int(fixed.leUInt16(30)), commentLength = Int(fixed.leUInt16(32))
            let rest = try handle.read(upToCount: nameLength + extraLength + commentLength) ?? Data()
            guard rest.count == nameLength + extraLength + commentLength else { throw StreamingZIPError.malformedArchive }
            let nameBytes = rest.prefix(nameLength)
            // 非 ASCII 文件名必须携带 UTF-8 标志位（0x0800）；纯 ASCII 允许兼容 Windows .NET ZipArchive
            if flags & 0x0800 == 0, nameBytes.contains(where: { $0 >= 0x80 }) {
                throw StreamingZIPError.malformedArchive
            }
            guard let name = String(data: nameBytes, encoding: .utf8) else { throw StreamingZIPError.malformedArchive }
            let external = fixed.leUInt32(38)
            let unixMode = UInt16(external >> 16)
            guard unixMode & 0xF000 != 0xA000 else { throw StreamingZIPError.symbolicLink(name) }
            var compressed = UInt64(fixed.leUInt32(20)), uncompressed = UInt64(fixed.leUInt32(24)), offset = UInt64(fixed.leUInt32(42))
            let extra = Data(rest[nameLength..<(nameLength + extraLength)])
            guard extra.hasValidExtraFields else { throw StreamingZIPError.malformedArchive }
            let needsZip64 = compressed == UInt64(UInt32.max) || uncompressed == UInt64(UInt32.max) || offset == UInt64(UInt32.max)
            if needsZip64 {
                guard extra.extraFieldCount(0x0001) == 1, let zip64 = extra.extraField(0x0001) else {
                    throw StreamingZIPError.malformedArchive
                }
                var cursor = 0
                if uncompressed == UInt64(UInt32.max) { guard cursor + 8 <= zip64.count else { throw StreamingZIPError.malformedArchive }; uncompressed = zip64.leUInt64(cursor); cursor += 8 }
                if compressed == UInt64(UInt32.max) { guard cursor + 8 <= zip64.count else { throw StreamingZIPError.malformedArchive }; compressed = zip64.leUInt64(cursor); cursor += 8 }
                if offset == UInt64(UInt32.max) { guard cursor + 8 <= zip64.count else { throw StreamingZIPError.malformedArchive }; offset = zip64.leUInt64(cursor); cursor += 8 }
                guard cursor == zip64.count else { throw StreamingZIPError.malformedArchive }
            } else if extra.extraFieldCount(0x0001) != 0 {
                throw StreamingZIPError.malformedArchive
            }
            let directory = name.hasSuffix("/") || unixMode & 0xF000 == 0x4000
            let (payloadEnd, payloadOverflow) = offset.addingReportingOverflow(compressed)
            guard !payloadOverflow, offset < centralOffset, payloadEnd <= centralOffset else {
                throw StreamingZIPError.malformedArchive
            }
            if directory && (uncompressed != 0 || fixed.leUInt32(16) != 0 || (method == 0 && compressed != 0) || (method == 8 && compressed > 2)) {
                throw StreamingZIPError.malformedArchive
            }
            entries.append(.init(
                name: name, method: method, flags: flags, crc32: fixed.leUInt32(16),
                compressedSize: compressed, uncompressedSize: uncompressed,
                localOffset: offset, dataLimit: centralOffset, isDirectory: directory
            ))
        }
        guard try handle.offset() == end, UInt64(entries.count) == count else { throw StreamingZIPError.malformedArchive }
        return entries
    }

    private static func readLocalHeader(_ handle: FileHandle, entry: CentralEntry) throws -> (dataOffset: UInt64, name: String) {
        try handle.seek(toOffset: entry.localOffset)
        let fixed = try handle.read(upToCount: 30) ?? Data()
        let hasDataDescriptor = (entry.flags & 0x0008) != 0
        let localCRC = fixed.leUInt32(14)
        guard fixed.count == 30, fixed.leUInt32(0) == 0x04034b50,
              fixed.leUInt16(6) == entry.flags, fixed.leUInt16(8) == entry.method,
              (localCRC == entry.crc32 || (hasDataDescriptor && localCRC == 0)) else { throw StreamingZIPError.malformedArchive }
        let nameLength = Int(fixed.leUInt16(26)), extraLength = Int(fixed.leUInt16(28))
        let rest = try handle.read(upToCount: nameLength + extraLength) ?? Data()
        guard rest.count == nameLength + extraLength,
              String(data: rest.prefix(nameLength), encoding: .utf8) == entry.name else { throw StreamingZIPError.malformedArchive }
        var compressed = UInt64(fixed.leUInt32(18)), uncompressed = UInt64(fixed.leUInt32(22))
        let extra = Data(rest[nameLength..<(nameLength + extraLength)])
        guard extra.hasValidExtraFields else { throw StreamingZIPError.malformedArchive }
        let needsZip64 = compressed == UInt64(UInt32.max) || uncompressed == UInt64(UInt32.max)
        if needsZip64 {
            guard extra.extraFieldCount(0x0001) == 1, let zip64 = extra.extraField(0x0001) else {
                throw StreamingZIPError.malformedArchive
            }
            var cursor = 0
            if uncompressed == UInt64(UInt32.max) { guard cursor + 8 <= zip64.count else { throw StreamingZIPError.malformedArchive }; uncompressed = zip64.leUInt64(cursor); cursor += 8 }
            if compressed == UInt64(UInt32.max) { guard cursor + 8 <= zip64.count else { throw StreamingZIPError.malformedArchive }; compressed = zip64.leUInt64(cursor); cursor += 8 }
            guard cursor == zip64.count else { throw StreamingZIPError.malformedArchive }
        } else if extra.extraFieldCount(0x0001) != 0 {
            throw StreamingZIPError.malformedArchive
        }
        guard (compressed == entry.compressedSize && uncompressed == entry.uncompressedSize) ||
              (hasDataDescriptor && compressed == 0 && uncompressed == 0) else { throw StreamingZIPError.malformedArchive }
        let (headerEnd, headerOverflow) = entry.localOffset.addingReportingOverflow(30)
        let (dataOffset, offsetOverflow) = headerEnd.addingReportingOverflow(UInt64(nameLength + extraLength))
        let (dataEnd, dataOverflow) = dataOffset.addingReportingOverflow(entry.compressedSize)
        guard !headerOverflow, !offsetOverflow, !dataOverflow, dataEnd <= entry.dataLimit else {
            throw StreamingZIPError.malformedArchive
        }
        return (dataOffset, entry.name)
    }

    private static func extractEntry(_ entry: CentralEntry, input: FileHandle, output: FileHandle, quotaRemaining: UInt64) throws -> UInt32 {
        if entry.method == 0 {
            guard entry.compressedSize == entry.uncompressedSize else { throw StreamingZIPError.malformedArchive }
            var remaining = entry.compressedSize, crc: UInt32 = 0xffff_ffff
            while remaining > 0 {
                let data = try input.read(upToCount: Int(min(remaining, 256 * 1_024))) ?? Data()
                guard !data.isEmpty else { throw StreamingZIPError.malformedArchive }
                try output.write(contentsOf: data); crc = updateCRC(crc, data); remaining -= UInt64(data.count)
            }
            return crc ^ 0xffff_ffff
        }
        var stream = z_stream()
        guard inflateInit2_(&stream, -MAX_WBITS, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
            throw StreamingZIPError.malformedArchive
        }
        defer { inflateEnd(&stream) }
        var compressedRemaining = entry.compressedSize, produced: UInt64 = 0, crc: UInt32 = 0xffff_ffff, ended = false
        while compressedRemaining > 0 && !ended {
            let chunk = try input.read(upToCount: Int(min(compressedRemaining, 256 * 1_024))) ?? Data()
            guard !chunk.isEmpty else { throw StreamingZIPError.malformedArchive }
            compressedRemaining -= UInt64(chunk.count)
            try chunk.withUnsafeBytes { raw in
                stream.next_in = UnsafeMutablePointer<Bytef>(mutating: raw.bindMemory(to: Bytef.self).baseAddress!)
                stream.avail_in = uInt(chunk.count)
                repeat {
                    var buffer = [UInt8](repeating: 0, count: 256 * 1_024)
                    let bufferCapacity = buffer.count
                    let status = buffer.withUnsafeMutableBytes { out -> Int32 in
                        stream.next_out = out.bindMemory(to: Bytef.self).baseAddress!; stream.avail_out = uInt(bufferCapacity)
                        return inflate(&stream, Z_NO_FLUSH)
                    }
                    guard status == Z_OK || status == Z_STREAM_END else { throw StreamingZIPError.malformedArchive }
                    let count = buffer.count - Int(stream.avail_out)
                    if count > 0 {
                        produced += UInt64(count)
                        guard produced <= entry.uncompressedSize, produced <= quotaRemaining else { throw StreamingZIPError.quotaExceeded }
                        let data = Data(buffer.prefix(count)); try output.write(contentsOf: data); crc = updateCRC(crc, data)
                    }
                    ended = status == Z_STREAM_END
                } while (stream.avail_in > 0 || stream.avail_out == 0) && !ended
            }
        }
        guard ended, compressedRemaining == 0, stream.avail_in == 0,
              produced == entry.uncompressedSize else { throw StreamingZIPError.malformedArchive }
        return crc ^ 0xffff_ffff
    }

    private static func updateCRC(_ initial: UInt32, _ data: Data) -> UInt32 {
        var crc = initial
        for byte in data { crc = table[Int((crc ^ UInt32(byte)) & 0xff)] ^ (crc >> 8) }
        return crc
    }

    private static func checksum(_ url: URL) throws -> UInt32 {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var crc: UInt32 = 0xffff_ffff
        while let data = try handle.read(upToCount: 256 * 1_024), !data.isEmpty {
            for byte in data { crc = table[Int((crc ^ UInt32(byte)) & 0xff)] ^ (crc >> 8) }
        }
        return crc ^ 0xffff_ffff
    }

    private static func streamFile(_ url: URL, expected: Entry, to output: FileHandle, quotaBytes: Int64) throws {
        let before = try url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        guard UInt64(before.fileSize ?? 0) == expected.size, before.contentModificationDate == expected.modification else {
            throw StreamingZIPError.sourceChanged(url.path)
        }
        let input = try FileHandle(forReadingFrom: url)
        defer { try? input.close() }
        var copied: UInt64 = 0
        var crc: UInt32 = 0xffff_ffff
        while let data = try input.read(upToCount: 256 * 1_024), !data.isEmpty {
            copied += UInt64(data.count)
            guard Int64(copied) <= quotaBytes else { throw StreamingZIPError.quotaExceeded }
            crc = updateCRC(crc, data)
            try output.write(contentsOf: data)
        }
        let after = try url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        guard copied == expected.size, crc ^ 0xffff_ffff == expected.crc32,
              after.contentModificationDate == expected.modification else {
            throw StreamingZIPError.sourceChanged(url.path)
        }
    }

    private static func streamDeflatedFile(
        _ url: URL, expected: Entry, to output: FileHandle, quotaBytes: Int64
    ) throws {
        let start = try output.offset()
        let written = try deflateFile(url, expectedSize: expected.size, modification: expected.modification) { data in
            let current = try output.offset()
            guard current <= UInt64(quotaBytes), UInt64(data.count) <= UInt64(quotaBytes) - current else {
                throw StreamingZIPError.quotaExceeded
            }
            try output.write(contentsOf: data)
        }
        guard written.byteCount == expected.compressedSize, written.crc32 == expected.crc32,
              try output.offset() - start == expected.compressedSize else {
            throw StreamingZIPError.sourceChanged(url.path)
        }
    }

    private static func deflateFile(
        _ url: URL,
        expectedSize: UInt64,
        modification: Date?,
        sink: (Data) throws -> Void
    ) throws -> (byteCount: UInt64, crc32: UInt32) {
        let before = try url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        guard UInt64(before.fileSize ?? 0) == expectedSize, before.contentModificationDate == modification else {
            throw StreamingZIPError.sourceChanged(url.path)
        }
        let input = try FileHandle(forReadingFrom: url)
        defer { try? input.close() }
        var stream = z_stream()
        guard deflateInit2_(
            &stream, Z_DEFAULT_COMPRESSION, Z_DEFLATED, -MAX_WBITS, 8, Z_DEFAULT_STRATEGY,
            ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)
        ) == Z_OK else { throw StreamingZIPError.malformedArchive }
        defer { deflateEnd(&stream) }
        var consumed: UInt64 = 0
        var produced: UInt64 = 0
        var crc: UInt32 = 0xffff_ffff

        while let chunk = try input.read(upToCount: 256 * 1_024), !chunk.isEmpty {
            consumed += UInt64(chunk.count)
            guard consumed <= expectedSize else { throw StreamingZIPError.sourceChanged(url.path) }
            crc = updateCRC(crc, chunk)
            try chunk.withUnsafeBytes { raw in
                stream.next_in = UnsafeMutablePointer<Bytef>(mutating: raw.bindMemory(to: Bytef.self).baseAddress!)
                stream.avail_in = uInt(chunk.count)
                repeat {
                    let data = try deflateStep(stream: &stream, flush: Z_NO_FLUSH)
                    let (next, overflow) = produced.addingReportingOverflow(UInt64(data.count))
                    guard !overflow else { throw StreamingZIPError.quotaExceeded }
                    produced = next
                    if !data.isEmpty { try sink(data) }
                } while stream.avail_in > 0 || stream.avail_out == 0
            }
        }
        guard consumed == expectedSize else { throw StreamingZIPError.sourceChanged(url.path) }
        while true {
            let (data, status) = try deflateFinalStep(stream: &stream)
            let (next, overflow) = produced.addingReportingOverflow(UInt64(data.count))
            guard !overflow else { throw StreamingZIPError.quotaExceeded }
            produced = next
            if !data.isEmpty { try sink(data) }
            if status == Z_STREAM_END { break }
        }
        let after = try url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        guard UInt64(after.fileSize ?? 0) == expectedSize, after.contentModificationDate == modification else {
            throw StreamingZIPError.sourceChanged(url.path)
        }
        return (produced, crc ^ 0xffff_ffff)
    }

    private static func deflateStep(stream: inout z_stream, flush: Int32) throws -> Data {
        var buffer = [UInt8](repeating: 0, count: 256 * 1_024)
        let capacity = buffer.count
        let status = buffer.withUnsafeMutableBytes { raw -> Int32 in
            stream.next_out = raw.bindMemory(to: Bytef.self).baseAddress!
            stream.avail_out = uInt(capacity)
            return deflate(&stream, flush)
        }
        guard status == Z_OK || (status == Z_BUF_ERROR && stream.avail_in == 0) else {
            throw StreamingZIPError.malformedArchive
        }
        return Data(buffer.prefix(capacity - Int(stream.avail_out)))
    }

    private static func deflateFinalStep(stream: inout z_stream) throws -> (Data, Int32) {
        var buffer = [UInt8](repeating: 0, count: 256 * 1_024)
        let capacity = buffer.count
        let status = buffer.withUnsafeMutableBytes { raw -> Int32 in
            stream.next_out = raw.bindMemory(to: Bytef.self).baseAddress!
            stream.avail_out = uInt(capacity)
            return deflate(&stream, Z_FINISH)
        }
        guard status == Z_OK || status == Z_STREAM_END else { throw StreamingZIPError.malformedArchive }
        return (Data(buffer.prefix(capacity - Int(stream.avail_out))), status)
    }

    private static func shouldDeflate(_ url: URL) -> Bool {
        !storedExtensions.contains(url.pathExtension.lowercased())
    }

    private static let storedExtensions: Set<String> = [
        "7z", "aac", "apk", "avi", "bz2", "dmg", "flac", "gif", "gz", "heic", "heif",
        "jpeg", "jpg", "m4a", "m4v", "mkv", "mov", "mp3", "mp4", "pdf", "pkg", "png",
        "rar", "tgz", "webm", "webp", "xz", "zip", "zst"
    ]

    private static func preflight(entries: [Entry], destination: URL, quotaBytes: Int64) throws {
        guard entries.count <= 1_000_000 else { throw StreamingZIPError.quotaExceeded }
        var estimate: UInt64 = 98 // ZIP64 end records upper bound.
        for entry in entries {
            let nameBytes = UInt64(entry.name.utf8.count)
            guard nameBytes <= UInt64(UInt16.max) else { throw StreamingZIPError.unsafePath(entry.name) }
            // local(30 + ZIP64 extra max 20) + central(46 + ZIP64 extra max 28) + name twice + payload
            for value in [UInt64(124), nameBytes, nameBytes, entry.compressedSize] {
                let (next, overflow) = estimate.addingReportingOverflow(value)
                guard !overflow else { throw StreamingZIPError.quotaExceeded }
                estimate = next
            }
        }
        guard estimate <= UInt64(quotaBytes) else { throw StreamingZIPError.quotaExceeded }
        let parent = destination.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let available = (try? parent.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
            .volumeAvailableCapacityForImportantUsage ?? 0
        guard available >= Int64(estimate) else { throw StreamingZIPError.quotaExceeded }
    }

    private static func writeLocalHeader(_ entry: Entry, to file: FileHandle) throws {
        let name = Data(entry.name.utf8)
        guard name.count <= Int(UInt16.max) else { throw StreamingZIPError.unsafePath(entry.name) }
        let uncompressed64 = entry.size > UInt64(UInt32.max)
        let compressed64 = entry.compressedSize > UInt64(UInt32.max)
        let needs64 = uncompressed64 || compressed64
        var extra = Data()
        if needs64 {
            var values = Data()
            if uncompressed64 { values.appendLE(entry.size) }
            if compressed64 { values.appendLE(entry.compressedSize) }
            extra.appendLE(UInt16(0x0001)); extra.appendLE(UInt16(values.count)); extra.append(values)
        }
        var data = Data(); data.appendLE(UInt32(0x04034b50)); data.appendLE(UInt16(needs64 ? 45 : 20))
        data.appendLE(UInt16(0x0800)); data.appendLE(entry.method); data.appendLE(UInt16(0)); data.appendLE(UInt16(0))
        data.appendLE(entry.crc32)
        data.appendLE(compressed64 ? UInt32.max : UInt32(entry.compressedSize))
        data.appendLE(uncompressed64 ? UInt32.max : UInt32(entry.size))
        data.appendLE(UInt16(name.count)); data.appendLE(UInt16(extra.count)); data.append(name); data.append(extra)
        try file.write(contentsOf: data)
    }

    private static func writeCentralHeader(_ entry: Entry, to file: FileHandle) throws {
        let name = Data(entry.name.utf8)
        guard name.count <= Int(UInt16.max) else { throw StreamingZIPError.unsafePath(entry.name) }
        let needsUncompressed64 = entry.size > UInt64(UInt32.max)
        let needsCompressed64 = entry.compressedSize > UInt64(UInt32.max)
        let needsOffset64 = entry.offset > UInt64(UInt32.max)
        var body = Data()
        if needsUncompressed64 { body.appendLE(entry.size) }
        if needsCompressed64 { body.appendLE(entry.compressedSize) }
        if needsOffset64 { body.appendLE(entry.offset) }
        var extra = Data()
        if !body.isEmpty { extra.appendLE(UInt16(0x0001)); extra.appendLE(UInt16(body.count)); extra.append(body) }
        let needs64 = needsUncompressed64 || needsCompressed64 || needsOffset64
        var data = Data(); data.appendLE(UInt32(0x02014b50)); data.appendLE(UInt16(45)); data.appendLE(UInt16(needs64 ? 45 : 20))
        data.appendLE(UInt16(0x0800)); data.appendLE(entry.method); data.appendLE(UInt16(0)); data.appendLE(UInt16(0)); data.appendLE(entry.crc32)
        data.appendLE(needsCompressed64 ? UInt32.max : UInt32(entry.compressedSize))
        data.appendLE(needsUncompressed64 ? UInt32.max : UInt32(entry.size))
        data.appendLE(UInt16(name.count)); data.appendLE(UInt16(extra.count)); data.appendLE(UInt16(0)); data.appendLE(UInt16(0)); data.appendLE(UInt16(0))
        data.appendLE(entry.isDirectory ? UInt32(0x10) : UInt32(0)); data.appendLE(needsOffset64 ? UInt32.max : UInt32(entry.offset))
        data.append(name); data.append(extra); try file.write(contentsOf: data)
    }

    private static func writeEndRecords(count: Int, centralOffset: UInt64, centralSize: UInt64, to file: FileHandle) throws {
        let zip64 = count > Int(UInt16.max) || centralOffset > UInt64(UInt32.max) || centralSize > UInt64(UInt32.max)
        if zip64 {
            let recordOffset = try file.offset()
            var record = Data(); record.appendLE(UInt32(0x06064b50)); record.appendLE(UInt64(44)); record.appendLE(UInt16(45)); record.appendLE(UInt16(45))
            record.appendLE(UInt32(0)); record.appendLE(UInt32(0)); record.appendLE(UInt64(count)); record.appendLE(UInt64(count))
            record.appendLE(centralSize); record.appendLE(centralOffset); try file.write(contentsOf: record)
            var locator = Data(); locator.appendLE(UInt32(0x07064b50)); locator.appendLE(UInt32(0)); locator.appendLE(recordOffset); locator.appendLE(UInt32(1))
            try file.write(contentsOf: locator)
        }
        var end = Data(); end.appendLE(UInt32(0x06054b50)); end.appendLE(UInt16(0)); end.appendLE(UInt16(0))
        end.appendLE(zip64 ? UInt16.max : UInt16(count)); end.appendLE(zip64 ? UInt16.max : UInt16(count))
        end.appendLE(zip64 ? UInt32.max : UInt32(centralSize)); end.appendLE(zip64 ? UInt32.max : UInt32(centralOffset)); end.appendLE(UInt16(0))
        try file.write(contentsOf: end)
    }

    private static let table: [UInt32] = (0..<256).map { value in
        var crc = UInt32(value)
        for _ in 0..<8 { crc = (crc & 1) == 1 ? 0xedb8_8320 ^ (crc >> 1) : crc >> 1 }
        return crc
    }
}

private extension Data {
    mutating func appendLE<T: FixedWidthInteger>(_ value: T) {
        var little = value.littleEndian
        Swift.withUnsafeBytes(of: &little) { append(contentsOf: $0) }
    }

    func leUInt16(_ offset: Int) -> UInt16 {
        UInt16(self[startIndex + offset]) | UInt16(self[startIndex + offset + 1]) << 8
    }

    func leUInt32(_ offset: Int) -> UInt32 {
        UInt32(leUInt16(offset)) | UInt32(leUInt16(offset + 2)) << 16
    }

    func leUInt64(_ offset: Int) -> UInt64 {
        UInt64(leUInt32(offset)) | UInt64(leUInt32(offset + 4)) << 32
    }

    func lastRange(ofLE value: UInt32) -> Int? {
        var bytes = Data(); bytes.appendLE(value)
        guard count >= bytes.count else { return nil }
        for offset in stride(from: count - bytes.count, through: 0, by: -1) where self[offset..<(offset + bytes.count)].elementsEqual(bytes) {
            return offset
        }
        return nil
    }

    func extraField(_ identifier: UInt16) -> Data? {
        var cursor = 0
        while cursor + 4 <= count {
            let type = leUInt16(cursor), length = Int(leUInt16(cursor + 2)); cursor += 4
            guard cursor + length <= count else { return nil }
            if type == identifier { return Data(self[cursor..<(cursor + length)]) }
            cursor += length
        }
        return nil
    }

    var hasValidExtraFields: Bool {
        var cursor = 0
        while cursor < count {
            guard cursor + 4 <= count else { return false }
            let length = Int(leUInt16(cursor + 2))
            cursor += 4
            guard cursor + length <= count else { return false }
            cursor += length
        }
        return cursor == count
    }

    func extraFieldCount(_ identifier: UInt16) -> Int {
        var cursor = 0
        var matches = 0
        while cursor + 4 <= count {
            let type = leUInt16(cursor), length = Int(leUInt16(cursor + 2))
            cursor += 4
            guard cursor + length <= count else { return .max }
            if type == identifier { matches += 1 }
            cursor += length
        }
        return cursor == count ? matches : .max
    }
}
