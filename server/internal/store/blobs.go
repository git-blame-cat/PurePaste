package store

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"database/sql"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strconv"
)

type BlobChunkSpec struct {
	Index  int    `json:"index"`
	Length int64  `json:"length"`
	SHA256 string `json:"sha256"`
}

type BlobStatus struct {
	Exists          bool
	Frozen          bool
	UploadedRanges  string
	ManifestSHA256  string
	CiphertextBytes int64
	ChunkCount      int
	KeyEpoch        int
}

func (s *Store) blobDir(spaceID string, epoch int, blobID string) (string, error) {
	if !validPathSegment(spaceID) || !validPathSegment(blobID) || epoch < 1 {
		return "", ErrManifestMismatch
	}
	return filepath.Join(s.dataDir, "blobs-v3", spaceID, strconv.Itoa(epoch), blobID), nil
}

func (s *Store) chunkPath(spaceID string, epoch int, blobID string, index int) (string, error) {
	dir, err := s.blobDir(spaceID, epoch, blobID)
	if err != nil {
		return "", err
	}
	return filepath.Join(dir, fmt.Sprintf("%08d.chunk", index)), nil
}

// CheckBlobs 批量检测最多 100 个 blob_id 在当前 (space_id, key_epoch) 下是否已完整冻结，支持跨端秒传。
func (s *Store) CheckBlobs(ctx context.Context, spaceID string, epoch int, blobIDs []string) ([]string, error) {
	tx, err := s.db.BeginTx(ctx, &sql.TxOptions{ReadOnly: true})
	if err != nil {
		return nil, err
	}
	defer tx.Rollback()
	return availableBlobsTx(ctx, tx, spaceID, epoch, normalizeUniqueStrings(blobIDs))
}

func (s *Store) BlobStatus(ctx context.Context, spaceID string, epoch int, blobID string) (BlobStatus, error) {
	lock, releaseLock := s.borrowBlobLock(spaceID, epoch, blobID)
	defer releaseLock()
	lock.mu.RLock()
	defer lock.mu.RUnlock()

	var status BlobStatus
	var frozen int
	var manifest sql.NullString
	err := s.db.QueryRowContext(ctx,
		`SELECT key_epoch,chunk_count,ciphertext_total_bytes,manifest_sha256,frozen
		 FROM hub_blobs_v3 WHERE space_id=? AND key_epoch=? AND blob_id=?`,
		spaceID, epoch, blobID).
		Scan(&status.KeyEpoch, &status.ChunkCount, &status.CiphertextBytes, &manifest, &frozen)
	if errors.Is(err, sql.ErrNoRows) {
		return status, nil
	}
	if err != nil {
		return status, err
	}
	status.Exists = true
	status.Frozen = frozen == 1
	status.ManifestSHA256 = manifest.String
	if !status.Frozen {
		rows, err := s.db.QueryContext(ctx,
			`SELECT chunk_index FROM hub_blob_chunks_v3
			 WHERE space_id=? AND key_epoch=? AND blob_id=? ORDER BY chunk_index`,
			spaceID, epoch, blobID)
		if err != nil {
			return BlobStatus{}, err
		}
		var indices []int
		for rows.Next() {
			var idx int
			if err := rows.Scan(&idx); err != nil {
				_ = rows.Close()
				return BlobStatus{}, err
			}
			indices = append(indices, idx)
		}
		if err := errors.Join(rows.Err(), rows.Close()); err != nil {
			return BlobStatus{}, err
		}
		status.UploadedRanges = CompressRanges(indices)
	}
	_, _ = s.db.ExecContext(ctx,
		`UPDATE hub_blobs_v3 SET last_access_at=? WHERE space_id=? AND key_epoch=? AND blob_id=?`,
		NowText(), spaceID, epoch, blobID)
	return status, nil
}

