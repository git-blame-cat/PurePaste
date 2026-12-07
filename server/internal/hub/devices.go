package hub

import (
	"database/sql"
	"errors"
	"net/http"

	"purepaste.local/server/internal/store"
)

type putDeviceRequest struct {
	ProtocolVersion int    `json:"protocol_version"`
	DeviceName      string `json:"device_name"`
	Platform        string `json:"platform"`
	AppVersion      string `json:"app_version"`
	TLSSPKISHA256   string `json:"tls_spki_sha256"`
}

func (s *Server) handlePutCurrentDevice(w http.ResponseWriter, r *http.Request, auth authContext) {
	var req putDeviceRequest
	if apiErr := decodeJSON(r, 32*1024, &req); apiErr != nil {
		writeAPIError(w, apiErr)
		return
	}
	if apiErr := validateBodyVersion(req.ProtocolVersion); apiErr != nil {
		writeAPIError(w, apiErr)
		return
	}
	name, ok := validateDeviceName(req.DeviceName)
	if !ok {
		writeAPIError(w, fail(http.StatusBadRequest, "invalid_device_name", "设备名称长度必须在 1 到 80 个字符之间"))
		return
	}
	if !validatePlatform(req.Platform) {
		writeAPIError(w, fail(http.StatusBadRequest, "invalid_platform", "platform 必须是 macos、windows 或 android"))
		return
	}
	if !validateAppVersion(req.AppVersion) {
		writeAPIError(w, fail(http.StatusBadRequest, "invalid_app_version", "app_version 无效"))
		return
	}
	spki := ""
	if req.TLSSPKISHA256 != "" {
		if !isBase64URL32(req.TLSSPKISHA256) {
			writeAPIError(w, fail(http.StatusBadRequest, "invalid_spki", "tls_spki_sha256 必须是 32 字节无填充 Base64URL"))
			return
		}
		spki = req.TLSSPKISHA256
	}
	if err := s.store.UpsertDevice(r.Context(), auth.spaceID, auth.deviceID, name, req.Platform, req.AppVersion, spki, auth.keyEpoch); err != nil {
		writeAPIError(w, mapStoreError(err))
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"protocol_version": ProtocolVersion,
		"device_id":        auth.deviceID,
		"device_name":      name,
		"platform":         req.Platform,
		"app_version":      req.AppVersion,
		"tls_spki_sha256":  spki,
		"server_time":      store.NowText(),
	})
}

func (s *Server) handleDevices(w http.ResponseWriter, r *http.Request, auth authContext) {
	devices, err := s.store.ListDevices(r.Context(), auth.spaceID)
	if err != nil {
		writeAPIError(w, mapStoreError(err))
		return
	}
	stats, err := s.store.StorageStats(r.Context(), auth.spaceID)
	if err != nil {
		writeAPIError(w, mapStoreError(err))
		return
	}
	deviceViews := make([]map[string]any, 0, len(devices))
	for _, d := range devices {
		deviceViews = append(deviceViews, map[string]any{
			"device_id":       d.DeviceID,
			"device_name":     d.DeviceName,
			"platform":        d.Platform,
			"app_version":     d.AppVersion,
			"tls_spki_sha256": d.TLSSPKISHA256,
			"online":          s.deviceOnline(auth.spaceID, d.DeviceID),
			"current":         d.DeviceID == auth.deviceID,
			"last_seen_at":    d.LastSeenAt,
			"removed_at_ms":   d.RemovedAtMs,
			"restored_at_ms":  d.RestoredAtMs,
		})
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"protocol_version": ProtocolVersion,
		"devices":          deviceViews,
		"hub_status": map[string]any{
			"used_bytes":             stats.UsedBytes,
			"max_bytes":              s.cfg.MaxBlobStorageBytes(),
			"item_count":             stats.ItemCount,
			"max_items":              s.cfg.MaxItems,
			"blob_count":             stats.BlobCount,
			"oldest_item_at":         stats.OldestItemAt,
			"ttl_enabled":            s.cfg.EnableCloudTTL,
			"retention_days":         s.cfg.EffectiveMaxItemDays(),
			"blob_ttl_days":          s.cfg.EffectiveBlobTTLDays(),
			"latest_seq":             stats.LatestSeq,
			"pruned_through_seq":     stats.PrunedThroughSeq,
			"space_reset_generation": stats.SpaceResetGeneration,
		},
	})
}

func (s *Server) handleDeleteDevice(w http.ResponseWriter, r *http.Request, auth authContext) {
	targetID := r.PathValue("device_id")
	if !isUUIDVersion(targetID, 4) {
		writeAPIError(w, fail(http.StatusBadRequest, "invalid_device_id", "设备 ID 格式无效"))
		return
	}
	if targetID == auth.deviceID {
		writeAPIError(w, fail(http.StatusConflict, "current_device", "不能移除当前正在使用的设备"))
		return
	}
	meta, err := s.store.RevokeDevice(r.Context(), auth.spaceID, targetID)
	if errors.Is(err, sql.ErrNoRows) {
		writeAPIError(w, fail(http.StatusNotFound, "device_not_found", "目标设备不存在"))
		return
	}
	if err != nil {
		writeAPIError(w, mapStoreError(err))
		return
	}
	s.closeDeviceConnections(auth.spaceID, targetID, "device_revoked")
	s.BroadcastChange(store.SpaceChangeNotification{
		SpaceID:              auth.spaceID,
		ExcludeDeviceID:      targetID,
		SpaceResetGeneration: meta.SpaceResetGeneration,
		CursorFromSeq:        meta.LatestSeq,
		LatestSeq:            meta.LatestSeq,
		PrunedThroughSeq:     meta.PrunedThroughSeq,
		LatestRemovedAtMs:    meta.LatestRemovedAtMs,
	})
	w.WriteHeader(http.StatusNoContent)
}
