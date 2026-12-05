package store

import (
	"context"
	"crypto/sha256"
	"database/sql"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"log"
	"os"
	"path/filepath"
	"strconv"
	"strings"
)

func (s *Store) recoverStorage() error {
	ctx := context.Background()
	if err := s.recoverTrash(ctx); err != nil {
		return err
	}
	rows, err := s.db.QueryContext(ctx, `SELECT reservation_id,resource_kind,space_id,resource_id,chunk_index,expected_bytes,expected_sha256,temp_path,final_path,state
		FROM hub_upload_reservations_v2 ORDER BY created_at`)
	if err != nil {
		return err
	}
	reservations := make([]uploadReservation, 0)
	for rows.Next() {
		var reservation uploadReservation
		if err := rows.Scan(&reservation.ID, &reservation.ResourceKind, &reservation.SpaceID, &reservation.ResourceID, &reservation.ChunkIndex,
			&reservation.ExpectedBytes, &reservation.ExpectedHash, &reservation.TempPath, &reservation.FinalPath, &reservation.State); err != nil {
			return errors.Join(err, rows.Close())
		}
		reservations = append(reservations, reservation)
	}
	if err := rows.Close(); err != nil {
		return err
	}
	if err := rows.Err(); err != nil {
		return err
	}
	for _, reservation := range reservations {
		if err := s.recoverReservation(ctx, reservation); err != nil {
			return err
		}
	}
	if err := s.removeOrphanFiles(ctx); err != nil {
		return err
	}
	if err := s.verifyPublishedFiles(ctx); err != nil {
		return err
	}
	_, err = s.db.ExecContext(ctx, `DELETE FROM hub_space_file_ops_v2`)
	return err
}

func (s *Store) recoverResourceReservation(ctx context.Context, kind, spaceID, resourceID string, chunkIndex int) error {
	var reservation uploadReservation
	err := s.db.QueryRowContext(ctx, `SELECT reservation_id,resource_kind,space_id,resource_id,chunk_index,expected_bytes,expected_sha256,temp_path,final_path,state
		FROM hub_upload_reservations_v2 WHERE resource_kind=? AND space_id=? AND resource_id=? AND chunk_index=?`, kind, spaceID, resourceID, chunkIndex).
		Scan(&reservation.ID, &reservation.ResourceKind, &reservation.SpaceID, &reservation.ResourceID, &reservation.ChunkIndex,
			&reservation.ExpectedBytes, &reservation.ExpectedHash, &reservation.TempPath, &reservation.FinalPath, &reservation.State)
	if errors.Is(err, sql.ErrNoRows) {
		return nil
	}
	if err != nil {
		return err
	}
	return s.recoverReservation(ctx, reservation)
}

func (s *Store) recoverReservation(ctx context.Context, reservation uploadReservation) error {
	if !s.pathInsideDataDir(reservation.TempPath) || !s.pathInsideDataDir(reservation.FinalPath) {
		return fmt.Errorf("upload reservation %s contains path outside data directory", reservation.ID)
	}
	committed, err := s.reservationCommitted(ctx, reservation)
	if err != nil {
		return err
	}
	if committed {
		if _, err := os.Stat(reservation.FinalPath); errors.Is(err, os.ErrNotExist) {
			if reservation.State != "verified" {
				return fmt.Errorf("committed resource %s is missing final file", reservation.ID)
			}
			if _, tempErr := os.Stat(reservation.TempPath); tempErr != nil {
				return fmt.Errorf("committed resource %s has neither final nor recoverable temp file", reservation.ID)
			}
			if err := os.Rename(reservation.TempPath, reservation.FinalPath); err != nil {
				return err
			}
		} else if err != nil {
			return err
		}
		if err := removeIfExists(reservation.TempPath); err != nil {
			return err
		}
	} else {
		if err := removeIfExists(reservation.TempPath); err != nil {
			return err
		}
		if err := removeIfExists(reservation.FinalPath); err != nil {
			return err
		}
	}
	_, err = s.db.ExecContext(ctx, `DELETE FROM hub_upload_reservations_v2 WHERE reservation_id=?`, reservation.ID)
	return err
}

func (s *Store) reservationCommitted(ctx context.Context, reservation uploadReservation) (bool, error) {
	var marker int
	var err error
	if reservation.ResourceKind == "chunk" {
		err = s.db.QueryRowContext(ctx, `SELECT 1 FROM hub_blob_chunks_v2 WHERE space_id=? AND blob_id=? AND chunk_index=?`, reservation.SpaceID, reservation.ResourceID, reservation.ChunkIndex).Scan(&marker)
	} else {
		keyEpoch, iconHash, valid := parseIconResourceID(reservation.ResourceID)
		if !valid {
			return false, nil
		}
		err = s.db.QueryRowContext(ctx, `SELECT 1 FROM hub_app_icons_v2 WHERE space_id=? AND key_epoch=? AND icon_hash=?`, reservation.SpaceID, keyEpoch, iconHash).Scan(&marker)
	}
	if errors.Is(err, sql.ErrNoRows) {
		return false, nil
	}
	return err == nil, err
}

