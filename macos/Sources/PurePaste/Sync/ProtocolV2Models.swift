import CryptoKit
import Foundation
import NIOHTTP1

public enum ProtocolV2 {
    public static let version = 2
    public static let cryptoProfile = 1
    public static let eventPlaintextLimit = 1_048_576
    public static let eventEnvelopeLimit = 1_048_606
    public static let eventRecordLimit = 1_500_000
    public static let eventBatchLimit = 8_388_608
    public static let eventBatchCount = 100
    public static let blobChunkBytes = 4 * 1_024 * 1_024
    public static let inlineBlobLimit = 512 * 1_024
    public static let timestampSkew: Int64 = 30

    public static func eventAAD(
        spaceId: String,
        keyEpoch: Int,
        eventId: String,
        syncKey: String,
        opType: SyncOperation,
        senderDeviceId: String,
        senderSeq: Int64,
        sourceRevision: String,
        createdAt: String,
        flags: UInt8
    ) -> Data {
        Data([
            "purepaste-event-aad-v2", String(version), String(cryptoProfile), spaceId,
            String(keyEpoch), eventId, syncKey, opType.rawValue, senderDeviceId,
            String(senderSeq), sourceRevision, createdAt, String(flags)
        ].joined(separator: "\n").utf8)
    }

    public static func blobAAD(
        spaceId: String,
        keyEpoch: Int,
        blobId: String,
        chunkIndex: Int,
        chunkCount: Int,
        flags: UInt8
    ) -> Data {
        Data([
            "purepaste-blob-aad-v2", String(version), String(cryptoProfile), spaceId,
            String(keyEpoch), blobId, String(chunkIndex), String(chunkCount), String(flags)
        ].joined(separator: "\n").utf8)
    }

    public static func appIconAAD(
        spaceId: String, keyEpoch: Int, iconHash: String, flags: UInt8 = 0
    ) -> Data {
        Data([
            "purepaste-app-icon-aad-v2", String(version), String(cryptoProfile),
            spaceId, String(keyEpoch), iconHash, String(flags)
        ].joined(separator: "\n").utf8)
    }

    public static func keyRotateAAD(
        spaceId: String, fromKeyEpoch: Int, toKeyEpoch: Int,
        rotationId: String, senderDeviceId: String, createdAt: String, flags: UInt8 = 0
    ) -> Data {
        Data([
            "purepaste-key-rotate-aad-v2", String(version), String(cryptoProfile), spaceId,
            String(fromKeyEpoch), String(toKeyEpoch), rotationId, senderDeviceId,
            createdAt, String(flags)
        ].joined(separator: "\n").utf8)
    }

    public static func protocolError(code: String, message: String) -> Data {
        (try? JSONEncoder.protocolV2.encode(ProtocolErrorEnvelope(error: .init(code: code, message: message)))) ?? Data()
    }
}

public struct KeyRotatePayload: Codable, Sendable {
    public let spaceId: String
    public let toKeyEpoch: Int
    public let groupKey: String
    public let hubURL: String?
    public let hubToken: String?
    public let rotatedByDeviceId: String

    enum CodingKeys: String, CodingKey {
        case spaceId = "space_id"
        case toKeyEpoch = "to_key_epoch"
        case groupKey = "group_key"
        case hubURL = "hub_url"
        case hubToken = "hub_token"
        case rotatedByDeviceId = "rotated_by_device_id"
    }
}

public struct KeyRotateRequest: Codable, Sendable {
    public let protocolVersion: Int
    public let cryptoProfile: Int
    public let spaceId: String
    public let fromKeyEpoch: Int
    public let toKeyEpoch: Int
    public let senderDeviceId: String
    public let rotationId: String
    public let createdAt: String
    public let encryptedPayload: String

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

    public func validated(authenticatedDeviceId: String, authenticatedSpaceId: String) throws -> KeyRotateRequest {
        guard protocolVersion == ProtocolV2.version, cryptoProfile == ProtocolV2.cryptoProfile,
              spaceId == authenticatedSpaceId, spaceId == spaceId.lowercased(), UUID(uuidString: spaceId) != nil,
              fromKeyEpoch >= 1, toKeyEpoch > fromKeyEpoch,
              senderDeviceId == authenticatedDeviceId, senderDeviceId == senderDeviceId.lowercased(),
              UUID(uuidString: senderDeviceId) != nil,
              rotationId == rotationId.lowercased(), SyncCrypto.isCanonicalUUIDv7(rotationId),
              createdAt.count == 24, Database.parseTimestamp(createdAt) != nil,
              let envelope = SyncCrypto.strictBase64UrlDecode(encryptedPayload),
              (30...131_072).contains(envelope.count), envelope.first == 0x01,
              envelope.dropFirst().first == 0 else {
            throw ProtocolV2Error.invalidRecord("key_rotate")
        }
        return self
    }
}

