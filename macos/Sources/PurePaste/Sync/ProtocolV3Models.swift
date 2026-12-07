import Foundation

public enum ProtocolV3Error: LocalizedError, Sendable {
    case unsupportedProtocol
    case invalidRecord(String)
    case payloadTooLarge
    case protocolFailure(code: String, message: String)

    public var errorDescription: String? {
        switch self {
        case .unsupportedProtocol: "对端或服务端协议版本不兼容，请全部升级到 Protocol Suite v3"
        case .invalidRecord(let field): "协议字段无效：\(field)"
        case .payloadTooLarge: "条目超过 1 MiB 同步快照上限"
        case .protocolFailure(_, let message): message
        }
    }
}

public enum ProtocolV3 {
    public static let protocolVersion = 3
    public static let cryptoProfile = 1
    public static let envelopeVersion = 1
    public static let snapshotPlaintextLimit = 1_048_576
    public static let maxTextFieldBytes = 524_288
    public static let inlineBlobLimit = 512 * 1024
    public static let lanBundleMaxBlobBytes = 2 * 1024 * 1024
    public static let blobChunkBytes = 4 * 1024 * 1024
    public static let syncBatchCount = 100
    public static let syncBundleContentType = "application/vnd.purepaste.sync-bundle-v3"

    public static func protocolError(code: String, message: String) -> Data {
        let obj: [String: Any] = [
            "protocol_version": protocolVersion,
            "error": ["code": code, "message": message]
        ]
        return (try? JSONSerialization.data(withJSONObject: obj)) ?? Data()
    }

    public static func compressRanges(_ indices: [Int]) -> String {
        guard !indices.isEmpty else { return "" }
        let sorted = Set(indices).sorted()
        var parts: [String] = []
        var start = sorted[0]
        var prev = sorted[0]
        for idx in sorted.dropFirst() {
            if idx == prev + 1 {
                prev = idx
                continue
            }
            parts.append(start == prev ? "\(start)" : "\(start)-\(prev)")
            start = idx
            prev = idx
        }
        parts.append(start == prev ? "\(start)" : "\(start)-\(prev)")
        return parts.joined(separator: ",")
    }

    public static func parseRanges(_ header: String) -> Set<Int> {
        var result = Set<Int>()
        for token in header.split(separator: ",") {
            let trimmed = token.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { continue }
            if let dash = trimmed.firstIndex(of: "-") {
                if let lo = Int(trimmed[..<dash]), let hi = Int(trimmed[trimmed.index(after: dash)...]), lo <= hi {
                    for i in lo...hi { result.insert(i) }
                }
            } else if let idx = Int(trimmed) {
                result.insert(idx)
            }
        }
        return result
    }
}

public extension JSONEncoder {
    static var protocolV3: JSONEncoder {
        let enc = JSONEncoder()
        enc.outputFormatting = [.withoutEscapingSlashes]
        return enc
    }
}

public extension JSONDecoder {
    static var protocolV3: JSONDecoder { JSONDecoder() }
}

// MARK: - 7 字段 CRDT 向量与纯函数合并引擎

public struct CRDTVersion: Codable, Sendable, Equatable, Hashable, Comparable {
    public var seq: Int64
    public var deviceId: String

    public init(seq: Int64 = 0, deviceId: String = "") {
        self.seq = seq
        self.deviceId = deviceId
    }

    enum CodingKeys: String, CodingKey {
        case seq
        case deviceId = "device_id"
    }

    public static func < (lhs: CRDTVersion, rhs: CRDTVersion) -> Bool {
        if lhs.seq != rhs.seq { return lhs.seq < rhs.seq }
        return lhs.deviceId.utf8.lexicographicallyPrecedes(rhs.deviceId.utf8)
    }
}

public struct CRDTItemVersions: Codable, Sendable, Equatable {
    public var content: CRDTVersion
    public var presence: CRDTVersion
    public var favorite: CRDTVersion
    public var pinned: CRDTVersion
    public var note: CRDTVersion
    public var groupRef: CRDTVersion
    public var sensitive: CRDTVersion

    public init(
        content: CRDTVersion = .init(),
        presence: CRDTVersion = .init(),
        favorite: CRDTVersion = .init(),
        pinned: CRDTVersion = .init(),
        note: CRDTVersion = .init(),
        groupRef: CRDTVersion = .init(),
        sensitive: CRDTVersion = .init()
    ) {
        self.content = content
        self.presence = presence
        self.favorite = favorite
        self.pinned = pinned
        self.note = note
        self.groupRef = groupRef
        self.sensitive = sensitive
    }

    public init(all version: CRDTVersion) {
        self.content = version
        self.presence = version
        self.favorite = version
        self.pinned = version
        self.note = version
        self.groupRef = version
        self.sensitive = version
    }

    public var maxSeq: Int64 {
        max(content.seq, max(presence.seq, max(favorite.seq, max(pinned.seq, max(note.seq, max(groupRef.seq, sensitive.seq))))))
    }

    enum CodingKeys: String, CodingKey {
        case content, presence, favorite, pinned, note
        case groupRef = "group_ref"
        case sensitive
    }
}

public struct CRDTGroupVersions: Codable, Sendable, Equatable {
    public var content: CRDTVersion
    public var presence: CRDTVersion

    public init(content: CRDTVersion = .init(), presence: CRDTVersion = .init()) {
        self.content = content
        self.presence = presence
    }

    public var maxSeq: Int64 { max(content.seq, presence.seq) }
}

// MARK: - 明文快照载荷（payload_version = 3）

public struct SnapshotSourceApp: Codable, Sendable, Equatable {
    public var id: String
    public var name: String
    public var platform: String
    public var iconHash: String?
    public var accentStart: String
    public var accentEnd: String

    enum CodingKeys: String, CodingKey {
        case id, name, platform
        case iconHash = "icon_hash"
        case accentStart = "accent_start"
        case accentEnd = "accent_end"
    }
}

