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
	"strings"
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

type uploadReservation struct {
	ID            string
	ResourceKind  string
	SpaceID       string
	ResourceID    string
	ChunkIndex    int
	ExpectedBytes int64
	ExpectedHash  string
	TempPath      string
	FinalPath     string
	State         string
}

func (s *Store) blobDir(spaceID, blobID string) string {
	return filepath.Join(s.dataDir, "blobs-v2", safeSegment(spaceID), safeSegment(blobID))
}

func (s *Store) chunkPath(spaceID, blobID string, index int) string {
	return filepath.Join(s.blobDir(spaceID, blobID), fmt.Sprintf("%08d.chunk", index))
}

func (s *Store) iconPath(spaceID string, keyEpoch int, iconHash string) string {
	return filepath.Join(s.dataDir, "icons-v2", safeSegment(spaceID), strconv.Itoa(keyEpoch), safeSegment(iconHash)+".enc")
}

func iconResourceID(keyEpoch int, iconHash string) string {
	return strconv.Itoa(keyEpoch) + "-" + iconHash
}

func parseIconResourceID(value string) (int, string, bool) {
	epochText, iconHash, found := strings.Cut(value, "-")
	if !found || len(iconHash) != 64 {
		return 0, "", false
	}
	epoch, err := strconv.Atoi(epochText)
	return epoch, iconHash, err == nil && epoch >= 1
}

func (s *Store) BlobStatus(ctx context.Context, spaceID, blobID string) (BlobStatus, error) {
	coord := s.blobCoord(spaceID, blobID)
	coord.mu.RLock()
	defer coord.mu.RUnlock()
	var status BlobStatus
	var frozen int
	var manifest sql.NullString
	err := s.db.QueryRowContext(ctx, `SELECT key_epoch,chunk_count,ciphertext_total_bytes,manifest_sha256,frozen
		FROM hub_blobs_v2 WHERE space_id=? AND blob_id=?`, spaceID, blobID).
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
		rows, err := s.db.QueryContext(ctx, `SELECT chunk_index FROM hub_blob_chunks_v2 WHERE space_id=? AND blob_id=? ORDER BY chunk_index`, spaceID, blobID)
		if err != nil {
			return BlobStatus{}, err
		}
		var indices []int
		for rows.Next() {
			var index int
			if err := rows.Scan(&index); err != nil {
				return BlobStatus{}, errors.Join(err, rows.Close())
			}
			indices = append(indices, index)
		}
		if err := rows.Close(); err != nil {
			return BlobStatus{}, err
		}
		if err := rows.Err(); err != nil {
			return BlobStatus{}, err
		}
		status.UploadedRanges = CompressRanges(indices)
	}
	if _, err := s.db.ExecContext(ctx, `UPDATE hub_blobs_v2 SET last_access_at=? WHERE space_id=? AND blob_id=?`, NowText(), spaceID, blobID); err != nil {
		return BlobStatus{}, err
	}
	return status, nil
}

