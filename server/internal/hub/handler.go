package hub

import (
	"crypto/subtle"
	"database/sql"
	"encoding/json"
	"errors"
	"net/http"
	"os"
	"strconv"
	"strings"
	"sync"

	"purepaste.local/server/internal/config"
	"purepaste.local/server/internal/store"
)

type authContext struct {
	spaceID  string
	deviceID string
	keyEpoch int
}

type Server struct {
	cfg   config.Config
	store *store.Store

	mu      sync.RWMutex
	clients map[string]map[*wsClient]struct{}
}

func NewServer(cfg config.Config, dataStore *store.Store) *Server {
	return &Server{cfg: cfg, store: dataStore, clients: make(map[string]map[*wsClient]struct{})}
}

func (s *Server) Handler() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /v2/health", s.handleHealth)
	mux.HandleFunc("GET /v2/ws", s.withAuth(s.handleWS))
	mux.HandleFunc("POST /v2/events", s.withAuth(s.handlePostEvents))
	mux.HandleFunc("GET /v2/events", s.withAuth(s.handleGetEvents))
	mux.HandleFunc("POST /v2/events/apply-acks", s.withAuth(s.handleApplyAcks))
	mux.HandleFunc("GET /v2/events/records", s.withAuth(s.handleRecords))
	mux.HandleFunc("DELETE /v2/events/{seq}", s.withAuth(s.handleDeleteEvent))
	mux.HandleFunc("POST /v2/events/clear", s.withAuth(s.handleClearEvents))
	mux.HandleFunc("PUT /v2/devices/current", s.withAuth(s.handlePutCurrentDevice))
	mux.HandleFunc("GET /v2/devices", s.withAuth(s.handleDevices))
	mux.HandleFunc("DELETE /v2/devices/{device_id}", s.withAuth(s.handleDeleteDevice))
	mux.HandleFunc("HEAD /v2/blobs/{blob_id}", s.withAuth(s.handleHeadBlob))
	mux.HandleFunc("PUT /v2/blobs/{blob_id}/chunks/{index}", s.withAuth(s.handlePutBlobChunk))
	mux.HandleFunc("GET /v2/blobs/{blob_id}/chunks/{index}", s.withAuth(s.handleGetBlobChunk))
	mux.HandleFunc("POST /v2/blobs/{blob_id}/complete", s.withAuth(s.handleCompleteBlob))
	mux.HandleFunc("PUT /v2/assets/app-icon/{icon_hash}", s.withAuth(s.handlePutAppIcon))
	mux.HandleFunc("GET /v2/assets/app-icon/{icon_hash}", s.withAuth(s.handleGetAppIcon))
	mux.HandleFunc("/v1/", s.rejectLegacy)
	mux.HandleFunc("/lan/v1/", s.rejectLegacy)
	mux.HandleFunc("/", func(w http.ResponseWriter, _ *http.Request) {
		writeAPIError(w, fail(http.StatusNotFound, "endpoint_not_found", "请求的 Hub 端点不存在"))
	})
	return s.versionGate(mux)
}

func (s *Server) versionGate(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("X-PurePaste-Protocol", strconv.Itoa(ProtocolVersion))
		if r.URL.Path == "/v1" || r.URL.Path == "/lan/v1" || strings.HasPrefix(r.URL.Path, "/v1/") || strings.HasPrefix(r.URL.Path, "/lan/v1/") {
			writeAPIError(w, fail(http.StatusUpgradeRequired, "unsupported_protocol_version", "协议版本 1 已停用，请升级到协议版本 2"))
			return
		}
		if r.URL.Path == "/v2" || r.URL.Path == "/lan/v2" || strings.HasPrefix(r.URL.Path, "/v2/") || strings.HasPrefix(r.URL.Path, "/lan/v2/") {
			version := r.Header.Get("X-PurePaste-Protocol")
			if version == "" {
				writeAPIError(w, fail(http.StatusUpgradeRequired, "protocol_version_required", "缺少 X-PurePaste-Protocol: 2"))
				return
			}
			if version != strconv.Itoa(ProtocolVersion) {
				writeAPIError(w, fail(http.StatusUpgradeRequired, "unsupported_protocol_version", "协议版本不受支持，请升级到版本 2"))
				return
			}
		}
		next.ServeHTTP(w, r)
	})
}

