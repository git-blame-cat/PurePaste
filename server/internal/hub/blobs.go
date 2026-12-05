package hub

import (
	"encoding/binary"
	"encoding/json"
	"errors"
	"io"
	"mime"
	"net"
	"net/http"
	"os"
	"strconv"
	"strings"
	"time"

	"purepaste.local/server/internal/store"
)

func (s *Server) handleHeadBlob(w http.ResponseWriter, r *http.Request, auth authContext) {
	blobID := r.PathValue("blob_id")
	if !isLowerHex(blobID, 64) {
		writeAPIError(w, fail(http.StatusBadRequest, "invalid_blob_id", "Blob ID 必须是 64 位小写十六进制"))
		return
	}
	status, err := s.store.BlobStatus(r.Context(), auth.spaceID, blobID)
	if err != nil {
		writeAPIError(w, mapStoreError(err))
		return
	}
	if !status.Exists {
		writeAPIError(w, fail(http.StatusNotFound, "blob_not_found", "Blob 不存在"))
		return
	}
	w.Header().Set("X-Key-Epoch", strconv.Itoa(status.KeyEpoch))
	w.Header().Set("X-Chunk-Count", strconv.Itoa(status.ChunkCount))
	if status.Frozen {
		w.Header().Set("X-Blob-Manifest-Sha256", status.ManifestSHA256)
		w.Header().Set("X-Ciphertext-Total-Bytes", strconv.FormatInt(status.CiphertextBytes, 10))
		w.WriteHeader(http.StatusOK)
		return
	}
	w.Header().Set("X-Uploaded-Ranges", status.UploadedRanges)
	w.WriteHeader(http.StatusPartialContent)
}

func (s *Server) handlePutBlobChunk(w http.ResponseWriter, r *http.Request, auth authContext) {
	blobID := r.PathValue("blob_id")
	if !isLowerHex(blobID, 64) {
		writeAPIError(w, fail(http.StatusBadRequest, "invalid_blob_id", "Blob ID 必须是 64 位小写十六进制"))
		return
	}
	index64, err := parseStrictNonNegative(r.PathValue("index"), -1)
	if err != nil || index64 < 0 || index64 > int64(^uint(0)>>1) {
		writeAPIError(w, fail(http.StatusBadRequest, "invalid_chunk_index", "分块序号必须是规范非负整数"))
		return
	}
	chunkHash := strings.TrimSpace(r.Header.Get("X-Chunk-Sha256"))
	if !isLowerHex(chunkHash, 64) {
		writeAPIError(w, fail(http.StatusBadRequest, "invalid_chunk_sha256", "缺少或无法识别 X-Chunk-Sha256"))
		return
	}
	chunkLength, err := parseStrictNonNegative(strings.TrimSpace(r.Header.Get("X-Chunk-Length")), -1)
	if err != nil || chunkLength < 1 || chunkLength > s.cfg.MaxChunkBytes {
		writeAPIError(w, fail(http.StatusBadRequest, "invalid_chunk_length", "X-Chunk-Length 缺失、超限或格式无效"))
		return
	}
	chunkCount64, err := parseStrictNonNegative(strings.TrimSpace(r.Header.Get("X-Chunk-Count")), -1)
	if err != nil || chunkCount64 < 1 || chunkCount64 > 1_000_000 || index64 >= chunkCount64 {
		writeAPIError(w, fail(http.StatusBadRequest, "invalid_chunk_count", "X-Chunk-Count 缺失、超限或与序号不一致"))
		return
	}
	epoch64, err := parseStrictNonNegative(strings.TrimSpace(r.Header.Get("X-Key-Epoch")), -1)
	if err != nil || epoch64 != int64(auth.keyEpoch) {
		writeAPIError(w, fail(http.StatusForbidden, "key_epoch_mismatch", "分块密钥代次与认证代次不一致"))
		return
	}
	if r.ContentLength >= 0 && r.ContentLength != chunkLength {
		writeAPIError(w, fail(http.StatusBadRequest, "chunk_length_mismatch", "Content-Length 与 X-Chunk-Length 不一致"))
		return
	}
	controller := http.NewResponseController(w)
	if err := controller.SetReadDeadline(time.Now().Add(30 * time.Second)); err != nil {
		writeAPIError(w, fail(http.StatusInternalServerError, "activity_deadline_unavailable", "服务端无法设置分块读取活跃超时"))
		return
	}
	defer controller.SetReadDeadline(time.Time{})
	body := &activityReader{reader: r.Body, refresh: func() error {
		return controller.SetReadDeadline(time.Now().Add(30 * time.Second))
	}}
	inserted, err := s.store.PutBlobChunk(r.Context(), auth.spaceID, blobID, auth.keyEpoch, int(index64), int(chunkCount64), chunkLength, chunkHash, body, s.cfg.MaxChunkBytes, s.maxStorageBytes())
	if err != nil {
		if isTimeoutError(err) {
			writeAPIError(w, fail(http.StatusRequestTimeout, "chunk_activity_timeout", "分块上传连续 30 秒没有字节进展"))
			return
		}
		writeAPIError(w, mapStoreError(err))
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"protocol_version": ProtocolVersion,
		"blob_id":          blobID,
		"index":            index64,
		"length":           chunkLength,
		"sha256":           chunkHash,
		"status":           map[bool]string{true: "committed", false: "already_committed"}[inserted],
	})
}

