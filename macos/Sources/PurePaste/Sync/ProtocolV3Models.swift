import Foundation

enum ProtocolV3Error: LocalizedError, Sendable {
    case unsupportedProtocol
    case invalidRecord(String)
    case payloadTooLarge
    case protocolFailure(code: String, message: String)

    var errorDescription: String? {
        switch self {
        case .unsupportedProtocol: "对端或服务端协议版本不兼容，请全部升级到 Protocol Suite v3"
        case .invalidRecord(let field): "协议字段无效：\(field)"
        case .payloadTooLarge: "条目超过 1 MiB 同步快照上限"
        case .protocolFailure(_, let message): message
        }
    }
}

enum ProtocolV3 {
    static let protocolVersion = 3
    static let cryptoProfile = 1
    static let envelopeVersion = 1
    static let snapshotPlaintextLimit = 1_048_576
    static let maxTextFieldBytes = 524_288
    static let inlineBlobLimit = 512 * 1024
    static let lanBundleMaxBlobBytes = 2 * 1024 * 1024
    static let blobChunkBytes = 4 * 1024 * 1024
    static let syncBatchCount = 100
    static let syncBundleContentType = "application/vnd.purepaste.sync-bundle-v3"
    static let capabilitiesHeader = "X-PurePaste-Capabilities"
    static let memberEntityCapability = "member_entity"
    static let memberTicketHeader = "X-Member-Ticket"

    static func hasCapability(_ headerValue: String?, _ capability: String) -> Bool {
        guard let raw = headerValue, !raw.isEmpty else { return false }
        return raw.split(separator: ",").contains {
            $0.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare(capability) == .orderedSame
        }
    }

    static func protocolError(code: String, message: String) -> Data {
        let obj: [String: Any] = [
            "protocol_version": protocolVersion,
            "error": ["code": code, "message": message]
        ]
        return (try? JSONSerialization.data(withJSONObject: obj)) ?? Data()
    }

