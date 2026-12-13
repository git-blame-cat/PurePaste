package hub

import (
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"strconv"
	"strings"
	"unicode/utf8"

	"purepaste.local/server/internal/store"
)

const (
	ProtocolVersion        = 3
	CryptoProfile          = 1
	EnvelopeVersion        = 1
	maxSnapshotPlainBytes  = 1_048_576
	maxEnvelopeBytes       = maxSnapshotPlainBytes + 30
	maxEnvelopeB64Len      = 1_398_144
	maxSyncBatchBytes      = 8 * 1024 * 1024
	maxSyncBatchCount      = 100
	maxBlobCheckCount      = 100
	minimumWSReadLimit     = 2 * 1024 * 1024
	protocolBlobChunkBytes = 4 * 1024 * 1024
	wsInlineMaxItems       = 16
	wsInlineMaxBytes       = 128 * 1024
)

// ServerVersion / BuildCommit / BuildTime 在 Docker/CI 构建时由根目录 VERSION 与提交信息通过 -ldflags 注入。
var (
	ServerVersion = "dev"
	BuildCommit   = ""
	BuildTime     = ""
)

type apiError struct {
	Status  int
	Code    string
	Message string
}

func fail(status int, code, message string) *apiError {
	return &apiError{Status: status, Code: code, Message: message}
}

func writeJSON(w http.ResponseWriter, status int, payload any) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.Header().Set("X-PurePaste-Protocol", strconv.Itoa(ProtocolVersion))
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(payload)
}

func writeAPIError(w http.ResponseWriter, err *apiError) {
	w.Header().Set("X-PurePaste-Error", err.Code)
	writeJSON(w, err.Status, map[string]any{
		"protocol_version": ProtocolVersion,
		"error": map[string]string{
			"code":    err.Code,
			"message": err.Message,
		},
	})
}

func decodeJSON(r *http.Request, limit int64, dst any) *apiError {
	limited := io.LimitReader(r.Body, limit+1)
	raw, err := io.ReadAll(limited)
	if err != nil {
		return fail(http.StatusBadRequest, "invalid_request", "读取请求体失败")
	}
	if int64(len(raw)) > limit {
		return fail(http.StatusRequestEntityTooLarge, "payload_too_large", "请求体超过大小限制")
	}
	if len(raw) == 0 {
		return fail(http.StatusBadRequest, "invalid_request", "请求体不能为空")
	}
	if err := json.Unmarshal(raw, dst); err != nil {
		return fail(http.StatusBadRequest, "invalid_json", "请求体不是有效 JSON")
	}
	return nil
}

func validateBodyVersion(version int) *apiError {
	if version != ProtocolVersion {
		return fail(http.StatusUpgradeRequired, "unsupported_protocol_version", "请求体 protocol_version 必须为 3")
	}
	return nil
}

func hasCapability(r *http.Request, name string) bool {
	raw := r.Header.Get("X-PurePaste-Capabilities")
	if raw == "" {
		return false
	}
	for _, part := range strings.Split(raw, ",") {
		if strings.EqualFold(strings.TrimSpace(part), name) {
			return true
		}
	}
	return false
}

func validatePushItem(item store.WirePushItem, expectedEpoch int) *apiError {
	if !isBase64URL32(item.ItemKey) {
		return fail(http.StatusBadRequest, "invalid_item_key", "item_key 必须是 32 字节无填充 Base64URL")
	}
	if item.EntityKind != "item" && item.EntityKind != "group" && item.EntityKind != "space" && item.EntityKind != "member" {
		return fail(http.StatusBadRequest, "invalid_entity_kind", "entity_kind 必须是 item、group、space 或 member")
	}
	if item.KeyEpoch != expectedEpoch {
		return fail(http.StatusConflict, "key_epoch_mismatch", "条目 key_epoch 与当前认证代次不一致")
	}
	if item.ExpectedHubRev < 0 {
		return fail(http.StatusBadRequest, "invalid_hub_rev", "expected_hub_rev 不能为负")
	}
	if (item.EntityKind == "group" || item.EntityKind == "space" || item.EntityKind == "member") && !item.Protected {
		return fail(http.StatusBadRequest, "invalid_group_protection", "分组、空间元数据与成员背书必须设置 protected=true")
	}
	if (item.EntityKind == "space" || item.EntityKind == "member") && (item.Deleted || len(item.BlobIDs) > 0) {
		return fail(http.StatusBadRequest, "invalid_space_entity", "空间元数据与成员背书不可删除且不能携带附件")
	}
	if len(item.BlobIDs) > 4 || len(item.RequiredBlobIDs) > len(item.BlobIDs) {
		return fail(http.StatusBadRequest, "invalid_blob_list", "附件清单数量超出限制")
	}
	blobSet := make(map[string]struct{}, len(item.BlobIDs))
	for _, bid := range item.BlobIDs {
		if !isLowerHex64(bid) {
			return fail(http.StatusBadRequest, "invalid_blob_id", "blob_id 必须是 64 位小写 hex")
		}
		blobSet[bid] = struct{}{}
	}
	for _, rid := range item.RequiredBlobIDs {
		if _, ok := blobSet[rid]; !ok {
			return fail(http.StatusBadRequest, "invalid_blob_list", "required_blob_ids 必须是 blob_ids 的子集")
		}
	}
	if len(item.Envelope) == 0 || len(item.Envelope) > maxEnvelopeB64Len {
		return fail(http.StatusBadRequest, "payload_too_large", "密文快照超过 1 MiB 上限")
	}
	if !isLowerHex64(item.EnvelopeSHA256) {
		return fail(http.StatusBadRequest, "invalid_envelope_sha256", "envelope_sha256 必须是 64 位小写 hex")
	}
	raw, err := base64.RawURLEncoding.DecodeString(item.Envelope)
	if err != nil || len(raw) < 30 || len(raw) > maxEnvelopeBytes {
		return fail(http.StatusBadRequest, "invalid_envelope", "密文快照编码或长度无效")
	}
	if raw[0] != EnvelopeVersion || (raw[1] != 0 && raw[1] != 1) {
		return fail(http.StatusBadRequest, "invalid_envelope_header", "密文封包头版本或 flags 无效")
	}
	digest := sha256.Sum256(raw)
	if hex.EncodeToString(digest[:]) != item.EnvelopeSHA256 {
		return fail(http.StatusBadRequest, "envelope_sha256_mismatch", "密文快照摘要校验失败")
	}
	return nil
}

