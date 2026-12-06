package hub

import (
	"io"
	"net/http"
	"strconv"
	"strings"

	"purepaste.local/server/internal/store"
)

type checkBlobsRequest struct {
	ProtocolVersion int      `json:"protocol_version"`
	BlobIDs         []string `json:"blob_ids"`
}

func (s *Server) handleCheckBlobs(w http.ResponseWriter, r *http.Request, auth authContext) {
	var req checkBlobsRequest
	if apiErr := decodeJSON(r, 64*1024, &req); apiErr != nil {
		writeAPIError(w, apiErr)
		return
	}
	if apiErr := validateBodyVersion(req.ProtocolVersion); apiErr != nil {
		writeAPIError(w, apiErr)
		return
	}
	if len(req.BlobIDs) > maxBlobCheckCount {
		writeAPIError(w, fail(http.StatusBadRequest, "blob_check_too_large", "单次最多检测 100 个 blob_id"))
		return
	}
	for _, bid := range req.BlobIDs {
		if !isLowerHex64(bid) {
			writeAPIError(w, fail(http.StatusBadRequest, "invalid_blob_id", "blob_id 必须是 64 位小写 hex"))
			return
		}
	}
	avail, err := s.store.CheckBlobs(r.Context(), auth.spaceID, auth.keyEpoch, req.BlobIDs)
	if err != nil {
		writeAPIError(w, mapStoreError(err))
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"protocol_version":   ProtocolVersion,
		"available_blob_ids": avail,
	})
}

func (s *Server) handleHeadBlob(w http.ResponseWriter, r *http.Request, auth authContext) {
	blobID := r.PathValue("blob_id")
	if !isLowerHex64(blobID) {
		writeAPIError(w, fail(http.StatusBadRequest, "invalid_blob_id", "blob_id 必须是 64 位小写 hex"))
		return
	}
	status, err := s.store.BlobStatus(r.Context(), auth.spaceID, auth.keyEpoch, blobID)
	if err != nil {
		writeAPIError(w, mapStoreError(err))
		return
	}
	if !status.Exists {
		w.WriteHeader(http.StatusNotFound)
		return
	}
	w.Header().Set("X-Key-Epoch", strconv.Itoa(status.KeyEpoch))
	w.Header().Set("X-Chunk-Count", strconv.Itoa(status.ChunkCount))
	if status.Frozen {
		w.Header().Set("X-Blob-Status", "frozen")
		w.Header().Set("X-Manifest-Sha256", status.ManifestSHA256)
		w.Header().Set("X-Ciphertext-Total-Bytes", strconv.FormatInt(status.CiphertextBytes, 10))
		w.WriteHeader(http.StatusOK)
		return
	}
	w.Header().Set("X-Blob-Status", "partial")
	w.Header().Set("X-Uploaded-Ranges", status.UploadedRanges)
	w.WriteHeader(http.StatusPartialContent)
}

func (s *Server) handlePutBlobChunk(w http.ResponseWriter, r *http.Request, auth authContext) {
	blobID := r.PathValue("blob_id")
	if !isLowerHex64(blobID) {
		writeAPIError(w, fail(http.StatusBadRequest, "invalid_blob_id", "blob_id 必须是 64 位小写 hex"))
		return
	}
	index64, err := parseStrictNonNegative(r.PathValue("index"), -1)
	if err != nil || index64 > 1_000_000 {
		writeAPIError(w, fail(http.StatusBadRequest, "invalid_chunk_index", "分块索引无效"))
		return
	}
	chunkCount64, err := parseStrictNonNegative(strings.TrimSpace(r.Header.Get("X-Chunk-Count")), -1)
	if err != nil || chunkCount64 < 1 || index64 >= chunkCount64 {
		writeAPIError(w, fail(http.StatusBadRequest, "invalid_chunk_count", "X-Chunk-Count 无效"))
		return
	}
	chunkLength, err := parseStrictNonNegative(strings.TrimSpace(r.Header.Get("X-Chunk-Length")), -1)
	if err != nil || chunkLength < 30 || chunkLength > s.cfg.MaxChunkBytes {
		writeAPIError(w, fail(http.StatusBadRequest, "chunk_length_mismatch", "X-Chunk-Length 无效或超过单块限制"))
		return
	}
	chunkSHA := strings.TrimSpace(r.Header.Get("X-Chunk-Sha256"))
	if !isLowerHex64(chunkSHA) {
		writeAPIError(w, fail(http.StatusBadRequest, "invalid_chunk_sha256", "X-Chunk-Sha256 必须是 64 位小写 hex"))
		return
	}
	created, err := s.store.PutBlobChunk(
		r.Context(), auth.spaceID, auth.keyEpoch, blobID,
		int(index64), int(chunkCount64), chunkLength, chunkSHA,
		r.Body, s.cfg.MaxChunkBytes, s.cfg.MaxBlobStorageBytes(),
	)
	if err != nil {
		writeAPIError(w, mapStoreError(err))
		return
	}
	status := "committed"
	if !created {
		status = "already_committed"
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"protocol_version": ProtocolVersion,
		"blob_id":          blobID,
		"chunk_index":      index64,
		"status":           status,
	})
}