public struct KeyRotateResponse: Codable, Sendable {
    public let protocolVersion = ProtocolV2.version
    public let status: String
    public let toKeyEpoch: Int
    enum CodingKeys: String, CodingKey {
        case protocolVersion = "protocol_version"
        case status
        case toKeyEpoch = "to_key_epoch"
    }
}

public enum SyncOperation: String, Codable, Sendable, CaseIterable {
    case upsertItem = "upsert_item"
    case updateMeta = "update_meta"
    case deleteItem = "delete_item"
    case upsertGroup = "upsert_group"
    case deleteGroup = "delete_group"
}

public enum SyncLane: String, Codable, Sendable {
    case realtime
    case backfill
    case meta
}

public enum SyncRoute: Sendable, Hashable {
    case hub
    case peer(String)

    public var databaseValue: String {
        switch self {
        case .hub: "hub"
        case .peer(let id): "peer:\(id)"
        }
    }
}

public enum ProtocolV2Error: LocalizedError, Sendable {
    case invalidRecord(String)
    case unsupportedProtocol
    case eventTooLarge
    case authenticationFailed
    case receiptConflict

    public var errorDescription: String? {
        switch self {
        case .invalidRecord(let field): "事件字段无效：\(field)"
        case .unsupportedProtocol: "只支持 Protocol Suite v2"
        case .eventTooLarge: "实时事件超过 1 MiB 上限"
        case .authenticationFailed: "局域网请求认证失败"
        case .receiptConflict: "入站 sender_seq 与既有收据冲突"
        }
    }
}

public struct EventRecord: Codable, Sendable, Hashable {
    public let protocolVersion: Int
    public let cryptoProfile: Int
    public let eventId: String
    public let spaceId: String
    public let keyEpoch: Int
    public let senderDeviceId: String
    public let senderSeq: Int64
    public let syncKey: String
    public let opType: SyncOperation
    public let sourceRevision: String
    public let createdAt: String
    public let envelope: String
    public let envelopeSHA256: String

    enum CodingKeys: String, CodingKey {
        case protocolVersion = "protocol_version"
        case cryptoProfile = "crypto_profile"
        case eventId = "event_id"
        case spaceId = "space_id"
        case keyEpoch = "key_epoch"
        case senderDeviceId = "sender_device_id"
        case senderSeq = "sender_seq"
        case syncKey = "sync_key"
        case opType = "op_type"
        case sourceRevision = "source_revision"
        case createdAt = "created_at"
        case envelope
        case envelopeSHA256 = "envelope_sha256"
    }

    public func validated(authenticatedSpaceId: String? = nil, authenticatedDeviceId: String? = nil) throws -> EventRecord {
        guard protocolVersion == ProtocolV2.version, cryptoProfile == ProtocolV2.cryptoProfile else {
            throw ProtocolV2Error.unsupportedProtocol
        }
        guard eventId == eventId.lowercased(), SyncCrypto.isCanonicalUUIDv7(eventId) else {
            throw ProtocolV2Error.invalidRecord("event_id")
        }
        guard Self.isCanonicalUUID(spaceId), authenticatedSpaceId == nil || spaceId == authenticatedSpaceId else {
            throw ProtocolV2Error.invalidRecord("space_id")
        }
        guard keyEpoch >= 1 else { throw ProtocolV2Error.invalidRecord("key_epoch") }
        guard Self.isCanonicalUUID(senderDeviceId), authenticatedDeviceId == nil || senderDeviceId == authenticatedDeviceId else {
            throw ProtocolV2Error.invalidRecord("sender_device_id")
        }
        guard senderSeq >= 1 else { throw ProtocolV2Error.invalidRecord("sender_seq") }
        guard Self.isCanonicalUUID(syncKey) else { throw ProtocolV2Error.invalidRecord("sync_key") }
        guard SyncCrypto.isCanonicalUUIDv7(sourceRevision) else { throw ProtocolV2Error.invalidRecord("source_revision") }
        guard Database.parseTimestamp(createdAt) != nil, createdAt.count == 24 else {
            throw ProtocolV2Error.invalidRecord("created_at")
        }
        guard envelope.utf8.count <= 1_398_142,
              let bytes = SyncCrypto.base64UrlDecode(envelope), bytes.count >= 30,
              bytes.count <= ProtocolV2.eventEnvelopeLimit,
              SyncCrypto.sha256Hex(bytes) == envelopeSHA256 else {
            throw ProtocolV2Error.invalidRecord("envelope")
        }
        guard (try? JSONEncoder.protocolV2.encode(self).count) ?? .max <= ProtocolV2.eventRecordLimit else {
            throw ProtocolV2Error.eventTooLarge
        }
        return self
    }

    private static func isCanonicalUUID(_ value: String) -> Bool {
        value == value.lowercased() && value.count == 36 && UUID(uuidString: value) != nil
    }
}

public struct EventBatch: Codable, Sendable {
    public let protocolVersion: Int
    public let events: [EventRecord]