func isLowerHex64(s string) bool {
	if len(s) != 64 {
		return false
	}
	for i := 0; i < len(s); i++ {
		c := s[i]
		if !((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f')) {
			return false
		}
	}
	return true
}

func isBase64URL32(s string) bool {
	if len(s) != 43 {
		return false
	}
	raw, err := base64.RawURLEncoding.DecodeString(s)
	return err == nil && len(raw) == 32
}

func isUUIDVersion(value string, allowed ...byte) bool {
	if len(value) != 36 {
		return false
	}
	for i := 0; i < len(value); i++ {
		c := value[i]
		if i == 8 || i == 13 || i == 18 || i == 23 {
			if c != '-' {
				return false
			}
			continue
		}
		if !((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f')) {
			return false
		}
	}
	ver := value[14]
	verOK := false
	for _, v := range allowed {
		if ver == '0'+v {
			verOK = true
			break
		}
	}
	if !verOK {
		return false
	}
	variant := value[19]
	return variant == '8' || variant == '9' || variant == 'a' || variant == 'b'
}

func parseStrictNonNegative(raw string, fallback int64) (int64, error) {
	if raw == "" {
		if fallback >= 0 {
			return fallback, nil
		}
		return 0, errors.New("missing value")
	}
	if len(raw) > 1 && raw[0] == '0' {
		return 0, errors.New("leading zero")
	}
	v, err := strconv.ParseInt(raw, 10, 64)
	if err != nil || v < 0 || strconv.FormatInt(v, 10) != raw {
		return 0, errors.New("invalid int")
	}
	return v, nil
}

func validateDeviceName(name string) (string, bool) {
	trimmed := strings.TrimSpace(name)
	n := utf8.RuneCountInString(trimmed)
	return trimmed, n >= 1 && n <= 80
}

func validatePlatform(platform string) bool {
	return platform == "macos" || platform == "windows" || platform == "android"
}

func validateAppVersion(version string) bool {
	if len(version) < 1 || len(version) > 32 {
		return false
	}
	for i := 0; i < len(version); i++ {
		if version[i] < 0x20 || version[i] > 0x7e {
			return false
		}
	}
	return true
}

func mapStoreError(err error) *apiError {
	switch {
	case errors.Is(err, store.ErrDeviceRevoked):
		return fail(http.StatusForbidden, "device_revoked", "设备已被撤销")
	case errors.Is(err, store.ErrKeyEpochMismatch):
		return fail(http.StatusConflict, "key_epoch_mismatch", "请求密钥代次与 Hub 当前代次不一致")
	case errors.Is(err, store.ErrCutoverConflict):
		return fail(http.StatusConflict, "key_epoch_conflict", "密钥轮换代次冲突")
	case errors.Is(err, store.ErrBlobNotFound):
		return fail(http.StatusNotFound, "blob_not_found", "云端附件不存在")
	case errors.Is(err, store.ErrBlobNotFrozen):
		return fail(http.StatusConflict, "blob_not_frozen", "云端附件尚未完成上传")
	case errors.Is(err, store.ErrBlobFrozen):
		return fail(http.StatusConflict, "blob_frozen", "云端附件已冻结，不可修改")
	case errors.Is(err, store.ErrBlobBusy):
		return fail(http.StatusConflict, "blob_busy", "云端附件或空间正在进行并发操作，请稍后重试")
	case errors.Is(err, store.ErrChunkConflict):
		return fail(http.StatusConflict, "chunk_conflict", "分块索引已存在不同密文")
	case errors.Is(err, store.ErrChunkLength):
		return fail(http.StatusBadRequest, "chunk_length_mismatch", "分块长度与声明不一致")
	case errors.Is(err, store.ErrChunkSHA256):
		return fail(http.StatusBadRequest, "chunk_sha256_mismatch", "分块摘要校验失败")
	case errors.Is(err, store.ErrQuotaExceeded):
		return fail(http.StatusInsufficientStorage, "quota_exceeded", "Hub 存储空间已满")
	case errors.Is(err, store.ErrManifestMismatch):
		return fail(http.StatusBadRequest, "manifest_mismatch", "附件分块清单不一致")
	default:
		return fail(http.StatusInternalServerError, "storage_error", "Hub 存储处理失败")
	}
}