func (s *Server) handleGetBlobChunk(w http.ResponseWriter, r *http.Request, auth authContext) {
	blobID := r.PathValue("blob_id")
	if !isLowerHex64(blobID) {
		writeAPIError(w, fail(http.StatusBadRequest, "invalid_blob_id", "blob_id 必须是 64 位小写 hex"))
		return
	}
	index64, err := parseStrictNonNegative(r.PathValue("index"), -1)
	if err != nil || index64 > 1_000_000 {
		writeAPIError(w, fail(http.StatusBadRequest, "invalid_chunk_index", "分块索引无效"))
		return
	}
	reader, length, hash, chunkCount, err := s.store.OpenBlobChunk(r.Context(), auth.spaceID, auth.keyEpoch, blobID, int(index64))
	if err != nil {
		writeAPIError(w, mapStoreError(err))
		return
	}
	defer reader.Close()
	w.Header().Set("Content-Type", "application/octet-stream")
	w.Header().Set("Content-Length", strconv.FormatInt(length, 10))
	w.Header().Set("X-Chunk-Sha256", hash)
	w.Header().Set("X-Chunk-Count", strconv.Itoa(chunkCount))
	w.Header().Set("X-Key-Epoch", strconv.Itoa(auth.keyEpoch))
	w.WriteHeader(http.StatusOK)
	_, _ = io.Copy(w, reader)
}

type completeBlobRequest struct {
	ProtocolVersion      int                   `json:"protocol_version"`
	SpaceID              string                `json:"space_id"`
	KeyEpoch             int                   `json:"key_epoch"`
	ChunkCount           int                   `json:"chunk_count"`
	Chunks               []store.BlobChunkSpec `json:"chunks"`
	CiphertextTotalBytes int64                 `json:"ciphertext_total_bytes"`
}

func (s *Server) handleCompleteBlob(w http.ResponseWriter, r *http.Request, auth authContext) {
	blobID := r.PathValue("blob_id")
	if !isLowerHex64(blobID) {
		writeAPIError(w, fail(http.StatusBadRequest, "invalid_blob_id", "blob_id 必须是 64 位小写 hex"))
		return
	}
	var req completeBlobRequest
	if apiErr := decodeJSON(r, 2*1024*1024, &req); apiErr != nil {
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
	if req.KeyEpoch != 0 && req.KeyEpoch != auth.keyEpoch {
		writeAPIError(w, fail(http.StatusConflict, "key_epoch_mismatch", "密钥代次不一致"))
		return
	}
	for _, c := range req.Chunks {
		if !isLowerHex64(c.SHA256) {
			writeAPIError(w, fail(http.StatusBadRequest, "manifest_mismatch", "分块清单摘要格式无效"))
			return
		}
	}
	manifest, newlyFrozen, change, err := s.store.CompleteBlob(r.Context(), auth.spaceID, auth.keyEpoch, blobID, req.ChunkCount, req.Chunks, req.CiphertextTotalBytes)
	if err != nil {
		writeAPIError(w, mapStoreError(err))
		return
	}
	var latestSeq int64
	if change != nil {
		latestSeq = change.LatestSeq
		change.ExcludeDeviceID = auth.deviceID
		s.BroadcastChange(*change)
	}
	status := "frozen"
	if !newlyFrozen {
		status = "already_frozen"
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"protocol_version":       ProtocolVersion,
		"blob_id":                blobID,
		"status":                 status,
		"manifest_sha256":        manifest,
		"chunk_count":            req.ChunkCount,
		"ciphertext_total_bytes": req.CiphertextTotalBytes,
		"latest_seq":             latestSeq,
	})
}
