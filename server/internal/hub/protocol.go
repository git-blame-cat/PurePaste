package hub

import (
	"bytes"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"regexp"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"

	"purepaste.local/server/internal/store"
)

const (
	ProtocolVersion        = 2
	CryptoProfile          = 1
	EnvelopeVersion        = 1
	maxEventRecordBytes    = 1_500_000
	maxEnvelopeBytes       = 1_048_606
	maxEnvelopeTextBytes   = 1_398_142
	maxEventBatchBytes     = 8 * 1024 * 1024
	maxEventBatchCount     = 100
	minimumWSReadLimit     = 2 * 1024 * 1024
	protocolBlobChunkBytes = 4 * 1024 * 1024
)

var rfc3339Milliseconds = regexp.MustCompile(`^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{3}Z$`)

type apiError struct {
	Status  int
	Code    string
	Message string
}

func (e *apiError) Error() string { return e.Code + ": " + e.Message }

func fail(status int, code, message string) *apiError {
	return &apiError{Status: status, Code: code, Message: message}
}

func writeJSON(w http.ResponseWriter, status int, body any) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(body)
}

func writeAPIError(w http.ResponseWriter, err *apiError) {
	writeJSON(w, err.Status, map[string]any{
		"protocol_version": ProtocolVersion,
		"error":            map[string]string{"code": err.Code, "message": err.Message},
	})
}

func decodeJSON(r *http.Request, limit int64, target any) *apiError {
	data, err := io.ReadAll(io.LimitReader(r.Body, limit+1))
	if err != nil {
		return fail(http.StatusBadRequest, "invalid_json", "无法读取 JSON 请求正文")
	}
	if int64(len(data)) > limit {
		return fail(http.StatusRequestEntityTooLarge, "request_too_large", "JSON 请求正文超过大小限制")
	}
	decoder := json.NewDecoder(bytes.NewReader(data))
	if err := decoder.Decode(target); err != nil {
		return fail(http.StatusBadRequest, "invalid_json", "JSON 请求正文格式无效")
	}
	var trailing any
	if err := decoder.Decode(&trailing); !errors.Is(err, io.EOF) {
		return fail(http.StatusBadRequest, "invalid_json", "JSON 请求正文只能包含一个值")
	}
	return nil
}

func validateBodyVersion(version int) *apiError {
	if version != ProtocolVersion {
		return fail(http.StatusUpgradeRequired, "unsupported_protocol_version", "请求正文协议版本不是 2，请升级客户端")
	}
	return nil
}

func validateEventRecord(record store.EventRecord, authenticatedSpace, authenticatedDevice string, authenticatedEpoch int) *apiError {
	if record.ProtocolVersion != ProtocolVersion || record.CryptoProfile != CryptoProfile {
		return fail(http.StatusBadRequest, "invalid_event_record", "事件协议或密码学配置无效")
	}
	if !isUUIDVersion(record.EventID, 7) || !isUUIDVersion(record.SourceRevision, 7) {
		return fail(http.StatusBadRequest, "invalid_event_record", "事件 ID 或内容版本必须是规范 UUIDv7")
	}
	if !isUUIDVersion(record.SpaceID, 4, 7) || record.SpaceID != authenticatedSpace {
		return fail(http.StatusBadRequest, "invalid_event_record", "事件空间与认证空间不一致")
	}
	if record.KeyEpoch < 1 || record.KeyEpoch > 2_147_483_647 || record.KeyEpoch != authenticatedEpoch {
		return fail(http.StatusBadRequest, "invalid_event_record", "事件密钥代次与认证代次不一致")
	}
	if !isUUIDVersion(record.SenderDeviceID, 4) || record.SenderDeviceID != authenticatedDevice {
		return fail(http.StatusBadRequest, "invalid_event_record", "事件发送设备与认证设备不一致")
	}
	if record.SenderSeq < 1 || !isCanonicalUUID(record.SyncKey) {
		return fail(http.StatusBadRequest, "invalid_event_record", "事件发送序号或稳定键无效")
	}
	switch record.OpType {
	case "upsert_item", "update_meta", "delete_item", "upsert_group", "delete_group":
	default:
		return fail(http.StatusBadRequest, "invalid_event_record", "事件操作类型无效")
	}
	if !isRFC3339Milliseconds(record.CreatedAt) {
		return fail(http.StatusBadRequest, "invalid_event_record", "事件时间必须是 UTC RFC3339 毫秒格式")
	}
	if len(record.Envelope) == 0 || len(record.Envelope) > maxEnvelopeTextBytes || strings.Contains(record.Envelope, "=") {
		return fail(http.StatusBadRequest, "invalid_event_record", "事件密文 Base64URL 长度或编码无效")
	}
	envelope, err := base64.RawURLEncoding.DecodeString(record.Envelope)
	if err != nil || len(envelope) < 30 || len(envelope) > maxEnvelopeBytes || envelope[0] != EnvelopeVersion {
		return fail(http.StatusBadRequest, "invalid_event_record", "事件密文不是有效的无填充 Base64URL 或已超限")
	}
	if !isLowerHex(record.EnvelopeSHA256, 64) {
		return fail(http.StatusBadRequest, "invalid_event_record", "事件密文摘要格式无效")
	}
	digest := sha256.Sum256(envelope)
	expected, _ := hex.DecodeString(record.EnvelopeSHA256)
	if subtle.ConstantTimeCompare(digest[:], expected) != 1 {
		return fail(http.StatusBadRequest, "invalid_event_record", "事件密文摘要不匹配")
	}
	encoded, err := json.Marshal(record)
	if err != nil || len(encoded) > maxEventRecordBytes {
		return fail(http.StatusBadRequest, "invalid_event_record", "事件记录 JSON 超过大小限制")
	}
	return nil
}