    static func parseRanges(_ header: String) -> Set<Int> {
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

extension JSONEncoder {
    static var protocolV3: JSONEncoder {
        let enc = JSONEncoder()
        enc.outputFormatting = [.withoutEscapingSlashes]
        return enc
    }
}

extension JSONDecoder {
    static var protocolV3: JSONDecoder { JSONDecoder() }
}

// MARK: - 7 字段 CRDT 向量与纯函数合并引擎

struct CRDTVersion: Codable, Sendable, Equatable, Hashable, Comparable {
    var seq: Int64 = 0
    var deviceId: String = ""

    enum CodingKeys: String, CodingKey {
        case seq
        case deviceId = "device_id"
    }

    static func < (lhs: CRDTVersion, rhs: CRDTVersion) -> Bool {
        if lhs.seq != rhs.seq { return lhs.seq < rhs.seq }
        return lhs.deviceId.utf8.lexicographicallyPrecedes(rhs.deviceId.utf8)
    }
}

struct CRDTItemVersions: Codable, Sendable, Equatable {
    var content: CRDTVersion = .init()
    var presence: CRDTVersion = .init()
    var favorite: CRDTVersion = .init()
    var pinned: CRDTVersion = .init()
    var note: CRDTVersion = .init()
    var groupRef: CRDTVersion = .init()
    var sensitive: CRDTVersion = .init()

    init(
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

    init(all version: CRDTVersion) {
        self.content = version
        self.presence = version
        self.favorite = version
        self.pinned = version
        self.note = version
        self.groupRef = version
        self.sensitive = version
    }

    var maxSeq: Int64 {
        max(content.seq, max(presence.seq, max(favorite.seq, max(pinned.seq, max(note.seq, max(groupRef.seq, sensitive.seq))))))
    }

    enum CodingKeys: String, CodingKey {
        case content, presence, favorite, pinned, note
        case groupRef = "group_ref"
        case sensitive
    }
}

struct CRDTGroupVersions: Codable, Sendable, Equatable {
    var content: CRDTVersion = .init()
    var presence: CRDTVersion = .init()

    var maxSeq: Int64 { max(content.seq, presence.seq) }
}

// MARK: - 明文快照载荷（payload_version = 3）

struct SnapshotSourceApp: Codable, Sendable, Equatable {
    var id: String
    var name: String
    var platform: String
    var iconHash: String?
    var accentStart: String
    var accentEnd: String

    enum CodingKeys: String, CodingKey {
        case id, name, platform
        case iconHash = "icon_hash"
        case accentStart = "accent_start"
        case accentEnd = "accent_end"
    }
}

struct SnapshotBlobDescriptor: Codable, Sendable, Equatable, Hashable {
    var blobId: String
    var role: String // "image" | "file" | "source_icon"
    var optional: Bool
    var plaintextSHA256: String
    var plaintextBytes: Int64
    var ciphertextBytes: Int64
    var chunkSize: Int
    var chunkCount: Int
    var isZip: Bool
    var fileName: String?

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

struct SnapshotItemBody: Codable, Sendable, Equatable {
    var kind: String
    var subKind: String?
    var groupId: String?
    var sourceApp: SnapshotSourceApp?
    var contentDeviceId: String
    var contentDeviceName: String
    var updatedByDeviceId: String
    var content: String
    var searchText: String?
    var richContent: String?
    var contentHash: String
    var summary: String
    var textCharCount: Int
    var fileTypes: String?
    var sizeBytes: Int64
    var width: Int?
    var height: Int?
    var useCount: Int
    var isFavorite: Bool
    var isPinned: Bool
    var isSensitive: Bool
    var note: String?
    var platform: String
    var createdAt: String
    var updatedAt: String
    var metaUpdatedAt: String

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

struct SnapshotGroupBody: Codable, Sendable, Equatable {
    var id: String
    var name: String
    var icon: String
    var isHidden: Bool
    var sortOrder: Int
    var createdAt: String
    var updatedAt: String

    enum CodingKeys: String, CodingKey {
        case id, name, icon
        case isHidden = "is_hidden"
        case sortOrder = "sort_order"
        case createdAt = "created_at"
        case updatedAt = "updated_at"
    }
}

struct ItemSnapshotPayload: Codable, Sendable, Equatable {
    var payloadVersion: Int = 3
    var entityKind: String = "item"
    var syncKey: String
    var isPresent: Bool
    var versions: CRDTItemVersions
    var item: SnapshotItemBody?
    var blobs: [SnapshotBlobDescriptor]

    enum CodingKeys: String, CodingKey {
        case payloadVersion = "payload_version"
        case entityKind = "entity_kind"
        case syncKey = "sync_key"
        case isPresent = "is_present"
        case versions, item, blobs
    }
}

struct GroupSnapshotPayload: Codable, Sendable, Equatable {
    var payloadVersion: Int = 3
    var entityKind: String = "group"
    var syncKey: String
    var isPresent: Bool
    var versions: CRDTGroupVersions
    var group: SnapshotGroupBody?

    enum CodingKeys: String, CodingKey {
        case payloadVersion = "payload_version"
        case entityKind = "entity_kind"
        case syncKey = "sync_key"
        case isPresent = "is_present"
        case versions, group
    }
}

struct SnapshotSpaceBody: Codable, Sendable, Equatable {
    var spaceId: String
    var name: String
    var updatedAt: String

    enum CodingKeys: String, CodingKey {
        case spaceId = "space_id"
        case name
        case updatedAt = "updated_at"
    }
}

struct SpaceSnapshotPayload: Codable, Sendable, Equatable {
    var payloadVersion: Int = 3
    var entityKind: String = "space"
    var syncKey: String
    var isPresent: Bool = true
    var versions: CRDTGroupVersions
    var space: SnapshotSpaceBody
    var blobs: [SnapshotBlobDescriptor] = []

    enum CodingKeys: String, CodingKey {
        case payloadVersion = "payload_version"
        case entityKind = "entity_kind"
        case syncKey = "sync_key"
        case isPresent = "is_present"
        case versions, space, blobs
    }
}

struct SignedMemberRecord: Codable, Sendable, Equatable {
    var spaceId: String
    var keyEpoch: Int
    var deviceId: String
    var deviceName: String
    var platform: String
    var tlsSPKISHA256: String
    var approverDeviceId: String
    var approverSPKIDER: String
    var signature: String
    var updatedAt: String

    enum CodingKeys: String, CodingKey {
        case spaceId = "space_id"
        case keyEpoch = "key_epoch"
        case deviceId = "device_id"
        case deviceName = "device_name"
        case platform
        case tlsSPKISHA256 = "tls_spki_sha256"
        case approverDeviceId = "approver_device_id"
        case approverSPKIDER = "approver_spki_der"
        case signature
        case updatedAt = "updated_at"
    }
}

struct MemberSnapshotPayload: Codable, Sendable, Equatable {
    var payloadVersion: Int = 3
    var entityKind: String = "member"
    var syncKey: String
    var isPresent: Bool = true
    var versions: CRDTGroupVersions
    var member: SignedMemberRecord
    var blobs: [SnapshotBlobDescriptor] = []

    enum CodingKeys: String, CodingKey {
        case payloadVersion = "payload_version"
        case entityKind = "entity_kind"
        case syncKey = "sync_key"
        case isPresent = "is_present"
        case versions, member, blobs
    }
}

// MARK: - 7 字段 CRDT 纯函数合并

enum CRDTMerge {
    static func mergeBool(
        localValue: Bool, localVer: CRDTVersion,
        remoteValue: Bool, remoteVer: CRDTVersion
    ) -> (Bool, CRDTVersion) {
        if remoteVer > localVer { return (remoteValue, remoteVer) }
        if localVer > remoteVer { return (localValue, localVer) }
        return (localValue || remoteValue, localVer)
    }

    static func mergePresence(
        localPresent: Bool, localVer: CRDTVersion,
        remotePresent: Bool, remoteVer: CRDTVersion
    ) -> (Bool, CRDTVersion) {
        if remoteVer > localVer { return (remotePresent, remoteVer) }
        if localVer > remoteVer { return (localPresent, localVer) }
        // 精确平局时墓碑（false）胜出
        return (localPresent && remotePresent, localVer)
    }

    static func mergeOptionalString(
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

    static func mergeItemSnapshots(local: ItemSnapshotPayload, remote: ItemSnapshotPayload) -> ItemSnapshotPayload {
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
}

// MARK: - 三元滑动拉取窗口状态机

struct SyncWindowCursor: Sendable, Equatable {
    var syncedSeq: Int64 = 0
    var windowHigh: Int64 = 0
    var catchupBefore: Int64? = nil

    /// 对端序列号回退（如 Hub 换库/重建或 LAN 对端重装）时，将游标安全复位至 prunedThroughSeq 并在本轮立刻补拉全量存活记录。
    @discardableResult
    mutating func rewindIfRegressed(remoteLatestSeq: Int64, prunedThroughSeq: Int64 = 0) -> Bool {
        guard syncedSeq > 0, remoteLatestSeq < syncedSeq else { return false }
        let baseline = max(0, min(prunedThroughSeq, remoteLatestSeq))
        syncedSeq = baseline
        windowHigh = baseline
        catchupBefore = nil
        return true
    }

    /// 返回是否因对端序列号回退触发了游标复位（调用方应立刻继续下一轮拉取）。
    @discardableResult
    mutating func applyPullResponse(
        preWriteLatestSeq: Int64,
        prunedThroughSeq: Int64,
        hasMore: Bool,
        nextBeforeSeq: Int64?,
        latestSeq: Int64 = 0
    ) -> Bool {
        if rewindIfRegressed(remoteLatestSeq: preWriteLatestSeq, prunedThroughSeq: prunedThroughSeq) {
            return true
        }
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
        return false
    }

    /// 返回是否需要立刻发 POST /v3/sync 补洞。
    @discardableResult
    mutating func applyWSInlineChange(
        cursorFromSeq: Int64,
        latestSeq: Int64,
        prunedThroughSeq: Int64,
        maxInlineSeq: Int64?
    ) -> Bool {
        if rewindIfRegressed(remoteLatestSeq: latestSeq, prunedThroughSeq: prunedThroughSeq) {
            return true
        }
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

struct CardStatusInput: Sendable, Equatable {
    var channelEnabled: Bool
    var isEligible: Bool
    var hasOnlinePeer: Bool
    var prepState: String = "ready"
    var prepError: String? = nil
    var origin: String = "local"
    var hasRequiredBlob: Bool = false
    var localAvailable: Bool = true
    var localState: String = "managed"
    var cloudBlobPolicy: String = "auto"
    var cloudBlobAvailable: Bool = false
    var pushedUpToDate: Bool = true
    var confirmedContent: String = "none" // none | metadata | complete
    var allOnlinePeersComplete: Bool = true
    var anyPeerError: String? = nil
    var activeTransferDirection: String? = nil // nil | "upload" | "download"
    var activeTransferProgress: Double? = nil
}

enum CardSyncStatus: String, Sendable, Equatable {
    case idle, queued, metadata, partial, complete, syncing, error
}

enum CardSyncAction: String, Sendable, Equatable {
    case none, upload, download, retry
}

struct CardStatusOutput: Sendable, Equatable {
    let status: CardSyncStatus
    let action: CardSyncAction
    let tooltip: String
}

enum CardStatusProjection {
    static func projectLAN(_ input: CardStatusInput) -> CardStatusOutput {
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

    static func projectHub(_ input: CardStatusInput) -> CardStatusOutput {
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

struct WirePushItem: Codable, Sendable {
    var itemKey: String
    var entityKind: String
    var keyEpoch: Int
    var expectedHubRev: Int64
    var deleted: Bool
    var protected: Bool
    var blobIds: [String]
    var requiredBlobIds: [String]
    var availableBlobIds: [String]? = nil
    var envelope: String
    var envelopeSHA256: String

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

struct WireSyncItem: Codable, Sendable, Identifiable, Hashable {
    var id: String { "\(itemKey)#\(seq)" }
    var seq: Int64
    var itemKey: String
    var entityKind: String
    var keyEpoch: Int
    var hubRev: Int64
    var deleted: Bool
    var protected: Bool
    var blobIds: [String]
    var requiredBlobIds: [String]
    var availableBlobIds: [String]
    var envelope: String
    var envelopeSHA256: String
    var updatedAt: String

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

struct RemovedDeviceRecord: Codable, Sendable, Equatable, Hashable {
    var deviceId: String
    var tlsSpkiSha256: String?
    var removedAtMs: Int64
    var restoredAtMs: Int64?

    var isActivelyRevoked: Bool {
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

struct SyncPullWindow: Codable, Sendable {
    var afterSeq: Int64
    var beforeSeq: Int64?
    var limit: Int

    enum CodingKeys: String, CodingKey {
        case afterSeq = "after_seq"
        case beforeSeq = "before_seq"
        case limit
    }
}

struct SyncAcceptedItem: Codable, Sendable {
    var itemKey: String
    var hubRev: Int64
    var seq: Int64
    var availableBlobIds: [String]

    enum CodingKeys: String, CodingKey {
        case itemKey = "item_key"
        case hubRev = "hub_rev"
        case seq
        case availableBlobIds = "available_blob_ids"
    }
}

struct SyncConflictItem: Codable, Sendable {
    var itemKey: String
    var current: WireSyncItem

    enum CodingKeys: String, CodingKey {
        case itemKey = "item_key"
        case current
    }
}

struct SyncRejectedItem: Codable, Sendable {
    var itemKey: String
    var code: String
    var message: String

    enum CodingKeys: String, CodingKey {
        case itemKey = "item_key"
        case code, message
    }
}

struct HubSyncRequest: Codable, Sendable {
    var protocolVersion: Int = 3
    var cryptoProfile: Int = 1
    var spaceId: String
    var keyEpoch: Int
    var deviceId: String
    var deviceName: String
    var platform: String
    var appVersion: String
    var tlsSpkiSha256: String
    var spaceResetGeneration: Int64
    var pushItems: [WirePushItem]
    var pull: SyncPullWindow
    var removedDevices: [RemovedDeviceRecord]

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

struct HubSyncResponse: Codable, Sendable {
    var protocolVersion: Int
    var cryptoProfile: Int
    var spaceId: String
    var keyEpoch: Int
    var resetRequired: Bool
    var spaceResetGeneration: Int64
    var preWriteLatestSeq: Int64
    var latestSeq: Int64
    var prunedThroughSeq: Int64
    var latestRemovedAtMs: Int64
    var accepted: [SyncAcceptedItem]
    var conflicts: [SyncConflictItem]
    var rejected: [SyncRejectedItem]
    var pullItems: [WireSyncItem]
    var nextBeforeSeq: Int64?
    var hasMore: Bool
    var removedDevices: [RemovedDeviceRecord]
    var serverTime: String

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

struct LANAckEntry: Codable, Sendable {
    var itemKey: String
    var confirmedContent: String // "metadata" | "complete"

    enum CodingKeys: String, CodingKey {
        case itemKey = "item_key"
        case confirmedContent = "confirmed_content"
    }
}

struct LANInlineBlobDescriptor: Codable, Sendable {
    var blobId: String
    var chunkCount: Int
    var ciphertextBytes: Int
    var chunkSHA256: String

    enum CodingKeys: String, CodingKey {
        case blobId = "blob_id"
        case chunkCount = "chunk_count"
        case ciphertextBytes = "ciphertext_bytes"
        case chunkSHA256 = "chunk_sha256"
    }
}

struct LANSyncRequest: Codable, Sendable {
    var protocolVersion: Int = 3
    var cryptoProfile: Int = 1
    var spaceId: String
    var keyEpoch: Int
    var senderDeviceId: String
    var senderDeviceName: String
    var senderPlatform: String
    var senderLanPort: Int
    var items: [WirePushItem]
    var inlineBlobs: [LANInlineBlobDescriptor]
    var pull: SyncPullWindow
    var acks: [LANAckEntry]
    var removedDevices: [RemovedDeviceRecord]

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

struct LANSyncResponse: Codable, Sendable {
    var protocolVersion: Int = 3
    var cryptoProfile: Int = 1
    var spaceId: String
    var keyEpoch: Int
    var peerDeviceId: String
    var peerDeviceName: String?
    var preWriteLatestSeq: Int64
    var latestSeq: Int64
    var acks: [LANAckEntry]
    var pullItems: [WireSyncItem]
    var inlineBlobs: [LANInlineBlobDescriptor]
    var nextBeforeSeq: Int64?
    var hasMore: Bool
    var removedDevices: [RemovedDeviceRecord]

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

struct LANAcksRequest: Codable, Sendable {
    var protocolVersion: Int = 3
    var spaceId: String
    var keyEpoch: Int
    var acks: [LANAckEntry]

    enum CodingKeys: String, CodingKey {
        case protocolVersion = "protocol_version"
        case spaceId = "space_id"
        case keyEpoch = "key_epoch"
        case acks
    }
}

enum SyncBundleCodec {
    static func encode(jsonBytes: Data, blobs: [Data]) -> Data {
        var out = Data(capacity: 4 + jsonBytes.count + blobs.reduce(0) { $0 + $1.count })
        var lenBE = UInt32(jsonBytes.count).bigEndian
        withUnsafeBytes(of: &lenBE) { out.append(contentsOf: $0) }
        out.append(jsonBytes)
        for blob in blobs {
            out.append(blob)
        }
        return out
    }

    static func decode(body: Data, descriptors: (Data) throws -> [LANInlineBlobDescriptor]) throws -> (jsonBytes: Data, blobs: [String: Data]) {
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

    static func decodePayload<T: Decodable>(
        _ type: T.Type,
        body: Data,
        contentType: String?,
        inlineBlobs: (T) -> [LANInlineBlobDescriptor]
    ) throws -> (T, [String: Data]) {
        if (contentType?.lowercased() ?? "").contains(ProtocolV3.syncBundleContentType) {
            var cached: T?
            let (jsonBytes, blobMap) = try decode(body: body) { jb in
                let decoded = try JSONDecoder.protocolV3.decode(T.self, from: jb)
                cached = decoded
                return inlineBlobs(decoded)
            }
            let payload = try cached ?? JSONDecoder.protocolV3.decode(T.self, from: jsonBytes)
            return (payload, blobMap)
        }
        return (try JSONDecoder.protocolV3.decode(T.self, from: body), [:])
    }
}

// MARK: - 配对与密钥轮换（Protocol Suite v3，透传 hub_tls_spki_sha256）

struct PairingQRCode: Codable, Sendable {
    var protocolVersion: Int = 3
    var requestId: String
    var targetDeviceId: String
    var targetDeviceName: String?
    var targetTLSSPKISHA256: String
    var spaceId: String?
    var host: String
    var port: Int
    var hubURL: String?
    var hubTLSSPKISHA256: String?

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

struct PairRequestBody: Codable, Sendable {
    var protocolVersion: Int = 3
    var requestId: String
    var deviceId: String
    var deviceName: String
    var platform: String
    var appVersion: String
    var ephemeralPublicKey: String
    var nonceCommitment: String
    var tlsSPKISHA256: String
    var replaceExistingSpace: Bool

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

struct PairRequestResponse: Codable, Sendable {
    var protocolVersion: Int
    var requestId: String
    var deviceId: String
    var deviceName: String
    var platform: String
    var ephemeralPublicKey: String
    var approverNonceCommitment: String
    var tlsSPKISHA256: String
    var expiresAt: String
    var pollAfterMs: Int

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

struct PairRevealBody: Codable, Sendable {
    var protocolVersion: Int = 3
    var requestId: String
    var applicantNonce: String

    enum CodingKeys: String, CodingKey {
        case protocolVersion = "protocol_version"
        case requestId = "request_id"
        case applicantNonce = "applicant_nonce"
    }
}

struct PairRevealResponse: Codable, Sendable {
    var protocolVersion: Int
    var requestId: String
    var approverNonce: String
    var approverProof: String

    enum CodingKeys: String, CodingKey {
        case protocolVersion = "protocol_version"
        case requestId = "request_id"
        case approverNonce = "approver_nonce"
        case approverProof = "approver_proof"
    }
}

struct PairApproveBody: Codable, Sendable {
    var protocolVersion: Int = 3
    var requestId: String
    var sasConfirmed: Bool
    var applicantProof: String

    enum CodingKeys: String, CodingKey {
        case protocolVersion = "protocol_version"
        case requestId = "request_id"
        case sasConfirmed = "sas_confirmed"
        case applicantProof = "applicant_proof"
    }
}

struct PairApproveResponse: Codable, Sendable {
    var protocolVersion: Int
    var requestId: String
    var state: String
    var transcriptHash: String?
    var encryptedBootstrap: String?
    var commitExpiresAt: String?

    enum CodingKeys: String, CodingKey {
        case protocolVersion = "protocol_version"
        case requestId = "request_id"
        case state
        case transcriptHash = "transcript_hash"
        case encryptedBootstrap = "encrypted_bootstrap"
        case commitExpiresAt = "commit_expires_at"
    }
}

struct PairBootstrapPayload: Codable, Sendable {
    var spaceId: String
    var spaceName: String
    var keyEpoch: Int
    var groupKey: String
    var hubURL: String?
    var hubToken: String?
    var hubTLSSPKISHA256: String?
    var approverDeviceId: String
    var approverDeviceName: String
    var approverPlatform: String
    var approverTLSSPKISHA256: String
    var members: [SignedMemberRecord]?
    var selfTicket: SignedMemberRecord?
    var removedDevices: [RemovedDeviceRecord]?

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
        case members
        case selfTicket = "self_ticket"
        case removedDevices = "removed_devices"
    }
}

struct PairConfirmBody: Codable, Sendable {
    var protocolVersion: Int = 3
    var requestId: String
    var accepted: Bool
    var confirmProof: String
    var errorCode: String?

    enum CodingKeys: String, CodingKey {
        case protocolVersion = "protocol_version"
        case requestId = "request_id"
        case accepted
        case confirmProof = "confirm_proof"
        case errorCode = "error_code"
    }
}

struct KeyRotateRequestBody: Codable, Sendable {
    var protocolVersion: Int = 3
    var cryptoProfile: Int = 1
    var spaceId: String
    var fromKeyEpoch: Int
    var toKeyEpoch: Int
    var senderDeviceId: String
    var rotationId: String
    var createdAt: String
    var encryptedPayload: String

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

struct KeyRotatePlaintext: Codable, Sendable {
    var spaceId: String
    var toKeyEpoch: Int
    var groupKey: String
    var hubURL: String?
    var hubToken: String?
    var hubTLSSPKISHA256: String?
    var rotatedByDeviceId: String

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
