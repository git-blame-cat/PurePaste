package hub

import (
	"crypto/subtle"
	"encoding/json"
	"errors"
	"net/http"
	"strconv"
	"strings"
	"sync"

	"purepaste.local/server/internal/config"
	"purepaste.local/server/internal/store"
)

type authContext struct {
	spaceID              string
	deviceID             string
	keyEpoch             int
	supportsMemberEntity bool
}

type Server struct {
	cfg   config.Config
	store *store.Store

	mu      sync.RWMutex
	clients map[string]map[*wsClient]struct{}
	wsWG    sync.WaitGroup
}

func NewServer(cfg config.Config, dataStore *store.Store) *Server {
	return &Server{
		cfg:     cfg,
		store:   dataStore,
		clients: make(map[string]map[*wsClient]struct{}),
	}
}

func (s *Server) Handler() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /v3/health", s.handleHealth)
	mux.HandleFunc("GET /v3/ws", s.withAuth(false, s.handleWS))
	mux.HandleFunc("POST /v3/sync", s.withAuth(false, s.handleSync))
	mux.HandleFunc("GET /v3/records", s.withAuth(false, s.handleRecords))
	mux.HandleFunc("GET /v3/devices", s.withAuth(false, s.handleDevices))
	mux.HandleFunc("PUT /v3/devices/current", s.withAuth(false, s.handlePutCurrentDevice))
	mux.HandleFunc("DELETE /v3/devices/{device_id}", s.withAuth(false, s.handleDeleteDevice))
	mux.HandleFunc("POST /v3/space/reset", s.withAuth(false, s.handleResetSpace))
	mux.HandleFunc("POST /v3/space/cutover", s.withAuth(true, s.handleEpochCutover))
	mux.HandleFunc("POST /v3/blobs/check", s.withAuth(false, s.handleCheckBlobs))
	mux.HandleFunc("HEAD /v3/blobs/{blob_id}", s.withAuth(false, s.handleHeadBlob))
	mux.HandleFunc("PUT /v3/blobs/{blob_id}/chunks/{index}", s.withAuth(false, s.handlePutBlobChunk))
	mux.HandleFunc("GET /v3/blobs/{blob_id}/chunks/{index}", s.withAuth(false, s.handleGetBlobChunk))
	mux.HandleFunc("POST /v3/blobs/{blob_id}/complete", s.withAuth(false, s.handleCompleteBlob))
	mux.HandleFunc("/", func(w http.ResponseWriter, _ *http.Request) {
		writeAPIError(w, fail(http.StatusNotFound, "endpoint_not_found", "请求的 Hub 端点不存在"))
	})
	return s.versionGate(mux)
}

func (s *Server) versionGate(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("X-PurePaste-Protocol", strconv.Itoa(ProtocolVersion))
		path := r.URL.Path
		// 硬拒绝全部旧版 v1 / v2（不进入认证、不解析正文、不降级）
		if path == "/v1" || path == "/v2" || path == "/lan/v1" || path == "/lan/v2" ||
			strings.HasPrefix(path, "/v1/") || strings.HasPrefix(path, "/v2/") ||
			strings.HasPrefix(path, "/lan/v1/") || strings.HasPrefix(path, "/lan/v2/") {
			writeAPIError(w, fail(http.StatusUpgradeRequired, "unsupported_protocol_version", "协议版本已停用，请将所有设备升级到支持 Protocol Suite v3 的最新版本"))
			return
		}
		if path == "/v3" || strings.HasPrefix(path, "/v3/") {
			version := r.Header.Get("X-PurePaste-Protocol")
			if version == "" {
				// 兼容 Docker/Nginx/Caddy 无头健康探针；若显式携带错误版本仍硬拒绝
				if r.Method == http.MethodGet && path == "/v3/health" {
					next.ServeHTTP(w, r)
					return
				}
				writeAPIError(w, fail(http.StatusUpgradeRequired, "protocol_version_required", "缺少 X-PurePaste-Protocol: 3"))
				return
			}
			if version != strconv.Itoa(ProtocolVersion) {
				writeAPIError(w, fail(http.StatusUpgradeRequired, "unsupported_protocol_version", "协议版本不受支持，请升级到 Protocol Suite v3"))
				return
			}
		}
		next.ServeHTTP(w, r)
	})
}