    public init(events: [EventRecord]) {
        protocolVersion = ProtocolV2.version
        self.events = events
    }

    enum CodingKeys: String, CodingKey {
        case protocolVersion = "protocol_version"
        case events
    }
}

public struct EventAck: Codable, Sendable, Hashable {
    public let protocolVersion: Int
    public let eventId: String
    public let senderDeviceId: String
    public let senderSeq: Int64
    public let syncKey: String
    public let sourceRevision: String
    public let route: String
    public let status: String
    public let committedAt: String
    public let hubSeq: Int64?
    public let peerDeviceId: String?

    enum CodingKeys: String, CodingKey {
        case protocolVersion = "protocol_version"
        case eventId = "event_id"
        case senderDeviceId = "sender_device_id"
        case senderSeq = "sender_seq"
        case syncKey = "sync_key"
        case sourceRevision = "source_revision"
        case route, status
        case committedAt = "committed_at"
        case hubSeq = "hub_seq"
        case peerDeviceId = "peer_device_id"
    }
}

public struct EventSubmitResponse: Codable, Sendable {
    public let protocolVersion: Int
    public let acks: [EventAck]
    public let rejected: [RejectedEvent]

    enum CodingKeys: String, CodingKey {
        case protocolVersion = "protocol_version"
        case acks, rejected
    }
}

public struct RejectedEvent: Codable, Sendable {
    public let eventId: String
    public let senderDeviceId: String
    public let senderSeq: Int64
    public let code: String
    public let message: String

    enum CodingKeys: String, CodingKey {
        case eventId = "event_id"
        case senderDeviceId = "sender_device_id"
        case senderSeq = "sender_seq"
        case code, message
    }
}

public struct HubEventPage: Codable, Sendable {
    public struct Entry: Codable, Sendable {
        public let hubSeq: Int64
        public let record: EventRecord
        enum CodingKeys: String, CodingKey { case hubSeq = "hub_seq"; case record }
    }
    public let protocolVersion: Int
    public let events: [Entry]
    public let nextSeq: Int64
    public let hasMore: Bool
    public let latestSeq: Int64
    public let minAvailableSeq: Int64
    public let trimmed: Bool
    enum CodingKeys: String, CodingKey {
        case protocolVersion = "protocol_version"; case events
        case nextSeq = "next_seq"; case hasMore = "has_more"
        case latestSeq = "latest_seq"; case minAvailableSeq = "min_available_seq"; case trimmed
    }
}

public struct SyncItemPayload: Codable, Sendable {
    public let payloadVersion: Int
    public let item: ClipboardItemWire
    enum CodingKeys: String, CodingKey { case payloadVersion = "payload_version"; case item }
}

public struct ClipboardGroupWire: Codable, Sendable {
    public let id: String
    public let name: String
    public let icon: String
    public let isHidden: Bool
    public let sortOrder: Int
    public let createdAt: String
    public let updatedAt: String
    public let deletedAt: String?

    enum CodingKeys: String, CodingKey {
        case id, name, icon
        case isHidden = "is_hidden"
        case sortOrder = "sort_order"
        case createdAt = "created_at"
        case updatedAt = "updated_at"
        case deletedAt = "deleted_at"
    }

    public init(
        group: ClipboardGroup, createdAt: String, updatedAt: String, deletedAt: String?
    ) {
        id = group.id
        name = group.name
        icon = group.icon
        isHidden = group.isHidden
        sortOrder = group.sortOrder
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.deletedAt = deletedAt
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        icon = try container.decode(String.self, forKey: .icon)
        isHidden = try container.decode(Bool.self, forKey: .isHidden)
        sortOrder = try container.decode(Int.self, forKey: .sortOrder)
        createdAt = try container.decode(String.self, forKey: .createdAt)
        updatedAt = try container.decode(String.self, forKey: .updatedAt)
        deletedAt = try container.decodeIfPresent(String.self, forKey: .deletedAt)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encode(icon, forKey: .icon)
        try container.encode(isHidden, forKey: .isHidden)
        try container.encode(sortOrder, forKey: .sortOrder)
        try container.encode(createdAt, forKey: .createdAt)
        try container.encode(updatedAt, forKey: .updatedAt)
        if let deletedAt {
            try container.encode(deletedAt, forKey: .deletedAt)
        } else {
            try container.encodeNil(forKey: .deletedAt)
        }
    }

    public var group: ClipboardGroup {
        ClipboardGroup(id: id, name: name, icon: icon, isHidden: isHidden, sortOrder: sortOrder)
    }
}

public struct SyncGroupPayload: Codable, Sendable {
    public let payloadVersion: Int
    public let group: ClipboardGroupWire
    public let deletedAt: String?
    enum CodingKeys: String, CodingKey {
        case payloadVersion = "payload_version"
        case group
        case deletedAt = "deleted_at"
        case groupId = "group_id"
        case updatedByDeviceId = "updated_by_device_id"
        case updatedAt = "updated_at"
    }