func (s *Server) rejectLegacy(w http.ResponseWriter, _ *http.Request) {
	writeAPIError(w, fail(http.StatusUpgradeRequired, "unsupported_protocol_version", "协议版本 1 已停用，请升级到协议版本 2"))
}

func (s *Server) withAuth(next func(http.ResponseWriter, *http.Request, authContext)) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		authorization := strings.TrimSpace(r.Header.Get("Authorization"))
		const prefix = "Bearer "
		if s.cfg.HubToken == "" || !strings.HasPrefix(authorization, prefix) {
			writeAPIError(w, fail(http.StatusForbidden, "invalid_hub_token", "Hub Token 缺失或无效"))
			return
		}
		providedToken := strings.TrimPrefix(authorization, prefix)
		if subtle.ConstantTimeCompare([]byte(providedToken), []byte(s.cfg.HubToken)) != 1 {
			writeAPIError(w, fail(http.StatusForbidden, "invalid_hub_token", "Hub Token 缺失或无效"))
			return
		}
		spaceID := strings.TrimSpace(r.Header.Get("X-Space-Id"))
		deviceID := strings.TrimSpace(r.Header.Get("X-Device-Id"))
		epochText := strings.TrimSpace(r.Header.Get("X-Key-Epoch"))
		epoch64, err := strconv.ParseInt(epochText, 10, 32)
		if !isUUIDVersion(spaceID, 4, 7) || !isUUIDVersion(deviceID, 4) || err != nil || epoch64 < 1 || strconv.FormatInt(epoch64, 10) != epochText {
			writeAPIError(w, fail(http.StatusForbidden, "invalid_hub_identity", "空间、设备或密钥代次认证头无效"))
			return
		}
		epoch := int(epoch64)
		if s.cfg.SpaceID != "" && spaceID != s.cfg.SpaceID {
			writeAPIError(w, fail(http.StatusForbidden, "space_mismatch", "请求空间与 Hub 配置空间不一致"))
			return
		}
		if s.cfg.KeyEpoch > 0 && epoch != s.cfg.KeyEpoch {
			writeAPIError(w, fail(http.StatusForbidden, "key_epoch_mismatch", "请求密钥代次与 Hub 当前代次不一致"))
			return
		}
		if err := s.store.EnsureSpaceEpoch(r.Context(), spaceID, epoch, s.cfg.KeyEpoch > 0); err != nil {
			if errors.Is(err, store.ErrKeyEpochMismatch) {
				writeAPIError(w, fail(http.StatusForbidden, "key_epoch_mismatch", "请求密钥代次与 Hub 当前代次不一致"))
			} else {
				writeAPIError(w, fail(http.StatusInternalServerError, "storage_error", "无法确认 Hub 空间状态"))
			}
			return
		}
		revoked, err := s.store.IsDeviceRevoked(r.Context(), spaceID, deviceID)
		if err != nil {
			writeAPIError(w, fail(http.StatusInternalServerError, "storage_error", "无法确认设备状态"))
			return
		}
		if revoked {
			writeAPIError(w, fail(http.StatusForbidden, "device_revoked", "设备已被撤销"))
			return
		}
		if err := s.store.TouchDevice(r.Context(), spaceID, deviceID, epoch); err != nil {
			writeAPIError(w, fail(http.StatusInternalServerError, "storage_error", "无法刷新设备状态"))
			return
		}
		next(w, r, authContext{spaceID: spaceID, deviceID: deviceID, keyEpoch: epoch})
	}
}

