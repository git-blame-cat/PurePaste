package hub

import (
	"errors"
	"net/http"
	"strings"

	"purepaste.local/server/internal/store"
)

type currentDeviceRequest struct {
	ProtocolVersion int    `json:"protocol_version"`
	DeviceName      string `json:"device_name"`
	Platform        string `json:"platform"`
	AppVersion      string `json:"app_version"`
}

func (s *Server) handlePutCurrentDevice(w http.ResponseWriter, r *http.Request, auth authContext) {
	var request currentDeviceRequest
	if apiErr := decodeJSON(r, 32*1024, &request); apiErr != nil {
		writeAPIError(w, apiErr)
		return
	}
	if apiErr := validateBodyVersion(request.ProtocolVersion); apiErr != nil {
		writeAPIError(w, apiErr)
		return
	}
	request.DeviceName = strings.TrimSpace(request.DeviceName)
	if !validDeviceName(request.DeviceName) {
		writeAPIError(w, fail(http.StatusBadRequest, "invalid_device_name", "设备名称去空白后必须为 1 到 80 个 Unicode 字符"))
		return
	}
	if request.Platform != "macos" && request.Platform != "windows" && request.Platform != "android" {
		writeAPIError(w, fail(http.StatusBadRequest, "invalid_platform", "设备平台必须是 macos、windows 或 android"))
		return
	}
	if !validAppVersion(request.AppVersion) {
		writeAPIError(w, fail(http.StatusBadRequest, "invalid_app_version", "应用版本必须是 1 到 32 个可打印 ASCII 字符"))
		return
	}
	device, err := s.store.UpsertDevice(r.Context(), auth.spaceID, auth.deviceID, request.DeviceName, request.Platform, request.AppVersion, auth.keyEpoch)
	if errors.Is(err, store.ErrDeviceRevoked) {
		writeAPIError(w, fail(http.StatusForbidden, "device_revoked", "设备已被撤销"))
		return
	}
	if err != nil {
		writeAPIError(w, fail(http.StatusInternalServerError, "storage_error", "无法登记当前设备"))
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"protocol_version": ProtocolVersion, "device": device})
}

func (s *Server) handleDevices(w http.ResponseWriter, r *http.Request, auth authContext) {
	devices, err := s.store.ListDevices(r.Context(), auth.spaceID)
	if err != nil {
		writeAPIError(w, fail(http.StatusInternalServerError, "storage_error", "无法读取设备列表"))
		return
	}
	items := make([]map[string]any, 0, len(devices))
	for _, device := range devices {
		items = append(items, map[string]any{
			"device_id":    device.DeviceID,
			"device_name":  device.DeviceName,
			"platform":     device.Platform,
			"app_version":  device.AppVersion,
			"online":       s.deviceOnline(auth.spaceID, device.DeviceID),
			"current":      device.DeviceID == auth.deviceID,
			"last_seen_at": device.LastSeenAt,
		})
	}
	stats, err := s.store.StorageStats(r.Context(), auth.spaceID)
	if err != nil {
		writeAPIError(w, fail(http.StatusInternalServerError, "storage_error", "无法读取 Hub 配额摘要"))
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"protocol_version": ProtocolVersion,
		"devices":          items,
		"hub_status": map[string]any{
			"used_bytes":      stats.UsedBytes,
			"max_bytes":       s.maxStorageBytes(),
			"event_count":     stats.EventCount,
			"blob_count":      stats.BlobCount,
			"oldest_event_at": nullableString(stats.OldestEvent),
			"retention_days":  s.cfg.MaxEventDays,
		},
	})
}

func nullableString(value string) any {
	if value == "" {
		return nil
	}
	return value
}

func (s *Server) handleDeleteDevice(w http.ResponseWriter, r *http.Request, auth authContext) {
	target := r.PathValue("device_id")
	if !isUUIDVersion(target, 4) {
		writeAPIError(w, fail(http.StatusBadRequest, "invalid_device_id", "目标设备 ID 必须是规范 UUIDv4"))
		return
	}
	if target == auth.deviceID {
		writeAPIError(w, fail(http.StatusConflict, "current_device", "不能撤销当前请求设备"))
		return
	}
	result, err := s.store.RevokeDevice(r.Context(), auth.spaceID, target)
	if err != nil {
		writeAPIError(w, fail(http.StatusInternalServerError, "storage_error", "无法撤销目标设备"))
		return
	}
	if result == store.RevokeMissing {
		writeAPIError(w, fail(http.StatusNotFound, "device_not_found", "目标设备不存在"))
		return
	}
	if result == store.RevokeDone {
		s.closeDeviceConnections(auth.spaceID, target, "device_revoked")
	}
	w.WriteHeader(http.StatusNoContent)
}