public struct SnapshotBlobDescriptor: Codable, Sendable, Equatable, Hashable {
    public var blobId: String
    public var role: String // "image" | "file" | "source_icon"
    public var optional: Bool
    public var plaintextSHA256: String
    public var plaintextBytes: Int64
    public var ciphertextBytes: Int64
    public var chunkSize: Int
    public var chunkCount: Int
    public var isZip: Bool
    public var fileName: String?

    enum CodingKeys: String, CodingKey {
        case blobId = "blob_id"
        case role, optional
        case plaintextSHA256 = "plaintext_sha256"
        case plaintextBytes = "plaintext_bytes"
        case ciphertextBytes = "ciphertext_bytes"
        case chunkSize = "chunk_size"
        case chunkCount = "chunk_count"
        case isZip = "is_zip"
        case fileName = "file_name"
    }
}

public struct SnapshotItemBody: Codable, Sendable, Equatable {
    public var kind: String
    public var subKind: String?
    public var groupId: String?
    public var sourceApp: SnapshotSourceApp?
    public var contentDeviceId: String
    public var contentDeviceName: String
    public var updatedByDeviceId: String
    public var content: String
    public var searchText: String?
    public var richContent: String?
    public var contentHash: String
    public var summary: String
    public var textCharCount: Int
    public var fileTypes: String?
    public var sizeBytes: Int64
    public var width: Int?
    public var height: Int?
    public var useCount: Int
    public var isFavorite: Bool
    public var isPinned: Bool
    public var isSensitive: Bool
    public var note: String?
    public var platform: String
    public var createdAt: String
    public var updatedAt: String
    public var metaUpdatedAt: String

    enum CodingKeys: String, CodingKey {
        case kind
        case subKind = "sub_kind"
        case groupId = "group_id"
        case sourceApp = "source_app"
        case contentDeviceId = "content_device_id"
        case contentDeviceName = "content_device_name"
        case updatedByDeviceId = "updated_by_device_id"
        case content
        case searchText = "search_text"
        case richContent = "rich_content"
        case contentHash = "content_hash"
        case summary
        case textCharCount = "text_char_count"
        case fileTypes = "file_types"
        case sizeBytes = "size_bytes"
        case width, height
        case useCount = "use_count"
        case isFavorite = "is_favorite"
        case isPinned = "is_pinned"
        case isSensitive = "is_sensitive"
        case note, platform
        case createdAt = "created_at"
        case updatedAt = "updated_at"
        case metaUpdatedAt = "meta_updated_at"
    }
}

public struct SnapshotGroupBody: Codable, Sendable, Equatable {
    public var id: String
    public var name: String
    public var icon: String
    public var isHidden: Bool
    public var sortOrder: Int
    public var createdAt: String
    public var updatedAt: String

    enum CodingKeys: String, CodingKey {
        case id, name, icon
        case isHidden = "is_hidden"
        case sortOrder = "sort_order"
        case createdAt = "created_at"
        case updatedAt = "updated_at"
    }
}

public struct ItemSnapshotPayload: Codable, Sendable, Equatable {
    public var payloadVersion: Int = 3
    public var entityKind: String = "item"
    public var syncKey: String
    public var isPresent: Bool
    public var versions: CRDTItemVersions
    public var item: SnapshotItemBody?
    public var blobs: [SnapshotBlobDescriptor]

    enum CodingKeys: String, CodingKey {
        case payloadVersion = "payload_version"
        case entityKind = "entity_kind"
        case syncKey = "sync_key"
        case isPresent = "is_present"
        case versions, item, blobs
    }
}

public struct GroupSnapshotPayload: Codable, Sendable, Equatable {
    public var payloadVersion: Int = 3
    public var entityKind: String = "group"
    public var syncKey: String
    public var isPresent: Bool
    public var versions: CRDTGroupVersions
    public var group: SnapshotGroupBody?

    enum CodingKeys: String, CodingKey {
        case payloadVersion = "payload_version"
        case entityKind = "entity_kind"
        case syncKey = "sync_key"
        case isPresent = "is_present"
        case versions, group
    }
}

public struct SnapshotSpaceBody: Codable, Sendable, Equatable {
    public var spaceId: String
    public var name: String
    public var updatedAt: String

    enum CodingKeys: String, CodingKey {
        case spaceId = "space_id"
        case name
        case updatedAt = "updated_at"
    }
}

public struct SpaceSnapshotPayload: Codable, Sendable, Equatable {
    public var payloadVersion: Int = 3
    public var entityKind: String = "space"
    public var syncKey: String
    public var isPresent: Bool = true
    public var versions: CRDTGroupVersions
    public var space: SnapshotSpaceBody
    public var blobs: [SnapshotBlobDescriptor] = []

    enum CodingKeys: String, CodingKey {
        case payloadVersion = "payload_version"
        case entityKind = "entity_kind"
        case syncKey = "sync_key"
        case isPresent = "is_present"
        case versions, space, blobs
    }
}

// MARK: - 7 字段 CRDT 纯函数合并

public enum CRDTMerge {
    public static func mergeBool(
        localValue: Bool, localVer: CRDTVersion,
        remoteValue: Bool, remoteVer: CRDTVersion
    ) -> (Bool, CRDTVersion) {
        if remoteVer > localVer { return (remoteValue, remoteVer) }
        if localVer > remoteVer { return (localValue, localVer) }
        return (localValue || remoteValue, localVer)
    }

    public static func mergePresence(
        localPresent: Bool, localVer: CRDTVersion,
        remotePresent: Bool, remoteVer: CRDTVersion
    ) -> (Bool, CRDTVersion) {
        if remoteVer > localVer { return (remotePresent, remoteVer) }
        if localVer > remoteVer { return (localPresent, localVer) }
        // 精确平局时墓碑（false）胜出
        return (localPresent && remotePresent, localVer)
    }

    public static func mergeOptionalString(
        localValue: String?, localVer: CRDTVersion,
        remoteValue: String?, remoteVer: CRDTVersion
    ) -> (String?, CRDTVersion) {
        if remoteVer > localVer { return (remoteValue, remoteVer) }
        if localVer > remoteVer { return (localValue, localVer) }
        switch (localValue, remoteValue) {
        case (nil, nil): return (nil, localVer)
        case (let l?, nil): return (l, localVer)
        case (nil, let r?): return (r, remoteVer)
        case (let l?, let r?):
            return l.utf8.lexicographicallyPrecedes(r.utf8) ? (r, remoteVer) : (l, localVer)
        }
    }