func (s *Server) handleHealth(w http.ResponseWriter, r *http.Request) {
	response := map[string]any{
		"protocol_version":            ProtocolVersion,
		"supported_protocol_versions": []int{ProtocolVersion},
		"crypto_profile":              CryptoProfile,
		"envelope_version":            EnvelopeVersion,
		"tls_min":                     "1.2",
		"transports":                  []string{"https", "wss"},
		"limits": map[string]int{
			"event_plaintext_bytes":   1_048_576,
			"event_record_json_bytes": maxEventRecordBytes,
			"event_batch_json_bytes":  maxEventBatchBytes,
			"event_batch_count":       maxEventBatchCount,
			"ws_read_limit_min_bytes": minimumWSReadLimit,
			"blob_chunk_bytes":        protocolBlobChunkBytes,
		},
		"capabilities": map[string]bool{
			"hub_apply_ack":         true,
			"frozen_blob_complete":  true,
			"pairing_commit_reveal": true,
		},
		"quota": map[string]any{
			"max_bytes":      s.maxStorageBytes(),
			"retention_days": s.cfg.MaxEventDays,
			"blob_ttl_days":  s.cfg.BlobTTLDays,
		},
		"server_time": store.NowText(),
	}
	spaceID := strings.TrimSpace(r.Header.Get("X-Space-Id"))
	if isUUIDVersion(spaceID, 4, 7) {
		stats, err := s.store.StorageStats(r.Context(), spaceID)
		if err != nil {
			writeAPIError(w, fail(http.StatusInternalServerError, "storage_error", "无法读取空间统计"))
			return
		}
		response["space_stats"] = stats
	}
	writeJSON(w, http.StatusOK, response)
}

func (s *Server) maxStorageBytes() int64 {
	const gib = int64(1024 * 1024 * 1024)
	if s.cfg.MaxBlobStorageGB <= 0 || s.cfg.MaxBlobStorageGB > (1<<63-1)/gib {
		return 0
	}
	return s.cfg.MaxBlobStorageGB * gib
}

type postEventsRequest struct {
	ProtocolVersion int               `json:"protocol_version"`
	Events          []json.RawMessage `json:"events"`
}

type rejectedEvent struct {
	EventID        string `json:"event_id"`
	SenderDeviceID string `json:"sender_device_id"`
	SenderSeq      int64  `json:"sender_seq"`
	Code           string `json:"code"`
	Message        string `json:"message"`
}

func (s *Server) handlePostEvents(w http.ResponseWriter, r *http.Request, auth authContext) {
	var request postEventsRequest
	if apiErr := decodeJSON(r, maxEventBatchBytes, &request); apiErr != nil {
		writeAPIError(w, apiErr)
		return
	}
	if apiErr := validateBodyVersion(request.ProtocolVersion); apiErr != nil {
		writeAPIError(w, apiErr)
		return
	}
	if len(request.Events) > maxEventBatchCount {
		writeAPIError(w, fail(http.StatusBadRequest, "event_batch_too_large", "单批事件不能超过 100 条"))
		return
	}
	acks := make([]store.EventAck, 0, len(request.Events))
	rejected := make([]rejectedEvent, 0)
	for _, rawRecord := range request.Events {
		var record store.EventRecord
		if len(rawRecord) > maxEventRecordBytes || json.Unmarshal(rawRecord, &record) != nil {
			rejected = append(rejected, rejectedEvent{EventID: record.EventID, SenderDeviceID: record.SenderDeviceID, SenderSeq: record.SenderSeq, Code: "invalid_event_record", Message: "事件记录 JSON 无效或超过大小限制"})
			continue
		}
		if apiErr := validateEventRecord(record, auth.spaceID, auth.deviceID, auth.keyEpoch); apiErr != nil {
			rejected = append(rejected, rejectedEvent{EventID: record.EventID, SenderDeviceID: record.SenderDeviceID, SenderSeq: record.SenderSeq, Code: apiErr.Code, Message: apiErr.Message})
			continue
		}
		result, err := s.store.AppendEvent(r.Context(), record)
		if err != nil {
			code, message := "storage_error", "Hub 无法持久化事件"
			if errors.Is(err, store.ErrSenderSeqConflict) {
				code, message = "sender_seq_conflict", "发送序号已绑定到另一事件"
			} else if errors.Is(err, store.ErrEventIDConflict) {
				code, message = "event_id_conflict", "事件 ID 已绑定到另一发送序号"
			}
			rejected = append(rejected, rejectedEvent{EventID: record.EventID, SenderDeviceID: record.SenderDeviceID, SenderSeq: record.SenderSeq, Code: code, Message: message})
			continue
		}
		acks = append(acks, s.store.IngestAck(result.Event, !result.Inserted))
		if result.Inserted {
			s.broadcastEvent(result.Event)
		}
	}
	writeJSON(w, http.StatusOK, map[string]any{"protocol_version": ProtocolVersion, "acks": acks, "rejected": rejected})
}