func (s *Store) removeOrphanFiles(ctx context.Context) error {
	if err := filepath.WalkDir(filepath.Join(s.dataDir, "blobs-v2"), func(path string, entry os.DirEntry, walkErr error) error {
		if walkErr != nil || entry.IsDir() {
			return walkErr
		}
		if strings.HasSuffix(entry.Name(), ".tmp") || strings.HasSuffix(entry.Name(), ".migrate") {
			return os.Remove(path)
		}
		if !strings.HasSuffix(entry.Name(), ".chunk") {
			return fmt.Errorf("unexpected file in blob storage: %s", path)
		}
		relative, err := filepath.Rel(filepath.Join(s.dataDir, "blobs-v2"), path)
		if err != nil {
			return err
		}
		parts := strings.Split(filepath.ToSlash(relative), "/")
		if len(parts) != 3 {
			return fmt.Errorf("unexpected chunk path: %s", path)
		}
		index, err := strconv.Atoi(strings.TrimSuffix(parts[2], ".chunk"))
		if err != nil {
			return fmt.Errorf("invalid chunk filename: %s", path)
		}
		var marker int
		err = s.db.QueryRowContext(ctx, `SELECT 1 FROM hub_blob_chunks_v2 WHERE space_id=? AND blob_id=? AND chunk_index=?`, parts[0], parts[1], index).Scan(&marker)
		if errors.Is(err, sql.ErrNoRows) {
			return os.Remove(path)
		}
		return err
	}); err != nil {
		return err
	}
	iconRoot := filepath.Join(s.dataDir, "icons-v2")
	return filepath.WalkDir(iconRoot, func(path string, entry os.DirEntry, walkErr error) error {
		if walkErr != nil {
			return walkErr
		}
		if entry.IsDir() {
			return nil
		}
		relative, err := filepath.Rel(iconRoot, path)
		if err != nil {
			return err
		}
		parts := strings.Split(filepath.ToSlash(relative), "/")
		if len(parts) == 2 {
			if err := os.Remove(path); err != nil {
				log.Printf("warning: cannot remove legacy app icon cache %s: %v", path, err)
			}
			return nil
		}
		if strings.HasSuffix(entry.Name(), ".tmp") || strings.HasSuffix(entry.Name(), ".migrate") {
			if err := os.Remove(path); err != nil {
				log.Printf("warning: cannot remove temporary app icon file %s: %v", path, err)
			}
			return nil
		}
		if !strings.HasSuffix(entry.Name(), ".enc") {
			return fmt.Errorf("unexpected file in icon storage: %s", path)
		}
		if len(parts) != 3 {
			return fmt.Errorf("unexpected icon path: %s", path)
		}
		keyEpoch, err := strconv.Atoi(parts[1])
		if err != nil || keyEpoch < 1 || strconv.Itoa(keyEpoch) != parts[1] {
			return fmt.Errorf("invalid icon epoch path: %s", path)
		}
		iconHash := strings.TrimSuffix(parts[2], ".enc")
		var marker int
		err = s.db.QueryRowContext(ctx, `SELECT 1 FROM hub_app_icons_v2 WHERE space_id=? AND key_epoch=? AND icon_hash=?`, parts[0], keyEpoch, iconHash).Scan(&marker)
		if errors.Is(err, sql.ErrNoRows) {
			if err := os.Remove(path); err != nil {
				log.Printf("warning: cannot remove orphaned app icon %s: %v", path, err)
			}
			return nil
		}
		return err
	})
}