    public static func mergeItemSnapshots(local: ItemSnapshotPayload, remote: ItemSnapshotPayload) -> ItemSnapshotPayload {
        let (present, presenceVer) = mergePresence(
            localPresent: local.isPresent, localVer: local.versions.presence,
            remotePresent: remote.isPresent, remoteVer: remote.versions.presence
        )
        let mergedFav = mergeBool(
            localValue: local.item?.isFavorite ?? false, localVer: local.versions.favorite,
            remoteValue: remote.item?.isFavorite ?? false, remoteVer: remote.versions.favorite
        )
        let mergedPin = mergeBool(
            localValue: local.item?.isPinned ?? false, localVer: local.versions.pinned,
            remoteValue: remote.item?.isPinned ?? false, remoteVer: remote.versions.pinned
        )
        let mergedNote = mergeOptionalString(
            localValue: local.item?.note, localVer: local.versions.note,
            remoteValue: remote.item?.note, remoteVer: remote.versions.note
        )
        let mergedGroup = mergeOptionalString(
            localValue: local.item?.groupId, localVer: local.versions.groupRef,
            remoteValue: remote.item?.groupId, remoteVer: remote.versions.groupRef
        )
        let mergedSens = mergeBool(
            localValue: local.item?.isSensitive ?? false, localVer: local.versions.sensitive,
            remoteValue: remote.item?.isSensitive ?? false, remoteVer: remote.versions.sensitive
        )

        let maxContentVer = max(local.versions.content, remote.versions.content)
        let versions = CRDTItemVersions(
            content: maxContentVer,
            presence: presenceVer,
            favorite: mergedFav.1,
            pinned: mergedPin.1,
            note: mergedNote.1,
            groupRef: mergedGroup.1,
            sensitive: mergedSens.1
        )

        if !present {
            return ItemSnapshotPayload(
                syncKey: local.syncKey,
                isPresent: false,
                versions: versions,
                item: nil,
                blobs: []
            )
        }

        // 选择基础内容（含 HTML/RTF 与纯文本无损可交换合并）
        let mergedBody: SnapshotItemBody?
        switch (local.item, remote.item) {
        case (let l?, nil):
            mergedBody = l
        case (nil, let r?):
            mergedBody = r
        case (let l?, let r?):
            var chosen: SnapshotItemBody
            if l.kind == "text" && r.kind == "text" {
                let lHasRich = (l.subKind == "html" || l.subKind == "rtf") && !(l.richContent?.isEmpty ?? true)
                let rHasRich = (r.subKind == "html" || r.subKind == "rtf") && !(r.richContent?.isEmpty ?? true)
                if lHasRich && !rHasRich {
                    chosen = l
                } else if !lHasRich && rHasRich {
                    chosen = r
                } else if remote.versions.content > local.versions.content {
                    chosen = r
                } else if local.versions.content > remote.versions.content {
                    chosen = l
                } else {
                    let lKey = "\(l.subKind ?? "")|\(l.richContent ?? "")"
                    let rKey = "\(r.subKind ?? "")|\(r.richContent ?? "")"
                    chosen = lKey.utf8.lexicographicallyPrecedes(rKey.utf8) ? r : l
                }
            } else {
                chosen = remote.versions.content > local.versions.content ? r : l
            }

            // 时间、使用次数与原始设备归属的可交换规则
            chosen.createdAt = min(l.createdAt, r.createdAt)
            chosen.updatedAt = max(l.updatedAt, r.updatedAt)
            chosen.metaUpdatedAt = max(l.metaUpdatedAt, r.metaUpdatedAt)
            chosen.useCount = max(l.useCount, r.useCount)
            let originFromLocal: Bool
            if l.createdAt != r.createdAt {
                originFromLocal = l.createdAt < r.createdAt
            } else {
                originFromLocal = l.contentDeviceId.utf8.lexicographicallyPrecedes(r.contentDeviceId.utf8) || l.contentDeviceId == r.contentDeviceId
            }
            let originSide = originFromLocal ? l : r
            chosen.contentDeviceId = originSide.contentDeviceId
            chosen.contentDeviceName = originSide.contentDeviceName
            chosen.platform = originSide.platform
            chosen.sourceApp = originSide.sourceApp ?? (originFromLocal ? r.sourceApp : l.sourceApp)
            mergedBody = chosen
        case (nil, nil):
            mergedBody = nil
        }

        var finalBody = mergedBody
        finalBody?.isFavorite = mergedFav.0
        finalBody?.isPinned = mergedPin.0
        finalBody?.note = mergedNote.0
        finalBody?.groupId = mergedGroup.0
        finalBody?.isSensitive = mergedSens.0

        var blobMap: [String: SnapshotBlobDescriptor] = [:]
        for b in local.blobs { blobMap[b.blobId] = b }
        for b in remote.blobs where blobMap[b.blobId] == nil { blobMap[b.blobId] = b }

        return ItemSnapshotPayload(
            syncKey: local.syncKey,
            isPresent: true,
            versions: versions,
            item: finalBody,
            blobs: Array(blobMap.values).sorted { $0.blobId < $1.blobId }
        )
    }

    public static func resurrectTombstone(
        syncKey: String,
        newItem: SnapshotItemBody,
        newBlobs: [SnapshotBlobDescriptor],
        nextLamportSeq: Int64,
        localDeviceId: String
    ) -> ItemSnapshotPayload {
        let ver = CRDTVersion(seq: nextLamportSeq, deviceId: localDeviceId)
        var cleanItem = newItem
        cleanItem.isFavorite = false
        cleanItem.isPinned = false
        cleanItem.note = nil
        cleanItem.groupId = nil
        return ItemSnapshotPayload(
            syncKey: syncKey,
            isPresent: true,
            versions: CRDTItemVersions(all: ver),
            item: cleanItem,
            blobs: newBlobs
        )
    }
}