type completeBlobRequest struct {
	ProtocolVersion      int                   `json:"protocol_version"`
	SpaceID              string                `json:"space_id"`
	KeyEpoch             int                   `json:"key_epoch"`
	ChunkCount           int                   `json:"chunk_count"`
	Chunks               []store.BlobChunkSpec `json:"chunks"`
	CiphertextTotalBytes int64                 `json:"ciphertext_total_bytes"`
	PlaintextSHA256      *json.RawMessage      `json:"plaintext_sha256_hex,omitempty"`
	PlaintextBytes       *json.RawMessage      `json:"plaintext_bytes,omitempty"`
}

func (s *Server) handleCompleteBlob(w http.ResponseWriter, r *http.Request, auth authContext) {
	blobID := r.PathValue("blob_id")
	if !isLowerHex(blobID, 64) {
		writeAPIError(w, fail(http.StatusBadRequest, "invalid_blob_id", "Blob ID 必须是 64 位小写十六进制"))
		return
	}
	var request completeBlobRequest
	if apiErr := decodeJSON(r, maxEventBatchBytes, &request); apiErr != nil {
		writeAPIError(w, apiErr)
		return
	}
	if apiErr := validateBodyVersion(request.ProtocolVersion); apiErr != nil {
		writeAPIError(w, apiErr)
		return
	}
	if request.SpaceID != auth.spaceID || request.KeyEpoch != auth.keyEpoch {
		writeAPIError(w, fail(http.StatusForbidden, "blob_identity_mismatch", "Blob 清单空间或密钥代次与认证信息不一致"))
		return
	}
	if request.PlaintextSHA256 != nil || request.PlaintextBytes != nil {
		writeAPIError(w, fail(http.StatusBadRequest, "plaintext_metadata_forbidden", "Hub complete 请求不得包含明文摘要或明文长度"))
		return
	}
	if request.ChunkCount < 1 || request.ChunkCount > 1_000_000 || len(request.Chunks) != request.ChunkCount || request.CiphertextTotalBytes < 1 {
		writeAPIError(w, fail(http.StatusBadRequest, "invalid_blob_manifest", "Blob 清单数量或总长度无效"))
		return
	}
	for index, chunk := range request.Chunks {
		if chunk.Index != index || chunk.Length < 1 || chunk.Length > s.cfg.MaxChunkBytes || !isLowerHex(chunk.SHA256, 64) {
			writeAPIError(w, fail(http.StatusBadRequest, "invalid_blob_manifest", "Blob 清单必须按连续序号列出有效长度和 SHA-256"))
			return
		}
	}
	manifest, frozen, err := s.store.CompleteBlob(r.Context(), auth.spaceID, blobID, auth.keyEpoch, request.ChunkCount, request.Chunks, request.CiphertextTotalBytes)
	if err != nil {
		writeAPIError(w, mapStoreError(err))
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"protocol_version":       ProtocolVersion,
		"blob_id":                blobID,
		"manifest_sha256":        manifest,
		"ciphertext_total_bytes": request.CiphertextTotalBytes,
		"chunk_count":            request.ChunkCount,
		"status":                 map[bool]string{true: "frozen", false: "already_frozen"}[frozen],
	})
}

func (s *Server) handleGetBlobChunk(w http.ResponseWriter, r *http.Request, auth authContext) {
	blobID := r.PathValue("blob_id")
	if !isLowerHex(blobID, 64) {
		writeAPIError(w, fail(http.StatusBadRequest, "invalid_blob_id", "Blob ID 必须是 64 位小写十六进制"))
		return
	}
	index64, err := parseStrictNonNegative(r.PathValue("index"), -1)
	if err != nil || index64 < 0 || index64 > int64(^uint(0)>>1) {
		writeAPIError(w, fail(http.StatusBadRequest, "invalid_chunk_index", "分块序号必须是规范非负整数"))
		return
	}
	reader, length, hash, err := s.store.OpenBlobChunk(r.Context(), auth.spaceID, blobID, int(index64))
	if err != nil {
		writeAPIError(w, mapStoreError(err))
		return
	}
	defer reader.Close()
	controller := http.NewResponseController(w)
	if err := controller.SetWriteDeadline(time.Now().Add(30 * time.Second)); err != nil {
		writeAPIError(w, fail(http.StatusInternalServerError, "activity_deadline_unavailable", "服务端无法设置分块写入活跃超时"))
		return
	}
	defer controller.SetWriteDeadline(time.Time{})
	w.Header().Set("Content-Type", "application/octet-stream")
	w.Header().Set("Content-Length", strconv.FormatInt(length, 10))
	w.Header().Set("X-Chunk-Length", strconv.FormatInt(length, 10))
	w.Header().Set("X-Chunk-Sha256", hash)
	writer := &activityWriter{writer: w, refresh: func() error {
		return controller.SetWriteDeadline(time.Now().Add(30 * time.Second))
	}}
	if _, err := io.Copy(writer, reader); err != nil {
		return
	}
}