// PutBlobChunk holds only a shared lock for this Blob and an exclusive lock for
// this chunk index. Different chunks of the same Blob can therefore upload in
// parallel, while complete/eviction wait for the Blob's active uploads.
func (s *Store) PutBlobChunk(ctx context.Context, spaceID, blobID string, epoch, index, chunkCount int, expectedLength int64, expectedHash string, body io.Reader, maxChunkBytes, maxStorageBytes int64) (bool, error) {
	if err := s.beginUpload(ctx, spaceID); err != nil {
		return false, err
	}
	defer s.endUpload(spaceID)
	coord := s.blobCoord(spaceID, blobID)
	if !coord.tryBeginUpload() {
		return false, ErrBlobBusy
	}
	defer coord.endUpload()
	coord.mu.RLock()
	defer coord.mu.RUnlock()
	chunkLock := coord.chunk(index)
	chunkLock.Lock()
	defer chunkLock.Unlock()

	if err := s.recoverResourceReservation(ctx, "chunk", spaceID, blobID, index); err != nil {
		return false, err
	}
	var storedEpoch, storedCount, frozen int
	err := s.db.QueryRowContext(ctx, `SELECT key_epoch,chunk_count,frozen FROM hub_blobs_v2 WHERE space_id=? AND blob_id=?`, spaceID, blobID).
		Scan(&storedEpoch, &storedCount, &frozen)
	if err != nil && !errors.Is(err, sql.ErrNoRows) {
		return false, err
	}
	if err == nil {
		if frozen == 1 {
			return false, ErrBlobFrozen
		}
		if storedEpoch != epoch || storedCount != chunkCount {
			return false, ErrManifestMismatch
		}
		var storedLength int64
		var storedHash string
		err = s.db.QueryRowContext(ctx, `SELECT chunk_length,chunk_sha256 FROM hub_blob_chunks_v2 WHERE space_id=? AND blob_id=? AND chunk_index=?`, spaceID, blobID, index).
			Scan(&storedLength, &storedHash)
		if err == nil {
			if storedLength != expectedLength || storedHash != expectedHash {
				return false, ErrChunkConflict
			}
			actualLength, actualHash, digestErr := fileDigest(s.chunkPath(spaceID, blobID, index))
			if digestErr != nil {
				return false, fmt.Errorf("verified chunk file unavailable: %w", digestErr)
			}
			if actualLength != storedLength || actualHash != storedHash {
				return false, fmt.Errorf("verified chunk file content changed")
			}
			return false, nil
		}
		if !errors.Is(err, sql.ErrNoRows) {
			return false, err
		}
	}
	if expectedLength <= 0 || expectedLength > maxChunkBytes {
		return false, ErrChunkLength
	}
	if err := os.MkdirAll(s.blobDir(spaceID, blobID), 0o700); err != nil {
		return false, err
	}
	reservation, err := s.reserveUpload(ctx, "chunk", spaceID, blobID, index, expectedLength, expectedHash, s.chunkPath(spaceID, blobID, index), maxStorageBytes, spaceID, blobID)
	if err != nil {
		return false, err
	}
	temporary, err := os.OpenFile(reservation.TempPath, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0o600)
	if err != nil {
		return false, s.abortReservation(ctx, reservation, err)
	}
	hasher := sha256.New()
	written, copyErr := io.Copy(io.MultiWriter(temporary, hasher), io.LimitReader(body, expectedLength))
	if copyErr == nil && written == expectedLength {
		var extra [1]byte
		if _, extraErr := io.ReadFull(body, extra[:]); extraErr == nil {
			copyErr = ErrChunkLength
		} else if !errors.Is(extraErr, io.EOF) && !errors.Is(extraErr, io.ErrUnexpectedEOF) {
			copyErr = extraErr
		}
	}
	syncErr := temporary.Sync()
	closeErr := temporary.Close()
	if copyErr != nil || syncErr != nil || closeErr != nil {
		return false, s.abortReservation(ctx, reservation, errors.Join(copyErr, syncErr, closeErr))
	}
	if written != expectedLength {
		return false, s.abortReservation(ctx, reservation, ErrChunkLength)
	}
	if hex.EncodeToString(hasher.Sum(nil)) != expectedHash {
		return false, s.abortReservation(ctx, reservation, ErrChunkSHA256)
	}
	if _, err := s.db.ExecContext(ctx, `UPDATE hub_upload_reservations_v2 SET state='verified',updated_at=? WHERE reservation_id=?`, NowText(), reservation.ID); err != nil {
		return false, err
	}
	reservation.State = "verified"
	if _, err := os.Stat(reservation.FinalPath); err == nil {
		return false, fmt.Errorf("unregistered chunk file already exists")
	} else if !errors.Is(err, os.ErrNotExist) {
		return false, err
	}
	if err := os.Rename(reservation.TempPath, reservation.FinalPath); err != nil {
		return false, err
	}
	if err := s.commitChunkReservation(ctx, reservation, epoch, chunkCount); err != nil {
		return false, err
	}
	return true, nil
}