// MARK: - 三元滑动拉取窗口状态机

public struct SyncWindowCursor: Sendable, Equatable {
    public var syncedSeq: Int64
    public var windowHigh: Int64
    public var catchupBefore: Int64?

    public init(syncedSeq: Int64 = 0, windowHigh: Int64 = 0, catchupBefore: Int64? = nil) {
        self.syncedSeq = syncedSeq
        self.windowHigh = windowHigh
        self.catchupBefore = catchupBefore
    }

    public mutating func applyPullResponse(
        preWriteLatestSeq: Int64,
        prunedThroughSeq: Int64,
        hasMore: Bool,
        nextBeforeSeq: Int64?,
        latestSeq: Int64 = 0
    ) {
        if prunedThroughSeq > syncedSeq {
            syncedSeq = prunedThroughSeq
        }
        if catchupBefore == nil {
            windowHigh = max(syncedSeq, preWriteLatestSeq)
        } else if windowHigh < syncedSeq {
            windowHigh = syncedSeq
        }
        if hasMore, let next = nextBeforeSeq, next > syncedSeq {
            catchupBefore = next
        } else {
            // 仅当 windowHigh >= preWriteLatestSeq（无并发他端写入落在窗口外）时才可连同本次自推 latestSeq 一起推进，严禁跳号丢数据
            let targetSeq = windowHigh >= preWriteLatestSeq ? max(windowHigh, latestSeq) : windowHigh
            syncedSeq = max(syncedSeq, targetSeq)
            windowHigh = syncedSeq
            catchupBefore = nil
        }
    }

    /// 返回是否需要立刻发 POST /v3/sync 补洞。
    @discardableResult
    public mutating func applyWSInlineChange(
        cursorFromSeq: Int64,
        latestSeq: Int64,
        prunedThroughSeq: Int64,
        maxInlineSeq: Int64?
    ) -> Bool {
        if prunedThroughSeq > syncedSeq {
            return true
        }
        if catchupBefore == nil,
           cursorFromSeq <= syncedSeq,
           let maxIn = maxInlineSeq,
           maxIn == latestSeq {
            syncedSeq = max(syncedSeq, latestSeq)
            windowHigh = syncedSeq
            return false
        }
        return latestSeq > max(syncedSeq, windowHigh)
    }
}

// MARK: - 两段纯函数卡片状态投影（四端强一致）

public struct CardStatusInput: Sendable, Equatable {
    public var channelEnabled: Bool
    public var isEligible: Bool
    public var hasOnlinePeer: Bool
    public var prepState: String
    public var prepError: String?
    public var origin: String
    public var hasRequiredBlob: Bool
    public var localAvailable: Bool
    public var localState: String
    public var cloudBlobPolicy: String
    public var cloudBlobAvailable: Bool
    public var pushedUpToDate: Bool
    public var confirmedContent: String // none | metadata | complete
    public var allOnlinePeersComplete: Bool
    public var anyPeerError: String?
    public var activeTransferDirection: String? // nil | "upload" | "download"
    public var activeTransferProgress: Double?

    public init(
        channelEnabled: Bool,
        isEligible: Bool,
        hasOnlinePeer: Bool,
        prepState: String = "ready",
        prepError: String? = nil,
        origin: String = "local",
        hasRequiredBlob: Bool = false,
        localAvailable: Bool = true,
        localState: String = "managed",
        cloudBlobPolicy: String = "auto",
        cloudBlobAvailable: Bool = false,
        pushedUpToDate: Bool = true,
        confirmedContent: String = "none",
        allOnlinePeersComplete: Bool = true,
        anyPeerError: String? = nil,
        activeTransferDirection: String? = nil,
        activeTransferProgress: Double? = nil
    ) {
        self.channelEnabled = channelEnabled
        self.isEligible = isEligible
        self.hasOnlinePeer = hasOnlinePeer
        self.prepState = prepState
        self.prepError = prepError
        self.origin = origin
        self.hasRequiredBlob = hasRequiredBlob
        self.localAvailable = localAvailable
        self.localState = localState
        self.cloudBlobPolicy = cloudBlobPolicy
        self.cloudBlobAvailable = cloudBlobAvailable
        self.pushedUpToDate = pushedUpToDate
        self.confirmedContent = confirmedContent
        self.allOnlinePeersComplete = allOnlinePeersComplete
        self.anyPeerError = anyPeerError
        self.activeTransferDirection = activeTransferDirection
        self.activeTransferProgress = activeTransferProgress
    }
}

public enum CardSyncStatus: String, Sendable, Equatable {
    case idle, queued, metadata, partial, complete, syncing, error
}

public enum CardSyncAction: String, Sendable, Equatable {
    case none, upload, download, retry
}

public struct CardStatusOutput: Sendable, Equatable {
    public let status: CardSyncStatus
    public let action: CardSyncAction
    public let tooltip: String
}