func (s *Server) handlePutAppIcon(w http.ResponseWriter, r *http.Request, auth authContext) {
	iconHash := r.PathValue("icon_hash")
	if !isLowerHex(iconHash, 64) {
		writeAPIError(w, fail(http.StatusBadRequest, "invalid_icon_hash", "图标哈希必须是 64 位小写十六进制"))
		return
	}
	mediaType, _, err := mime.ParseMediaType(r.Header.Get("Content-Type"))
	if err != nil || mediaType != "application/octet-stream" {
		writeAPIError(w, fail(http.StatusUnsupportedMediaType, "unsupported_media_type", "图标上传必须使用 Content-Type: application/octet-stream"))
		return
	}
	controller := http.NewResponseController(w)
	if err := controller.SetReadDeadline(time.Now().Add(30 * time.Second)); err != nil {
		writeAPIError(w, fail(http.StatusInternalServerError, "activity_deadline_unavailable", "服务端无法设置图标读取活跃超时"))
		return
	}
	defer controller.SetReadDeadline(time.Time{})
	body := &activityReader{reader: r.Body, refresh: func() error {
		return controller.SetReadDeadline(time.Now().Add(30 * time.Second))
	}}
	data, err := io.ReadAll(io.LimitReader(body, 128*1024+1))
	if isTimeoutError(err) {
		writeAPIError(w, fail(http.StatusRequestTimeout, "asset_activity_timeout", "图标上传连续 30 秒没有字节进展"))
		return
	}
	if err != nil || len(data) < 34 || len(data) > 128*1024 || data[0] != EnvelopeVersion || data[1] != 0 {
		writeAPIError(w, fail(http.StatusBadRequest, "invalid_app_icon", "图标 envelope 版本、标志或长度无效"))
		return
	}
	headerEpoch := binary.BigEndian.Uint32(data[2:6])
	if headerEpoch < 1 || headerEpoch > 1<<31-1 || int(headerEpoch) != auth.keyEpoch {
		writeAPIError(w, fail(http.StatusBadRequest, "key_epoch_mismatch", "图标 envelope 头部密钥代次与 X-Key-Epoch 不一致"))
		return
	}
	inserted, err := s.store.PutAppIcon(r.Context(), auth.spaceID, auth.keyEpoch, iconHash, data, s.maxStorageBytes())
	if err != nil {
		writeAPIError(w, mapStoreError(err))
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"protocol_version": ProtocolVersion,
		"icon_hash":        iconHash,
		"status":           map[bool]string{true: "committed", false: "already_committed"}[inserted],
	})
}

type activityReader struct {
	reader  io.Reader
	refresh func() error
}

func (reader *activityReader) Read(buffer []byte) (int, error) {
	count, err := reader.reader.Read(buffer)
	if count > 0 {
		if refreshErr := reader.refresh(); refreshErr != nil && err == nil {
			err = refreshErr
		}
	}
	return count, err
}

type activityWriter struct {
	writer  io.Writer
	refresh func() error
}

func (writer *activityWriter) Write(buffer []byte) (int, error) {
	count, err := writer.writer.Write(buffer)
	if count > 0 {
		if refreshErr := writer.refresh(); refreshErr != nil && err == nil {
			err = refreshErr
		}
	}
	return count, err
}

func isTimeoutError(err error) bool {
	var networkError net.Error
	return errors.As(err, &networkError) && networkError.Timeout()
}

func (s *Server) handleGetAppIcon(w http.ResponseWriter, r *http.Request, auth authContext) {
	iconHash := r.PathValue("icon_hash")
	if !isLowerHex(iconHash, 64) {
		writeAPIError(w, fail(http.StatusBadRequest, "invalid_icon_hash", "图标哈希必须是 64 位小写十六进制"))
		return
	}
	data, err := s.store.GetAppIcon(r.Context(), auth.spaceID, auth.keyEpoch, iconHash)
	if errors.Is(err, os.ErrNotExist) {
		writeAPIError(w, fail(http.StatusNotFound, "app_icon_not_found", "加密来源图标不存在"))
		return
	}
	if err != nil {
		writeAPIError(w, mapStoreError(err))
		return
	}
	w.Header().Set("Content-Type", "application/octet-stream")
	w.Header().Set("Content-Length", strconv.Itoa(len(data)))
	w.Header().Set("X-Key-Epoch", strconv.Itoa(auth.keyEpoch))
	_, _ = w.Write(data)
}