func (s *Store) commitChunkReservation(ctx context.Context, reservation uploadReservation, epoch, chunkCount int) error {
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	now := NowText()
	if _, err := tx.ExecContext(ctx, `INSERT INTO hub_blobs_v2(space_id,blob_id,key_epoch,chunk_count,ciphertext_total_bytes,manifest_sha256,frozen,created_at,last_access_at)
		VALUES(?,?,?,?,0,NULL,0,?,?) ON CONFLICT(space_id,blob_id) DO NOTHING`, reservation.SpaceID, reservation.ResourceID, epoch, chunkCount, now, now); err != nil {
		return err
	}
	var storedEpoch, storedCount, frozen int
	if err := tx.QueryRowContext(ctx, `SELECT key_epoch,chunk_count,frozen FROM hub_blobs_v2 WHERE space_id=? AND blob_id=?`, reservation.SpaceID, reservation.ResourceID).Scan(&storedEpoch, &storedCount, &frozen); err != nil {
		return err
	}
	if frozen == 1 {
		return ErrBlobFrozen
	}
	if storedEpoch != epoch || storedCount != chunkCount {
		return ErrManifestMismatch
	}
	if _, err := tx.ExecContext(ctx, `INSERT INTO hub_blob_chunks_v2(space_id,blob_id,chunk_index,chunk_length,chunk_sha256,verified_at)
		VALUES(?,?,?,?,?,?)`, reservation.SpaceID, reservation.ResourceID, reservation.ChunkIndex, reservation.ExpectedBytes, reservation.ExpectedHash, now); err != nil {
		return err
	}
	if _, err := tx.ExecContext(ctx, `UPDATE hub_blobs_v2 SET last_access_at=? WHERE space_id=? AND blob_id=?`, now, reservation.SpaceID, reservation.ResourceID); err != nil {
		return err
	}
	if _, err := tx.ExecContext(ctx, `DELETE FROM hub_upload_reservations_v2 WHERE reservation_id=?`, reservation.ID); err != nil {
		return err
	}
	return tx.Commit()
}