// PutBlobChunk 使用内存配额预留 + defer 无条件释放，逐块流式核对长度与 SHA-256 后原子落盘。
func (s *Store) PutBlobChunk(
	ctx context.Context,
	spaceID string,
	epoch int,
	blobID string,
	index, chunkCount int,
	expectedLength int64,
	expectedHash string,
	body io.Reader,
	maxChunkBytes, maxStorageBytes int64,
) (bool, error) {
	if expectedLength <= 0 || expectedLength > maxChunkBytes {
		return false, ErrChunkLength
	}
	finalPath, err := s.chunkPath(spaceID, epoch, blobID, index)
	if err != nil {
		return false, err
	}

	releaseUpload, err := s.beginSpaceUpload(spaceID)
	if err != nil {
		return false, err
	}
	defer releaseUpload()

	blobLock, releaseBlobLock := s.borrowBlobLock(spaceID, epoch, blobID)
	defer releaseBlobLock()
	blobLock.mu.RLock()
	defer blobLock.mu.RUnlock()

	chunkLock := s.shardLock("chunk:" + spaceID + ":" + strconv.Itoa(epoch) + ":" + blobID + ":" + strconv.Itoa(index))
	chunkLock.Lock()
	defer chunkLock.Unlock()

	var storedCount, frozen int
	err = s.db.QueryRowContext(ctx,
		`SELECT chunk_count,frozen FROM hub_blobs_v3 WHERE space_id=? AND key_epoch=? AND blob_id=?`,
		spaceID, epoch, blobID).Scan(&storedCount, &frozen)
	if err != nil && !errors.Is(err, sql.ErrNoRows) {
		return false, err
	}
	if err == nil {
		if frozen == 1 {
			return false, ErrBlobFrozen
		}
		if storedCount != chunkCount {
			return false, ErrManifestMismatch
		}
		var storedLength int64
		var storedHash string
		err = s.db.QueryRowContext(ctx,
			`SELECT chunk_length,chunk_sha256 FROM hub_blob_chunks_v3
			 WHERE space_id=? AND key_epoch=? AND blob_id=? AND chunk_index=?`,
			spaceID, epoch, blobID, index).Scan(&storedLength, &storedHash)
		if err == nil {
			if storedLength != expectedLength || storedHash != expectedHash {
				return false, ErrChunkConflict
			}
			if info, statErr := os.Stat(finalPath); statErr == nil && info.Size() == storedLength {
				return false, nil
			}
			return false, fmt.Errorf("verified chunk file unavailable on disk")
		}
		if !errors.Is(err, sql.ErrNoRows) {
			return false, err
		}
	}

	releaseQuota, err := s.reserveQuota(ctx, expectedLength, maxStorageBytes, spaceID, epoch, blobID)
	if err != nil {
		return false, err
	}
	defer releaseQuota()

	if err := os.MkdirAll(filepath.Dir(finalPath), 0o700); err != nil {
		return false, err
	}
	tmpPath := finalPath + "." + randomHex() + ".tmp"
	tmpFile, err := os.OpenFile(tmpPath, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0o600)
	if err != nil {
		return false, err
	}
	defer func() { _ = os.Remove(tmpPath) }()

	hasher := sha256.New()
	written, copyErr := io.Copy(io.MultiWriter(tmpFile, hasher), io.LimitReader(body, expectedLength))
	if copyErr == nil && written == expectedLength {
		var extra [1]byte
		if _, extraErr := io.ReadFull(body, extra[:]); extraErr == nil {
			copyErr = ErrChunkLength
		} else if !errors.Is(extraErr, io.EOF) && !errors.Is(extraErr, io.ErrUnexpectedEOF) {
			copyErr = extraErr
		}
	}
	syncErr := tmpFile.Sync()
	closeErr := tmpFile.Close()
	if err := errors.Join(copyErr, syncErr, closeErr); err != nil {
		return false, err
	}
	if written != expectedLength {
		return false, ErrChunkLength
	}
	if hex.EncodeToString(hasher.Sum(nil)) != expectedHash {
		return false, ErrChunkSHA256
	}
	if err := os.Rename(tmpPath, finalPath); err != nil {
		return false, err
	}

	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		_ = os.Remove(finalPath)
		return false, err
	}
	defer tx.Rollback()

	now := NowText()
	if _, err := tx.ExecContext(ctx,
		`INSERT INTO hub_blobs_v3(space_id,key_epoch,blob_id,chunk_count,ciphertext_total_bytes,manifest_sha256,frozen,created_at,last_access_at)
		 VALUES(?,?,?,?,0,NULL,0,?,?)
		 ON CONFLICT(space_id,key_epoch,blob_id) DO NOTHING`,
		spaceID, epoch, blobID, chunkCount, now, now); err != nil {
		_ = os.Remove(finalPath)
		return false, err
	}
	if err := tx.QueryRowContext(ctx,
		`SELECT chunk_count,frozen FROM hub_blobs_v3 WHERE space_id=? AND key_epoch=? AND blob_id=?`,
		spaceID, epoch, blobID).Scan(&storedCount, &frozen); err != nil {
		_ = os.Remove(finalPath)
		return false, err
	}
	if frozen == 1 {
		_ = os.Remove(finalPath)
		return false, ErrBlobFrozen
	}
	if storedCount != chunkCount {
		_ = os.Remove(finalPath)
		return false, ErrManifestMismatch
	}
	if _, err := tx.ExecContext(ctx,
		`INSERT INTO hub_blob_chunks_v3(space_id,key_epoch,blob_id,chunk_index,chunk_length,chunk_sha256,verified_at)
		 VALUES(?,?,?,?,?,?,?)`,
		spaceID, epoch, blobID, index, expectedLength, expectedHash, now); err != nil {
		_ = os.Remove(finalPath)
		return false, err
	}
	if _, err := tx.ExecContext(ctx,
		`UPDATE hub_blobs_v3 SET last_access_at=? WHERE space_id=? AND key_epoch=? AND blob_id=?`,
		now, spaceID, epoch, blobID); err != nil {
		_ = os.Remove(finalPath)
		return false, err
	}
	if err := tx.Commit(); err != nil {
		_ = os.Remove(finalPath)
		return false, err
	}
	return true, nil
}