func (s *Server) withAuth(allowEpochTransition bool, next func(http.ResponseWriter, *http.Request, authContext)) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		authorization := strings.TrimSpace(r.Header.Get("Authorization"))
		const prefix = "Bearer "
		if s.cfg.HubToken == "" || !strings.HasPrefix(authorization, prefix) {
			writeAPIError(w, fail(http.StatusUnauthorized, "invalid_hub_token", "Hub Token 缺失或无效"))
			return
		}
		providedToken := strings.TrimPrefix(authorization, prefix)
		if subtle.ConstantTimeCompare([]byte(providedToken), []byte(s.cfg.HubToken)) != 1 {
			writeAPIError(w, fail(http.StatusUnauthorized, "invalid_hub_token", "Hub Token 缺失或无效"))
			return
		}
		spaceID := strings.TrimSpace(r.Header.Get("X-Space-Id"))
		deviceID := strings.TrimSpace(r.Header.Get("X-Device-Id"))
		epochText := strings.TrimSpace(r.Header.Get("X-Key-Epoch"))
		epoch64, err := strconv.ParseInt(epochText, 10, 32)
		if !isUUIDVersion(spaceID, 4, 7) || !isUUIDVersion(deviceID, 4) || err != nil || epoch64 < 1 || strconv.FormatInt(epoch64, 10) != epochText {
			writeAPIError(w, fail(http.StatusUnauthorized, "invalid_hub_identity", "空间、设备或密钥代次认证头无效"))
			return
		}
		epoch := int(epoch64)
		if s.cfg.SpaceID != "" && spaceID != s.cfg.SpaceID {
			writeAPIError(w, fail(http.StatusForbidden, "space_mismatch", "请求空间与 Hub 配置空间不一致"))
			return
		}
		if !allowEpochTransition {
			if s.cfg.KeyEpoch > 0 && epoch != s.cfg.KeyEpoch {
				writeAPIError(w, fail(http.StatusConflict, "key_epoch_mismatch", "请求密钥代次与 Hub 配置代次不一致"))
				return
			}
			currentEpoch, err := s.store.EnsureSpaceEpoch(r.Context(), spaceID, epoch)
			if err != nil {
				if errors.Is(err, store.ErrKeyEpochMismatch) {
					w.Header().Set("X-PurePaste-Error", "key_epoch_mismatch")
					writeJSON(w, http.StatusConflict, map[string]any{
						"protocol_version":  ProtocolVersion,
						"current_key_epoch": currentEpoch,
						"error": map[string]string{
							"code":    "key_epoch_mismatch",
							"message": "请求密钥代次与 Hub 当前代次不一致",
						},
					})
				} else {
					writeAPIError(w, fail(http.StatusInternalServerError, "storage_error", "无法确认 Hub 空间状态"))
				}
				return
			}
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
		next(w, r, authContext{
			spaceID:              spaceID,
			deviceID:             deviceID,
			keyEpoch:             epoch,
			supportsMemberEntity: hasCapability(r, "member_entity"),
		})
	}
}

func (s *Server) handleHealth(w http.ResponseWriter, _ *http.Request) {
	payload := map[string]any{
		"protocol_version":            ProtocolVersion,
		"supported_protocol_versions": []int{ProtocolVersion},
		"crypto_profile":              CryptoProfile,
		"envelope_version":            EnvelopeVersion,
		"server_version":              ServerVersion,
		"tls_min":                     "1.2",
		"transports":                  []string{"https", "wss"},
		"limits": map[string]int{
			"snapshot_plaintext_bytes": maxSnapshotPlainBytes,
			"sync_batch_json_bytes":    maxSyncBatchBytes,
			"sync_batch_count":         maxSyncBatchCount,
			"blob_check_count":         maxBlobCheckCount,
			"ws_read_limit_min_bytes":  minimumWSReadLimit,
			"blob_chunk_bytes":         protocolBlobChunkBytes,
		},
		"capabilities": map[string]bool{
			"per_item_state":        true,
			"crdt_7field":           true,
			"blob_check_dedup":      true,
			"frozen_blob_complete":  true,
			"space_reset":           true,
			"epoch_cutover":         true,
			"pairing_commit_reveal": true,
			"space_entity":          true,
			"member_entity":         true,
		},
		"quota": map[string]any{
			"max_bytes":      s.cfg.MaxBlobStorageBytes(),
			"max_items":      s.cfg.MaxItems,
			"ttl_enabled":    s.cfg.EnableCloudTTL,
			"retention_days": s.cfg.EffectiveMaxItemDays(),
			"blob_ttl_days":  s.cfg.EffectiveBlobTTLDays(),
		},
		"server_time": store.NowText(),
	}
	if BuildCommit != "" {
		payload["build_commit"] = BuildCommit
	}
	if BuildTime != "" {
		payload["build_time"] = BuildTime
	}
	writeJSON(w, http.StatusOK, payload)
}