func (s *Store) verifyPublishedFiles(ctx context.Context) error {
	rows, err := s.db.QueryContext(ctx, `SELECT space_id,blob_id,chunk_index,chunk_length,chunk_sha256 FROM hub_blob_chunks_v2`)
	if err != nil {
		return err
	}
	for rows.Next() {
		var spaceID, blobID string
		var index int
		var length int64
		var expectedHash string
		if err := rows.Scan(&spaceID, &blobID, &index, &length, &expectedHash); err != nil {
			return errors.Join(err, rows.Close())
		}
		actualLength, actualHash, err := fileDigest(s.chunkPath(spaceID, blobID, index))
		if err != nil || actualLength != length || actualHash != expectedHash {
			return errors.Join(fmt.Errorf("published chunk file missing or length changed: %s/%s/%d", spaceID, blobID, index), err, rows.Close())
		}
	}
	if err := rows.Close(); err != nil {
		return err
	}
	if err := rows.Err(); err != nil {
		return err
	}
	rows, err = s.db.QueryContext(ctx, `SELECT space_id,key_epoch,icon_hash,byte_length,ciphertext_sha256 FROM hub_app_icons_v2`)
	if err != nil {
		return err
	}
	defer rows.Close()
	for rows.Next() {
		var spaceID, iconHash string
		var keyEpoch int
		var length int64
		var expectedHash string
		if err := rows.Scan(&spaceID, &keyEpoch, &iconHash, &length, &expectedHash); err != nil {
			return err
		}
		actualLength, actualHash, err := fileDigest(s.iconPath(spaceID, keyEpoch, iconHash))
		if err != nil || actualLength != length || actualHash != expectedHash {
			return errors.Join(fmt.Errorf("published icon file missing or length changed: %s/%d/%s", spaceID, keyEpoch, iconHash), err)
		}
	}
	return rows.Err()
}

func (s *Store) recoverTrash(ctx context.Context) error {
	rows, err := s.db.QueryContext(ctx, `SELECT trash_path,space_id,blob_id FROM hub_trash_v2 ORDER BY created_at`)
	if err != nil {
		return err
	}
	type trashRecord struct{ path, spaceID, blobID string }
	var records []trashRecord
	for rows.Next() {
		var record trashRecord
		if err := rows.Scan(&record.path, &record.spaceID, &record.blobID); err != nil {
			return errors.Join(err, rows.Close())
		}
		records = append(records, record)
	}
	if err := rows.Close(); err != nil {
		return err
	}
	for _, record := range records {
		if !s.pathInsideDataDir(record.path) {
			return fmt.Errorf("trash record path outside data directory: %s", record.path)
		}
		var marker int
		err := s.db.QueryRowContext(ctx, `SELECT 1 FROM hub_blobs_v2 WHERE space_id=? AND blob_id=?`, record.spaceID, record.blobID).Scan(&marker)
		_, trashErr := os.Stat(record.path)
		trashExists := trashErr == nil
		if trashErr != nil && !errors.Is(trashErr, os.ErrNotExist) {
			return trashErr
		}
		if err == nil {
			original := s.blobDir(record.spaceID, record.blobID)
			_, statErr := os.Stat(original)
			originalExists := statErr == nil
			if statErr != nil && !errors.Is(statErr, os.ErrNotExist) {
				return statErr
			}
			if !trashExists && originalExists {
				// Intent was persisted, but rename never happened.
			} else if trashExists && !originalExists {
				if err := os.MkdirAll(filepath.Dir(original), 0o700); err != nil {
					return err
				}
				if err := os.Rename(record.path, original); err != nil {
					return err
				}
			} else if trashExists && originalExists {
				return fmt.Errorf("both live and trash blob directories exist for %s/%s", record.spaceID, record.blobID)
			} else {
				return fmt.Errorf("blob %s/%s has metadata but neither live nor trash directory", record.spaceID, record.blobID)
			}
		} else if errors.Is(err, sql.ErrNoRows) {
			if trashExists {
				if err := os.RemoveAll(record.path); err != nil {
					return err
				}
			}
		} else {
			return err
		}
		if _, err := s.db.ExecContext(ctx, `DELETE FROM hub_trash_v2 WHERE trash_path=?`, record.path); err != nil {
			return err
		}
	}
	return s.removeOrphanTrash(ctx)
}

func (s *Store) removeOrphanTrash(ctx context.Context) error {
	_ = ctx
	root := filepath.Join(s.dataDir, "trash-v2")
	entries, err := os.ReadDir(root)
	if err != nil {
		return err
	}
	for _, entry := range entries {
		if err := os.RemoveAll(filepath.Join(root, entry.Name())); err != nil {
			return err
		}
	}
	return nil
}

func (s *Store) pathInsideDataDir(path string) bool {
	relative, err := filepath.Rel(s.dataDir, path)
	return err == nil && relative != ".." && !strings.HasPrefix(relative, ".."+string(os.PathSeparator))
}

func removeIfExists(path string) error {
	err := os.Remove(path)
	if errors.Is(err, os.ErrNotExist) {
		return nil
	}
	return err
}

func fileDigest(path string) (int64, string, error) {
	file, err := os.Open(path)
	if err != nil {
		return 0, "", err
	}
	hasher := sha256.New()
	length, copyErr := io.Copy(hasher, file)
	closeErr := file.Close()
	if copyErr != nil || closeErr != nil {
		return 0, "", errors.Join(copyErr, closeErr)
	}
	return length, hex.EncodeToString(hasher.Sum(nil)), nil
}