func (s *Store) CompleteBlob(ctx context.Context, spaceID, blobID string, epoch, chunkCount int, chunks []BlobChunkSpec, ciphertextTotal int64) (string, bool, error) {
	coord := s.blobCoord(spaceID, blobID)
	if !coord.mu.TryLock() {
		return "", false, ErrBlobBusy
	}
	defer coord.mu.Unlock()
	if chunkCount <= 0 || len(chunks) != chunkCount || ciphertextTotal <= 0 {
		return "", false, ErrManifestMismatch
	}
	var sum int64
	for index, chunk := range chunks {
		if chunk.Index != index || chunk.Length <= 0 || chunk.Length > int64(^uint64(0)>>1)-sum {
			return "", false, ErrManifestMismatch
		}
		sum += chunk.Length
	}
	if sum != ciphertextTotal {
		return "", false, ErrManifestMismatch
	}
	canonical, err := json.Marshal(struct {
		ChunkCount           int             `json:"chunk_count"`
		Chunks               []BlobChunkSpec `json:"chunks"`
		CiphertextTotalBytes int64           `json:"ciphertext_total_bytes"`
	}{ChunkCount: chunkCount, Chunks: chunks, CiphertextTotalBytes: ciphertextTotal})
	if err != nil {
		return "", false, err
	}
	digestBytes := sha256.Sum256(canonical)
	manifestDigest := hex.EncodeToString(digestBytes[:])
	var storedEpoch, storedCount, frozen int
	var storedTotal int64
	var storedManifest sql.NullString
	err = s.db.QueryRowContext(ctx, `SELECT key_epoch,chunk_count,ciphertext_total_bytes,manifest_sha256,frozen
		FROM hub_blobs_v2 WHERE space_id=? AND blob_id=?`, spaceID, blobID).
		Scan(&storedEpoch, &storedCount, &storedTotal, &storedManifest, &frozen)
	if errors.Is(err, sql.ErrNoRows) {
		return "", false, ErrBlobNotFound
	}
	if err != nil {
		return "", false, err
	}
	if storedEpoch != epoch || storedCount != chunkCount {
		return "", false, ErrManifestMismatch
	}
	if frozen == 1 {
		if storedTotal == ciphertextTotal && storedManifest.String == manifestDigest {
			return manifestDigest, false, nil
		}
		return "", false, ErrBlobFrozen
	}
	var verifiedCount int
	if err := s.db.QueryRowContext(ctx, `SELECT COUNT(*) FROM hub_blob_chunks_v2 WHERE space_id=? AND blob_id=?`, spaceID, blobID).Scan(&verifiedCount); err != nil {
		return "", false, err
	}
	if verifiedCount != chunkCount {
		return "", false, ErrManifestMismatch
	}
	for _, chunk := range chunks {
		var storedLength int64
		var storedHash string
		if err := s.db.QueryRowContext(ctx, `SELECT chunk_length,chunk_sha256 FROM hub_blob_chunks_v2 WHERE space_id=? AND blob_id=? AND chunk_index=?`, spaceID, blobID, chunk.Index).
			Scan(&storedLength, &storedHash); err != nil {
			return "", false, err
		}
		if storedLength != chunk.Length || storedHash != chunk.SHA256 {
			return "", false, ErrManifestMismatch
		}
		file, err := os.Open(s.chunkPath(spaceID, blobID, chunk.Index))
		if err != nil {
			return "", false, err
		}
		hasher := sha256.New()
		actualLength, copyErr := io.Copy(hasher, file)
		closeErr := file.Close()
		if copyErr != nil || closeErr != nil {
			return "", false, errors.Join(copyErr, closeErr)
		}
		if actualLength != chunk.Length || hex.EncodeToString(hasher.Sum(nil)) != chunk.SHA256 {
			return "", false, ErrManifestMismatch
		}
	}
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return "", false, err
	}
	defer tx.Rollback()
	result, err := tx.ExecContext(ctx, `UPDATE hub_blobs_v2 SET ciphertext_total_bytes=?,manifest_sha256=?,frozen=1,last_access_at=?
		WHERE space_id=? AND blob_id=? AND frozen=0`, ciphertextTotal, manifestDigest, NowText(), spaceID, blobID)
	if err != nil {
		return "", false, err
	}
	affected, err := result.RowsAffected()
	if err != nil {
		return "", false, err
	}
	if affected != 1 {
		return "", false, ErrBlobFrozen
	}
	if err := tx.Commit(); err != nil {
		return "", false, err
	}
	return manifestDigest, true, nil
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

func (s *Store) OpenBlobChunk(ctx context.Context, spaceID, blobID string, index int) (*BlobReader, int64, string, error) {
	coord := s.blobCoord(spaceID, blobID)
	coord.mu.RLock()
	defer coord.mu.RUnlock()
	var frozen int
	if err := s.db.QueryRowContext(ctx, `SELECT frozen FROM hub_blobs_v2 WHERE space_id=? AND blob_id=?`, spaceID, blobID).Scan(&frozen); errors.Is(err, sql.ErrNoRows) {
		return nil, 0, "", ErrBlobNotFound
	} else if err != nil {
		return nil, 0, "", err
	} else if frozen != 1 {
		return nil, 0, "", ErrBlobNotFrozen
	}
	var length int64
	var hash string
	err := s.db.QueryRowContext(ctx, `SELECT chunk_length,chunk_sha256 FROM hub_blob_chunks_v2 WHERE space_id=? AND blob_id=? AND chunk_index=?`, spaceID, blobID, index).Scan(&length, &hash)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, 0, "", ErrBlobNotFound
	}
	if err != nil {
		return nil, 0, "", err
	}
	file, err := os.Open(s.chunkPath(spaceID, blobID, index))
	if err != nil {
		return nil, 0, "", err
	}
	release := s.acquireLease(spaceID, blobID)
	if _, err := s.db.ExecContext(ctx, `UPDATE hub_blobs_v2 SET last_access_at=? WHERE space_id=? AND blob_id=?`, NowText(), spaceID, blobID); err != nil {
		release()
		return nil, 0, "", errors.Join(err, file.Close())
	}
	return &BlobReader{file: file, release: release}, length, hash, nil
}