func validateApplyAck(ack store.EventAck, deviceID string) *apiError {
	if ack.ProtocolVersion != ProtocolVersion || ack.Route != "hub_apply" || ack.Status != "committed" || ack.HubSeq == nil || *ack.HubSeq < 1 {
		return fail(http.StatusBadRequest, "invalid_ack", "Hub apply ACK 的版本、路线、状态或序号无效")
	}
	if !isUUIDVersion(ack.EventID, 7) || !isUUIDVersion(ack.SenderDeviceID, 4) || ack.SenderSeq < 1 || !isCanonicalUUID(ack.SyncKey) || !isUUIDVersion(ack.SourceRevision, 7) {
		return fail(http.StatusBadRequest, "invalid_ack", "Hub apply ACK 的事件身份无效")
	}
	if ack.PeerDeviceID != deviceID || !isUUIDVersion(ack.PeerDeviceID, 4) {
		return fail(http.StatusBadRequest, "invalid_ack", "Hub apply ACK 的接收设备与认证设备不一致")
	}
	if !isRFC3339Milliseconds(ack.CommittedAt) {
		return fail(http.StatusBadRequest, "invalid_ack", "Hub apply ACK 的提交时间无效")
	}
	encoded, _ := json.Marshal(ack)
	if len(encoded) > 4096 {
		return fail(http.StatusBadRequest, "invalid_ack", "Hub apply ACK 超过大小限制")
	}
	return nil
}

func isRFC3339Milliseconds(value string) bool {
	if !rfc3339Milliseconds.MatchString(value) {
		return false
	}
	_, err := time.Parse("2006-01-02T15:04:05.000Z", value)
	return err == nil
}

func isCanonicalUUID(value string) bool {
	if len(value) != 36 || value[8] != '-' || value[13] != '-' || value[18] != '-' || value[23] != '-' {
		return false
	}
	for index, char := range value {
		if index == 8 || index == 13 || index == 18 || index == 23 {
			continue
		}
		if !((char >= '0' && char <= '9') || (char >= 'a' && char <= 'f')) {
			return false
		}
	}
	return value[19] == '8' || value[19] == '9' || value[19] == 'a' || value[19] == 'b'
}

func isUUIDVersion(value string, versions ...byte) bool {
	if !isCanonicalUUID(value) {
		return false
	}
	for _, version := range versions {
		if value[14] == '0'+version {
			return true
		}
	}
	return false
}

func isLowerHex(value string, length int) bool {
	if len(value) != length {
		return false
	}
	for _, char := range value {
		if !((char >= '0' && char <= '9') || (char >= 'a' && char <= 'f')) {
			return false
		}
	}
	return true
}

func parseStrictNonNegative(value string, fallback int64) (int64, error) {
	if value == "" {
		return fallback, nil
	}
	parsed, err := strconv.ParseInt(value, 10, 64)
	if err != nil || parsed < 0 || strconv.FormatInt(parsed, 10) != value {
		return 0, fmt.Errorf("not a canonical non-negative integer")
	}
	return parsed, nil
}

func validDeviceName(value string) bool {
	trimmed := strings.TrimSpace(value)
	count := utf8.RuneCountInString(trimmed)
	return value == trimmed && count >= 1 && count <= 80
}

func validAppVersion(value string) bool {
	if len(value) < 1 || len(value) > 32 {
		return false
	}
	for _, char := range value {
		if char < 0x20 || char > 0x7e {
			return false
		}
	}
	return true
}