// CompleteBlob 校验全部分块并单事务冻结，同时 bump 引用该 blob_id 的存活 hub_items_v3.seq（不改 hub_rev）以触发 WSS 通知。
func (s *Store) CompleteBlob(
	ctx context.Context,
	spaceID string,
	epoch int,
	blobID string,
	chunkCount int,
	chunks []BlobChunkSpec,
	ciphertextTotal int64,
) (string, bool, *SpaceChangeNotification, error) {
	lock, releaseLock := s.borrowBlobLock(spaceID, epoch, blobID)
	defer releaseLock()
	if !lock.mu.TryLock() {
		return "", false, nil, ErrBlobBusy
	}
	defer lock.mu.Unlock()

	if chunkCount <= 0 || len(chunks) != chunkCount || ciphertextTotal <= 0 {
		return "", false, nil, ErrManifestMismatch
	}
	var sum int64
	for index, chunk := range chunks {
		if chunk.Index != index || chunk.Length <= 0 || chunk.Length > int64(^uint64(0)>>1)-sum {
			return "", false, nil, ErrManifestMismatch
		}
		sum += chunk.Length
	}
	if sum != ciphertextTotal {
		return "", false, nil, ErrManifestMismatch
	}
	canonical, err := json.Marshal(struct {
		ChunkCount           int             `json:"chunk_count"`
		Chunks               []BlobChunkSpec `json:"chunks"`
		CiphertextTotalBytes int64           `json:"ciphertext_total_bytes"`
	}{ChunkCount: chunkCount, Chunks: chunks, CiphertextTotalBytes: ciphertextTotal})
	if err != nil {
		return "", false, nil, err
	}
	digestBytes := sha256.Sum256(canonical)
	manifestDigest := hex.EncodeToString(digestBytes[:])

	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return "", false, nil, err
	}
	defer tx.Rollback()

	var storedCount, frozen int
	var storedTotal int64
	var storedManifest sql.NullString
	err = tx.QueryRowContext(ctx,
		`SELECT chunk_count,ciphertext_total_bytes,manifest_sha256,frozen
		 FROM hub_blobs_v3 WHERE space_id=? AND key_epoch=? AND blob_id=?`,
		spaceID, epoch, blobID).Scan(&storedCount, &storedTotal, &storedManifest, &frozen)
	if errors.Is(err, sql.ErrNoRows) {
		return "", false, nil, ErrBlobNotFound
	}
	if err != nil {
		return "", false, nil, err
	}
	if storedCount != chunkCount {
		return "", false, nil, ErrManifestMismatch
	}
	if frozen == 1 {
		if storedTotal == ciphertextTotal && storedManifest.String == manifestDigest {
			return manifestDigest, false, nil, nil
		}
		return "", false, nil, ErrBlobFrozen
	}

	rows, err := tx.QueryContext(ctx,
		`SELECT chunk_index,chunk_length,chunk_sha256 FROM hub_blob_chunks_v3
		 WHERE space_id=? AND key_epoch=? AND blob_id=? ORDER BY chunk_index`,
		spaceID, epoch, blobID)
	if err != nil {
		return "", false, nil, err
	}
	verified := 0
	for rows.Next() {
		var idx int
		var length int64
		var hash string
		if err := rows.Scan(&idx, &length, &hash); err != nil {
			_ = rows.Close()
			return "", false, nil, err
		}
		if verified >= len(chunks) || idx != verified || length != chunks[verified].Length || hash != chunks[verified].SHA256 {
			_ = rows.Close()
			return "", false, nil, ErrManifestMismatch
		}
		path, err := s.chunkPath(spaceID, epoch, blobID, idx)
		if err != nil {
			_ = rows.Close()
			return "", false, nil, err
		}
		info, statErr := os.Stat(path)
		if statErr != nil || info.Size() != length {
			_ = rows.Close()
			return "", false, nil, ErrManifestMismatch
		}
		verified++
	}
	if err := errors.Join(rows.Err(), rows.Close()); err != nil {
		return "", false, nil, err
	}
	if verified != chunkCount {
		return "", false, nil, ErrManifestMismatch
	}

	res, err := tx.ExecContext(ctx,
		`UPDATE hub_blobs_v3 SET ciphertext_total_bytes=?,manifest_sha256=?,frozen=1,last_access_at=?
		 WHERE space_id=? AND key_epoch=? AND blob_id=? AND frozen=0`,
		ciphertextTotal, manifestDigest, NowText(), spaceID, epoch, blobID)
	if err != nil {
		return "", false, nil, err
	}
	if affected, err := res.RowsAffected(); err != nil {
		return "", false, nil, err
	} else if affected != 1 {
		return "", false, nil, ErrBlobFrozen
	}

	var changePtr *SpaceChangeNotification
	change, hasBumped, err := s.bumpReferencingItemsTx(ctx, tx, spaceID, epoch, blobID)
	if err != nil {
		return "", false, nil, err
	}
	if hasBumped {
		changePtr = &change
	}

	if err := tx.Commit(); err != nil {
		return "", false, nil, err
	}
	return manifestDigest, true, changePtr, nil
}