public enum CardStatusProjection {
    public static func projectLAN(_ input: CardStatusInput) -> CardStatusOutput {
        guard input.channelEnabled, input.isEligible else {
            return .init(status: .idle, action: .none, tooltip: input.channelEnabled ? "局域网：不参与同步" : "局域网：未开启")
        }
        if let err = input.prepError, !err.isEmpty {
            return .init(status: .error, action: .retry, tooltip: "局域网：准备失败（\(err)），点击重试")
        }
        // Stage 2: 实时活跃传输覆盖
        if let dir = input.activeTransferDirection {
            let pct = Int(((input.activeTransferProgress ?? 0) * 100).rounded())
            return .init(status: .syncing, action: .none, tooltip: dir == "upload" ? "局域网：正在发送 (\(pct)%)" : "局域网：正在接收 (\(pct)%)")
        }
        // 远端未下载大文件在本地落盘前始终显蓝可点下载
        if input.origin == "remote", input.hasRequiredBlob, !input.localAvailable {
            if input.hasOnlinePeer, input.confirmedContent == "complete" {
                return .init(status: .metadata, action: .download, tooltip: "局域网：仅同步元数据，点击高速下载")
            }
            if let err = input.anyPeerError {
                return .init(status: .error, action: .retry, tooltip: "局域网：\(err)（点击重试）")
            }
            return .init(status: .idle, action: .none, tooltip: "局域网：来源设备暂不在线")
        }
        if !input.hasOnlinePeer {
            if input.confirmedContent == "complete", input.pushedUpToDate, (!input.hasRequiredBlob || input.localAvailable) {
                return .init(status: .complete, action: .none, tooltip: "局域网：已同步到对端")
            }
            if input.confirmedContent == "metadata" {
                return .init(status: .metadata, action: .none, tooltip: "局域网：已推送元数据（对端离线）")
            }
            return .init(status: .idle, action: .none, tooltip: "局域网：暂无在线设备")
        }
        if input.prepState != "ready" || !input.pushedUpToDate {
            if let err = input.anyPeerError {
                return .init(status: .error, action: .retry, tooltip: "局域网：\(err)（点击重试）")
            }
            return .init(status: .queued, action: .none, tooltip: "局域网：排队同步中")
        }
        if !input.hasRequiredBlob {
            if input.confirmedContent == "complete" {
                return input.allOnlinePeersComplete
                    ? .init(status: .complete, action: .none, tooltip: "局域网：已同步")
                    : .init(status: .partial, action: .none, tooltip: "局域网：部分设备已同步")
            }
            return .init(status: .queued, action: .none, tooltip: "局域网：等待对端确认")
        }
        if input.confirmedContent == "complete" {
            return input.allOnlinePeersComplete
                ? .init(status: .complete, action: .none, tooltip: "局域网：文件已就绪")
                : .init(status: .partial, action: .none, tooltip: "局域网：部分设备已获取文件")
        }
        if input.confirmedContent == "metadata" {
            return .init(status: .metadata, action: .none, tooltip: "局域网：已送达卡片元数据，等待对端拉取文件")
        }
        return .init(status: .queued, action: .none, tooltip: "局域网：等待同步")
    }

    public static func projectHub(_ input: CardStatusInput) -> CardStatusOutput {
        guard input.channelEnabled, input.isEligible else {
            return .init(status: .idle, action: .none, tooltip: input.channelEnabled ? "云端：不参与同步" : "云端：未开启")
        }
        if let err = input.prepError, !err.isEmpty {
            return .init(status: .error, action: .retry, tooltip: "云端：准备失败（\(err)），点击重试")
        }
        if let dir = input.activeTransferDirection {
            let pct = Int(((input.activeTransferProgress ?? 0) * 100).rounded())
            return .init(status: .syncing, action: .none, tooltip: dir == "upload" ? "云端：正在上传 (\(pct)%)" : "云端：正在下载 (\(pct)%)")
        }
        if input.anyPeerError != nil || input.cloudBlobPolicy == "blocked" {
            return .init(status: .error, action: .retry, tooltip: "云端：\(input.anyPeerError ?? "文件不可用")（点击重试）")
        }
        if input.origin == "remote", input.hasRequiredBlob, !input.localAvailable {
            if input.cloudBlobAvailable {
                return .init(status: .complete, action: .download, tooltip: "云端：文件已上传，点击下载")
            }
            return .init(status: .idle, action: .none, tooltip: "云端：仅记录元数据，来源端未上传文件")
        }
        if input.prepState != "ready" || !input.pushedUpToDate {
            return .init(status: .queued, action: .none, tooltip: "云端：排队同步中")
        }
        // 云端空间重置后：confirmed=none 且 pushedUpToDate=true，不自动回推，允许手动点击重新上传
        if input.confirmedContent == "none" {
            return .init(status: .idle, action: .upload, tooltip: "云端：未上传到云端（点击手动上传）")
        }
        if !input.hasRequiredBlob {
            return input.confirmedContent == "complete"
                ? .init(status: .complete, action: .none, tooltip: "云端：已同步")
                : .init(status: .queued, action: .none, tooltip: "云端：等待确认")
        }
        if input.confirmedContent == "complete", input.cloudBlobAvailable {
            return .init(status: .complete, action: .none, tooltip: "云端：文件已同步")
        }
        if input.cloudBlobPolicy == "defer" || input.cloudBlobPolicy == "canceled" {
            return .init(status: .metadata, action: .upload, tooltip: "云端：超过自动上传阈值，点击手动上传文件")
        }
        if input.localState == "external_missing" {
            return .init(status: .error, action: .retry, tooltip: "云端：本地源文件已丢失")
        }
        return .init(status: .queued, action: .none, tooltip: "云端：等待上传文件内容")
    }
}

// MARK: - 网络线格式（Hub /v3/* & LAN /lan/v3/*）

public struct WirePushItem: Codable, Sendable {
    public var itemKey: String
    public var entityKind: String
    public var keyEpoch: Int
    public var expectedHubRev: Int64
    public var deleted: Bool
    public var protected: Bool
    public var blobIds: [String]
    public var requiredBlobIds: [String]
    public var availableBlobIds: [String]?
    public var envelope: String
    public var envelopeSHA256: String

    public init(
        itemKey: String,
        entityKind: String,
        keyEpoch: Int,
        expectedHubRev: Int64,
        deleted: Bool,
        protected: Bool,
        blobIds: [String],
        requiredBlobIds: [String],
        availableBlobIds: [String]? = nil,
        envelope: String,
        envelopeSHA256: String
    ) {
        self.itemKey = itemKey
        self.entityKind = entityKind
        self.keyEpoch = keyEpoch
        self.expectedHubRev = expectedHubRev
        self.deleted = deleted
        self.protected = protected
        self.blobIds = blobIds
        self.requiredBlobIds = requiredBlobIds
        self.availableBlobIds = availableBlobIds
        self.envelope = envelope
        self.envelopeSHA256 = envelopeSHA256
    }

    enum CodingKeys: String, CodingKey {
        case itemKey = "item_key"
        case entityKind = "entity_kind"
        case keyEpoch = "key_epoch"
        case expectedHubRev = "expected_hub_rev"
        case deleted, protected
        case blobIds = "blob_ids"
        case requiredBlobIds = "required_blob_ids"
        case availableBlobIds = "available_blob_ids"
        case envelope
        case envelopeSHA256 = "envelope_sha256"
    }
}