func (s *Server) handleGetEvents(w http.ResponseWriter, r *http.Request, auth authContext) {
	after, err := parseStrictNonNegative(r.URL.Query().Get("after"), 0)
	if err != nil {
		writeAPIError(w, fail(http.StatusBadRequest, "invalid_cursor", "after 必须是规范非负十进制整数"))
		return
	}
	limit64, err := parseStrictNonNegative(r.URL.Query().Get("limit"), 100)
	if err != nil || limit64 < 1 || limit64 > 100 {
		writeAPIError(w, fail(http.StatusBadRequest, "invalid_limit", "limit 必须在 1 到 100 之间"))
		return
	}
	events, next, hasMore, latest, minimum, err := s.store.ListEventsAfter(r.Context(), auth.spaceID, after, int(limit64))
	if err != nil {
		writeAPIError(w, fail(http.StatusInternalServerError, "storage_error", "无法读取事件回补页"))
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"protocol_version":  ProtocolVersion,
		"events":            events,
		"next_seq":          next,
		"has_more":          hasMore,
		"latest_seq":        latest,
		"min_available_seq": minimum,
		"trimmed":           after < minimum,
	})
}

type applyAcksRequest struct {
	ProtocolVersion int              `json:"protocol_version"`
	Acks            []store.EventAck `json:"acks"`
}

func (s *Server) handleApplyAcks(w http.ResponseWriter, r *http.Request, auth authContext) {
	var request applyAcksRequest
	if apiErr := decodeJSON(r, 512*1024, &request); apiErr != nil {
		writeAPIError(w, apiErr)
		return
	}
	if apiErr := validateBodyVersion(request.ProtocolVersion); apiErr != nil {
		writeAPIError(w, apiErr)
		return
	}
	if len(request.Acks) > 100 {
		writeAPIError(w, fail(http.StatusBadRequest, "ack_batch_too_large", "单批 ACK 不能超过 100 条"))
		return
	}
	accepted := make([]store.EventAck, 0, len(request.Acks))
	for _, ack := range request.Acks {
		if apiErr := validateApplyAck(ack, auth.deviceID); apiErr != nil {
			writeAPIError(w, apiErr)
			return
		}
		committed, senderID, err := s.store.CommitApplyAck(r.Context(), auth.spaceID, auth.deviceID, ack)
		if errors.Is(err, sql.ErrNoRows) {
			writeAPIError(w, fail(http.StatusNotFound, "event_not_found", "ACK 对应的 Hub 事件不存在"))
			return
		}
		if errors.Is(err, store.ErrManifestMismatch) {
			writeAPIError(w, fail(http.StatusConflict, "ack_event_mismatch", "ACK 与 Hub 事件身份不一致"))
			return
		}
		if err != nil {
			writeAPIError(w, fail(http.StatusInternalServerError, "storage_error", "无法持久化 Hub apply ACK"))
			return
		}
		accepted = append(accepted, committed)
		s.sendAckToDevice(auth.spaceID, senderID, committed)
	}
	writeJSON(w, http.StatusOK, map[string]any{"protocol_version": ProtocolVersion, "accepted": accepted})
}

func (s *Server) handleRecords(w http.ResponseWriter, r *http.Request, auth authContext) {
	before, err := parseStrictNonNegative(r.URL.Query().Get("before"), 0)
	if err != nil {
		writeAPIError(w, fail(http.StatusBadRequest, "invalid_cursor", "before 必须是规范非负十进制整数"))
		return
	}
	limit, err := parseStrictNonNegative(r.URL.Query().Get("limit"), 30)
	if err != nil || limit < 1 || limit > 100 {
		writeAPIError(w, fail(http.StatusBadRequest, "invalid_limit", "limit 必须在 1 到 100 之间"))
		return
	}
	records, next, hasMore, total, err := s.store.ListRecordsBefore(r.Context(), auth.spaceID, before, int(limit))
	if err != nil {
		writeAPIError(w, fail(http.StatusInternalServerError, "storage_error", "无法读取云端记录"))
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"protocol_version": ProtocolVersion, "records": records, "next_before_seq": next, "has_more": hasMore, "total": total})
}