    public init(payloadVersion: Int, group: ClipboardGroupWire, deletedAt: String?) {
        self.payloadVersion = payloadVersion
        self.group = group
        self.deletedAt = deletedAt
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        payloadVersion = try container.decode(Int.self, forKey: .payloadVersion)
        if container.contains(.group) {
            group = try container.decode(ClipboardGroupWire.self, forKey: .group)
            deletedAt = try container.decodeIfPresent(String.self, forKey: .deletedAt)
            return
        }

        let raw = try decoder.container(keyedBy: AnyCodingKey.self)
        let legacyKeys = Set([
            CodingKeys.payloadVersion.rawValue, CodingKeys.groupId.rawValue,
            CodingKeys.updatedByDeviceId.rawValue, CodingKeys.updatedAt.rawValue,
            CodingKeys.deletedAt.rawValue,
        ])
        guard Set(raw.allKeys.map(\.stringValue)) == legacyKeys else {
            throw DecodingError.dataCorrupted(
                .init(codingPath: decoder.codingPath, debugDescription: "delete_group 载荷结构无效")
            )
        }
        let groupId = try container.decode(String.self, forKey: .groupId)
        let updatedByDeviceId = try container.decode(String.self, forKey: .updatedByDeviceId)
        let updatedAt = try container.decode(String.self, forKey: .updatedAt)
        let legacyDeletedAt = try container.decode(String.self, forKey: .deletedAt)
        guard updatedByDeviceId == updatedByDeviceId.lowercased(),
              updatedByDeviceId.count == 36, UUID(uuidString: updatedByDeviceId) != nil else {
            throw DecodingError.dataCorrupted(
                .init(codingPath: decoder.codingPath, debugDescription: "delete_group.updated_by_device_id 无效")
            )
        }
        group = ClipboardGroupWire(
            group: ClipboardGroup(
                id: groupId, name: "已删除分组", icon: "🗑️", isHidden: true, sortOrder: 0
            ),
            createdAt: updatedAt, updatedAt: updatedAt, deletedAt: legacyDeletedAt
        )
        deletedAt = legacyDeletedAt
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(payloadVersion, forKey: .payloadVersion)
        try container.encode(group, forKey: .group)
        if let deletedAt {
            try container.encode(deletedAt, forKey: .deletedAt)
        } else {
            try container.encodeNil(forKey: .deletedAt)
        }
    }
}

public enum SparseNullableString: Sendable, Equatable {
    case unchanged
    case value(String?)

    public static func replacing(with value: String?) -> SparseNullableString { .value(value) }
    public var isPresent: Bool {
        if case .value = self { return true }
        return false
    }
    public var replacement: String? {
        guard case .value(let value) = self else { return nil }
        return value
    }
}

public struct SyncMetadataChanges: Codable, Sendable {
    public let isFavorite: Bool?
    public let isPinned: Bool?
    public let isSensitive: Bool?
    public let note: SparseNullableString
    public let groupId: SparseNullableString

    enum CodingKeys: String, CodingKey {
        case isFavorite = "is_favorite"
        case isPinned = "is_pinned"
        case isSensitive = "is_sensitive"
        case note
        case groupId = "group_id"
        case useCount = "use_count"
    }

    public init(
        isFavorite: Bool? = nil,
        isPinned: Bool? = nil,
        isSensitive: Bool? = nil,
        note: SparseNullableString = .unchanged,
        groupId: SparseNullableString = .unchanged
    ) {
        self.isFavorite = isFavorite
        self.isPinned = isPinned
        self.isSensitive = isSensitive
        self.note = note
        self.groupId = groupId
    }

    public var isEmpty: Bool {
        isFavorite == nil && isPinned == nil && isSensitive == nil && !note.isPresent && !groupId.isPresent
    }

    public init(from decoder: Decoder) throws {
        let raw = try decoder.container(keyedBy: AnyCodingKey.self)
        let allowed = Set(CodingKeys.allCases.map(\.rawValue))
        let unknown = raw.allKeys.map(\.stringValue).filter { !allowed.contains($0) }
        guard unknown.isEmpty else {
            throw DecodingError.dataCorrupted(
                .init(codingPath: decoder.codingPath, debugDescription: "changes 含未知字段：\(unknown.joined(separator: ","))")
            )
        }
        guard !raw.allKeys.isEmpty else {
            throw DecodingError.dataCorrupted(
                .init(codingPath: decoder.codingPath, debugDescription: "changes 不能为空")
            )
        }

        let container = try decoder.container(keyedBy: CodingKeys.self)
        isFavorite = container.contains(.isFavorite) ? try container.decode(Bool.self, forKey: .isFavorite) : nil
        isPinned = container.contains(.isPinned) ? try container.decode(Bool.self, forKey: .isPinned) : nil
        isSensitive = container.contains(.isSensitive) ? try container.decode(Bool.self, forKey: .isSensitive) : nil
        note = try Self.decodeNullableString(.note, from: container)
        groupId = try Self.decodeNullableString(.groupId, from: container)
        if container.contains(.useCount) {
            let legacyUseCount = try container.decode(Int.self, forKey: .useCount)
            guard legacyUseCount >= 0 else {
                throw DecodingError.dataCorruptedError(
                    forKey: .useCount, in: container, debugDescription: "use_count 必须为非负整数"
                )
            }
        }
    }