type syncRequest struct {
	ProtocolVersion      int                         `json:"protocol_version"`
	CryptoProfile        int                         `json:"crypto_profile"`
	SpaceID              string                      `json:"space_id"`
	KeyEpoch             int                         `json:"key_epoch"`
	DeviceID             string                      `json:"device_id"`
	DeviceName           string                      `json:"device_name"`
	Platform             string                      `json:"platform"`
	AppVersion           string                      `json:"app_version"`
	TLSSPKISHA256        string                      `json:"tls_spki_sha256"`
	SpaceResetGeneration int64                       `json:"space_reset_generation"`
	PushItems            []json.RawMessage           `json:"push_items"`
	Pull                 *store.PullRequest          `json:"pull"`
	RemovedDevices       []store.RemovedDeviceRecord `json:"removed_devices"`
}

func (s *Server) handleSync(w http.ResponseWriter, r *http.Request, auth authContext) {
	var req syncRequest
	if apiErr := decodeJSON(r, maxSyncBatchBytes, &req); apiErr != nil {
		writeAPIError(w, apiErr)
		return
	}
	if apiErr := validateBodyVersion(req.ProtocolVersion); apiErr != nil {
		writeAPIError(w, apiErr)
		return
	}
	if req.CryptoProfile != 0 && req.CryptoProfile != CryptoProfile {
		writeAPIError(w, fail(http.StatusBadRequest, "unsupported_crypto_profile", "crypto_profile 必须为 1"))
		return
	}
	if req.SpaceID != "" && req.SpaceID != auth.spaceID {
		writeAPIError(w, fail(http.StatusForbidden, "space_mismatch", "请求体 space_id 与认证头不一致"))
		return
	}
	if req.DeviceID != "" && req.DeviceID != auth.deviceID {
		writeAPIError(w, fail(http.StatusForbidden, "device_mismatch", "请求体 device_id 与认证头不一致"))
		return
	}
	if req.KeyEpoch != 0 && req.KeyEpoch != auth.keyEpoch {
		writeAPIError(w, fail(http.StatusConflict, "key_epoch_mismatch", "请求体 key_epoch 与认证头不一致"))
		return
	}
	if len(req.PushItems) > maxSyncBatchCount {
		writeAPIError(w, fail(http.StatusBadRequest, "sync_batch_too_large", "单批同步不能超过 100 条"))
		return
	}

	// 若请求携带设备元数据，顺带刷新设备表
	if name, ok := validateDeviceName(req.DeviceName); ok && validatePlatform(req.Platform) && validateAppVersion(req.AppVersion) {
		spki := ""
		if isBase64URL32(req.TLSSPKISHA256) {
			spki = req.TLSSPKISHA256
		}
		_ = s.store.UpsertDevice(r.Context(), auth.spaceID, auth.deviceID, name, req.Platform, req.AppVersion, spki, auth.keyEpoch)
	}

	validItems := make([]store.WirePushItem, 0, len(req.PushItems))
	rejected := make([]store.SyncRejected, 0)
	for _, raw := range req.PushItems {
		var item store.WirePushItem
		if err := json.Unmarshal(raw, &item); err != nil {
			rejected = append(rejected, store.SyncRejected{
				ItemKey: item.ItemKey,
				Code:    "invalid_item_json",
				Message: "快照 JSON 格式无效",
			})
			continue
		}
		if apiErr := validatePushItem(item, auth.keyEpoch); apiErr != nil {
			rejected = append(rejected, store.SyncRejected{
				ItemKey: item.ItemKey,
				Code:    apiErr.Code,
				Message: apiErr.Message,
			})
			continue
		}
		validItems = append(validItems, item)
	}

	pull := store.PullRequest{Limit: 50}
	if req.Pull != nil {
		if req.Pull.AfterSeq < 0 || req.Pull.Limit < 0 || req.Pull.Limit > maxSyncBatchCount {
			writeAPIError(w, fail(http.StatusBadRequest, "invalid_pull_window", "pull 参数无效"))
			return
		}
		if req.Pull.BeforeSeq != nil && *req.Pull.BeforeSeq < 0 {
			writeAPIError(w, fail(http.StatusBadRequest, "invalid_pull_window", "before_seq 不能为负"))
			return
		}
		pull = *req.Pull
	}

	validRemoved := make([]store.RemovedDeviceRecord, 0, len(req.RemovedDevices))
	for _, rec := range req.RemovedDevices {
		if isUUIDVersion(rec.DeviceID, 4) && rec.RemovedAtMs > 0 {
			if rec.TLSSPKISHA256 != "" && !isBase64URL32(rec.TLSSPKISHA256) {
				rec.TLSSPKISHA256 = ""
			}
			validRemoved = append(validRemoved, rec)
		}
	}

	result, err := s.store.SyncBatch(r.Context(), auth.spaceID, auth.deviceID, auth.keyEpoch, req.SpaceResetGeneration, validItems, pull, validRemoved, auth.supportsMemberEntity)
	if err != nil {
		writeAPIError(w, mapStoreError(err))
		return
	}

	// 若新撤销了其它在线设备，立刻关闭其 WebSocket
	for _, rec := range result.RemovedDevices {
		if rec.DeviceID != auth.deviceID && rec.RemovedAtMs > 0 && (rec.RestoredAtMs == nil || rec.RemovedAtMs > *rec.RestoredAtMs) {
			s.closeDeviceConnections(auth.spaceID, rec.DeviceID, "device_revoked")
		}
	}

	if len(result.BroadcastItems) > 0 || result.RemovedChanged {
		s.BroadcastChange(store.SpaceChangeNotification{
			SpaceID:              auth.spaceID,
			ExcludeDeviceID:      auth.deviceID,
			SpaceResetGeneration: result.SpaceResetGeneration,
			CursorFromSeq:        result.PreWriteLatestSeq,
			LatestSeq:            result.LatestSeq,
			PrunedThroughSeq:     result.PrunedThroughSeq,
			LatestRemovedAtMs:    result.LatestRemovedAtMs,
			Items:                result.BroadcastItems,
		})
	}

	writeJSON(w, http.StatusOK, map[string]any{
		"protocol_version":       ProtocolVersion,
		"crypto_profile":         CryptoProfile,
		"space_id":               auth.spaceID,
		"key_epoch":              auth.keyEpoch,
		"reset_required":         result.ResetRequired,
		"space_reset_generation": result.SpaceResetGeneration,
		"pre_write_latest_seq":   result.PreWriteLatestSeq,
		"latest_seq":             result.LatestSeq,
		"pruned_through_seq":     result.PrunedThroughSeq,
		"latest_removed_at_ms":   result.LatestRemovedAtMs,
		"accepted":               result.Accepted,
		"conflicts":              result.Conflicts,
		"rejected":               rejected,
		"pull_items":             result.PullItems,
		"next_before_seq":        result.NextBeforeSeq,
		"has_more":               result.HasMore,
		"removed_devices":        result.RemovedDevices,
		"server_time":            store.NowText(),
	})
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
	records, next, hasMore, total, err := s.store.ListRecordsBefore(r.Context(), auth.spaceID, auth.keyEpoch, before, int(limit))
	if err != nil {
		writeAPIError(w, mapStoreError(err))
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"protocol_version": ProtocolVersion,
		"records":          records,
		"next_before_seq":  next,
		"has_more":         hasMore,
		"total":            total,
	})
}