func (s *Store) PutAppIcon(ctx context.Context, spaceID string, keyEpoch int, iconHash string, data []byte, maxStorageBytes int64) (bool, error) {
	lock := s.iconCoord(spaceID, keyEpoch, iconHash)
	lock.Lock()
	defer lock.Unlock()
	resourceID := iconResourceID(keyEpoch, iconHash)
	if err := s.recoverResourceReservation(ctx, "icon", spaceID, resourceID, -1); err != nil {
		return false, err
	}
	digest := sha256.Sum256(data)
	digestText := hex.EncodeToString(digest[:])
	var storedDigest string
	var storedLength int64
	err := s.db.QueryRowContext(ctx, `SELECT ciphertext_sha256,byte_length FROM hub_app_icons_v2 WHERE space_id=? AND key_epoch=? AND icon_hash=?`, spaceID, keyEpoch, iconHash).Scan(&storedDigest, &storedLength)
	if err == nil {
		actualLength, actualHash, err := fileDigest(s.iconPath(spaceID, keyEpoch, iconHash))
		if err != nil {
			return false, err
		}
		if actualLength != storedLength || actualHash != storedDigest {
			return false, fmt.Errorf("verified app icon file content changed")
		}
		return false, nil
	}
	if !errors.Is(err, sql.ErrNoRows) {
		return false, err
	}
	if err := os.MkdirAll(filepath.Dir(s.iconPath(spaceID, keyEpoch, iconHash)), 0o700); err != nil {
		return false, err
	}
	reservation, err := s.reserveUpload(ctx, "icon", spaceID, resourceID, -1, int64(len(data)), digestText, s.iconPath(spaceID, keyEpoch, iconHash), maxStorageBytes, "", "")
	if err != nil {
		return false, err
	}
	temporary, err := os.OpenFile(reservation.TempPath, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0o600)
	if err != nil {
		return false, s.abortReservation(ctx, reservation, err)
	}
	written, writeErr := temporary.Write(data)
	syncErr := temporary.Sync()
	closeErr := temporary.Close()
	if writeErr == nil && written != len(data) {
		writeErr = io.ErrShortWrite
	}
	if writeErr != nil || syncErr != nil || closeErr != nil {
		return false, s.abortReservation(ctx, reservation, errors.Join(writeErr, syncErr, closeErr))
	}
	if _, err := s.db.ExecContext(ctx, `UPDATE hub_upload_reservations_v2 SET state='verified',updated_at=? WHERE reservation_id=?`, NowText(), reservation.ID); err != nil {
		return false, err
	}
	if _, err := os.Stat(reservation.FinalPath); err == nil {
		return false, fmt.Errorf("unregistered app icon file already exists")
	} else if !errors.Is(err, os.ErrNotExist) {
		return false, err
	}
	if err := os.Rename(reservation.TempPath, reservation.FinalPath); err != nil {
		return false, err
	}
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return false, err
	}
	defer tx.Rollback()
	now := NowText()
	if _, err := tx.ExecContext(ctx, `INSERT INTO hub_app_icons_v2(space_id,key_epoch,icon_hash,ciphertext_sha256,byte_length,created_at,last_access_at)
		VALUES(?,?,?,?,?,?,?)`, spaceID, keyEpoch, iconHash, digestText, len(data), now, now); err != nil {
		return false, err
	}
	if _, err := tx.ExecContext(ctx, `DELETE FROM hub_upload_reservations_v2 WHERE reservation_id=?`, reservation.ID); err != nil {
		return false, err
	}
	if err := tx.Commit(); err != nil {
		return false, err
	}
	return true, nil
}