    public func encode(to encoder: Encoder) throws {
        guard !isEmpty else {
            throw EncodingError.invalidValue(
                self,
                .init(codingPath: encoder.codingPath, debugDescription: "changes 不能为空")
            )
        }
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(isFavorite, forKey: .isFavorite)
        try container.encodeIfPresent(isPinned, forKey: .isPinned)
        try container.encodeIfPresent(isSensitive, forKey: .isSensitive)
        try Self.encodeNullableString(note, key: .note, to: &container)
        try Self.encodeNullableString(groupId, key: .groupId, to: &container)
    }

    private static func decodeNullableString(
        _ key: CodingKeys, from container: KeyedDecodingContainer<CodingKeys>
    ) throws -> SparseNullableString {
        guard container.contains(key) else { return .unchanged }
        if try container.decodeNil(forKey: key) { return .value(nil) }
        return .value(try container.decode(String.self, forKey: key))
    }

    private static func encodeNullableString(
        _ value: SparseNullableString,
        key: CodingKeys,
        to container: inout KeyedEncodingContainer<CodingKeys>
    ) throws {
        guard case .value(let replacement) = value else { return }
        if let replacement {
            try container.encode(replacement, forKey: key)
        } else {
            try container.encodeNil(forKey: key)
        }
    }
}

private struct AnyCodingKey: CodingKey {
    let stringValue: String
    let intValue: Int?
    init?(stringValue: String) { self.stringValue = stringValue; intValue = nil }
    init?(intValue: Int) { stringValue = String(intValue); self.intValue = intValue }
}

private extension SyncMetadataChanges.CodingKeys {
    static var allCases: [SyncMetadataChanges.CodingKeys] {
        [.isFavorite, .isPinned, .isSensitive, .note, .groupId, .useCount]
    }
}

public struct SyncMetadataPayload: Codable, Sendable {
    public let payloadVersion: Int
    public let updatedByDeviceId: String
    public let metaUpdatedAt: String
    public let changes: SyncMetadataChanges
    enum CodingKeys: String, CodingKey {
        case payloadVersion = "payload_version"; case updatedByDeviceId = "updated_by_device_id"
        case metaUpdatedAt = "meta_updated_at"; case changes
    }
}

public struct SyncDeletePayload: Codable, Sendable {
    public let payloadVersion: Int
    public let updatedByDeviceId: String
    public let metaUpdatedAt: String
    public let deletedAt: String
    enum CodingKeys: String, CodingKey {
        case payloadVersion = "payload_version"; case updatedByDeviceId = "updated_by_device_id"
        case metaUpdatedAt = "meta_updated_at"; case deletedAt = "deleted_at"
    }
}

public struct ClipboardItemWire: Codable, Sendable {
    public struct SourceApp: Codable, Sendable {
        private static let fallbackAccentStart = "#5B8DEF"
        private static let fallbackAccentEnd = "#3D6CE0"

        public let id: String
        public let name: String
        public let iconHash: String?
        public let accentStart: String
        public let accentEnd: String
        enum CodingKeys: String, CodingKey {
            case id, name; case iconHash = "icon_hash"; case accentStart = "accent_start"; case accentEnd = "accent_end"
        }

        public init(id: String, name: String, iconHash: String?, accentStart: String, accentEnd: String) {
            self.id = id
            self.name = name
            self.iconHash = iconHash
            self.accentStart = accentStart.isEmpty ? Self.fallbackAccentStart : accentStart
            self.accentEnd = accentEnd.isEmpty ? Self.fallbackAccentEnd : accentEnd
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            id = try container.decode(String.self, forKey: .id)
            name = try container.decode(String.self, forKey: .name)
            iconHash = try container.decodeIfPresent(String.self, forKey: .iconHash)
            accentStart = try container.decodeIfPresent(String.self, forKey: .accentStart)
                ?? Self.fallbackAccentStart
            accentEnd = try container.decodeIfPresent(String.self, forKey: .accentEnd)
                ?? Self.fallbackAccentEnd
        }
    }

    public let id: String
    public let kind: String
    public let subKind: String?
    public let groupId: String?
    public let sourceApp: SourceApp?
    public let contentDeviceId: String
    public let contentDeviceName: String
    public let updatedByDeviceId: String
    public let content: String
    public let richContent: String?
    public let contentHash: String
    public let perceptualHash: String?
    public let summary: String
    public let textCharCount: Int
    public let searchText: String?
    public let fileTypes: String?
    public let sizeBytes: Int64
    public let width: Int?
    public let height: Int?
    public let useCount: Int
    public let isFavorite: Bool
    public let isPinned: Bool
    public let isSensitive: Bool
    public let note: String?
    public let blob: BlobReference?
    public let platform: String
    public let createdAt: String
    public let updatedAt: String
    public let metaUpdatedAt: String
    public let deletedAt: String?