public struct WireSyncItem: Codable, Sendable, Identifiable, Hashable {
    public var id: String { "\(itemKey)#\(seq)" }
    public var seq: Int64
    public var itemKey: String
    public var entityKind: String
    public var keyEpoch: Int
    public var hubRev: Int64
    public var deleted: Bool
    public var protected: Bool
    public var blobIds: [String]
    public var requiredBlobIds: [String]
    public var availableBlobIds: [String]
    public var envelope: String
    public var envelopeSHA256: String
    public var updatedAt: String

    enum CodingKeys: String, CodingKey {
        case seq
        case itemKey = "item_key"
        case entityKind = "entity_kind"
        case keyEpoch = "key_epoch"
        case hubRev = "hub_rev"
        case deleted, protected
        case blobIds = "blob_ids"
        case requiredBlobIds = "required_blob_ids"
        case availableBlobIds = "available_blob_ids"
        case envelope
        case envelopeSHA256 = "envelope_sha256"
        case updatedAt = "updated_at"
    }
}

public struct RemovedDeviceRecord: Codable, Sendable, Equatable, Hashable {
    public var deviceId: String
    public var tlsSpkiSha256: String?
    public var removedAtMs: Int64
    public var restoredAtMs: Int64?

    public var isActivelyRevoked: Bool {
        guard removedAtMs > 0 else { return false }
        guard let restored = restoredAtMs else { return true }
        return removedAtMs > restored
    }

    enum CodingKeys: String, CodingKey {
        case deviceId = "device_id"
        case tlsSpkiSha256 = "tls_spki_sha256"
        case removedAtMs = "removed_at_ms"
        case restoredAtMs = "restored_at_ms"
    }
}

public struct SyncPullWindow: Codable, Sendable {
    public var afterSeq: Int64
    public var beforeSeq: Int64?
    public var limit: Int

    enum CodingKeys: String, CodingKey {
        case afterSeq = "after_seq"
        case beforeSeq = "before_seq"
        case limit
    }
}

public struct SyncAcceptedItem: Codable, Sendable {
    public var itemKey: String
    public var hubRev: Int64
    public var seq: Int64
    public var availableBlobIds: [String]

    enum CodingKeys: String, CodingKey {
        case itemKey = "item_key"
        case hubRev = "hub_rev"
        case seq
        case availableBlobIds = "available_blob_ids"
    }
}

public struct SyncConflictItem: Codable, Sendable {
    public var itemKey: String
    public var current: WireSyncItem

    enum CodingKeys: String, CodingKey {
        case itemKey = "item_key"
        case current
    }
}

public struct SyncRejectedItem: Codable, Sendable {
    public var itemKey: String
    public var code: String
    public var message: String

    enum CodingKeys: String, CodingKey {
        case itemKey = "item_key"
        case code, message
    }
}

public struct HubSyncRequest: Codable, Sendable {
    public var protocolVersion: Int = 3
    public var cryptoProfile: Int = 1
    public var spaceId: String
    public var keyEpoch: Int
    public var deviceId: String
    public var deviceName: String
    public var platform: String
    public var appVersion: String
    public var tlsSpkiSha256: String
    public var spaceResetGeneration: Int64
    public var pushItems: [WirePushItem]
    public var pull: SyncPullWindow
    public var removedDevices: [RemovedDeviceRecord]

    enum CodingKeys: String, CodingKey {
        case protocolVersion = "protocol_version"
        case cryptoProfile = "crypto_profile"
        case spaceId = "space_id"
        case keyEpoch = "key_epoch"
        case deviceId = "device_id"
        case deviceName = "device_name"
        case platform
        case appVersion = "app_version"
        case tlsSpkiSha256 = "tls_spki_sha256"
        case spaceResetGeneration = "space_reset_generation"
        case pushItems = "push_items"
        case pull
        case removedDevices = "removed_devices"
    }
}

public struct HubSyncResponse: Codable, Sendable {
    public var protocolVersion: Int
    public var cryptoProfile: Int
    public var spaceId: String
    public var keyEpoch: Int
    public var resetRequired: Bool
    public var spaceResetGeneration: Int64
    public var preWriteLatestSeq: Int64
    public var latestSeq: Int64
    public var prunedThroughSeq: Int64
    public var latestRemovedAtMs: Int64
    public var accepted: [SyncAcceptedItem]
    public var conflicts: [SyncConflictItem]
    public var rejected: [SyncRejectedItem]
    public var pullItems: [WireSyncItem]
    public var nextBeforeSeq: Int64?
    public var hasMore: Bool
    public var removedDevices: [RemovedDeviceRecord]
    public var serverTime: String

    enum CodingKeys: String, CodingKey {
        case protocolVersion = "protocol_version"
        case cryptoProfile = "crypto_profile"
        case spaceId = "space_id"
        case keyEpoch = "key_epoch"
        case resetRequired = "reset_required"
        case spaceResetGeneration = "space_reset_generation"
        case preWriteLatestSeq = "pre_write_latest_seq"
        case latestSeq = "latest_seq"
        case prunedThroughSeq = "pruned_through_seq"
        case latestRemovedAtMs = "latest_removed_at_ms"
        case accepted, conflicts, rejected
        case pullItems = "pull_items"
        case nextBeforeSeq = "next_before_seq"
        case hasMore = "has_more"
        case removedDevices = "removed_devices"
        case serverTime = "server_time"
    }
}

// MARK: - LAN v3 1-RTT 双向同步与零 Base64 sync-bundle-v3 编解码

public struct LANAckEntry: Codable, Sendable {
    public var itemKey: String
    public var confirmedContent: String // "metadata" | "complete"

    enum CodingKeys: String, CodingKey {
        case itemKey = "item_key"
        case confirmedContent = "confirmed_content"
    }
}