type BlobReader struct {
	file    *os.File
	release func()
}

func (r *BlobReader) Read(data []byte) (int, error) { return r.file.Read(data) }

func (r *BlobReader) Close() error {
	err := r.file.Close()
	if r.release != nil {
		r.release()
		r.release = nil
	}
	return err
}

func (s *Store) OpenBlobChunk(ctx context.Context, spaceID string, epoch int, blobID string, index int) (*BlobReader, int64, string, int, error) {
	path, err := s.chunkPath(spaceID, epoch, blobID, index)
	if err != nil {
		return nil, 0, "", 0, err
	}
	lock, releaseLock := s.borrowBlobLock(spaceID, epoch, blobID)
	defer releaseLock()
	lock.mu.RLock()
	defer lock.mu.RUnlock()

	var frozen, chunkCount int
	if err := s.db.QueryRowContext(ctx,
		`SELECT frozen, chunk_count FROM hub_blobs_v3 WHERE space_id=? AND key_epoch=? AND blob_id=?`,
		spaceID, epoch, blobID).Scan(&frozen, &chunkCount); errors.Is(err, sql.ErrNoRows) {
		return nil, 0, "", 0, ErrBlobNotFound
	} else if err != nil {
		return nil, 0, "", 0, err
	} else if frozen != 1 {
		return nil, 0, "", 0, ErrBlobNotFrozen
	}
	var length int64
	var hash string
	err = s.db.QueryRowContext(ctx,
		`SELECT chunk_length,chunk_sha256 FROM hub_blob_chunks_v3
		 WHERE space_id=? AND key_epoch=? AND blob_id=? AND chunk_index=?`,
		spaceID, epoch, blobID, index).Scan(&length, &hash)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, 0, "", 0, ErrBlobNotFound
	}
	if err != nil {
		return nil, 0, "", 0, err
	}
	file, err := os.Open(path)
	if errors.Is(err, os.ErrNotExist) {
		return nil, 0, "", 0, ErrBlobNotFound
	}
	if err != nil {
		return nil, 0, "", 0, err
	}
	release := s.acquireLease(spaceID, epoch, blobID)
	_, _ = s.db.ExecContext(ctx,
		`UPDATE hub_blobs_v3 SET last_access_at=? WHERE space_id=? AND key_epoch=? AND blob_id=?`,
		NowText(), spaceID, epoch, blobID)
	return &BlobReader{file: file, release: release}, length, hash, chunkCount, nil
}

func randomHex() string {
	var raw [8]byte
	_, _ = rand.Read(raw[:])
	return hex.EncodeToString(raw[:])
}