    enum CodingKeys: String, CodingKey {
        case id, kind, content, summary, width, height, note, platform
        case subKind = "sub_kind"; case groupId = "group_id"; case sourceApp = "source_app"
        case contentDeviceId = "content_device_id"
        case contentDeviceName = "content_device_name"; case updatedByDeviceId = "updated_by_device_id"
        case richContent = "rich_content"; case contentHash = "content_hash"; case perceptualHash = "perceptual_hash"
        case textCharCount = "text_char_count"; case searchText = "search_text"; case fileTypes = "file_types"
        case sizeBytes = "size_bytes"; case useCount = "use_count"
        case isFavorite = "is_favorite"; case isPinned = "is_pinned"; case isSensitive = "is_sensitive"
        case blob
        case createdAt = "created_at"; case updatedAt = "updated_at"; case metaUpdatedAt = "meta_updated_at"
        case deletedAt = "deleted_at"
    }

    public struct BlobReference: Codable, Sendable {
        public let blobId: String
        public let plaintextSHA256Hex: String
        public let plaintextBytes: Int64
        public let chunkSize: Int
        public let chunkCount: Int
        public let isZip: Bool
        enum CodingKeys: String, CodingKey {
            case blobId = "blob_id"; case plaintextSHA256Hex = "plaintext_sha256_hex"
            case plaintextBytes = "plaintext_bytes"; case chunkSize = "chunk_size"
            case chunkCount = "chunk_count"; case isZip = "is_zip"
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        kind = try container.decode(String.self, forKey: .kind)
        subKind = try container.decodeIfPresent(String.self, forKey: .subKind)
        groupId = try container.decodeIfPresent(String.self, forKey: .groupId)
        sourceApp = try container.decodeIfPresent(SourceApp.self, forKey: .sourceApp)
        contentDeviceId = try container.decode(String.self, forKey: .contentDeviceId)
        contentDeviceName = try container.decode(String.self, forKey: .contentDeviceName)
        updatedByDeviceId = try container.decode(String.self, forKey: .updatedByDeviceId)
        content = try container.decode(String.self, forKey: .content)
        richContent = try container.decodeIfPresent(String.self, forKey: .richContent)
        contentHash = try container.decode(String.self, forKey: .contentHash)
        perceptualHash = try container.decodeIfPresent(String.self, forKey: .perceptualHash)
        summary = try container.decode(String.self, forKey: .summary)
        // Early v2 payloads could encode these required counters as null. Treat
        // only null/missing historical values as zero; type errors still fail.
        textCharCount = try container.decodeIfPresent(Int.self, forKey: .textCharCount) ?? 0
        searchText = try container.decodeIfPresent(String.self, forKey: .searchText)
        fileTypes = try container.decodeIfPresent(String.self, forKey: .fileTypes)
        sizeBytes = try container.decodeIfPresent(Int64.self, forKey: .sizeBytes) ?? 0
        width = try container.decodeIfPresent(Int.self, forKey: .width)
        height = try container.decodeIfPresent(Int.self, forKey: .height)
        useCount = try container.decode(Int.self, forKey: .useCount)
        isFavorite = try container.decode(Bool.self, forKey: .isFavorite)
        isPinned = try container.decode(Bool.self, forKey: .isPinned)
        isSensitive = try container.decode(Bool.self, forKey: .isSensitive)
        note = try container.decodeIfPresent(String.self, forKey: .note)
        blob = try container.decodeIfPresent(BlobReference.self, forKey: .blob)
        platform = try container.decode(String.self, forKey: .platform)
        createdAt = try container.decode(String.self, forKey: .createdAt)
        updatedAt = try container.decode(String.self, forKey: .updatedAt)
        metaUpdatedAt = try container.decode(String.self, forKey: .metaUpdatedAt)
        deletedAt = try container.decodeIfPresent(String.self, forKey: .deletedAt)
    }