public struct LANInlineBlobDescriptor: Codable, Sendable {
    public var blobId: String
    public var chunkCount: Int
    public var ciphertextBytes: Int
    public var chunkSHA256: String

    enum CodingKeys: String, CodingKey {
        case blobId = "blob_id"
        case chunkCount = "chunk_count"
        case ciphertextBytes = "ciphertext_bytes"
        case chunkSHA256 = "chunk_sha256"
    }
}

public struct LANSyncRequest: Codable, Sendable {
    public var protocolVersion: Int = 3
    public var cryptoProfile: Int = 1
    public var spaceId: String
    public var keyEpoch: Int
    public var senderDeviceId: String
    public var senderDeviceName: String
    public var senderPlatform: String
    public var senderLanPort: Int
    public var items: [WirePushItem]
    public var inlineBlobs: [LANInlineBlobDescriptor]
    public var pull: SyncPullWindow
    public var acks: [LANAckEntry]
    public var removedDevices: [RemovedDeviceRecord]

    enum CodingKeys: String, CodingKey {
        case protocolVersion = "protocol_version"
        case cryptoProfile = "crypto_profile"
        case spaceId = "space_id"
        case keyEpoch = "key_epoch"
        case senderDeviceId = "sender_device_id"
        case senderDeviceName = "sender_device_name"
        case senderPlatform = "sender_platform"
        case senderLanPort = "sender_lan_port"
        case items
        case inlineBlobs = "inline_blobs"
        case pull, acks
        case removedDevices = "removed_devices"
    }
}

public struct LANSyncResponse: Codable, Sendable {
    public var protocolVersion: Int = 3
    public var cryptoProfile: Int = 1
    public var spaceId: String
    public var keyEpoch: Int
    public var peerDeviceId: String
    public var peerDeviceName: String?
    public var preWriteLatestSeq: Int64
    public var latestSeq: Int64
    public var acks: [LANAckEntry]
    public var pullItems: [WireSyncItem]
    public var inlineBlobs: [LANInlineBlobDescriptor]
    public var nextBeforeSeq: Int64?
    public var hasMore: Bool
    public var removedDevices: [RemovedDeviceRecord]

    enum CodingKeys: String, CodingKey {
        case protocolVersion = "protocol_version"
        case cryptoProfile = "crypto_profile"
        case spaceId = "space_id"
        case keyEpoch = "key_epoch"
        case peerDeviceId = "peer_device_id"
        case peerDeviceName = "peer_device_name"
        case preWriteLatestSeq = "pre_write_latest_seq"
        case latestSeq = "latest_seq"
        case acks
        case pullItems = "pull_items"
        case inlineBlobs = "inline_blobs"
        case nextBeforeSeq = "next_before_seq"
        case hasMore = "has_more"
        case removedDevices = "removed_devices"
    }
}

public struct LANAcksRequest: Codable, Sendable {
    public var protocolVersion: Int = 3
    public var spaceId: String
    public var keyEpoch: Int
    public var acks: [LANAckEntry]

    enum CodingKeys: String, CodingKey {
        case protocolVersion = "protocol_version"
        case spaceId = "space_id"
        case keyEpoch = "key_epoch"
        case acks
    }
}

public enum SyncBundleCodec {
    public static func encode(jsonBytes: Data, blobs: [Data]) -> Data {
        var out = Data(capacity: 4 + jsonBytes.count + blobs.reduce(0) { $0 + $1.count })
        var lenBE = UInt32(jsonBytes.count).bigEndian
        withUnsafeBytes(of: &lenBE) { out.append(contentsOf: $0) }
        out.append(jsonBytes)
        for blob in blobs {
            out.append(blob)
        }
        return out
    }

    public static func decode(body: Data, descriptors: (Data) throws -> [LANInlineBlobDescriptor]) throws -> (jsonBytes: Data, blobs: [String: Data]) {
        guard body.count >= 4 else { throw ProtocolV3Error.invalidRecord("sync_bundle_header") }
        let jsonLen = Int(UInt32(body[0]) << 24 | UInt32(body[1]) << 16 | UInt32(body[2]) << 8 | UInt32(body[3]))
        guard jsonLen > 0, 4 + jsonLen <= body.count else { throw ProtocolV3Error.invalidRecord("sync_bundle_len") }
        let jsonBytes = body.subdata(in: 4..<(4 + jsonLen))
        let specs = try descriptors(jsonBytes)
        var offset = 4 + jsonLen
        var map: [String: Data] = [:]
        for spec in specs {
            guard spec.ciphertextBytes >= 30, offset + spec.ciphertextBytes <= body.count else {
                throw ProtocolV3Error.invalidRecord("sync_bundle_blob_bounds")
            }
            let raw = body.subdata(in: offset..<(offset + spec.ciphertextBytes))
            guard SyncCrypto.sha256Hex(raw) == spec.chunkSHA256 else {
                throw ProtocolV3Error.invalidRecord("sync_bundle_blob_sha256")
            }
            map[spec.blobId] = raw
            offset += spec.ciphertextBytes
        }
        return (jsonBytes, map)
    }
}

// MARK: - 配对与密钥轮换（Protocol Suite v3，透传 hub_tls_spki_sha256）

public struct PairingQRCode: Codable, Sendable {
    public var protocolVersion: Int = 3
    public var requestId: String
    public var targetDeviceId: String
    public var targetDeviceName: String?
    public var targetTLSSPKISHA256: String
    public var spaceId: String?
    public var host: String
    public var port: Int
    public var hubURL: String?
    public var hubTLSSPKISHA256: String?

    enum CodingKeys: String, CodingKey {
        case protocolVersion = "protocol_version"
        case requestId = "request_id"
        case targetDeviceId = "device_id"
        case targetDeviceName = "device_name"
        case targetTLSSPKISHA256 = "tls_spki_sha256"
        case spaceId = "space_id"
        case host, port
        case hubURL = "hub_url"
        case hubTLSSPKISHA256 = "hub_tls_spki_sha256"
    }
}