type resetSpaceRequest struct {
	ProtocolVersion int    `json:"protocol_version"`
	ConfirmSpaceID  string `json:"confirm_space_id"`
}

func (s *Server) handleResetSpace(w http.ResponseWriter, r *http.Request, auth authContext) {
	var req resetSpaceRequest
	if apiErr := decodeJSON(r, 32*1024, &req); apiErr != nil {
		writeAPIError(w, apiErr)
		return
	}
	if apiErr := validateBodyVersion(req.ProtocolVersion); apiErr != nil {
		writeAPIError(w, apiErr)
		return
	}
	if req.ConfirmSpaceID != auth.spaceID {
		writeAPIError(w, fail(http.StatusConflict, "space_confirmation_mismatch", "确认空间与当前认证空间不一致"))
		return
	}
	res, err := s.store.ResetSpace(r.Context(), auth.spaceID)
	if err != nil {
		writeAPIError(w, mapStoreError(err))
		return
	}
	s.broadcastSpaceReset(auth.spaceID, res)
	writeJSON(w, http.StatusOK, map[string]any{
		"protocol_version":       ProtocolVersion,
		"space_reset_generation": res.SpaceResetGeneration,
		"deleted_items":          res.DeletedItems,
		"deleted_blobs":          res.DeletedBlobs,
		"latest_seq":             res.LatestSeq,
		"pruned_through_seq":     res.PrunedThroughSeq,
		"server_time":            store.NowText(),
	})
}