func (s *Store) GetAppIcon(ctx context.Context, spaceID string, keyEpoch int, iconHash string) ([]byte, error) {
	lock := s.iconCoord(spaceID, keyEpoch, iconHash)
	lock.Lock()
	defer lock.Unlock()
	var expectedLength int64
	var expectedHash string
	if err := s.db.QueryRowContext(ctx, `SELECT byte_length,ciphertext_sha256 FROM hub_app_icons_v2 WHERE space_id=? AND key_epoch=? AND icon_hash=?`, spaceID, keyEpoch, iconHash).Scan(&expectedLength, &expectedHash); err != nil {
		if errors.Is(err, sql.ErrNoRows) {
			return nil, os.ErrNotExist
		}
		return nil, err
	}
	data, err := os.ReadFile(s.iconPath(spaceID, keyEpoch, iconHash))
	if err != nil {
		return nil, err
	}
	digest := sha256.Sum256(data)
	if int64(len(data)) != expectedLength || hex.EncodeToString(digest[:]) != expectedHash {
		return nil, fmt.Errorf("app icon ciphertext changed on disk")
	}
	if _, err := s.db.ExecContext(ctx, `UPDATE hub_app_icons_v2 SET last_access_at=? WHERE space_id=? AND key_epoch=? AND icon_hash=?`, NowText(), spaceID, keyEpoch, iconHash); err != nil {
		return nil, err
	}
	return data, nil
}

func (s *Store) reserveUpload(ctx context.Context, kind, spaceID, resourceID string, chunkIndex int, expectedBytes int64, expectedHash, finalPath string, maxStorageBytes int64, protectedSpace, protectedBlob string) (uploadReservation, error) {
	id, err := randomID()
	if err != nil {
		return uploadReservation{}, err
	}
	reservation := uploadReservation{
		ID: id, ResourceKind: kind, SpaceID: spaceID, ResourceID: resourceID, ChunkIndex: chunkIndex,
		ExpectedBytes: expectedBytes, ExpectedHash: expectedHash, TempPath: finalPath + "." + id + ".tmp", FinalPath: finalPath, State: "reserved",
	}
	s.quotaMu.Lock()
	defer s.quotaMu.Unlock()
	var operation string
	err = s.db.QueryRowContext(ctx, `SELECT operation FROM hub_space_file_ops_v2 WHERE space_id=?`, spaceID).Scan(&operation)
	if err == nil {
		return uploadReservation{}, ErrBlobBusy
	}
	if !errors.Is(err, sql.ErrNoRows) {
		return uploadReservation{}, err
	}
	if err := s.ensureQuotaAvailable(ctx, maxStorageBytes, expectedBytes, protectedSpace, protectedBlob); err != nil {
		return uploadReservation{}, err
	}
	now := NowText()
	_, err = s.db.ExecContext(ctx, `INSERT INTO hub_upload_reservations_v2(
		reservation_id,resource_kind,space_id,resource_id,chunk_index,expected_bytes,expected_sha256,temp_path,final_path,state,created_at,updated_at)
		VALUES(?,?,?,?,?,?,?,?,?,'reserved',?,?)`, id, kind, spaceID, resourceID, chunkIndex, expectedBytes, expectedHash, reservation.TempPath, finalPath, now, now)
	if err != nil {
		return uploadReservation{}, err
	}
	return reservation, nil
}

func (s *Store) abortReservation(ctx context.Context, reservation uploadReservation, base error) error {
	removeErr := os.Remove(reservation.TempPath)
	if errors.Is(removeErr, os.ErrNotExist) {
		removeErr = nil
	}
	if removeErr == nil {
		if _, err := s.db.ExecContext(ctx, `DELETE FROM hub_upload_reservations_v2 WHERE reservation_id=?`, reservation.ID); err != nil {
			return errors.Join(base, err)
		}
	}
	return errors.Join(base, removeErr)
}

func randomID() (string, error) {
	var bytes [16]byte
	if _, err := rand.Read(bytes[:]); err != nil {
		return "", err
	}
	return hex.EncodeToString(bytes[:]), nil
}