public struct PairRequestBody: Codable, Sendable {
    public var protocolVersion: Int = 3
    public var requestId: String
    public var deviceId: String
    public var deviceName: String
    public var platform: String
    public var appVersion: String
    public var ephemeralPublicKey: String
    public var nonceCommitment: String
    public var tlsSPKISHA256: String
    public var replaceExistingSpace: Bool

    enum CodingKeys: String, CodingKey {
        case protocolVersion = "protocol_version"
        case requestId = "request_id"
        case deviceId = "device_id"
        case deviceName = "device_name"
        case platform
        case appVersion = "app_version"
        case ephemeralPublicKey = "ephemeral_public_key"
        case nonceCommitment = "nonce_commitment"
        case tlsSPKISHA256 = "tls_spki_sha256"
        case replaceExistingSpace = "replace_existing_space"
    }
}

public struct PairRequestResponse: Codable, Sendable {
    public var protocolVersion: Int
    public var requestId: String
    public var deviceId: String
    public var deviceName: String
    public var platform: String
    public var ephemeralPublicKey: String
    public var approverNonceCommitment: String
    public var tlsSPKISHA256: String
    public var expiresAt: String
    public var pollAfterMs: Int

    enum CodingKeys: String, CodingKey {
        case protocolVersion = "protocol_version"
        case requestId = "request_id"
        case deviceId = "device_id"
        case deviceName = "device_name"
        case platform
        case ephemeralPublicKey = "ephemeral_public_key"
        case approverNonceCommitment = "approver_nonce_commitment"
        case tlsSPKISHA256 = "tls_spki_sha256"
        case expiresAt = "expires_at"
        case pollAfterMs = "poll_after_ms"
    }
}

public struct PairRevealBody: Codable, Sendable {
    public var protocolVersion: Int = 3
    public var requestId: String
    public var applicantNonce: String

    enum CodingKeys: String, CodingKey {
        case protocolVersion = "protocol_version"
        case requestId = "request_id"
        case applicantNonce = "applicant_nonce"
    }
}

public struct PairRevealResponse: Codable, Sendable {
    public var protocolVersion: Int
    public var requestId: String
    public var approverNonce: String
    public var approverProof: String

    enum CodingKeys: String, CodingKey {
        case protocolVersion = "protocol_version"
        case requestId = "request_id"
        case approverNonce = "approver_nonce"
        case approverProof = "approver_proof"
    }
}

public struct PairApproveBody: Codable, Sendable {
    public var protocolVersion: Int = 3
    public var requestId: String
    public var sasConfirmed: Bool
    public var applicantProof: String

    enum CodingKeys: String, CodingKey {
        case protocolVersion = "protocol_version"
        case requestId = "request_id"
        case sasConfirmed = "sas_confirmed"
        case applicantProof = "applicant_proof"
    }
}

public struct PairApproveResponse: Codable, Sendable {
    public var protocolVersion: Int
    public var requestId: String
    public var state: String
    public var transcriptHash: String?
    public var encryptedBootstrap: String?
    public var commitExpiresAt: String?

    enum CodingKeys: String, CodingKey {
        case protocolVersion = "protocol_version"
        case requestId = "request_id"
        case state
        case transcriptHash = "transcript_hash"
        case encryptedBootstrap = "encrypted_bootstrap"
        case commitExpiresAt = "commit_expires_at"
    }
}

public struct PairBootstrapPayload: Codable, Sendable {
    public var spaceId: String
    public var spaceName: String
    public var keyEpoch: Int
    public var groupKey: String
    public var hubURL: String?
    public var hubToken: String?
    public var hubTLSSPKISHA256: String?
    public var approverDeviceId: String
    public var approverDeviceName: String
    public var approverPlatform: String
    public var approverTLSSPKISHA256: String

    enum CodingKeys: String, CodingKey {
        case spaceId = "space_id"
        case spaceName = "space_name"
        case keyEpoch = "key_epoch"
        case groupKey = "group_key"
        case hubURL = "hub_url"
        case hubToken = "hub_token"
        case hubTLSSPKISHA256 = "hub_tls_spki_sha256"
        case approverDeviceId = "approver_device_id"
        case approverDeviceName = "approver_device_name"
        case approverPlatform = "approver_platform"
        case approverTLSSPKISHA256 = "approver_tls_spki_sha256"
    }
}

public struct PairConfirmBody: Codable, Sendable {
    public var protocolVersion: Int = 3
    public var requestId: String
    public var accepted: Bool
    public var confirmProof: String
    public var errorCode: String?

    enum CodingKeys: String, CodingKey {
        case protocolVersion = "protocol_version"
        case requestId = "request_id"
        case accepted
        case confirmProof = "confirm_proof"
        case errorCode = "error_code"
    }
}

public struct KeyRotateRequestBody: Codable, Sendable {
    public var protocolVersion: Int = 3
    public var cryptoProfile: Int = 1
    public var spaceId: String
    public var fromKeyEpoch: Int
    public var toKeyEpoch: Int
    public var senderDeviceId: String
    public var rotationId: String
    public var createdAt: String
    public var encryptedPayload: String

    enum CodingKeys: String, CodingKey {
        case protocolVersion = "protocol_version"
        case cryptoProfile = "crypto_profile"
        case spaceId = "space_id"
        case fromKeyEpoch = "from_key_epoch"
        case toKeyEpoch = "to_key_epoch"
        case senderDeviceId = "sender_device_id"
        case rotationId = "rotation_id"
        case createdAt = "created_at"
        case encryptedPayload = "encrypted_payload"
    }
}

public struct KeyRotatePlaintext: Codable, Sendable {
    public var spaceId: String
    public var toKeyEpoch: Int
    public var groupKey: String
    public var hubURL: String?
    public var hubToken: String?
    public var hubTLSSPKISHA256: String?
    public var rotatedByDeviceId: String

    enum CodingKeys: String, CodingKey {
        case spaceId = "space_id"
        case toKeyEpoch = "to_key_epoch"
        case groupKey = "group_key"
        case hubURL = "hub_url"
        case hubToken = "hub_token"
        case hubTLSSPKISHA256 = "hub_tls_spki_sha256"
        case rotatedByDeviceId = "rotated_by_device_id"
    }
}