    public init(_ item: ClipboardItem, blob: BlobReference? = nil, contentOverride: String? = nil) {
        id = item.syncKey; kind = item.kind.rawValue; subKind = item.subKind?.rawValue; groupId = item.groupId
        sourceApp = item.sourceAppId.map {
            SourceApp(
                id: $0, name: item.sourceAppName ?? $0, iconHash: item.sourceAppIconHash,
                accentStart: item.sourceAppAccentStart, accentEnd: item.sourceAppAccentEnd
            )
        }
        contentDeviceId = item.contentDeviceId; contentDeviceName = item.contentDeviceName
        updatedByDeviceId = item.updatedByDeviceId; content = contentOverride ?? item.content; richContent = item.richContent
        contentHash = item.contentHash; perceptualHash = item.perceptualHash; summary = item.summary
        textCharCount = item.kind == .text ? item.textCharCount : 0
        searchText = item.searchText; fileTypes = item.fileTypes
        sizeBytes = item.sizeBytes; width = item.width; height = item.height
        useCount = item.useCount; isFavorite = item.isFavorite; isPinned = item.isPinned
        isSensitive = item.isSensitive; note = item.note; self.blob = blob; platform = item.platform
        createdAt = Database.timestamp(item.createdAt); updatedAt = Database.timestamp(item.updatedAt)
        metaUpdatedAt = Database.timestamp(item.metaUpdatedAt); deletedAt = item.deletedAt.map(Database.timestamp)
    }

    public func item(syncKey: String, sourceRevision: String, dataDirectory: URL) throws -> ClipboardItem {
        let fields = [content, searchText ?? "", richContent ?? "", note ?? ""]
        guard fields.allSatisfy({ $0.lengthOfBytes(using: .utf8) <= ProtocolV2.inlineBlobLimit }),
              fields.reduce(0, { $0 + $1.lengthOfBytes(using: .utf8) }) <= ProtocolV2.eventPlaintextLimit else {
            throw ProtocolV2Error.eventTooLarge
        }
        guard let kind = ClipboardKind(rawValue: kind),
              let created = Database.parseTimestamp(createdAt),
              let updated = Database.parseTimestamp(updatedAt),
              let meta = Database.parseTimestamp(metaUpdatedAt) else {
            throw ProtocolV2Error.invalidRecord("item")
        }
        let parsedSubKind = subKind.flatMap(ClipboardSubKind.init(rawValue:))
        guard subKind == nil || parsedSubKind != nil,
              (platform == "macos" || platform == "windows" || platform == "android"),
              Self.isCanonicalUUID(contentDeviceId), Self.isCanonicalUUID(updatedByDeviceId),
              contentDeviceName.count <= 80,
              groupId == nil || Self.isCanonicalUUID(groupId!),
              Self.isLowerHex(contentHash, bytes: 32),
              perceptualHash == nil || Self.isLowerHex(perceptualHash!, bytes: 32),
              textCharCount >= 0, (kind == .text || textCharCount == 0), sizeBytes >= 0, useCount >= 0,
              width.map({ $0 > 0 }) ?? true, height.map({ $0 > 0 }) ?? true,
              createdAt.count == 24, updatedAt.count == 24, metaUpdatedAt.count == 24,
              deletedAt == nil || (deletedAt!.count == 24 && Database.parseTimestamp(deletedAt!) != nil),
              sourceApp.map({ app in
                  !app.id.isEmpty && app.id.utf8.count <= 255 && !app.name.isEmpty && app.name.count <= 80
                    && (app.iconHash == nil || Self.isLowerHex(app.iconHash!, bytes: 32))
                    && Self.isHexColor(app.accentStart) && Self.isHexColor(app.accentEnd)
              }) ?? true else {
            throw ProtocolV2Error.invalidRecord("item_fields")
        }
        let expectsRichContent = kind == .text && (parsedSubKind == .html || parsedSubKind == .rtf)
        guard expectsRichContent ? (richContent?.isEmpty == false) : richContent == nil else {
            throw ProtocolV2Error.invalidRecord("rich_content")
        }
        if let blob {
            guard blob.plaintextBytes >= 0 else { throw ProtocolV2Error.invalidRecord("blob_reference") }
            let expectedChunks = blob.plaintextBytes == 0 ? 1 : Int(
                (blob.plaintextBytes - 1) / Int64(ProtocolV2.blobChunkBytes) + 1
            )
            guard blob.chunkSize == ProtocolV2.blobChunkBytes,
                  blob.chunkCount == expectedChunks, blob.chunkCount > 0, blob.chunkCount <= 1_000_000,
                  Self.isLowerHex(blob.blobId, bytes: 32),
                  Self.isLowerHex(blob.plaintextSHA256Hex, bytes: 32),
                  !blob.isZip || kind == .files else {
                throw ProtocolV2Error.invalidRecord("blob_reference")
            }
        }
        var localContent = content
        if kind == .image, blob == nil {
            guard let bytes = SyncCrypto.base64UrlDecode(content), bytes.count <= ProtocolV2.inlineBlobLimit,
                  SyncCrypto.sha256Hex(bytes) == contentHash else {
                throw ProtocolV2Error.invalidRecord("inline_image")
            }
            localContent = "images/\(contentHash).png"
            let destination = dataDirectory.appendingPathComponent(localContent)
            if !FileManager.default.fileExists(atPath: destination.path) { try bytes.write(to: destination, options: .atomic) }
        }
        return ClipboardItem(
            id: syncKey, syncKey: syncKey, kind: kind, subKind: subKind.flatMap(ClipboardSubKind.init(rawValue:)),
            groupId: groupId, sourceAppId: sourceApp?.id, sourceAppName: sourceApp?.name,
            sourceAppIconHash: sourceApp?.iconHash, sourceAppAccentStart: sourceApp?.accentStart ?? "#2B8FF7",
            sourceAppAccentEnd: sourceApp?.accentEnd ?? "#1B80F4", sourceRevision: sourceRevision,
            contentDeviceId: contentDeviceId, contentDeviceName: contentDeviceName,
            updatedByDeviceId: updatedByDeviceId, content: localContent, richContent: richContent,
            contentHash: contentHash, perceptualHash: perceptualHash, summary: summary,
            textCharCount: textCharCount, searchText: searchText, fileTypes: fileTypes,
            sizeBytes: sizeBytes, width: width, height: height, thumbnailFile: nil,
            useCount: useCount, isFavorite: isFavorite, isPinned: isPinned, isSensitive: isSensitive,
            note: note, blobId: blob?.blobId, remoteFileState: blob == nil ? nil : "available",
            platform: platform, createdAt: created, updatedAt: updated, metaUpdatedAt: meta,
            deletedAt: try deletedAt.map { value in
                guard let date = Database.parseTimestamp(value) else { throw ProtocolV2Error.invalidRecord("deleted_at") }
                return date
            },
            syncFacts: .init(lanAckedPeers: [], hubAckedSeq: nil, blobLocalReady: blob == nil, blobHubReady: false, lastError: nil)
        )
    }