func (s *Server) handleDeleteEvent(w http.ResponseWriter, r *http.Request, auth authContext) {
	seq, err := parseStrictNonNegative(r.PathValue("seq"), -1)
	if err != nil || seq < 1 {
		writeAPIError(w, fail(http.StatusBadRequest, "invalid_event_seq", "事件序号必须是正整数"))
		return
	}
	if _, err := s.store.DeleteEvent(r.Context(), auth.spaceID, seq); errors.Is(err, sql.ErrNoRows) {
		writeAPIError(w, fail(http.StatusNotFound, "event_not_found", "云端记录不存在"))
		return
	} else if err != nil {
		writeAPIError(w, fail(http.StatusInternalServerError, "storage_error", "无法删除云端记录"))
		return
	}
	w.WriteHeader(http.StatusNoContent)
}

type clearEventsRequest struct {
	ProtocolVersion int    `json:"protocol_version"`
	ThroughSeq      int64  `json:"through_seq"`
	ConfirmSpaceID  string `json:"confirm_space_id"`
	DeleteBlobs     bool   `json:"delete_blobs"`
}

func (s *Server) handleClearEvents(w http.ResponseWriter, r *http.Request, auth authContext) {
	var request clearEventsRequest
	if apiErr := decodeJSON(r, 64*1024, &request); apiErr != nil {
		writeAPIError(w, apiErr)
		return
	}
	if apiErr := validateBodyVersion(request.ProtocolVersion); apiErr != nil {
		writeAPIError(w, apiErr)
		return
	}
	if request.ConfirmSpaceID != auth.spaceID {
		writeAPIError(w, fail(http.StatusConflict, "space_confirmation_mismatch", "确认空间与当前认证空间不一致"))
		return
	}
	result, err := s.store.ClearEvents(r.Context(), auth.spaceID, request.ThroughSeq, request.DeleteBlobs)
	if errors.Is(err, store.ErrEventsAdvanced) {
		writeAPIError(w, fail(http.StatusConflict, "events_advanced", "云端事件已前进，请刷新后重试"))
		return
	}
	if errors.Is(err, store.ErrBlobBusy) {
		writeAPIError(w, mapStoreError(err))
		return
	}
	if err != nil {
		writeAPIError(w, fail(http.StatusInternalServerError, "storage_error", "无法清空云端中转记录"))
		return
	}
	s.broadcastRecordsCleared(auth.spaceID, result)
	writeJSON(w, http.StatusOK, map[string]any{
		"protocol_version":    ProtocolVersion,
		"deleted_events":      result.DeletedEvents,
		"deleted_blobs":       result.DeletedBlobs,
		"cleared_through_seq": result.ClearedThroughSeq,
		"latest_seq":          result.LatestSeq,
		"min_available_seq":   result.MinAvailableSeq,
	})
}

func mapStoreError(err error) *apiError {
	switch {
	case errors.Is(err, store.ErrBlobNotFound):
		return fail(http.StatusNotFound, "blob_not_found", "Blob 不存在")
	case errors.Is(err, store.ErrBlobNotFrozen):
		return fail(http.StatusConflict, "blob_not_complete", "Blob 尚未完成冻结")
	case errors.Is(err, store.ErrBlobFrozen):
		return fail(http.StatusConflict, "blob_frozen", "Blob 已冻结，不能再修改")
	case errors.Is(err, store.ErrBlobBusy):
		return fail(http.StatusConflict, "blob_busy", "Blob 存在活跃传输，请稍后重试")
	case errors.Is(err, store.ErrChunkConflict):
		return fail(http.StatusConflict, "chunk_conflict", "相同分块序号已存在不同内容")
	case errors.Is(err, store.ErrChunkLength):
		return fail(http.StatusBadRequest, "chunk_length_mismatch", "分块实际长度与 X-Chunk-Length 不一致")
	case errors.Is(err, store.ErrChunkSHA256):
		return fail(http.StatusBadRequest, "chunk_sha256_mismatch", "分块实际 SHA-256 与 X-Chunk-Sha256 不一致")
	case errors.Is(err, store.ErrQuotaExceeded):
		return fail(http.StatusInsufficientStorage, "quota_exceeded", "Hub 密文存储配额不足")
	case errors.Is(err, store.ErrManifestMismatch):
		return fail(http.StatusConflict, "manifest_mismatch", "Blob 清单与已验证分块不一致")
	case errors.Is(err, os.ErrNotExist):
		return fail(http.StatusNotFound, "not_found", "请求的资源不存在")
	default:
		return fail(http.StatusInternalServerError, "storage_error", "Hub 持久化存储操作失败")
	}
}