type epochCutoverRequest struct {
	ProtocolVersion int    `json:"protocol_version"`
	SpaceID         string `json:"space_id"`
	FromKeyEpoch    int    `json:"from_key_epoch"`
	ToKeyEpoch      int    `json:"to_key_epoch"`
	RotationID      string `json:"rotation_id"`
}

func (s *Server) handleEpochCutover(w http.ResponseWriter, r *http.Request, auth authContext) {
	var req epochCutoverRequest
	if apiErr := decodeJSON(r, 32*1024, &req); apiErr != nil {
		writeAPIError(w, apiErr)
		return
	}
	if apiErr := validateBodyVersion(req.ProtocolVersion); apiErr != nil {
		writeAPIError(w, apiErr)
		return
	}
	if req.SpaceID != "" && req.SpaceID != auth.spaceID {
		writeAPIError(w, fail(http.StatusForbidden, "space_mismatch", "空间标识不一致"))
		return
	}
	if req.FromKeyEpoch < 1 || req.ToKeyEpoch <= req.FromKeyEpoch {
		writeAPIError(w, fail(http.StatusBadRequest, "invalid_key_epoch", "to_key_epoch 必须严格大于 from_key_epoch"))
		return
	}
	if !isUUIDVersion(req.RotationID, 7) {
		writeAPIError(w, fail(http.StatusBadRequest, "invalid_rotation_id", "rotation_id 必须是规范小写 UUIDv7"))
		return
	}
	if auth.keyEpoch != req.FromKeyEpoch && auth.keyEpoch != req.ToKeyEpoch {
		writeAPIError(w, fail(http.StatusConflict, "key_epoch_mismatch", "请求头 X-Key-Epoch 必须匹配 from_key_epoch 或 to_key_epoch"))
		return
	}
	if s.cfg.KeyEpoch > 0 && req.ToKeyEpoch != s.cfg.KeyEpoch {
		writeAPIError(w, fail(http.StatusConflict, "key_epoch_pinned", "服务端已通过 PUREPASTE_KEY_EPOCH 固定密钥纪元，拒绝切换"))
		return
	}
	res, err := s.store.EpochCutover(r.Context(), auth.spaceID, req.FromKeyEpoch, req.ToKeyEpoch, req.RotationID)
	if err != nil {
		writeAPIError(w, mapStoreError(err))
		return
	}
	if !res.AlreadyCommitted {
		s.broadcastEpochCutover(auth.spaceID, res)
	}
	status := "committed"
	if res.AlreadyCommitted {
		status = "already_committed"
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"protocol_version":   ProtocolVersion,
		"status":             status,
		"key_epoch":          res.KeyEpoch,
		"latest_seq":         res.LatestSeq,
		"pruned_through_seq": res.PrunedThroughSeq,
		"server_time":        store.NowText(),
	})
}