    private static func isCanonicalUUID(_ value: String) -> Bool {
        value == value.lowercased() && value.count == 36 && UUID(uuidString: value) != nil
    }

    private static func isLowerHex(_ value: String, bytes: Int) -> Bool {
        value.utf8.count == bytes * 2 && value.utf8.allSatisfy {
            ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102)
        }
    }

    private static func isHexColor(_ value: String) -> Bool {
        guard value.utf8.count == 7, value.first == "#" else { return false }
        return value.dropFirst().utf8.allSatisfy {
            ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102) || ($0 >= 65 && $0 <= 70)
        }
    }
}

public struct ProtocolErrorEnvelope: Codable, Sendable {
    public struct Detail: Codable, Sendable { public let code: String; public let message: String }
    public let protocolVersion = ProtocolV2.version
    public let error: Detail
    enum CodingKeys: String, CodingKey { case protocolVersion = "protocol_version"; case error }
}

public struct LANRequestAuthenticator: Sendable {
    public let deviceId: String
    public let spaceId: String
    public let keyEpoch: Int
    public let key: SymmetricKey

    public func headers(method: HTTPMethod, pathAndQuery: String, now: Date = Date()) -> HTTPHeaders {
        let timestamp = String(Int64(now.timeIntervalSince1970))
        let signature = SyncCrypto.lanHmacSignature(
            method: method.rawValue, pathAndQuery: pathAndQuery, timestamp: timestamp,
            deviceId: deviceId, spaceId: spaceId, keyEpoch: keyEpoch, lanAuthKey: key
        )
        var headers = HTTPHeaders()
        headers.add(name: "X-PurePaste-Protocol", value: "2")
        headers.add(name: "X-Device-Id", value: deviceId)
        headers.add(name: "X-Space-Id", value: spaceId)
        headers.add(name: "X-Key-Epoch", value: String(keyEpoch))
        headers.add(name: "X-Timestamp", value: timestamp)
        headers.add(name: "X-Lan-Signature", value: signature)
        return headers
    }

    public func validate(method: HTTPMethod, pathAndQuery: String, headers: HTTPHeaders, now: Date = Date()) -> Bool {
        guard headers.first(name: "X-PurePaste-Protocol") == "2",
              headers.first(name: "X-Device-Id") == deviceId,
              headers.first(name: "X-Space-Id") == spaceId,
              headers.first(name: "X-Key-Epoch") == String(keyEpoch),
              let timestamp = headers.first(name: "X-Timestamp"),
              !timestamp.isEmpty, timestamp.first != "0",
              timestamp.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }), let seconds = Int64(timestamp),
              abs(Int64(now.timeIntervalSince1970) - seconds) <= ProtocolV2.timestampSkew,
              let supplied = headers.first(name: "X-Lan-Signature"), supplied.count == 64,
              supplied.utf8.allSatisfy({ ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102) }) else { return false }
        let expected = SyncCrypto.lanHmacSignature(
            method: method.rawValue, pathAndQuery: pathAndQuery, timestamp: timestamp,
            deviceId: deviceId, spaceId: spaceId, keyEpoch: keyEpoch, lanAuthKey: key
        )
        return SyncCrypto.secureCompare(Data(supplied.utf8), Data(expected.utf8))
    }
}

extension JSONEncoder {
    static var protocolV2: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }
}

extension JSONDecoder {
    static var protocolV2: JSONDecoder { JSONDecoder() }
}
