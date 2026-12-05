package store

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"sync"
	"time"
)

type ClearResult struct {
	DeletedEvents     int64 `json:"deleted_events"`
	DeletedBlobs      int64 `json:"deleted_blobs"`
	ClearedThroughSeq int64 `json:"cleared_through_seq"`
	LatestSeq         int64 `json:"latest_seq"`
	MinAvailableSeq   int64 `json:"min_available_seq"`
}

type stagedDirectory struct {
	spaceID  string
	blobID   string
	original string
	trash    string
	bytes    int64
}

func (s *Store) ClearEvents(ctx context.Context, spaceID string, through int64, deleteBlobs bool) (result ClearResult, resultErr error) {
	if !deleteBlobs {
		return s.clearEventsTransaction(ctx, spaceID, through, nil, false)
	}
	if err := s.beginSpaceFileOperation(ctx, spaceID, "clear"); err != nil {
		return ClearResult{}, err
	}
	operationActive := true
	defer func() {
		if operationActive {
			resultErr = errors.Join(resultErr, s.endSpaceFileOperation(context.Background(), spaceID))
		}
	}()
	blobIDs, err := s.listBlobIDs(ctx, spaceID)
	if err != nil {
		return ClearResult{}, err
	}
	coords := make([]*blobCoord, 0, len(blobIDs))
	for _, blobID := range blobIDs {
		coord := s.blobCoord(spaceID, blobID)
		if !coord.mu.TryLock() {
			unlockBlobCoords(coords)
			return ClearResult{}, ErrBlobBusy
		}
		coords = append(coords, coord)
		if s.hasLease(spaceID, blobID) {
			unlockBlobCoords(coords)
			return ClearResult{}, ErrBlobBusy
		}
	}
	defer unlockBlobCoords(coords)
	icons, err := s.listAppIconKeys(ctx, spaceID)
	if err != nil {
		return ClearResult{}, err
	}
	iconLocks := make([]*sync.Mutex, 0, len(icons))
	for _, icon := range icons {
		lock := s.iconCoord(spaceID, icon.keyEpoch, icon.iconHash)
		if !lock.TryLock() {
			unlockIconCoords(iconLocks)
			return ClearResult{}, ErrBlobBusy
		}
		iconLocks = append(iconLocks, lock)
	}
	defer unlockIconCoords(iconLocks)
	staged := make([]stagedDirectory, 0, len(blobIDs))
	for _, blobID := range blobIDs {
		entry, err := s.stageBlobDirectory(ctx, spaceID, blobID)
		if err != nil {
			return ClearResult{}, errors.Join(err, s.restoreStagedDirectories(ctx, staged))
		}
		staged = append(staged, entry)
	}
	result, err = s.clearEventsTransaction(ctx, spaceID, through, blobIDs, true)
	if err != nil {
		return ClearResult{}, errors.Join(err, s.restoreStagedDirectories(ctx, staged))
	}
	if err := s.finalizeStagedDirectories(ctx, staged); err != nil {
		return result, err
	}
	if err := os.RemoveAll(filepath.Join(s.dataDir, "icons-v2", safeSegment(spaceID))); err != nil {
		return result, err
	}
	if err := s.endSpaceFileOperation(ctx, spaceID); err != nil {
		return result, err
	}
	operationActive = false
	return result, nil
}

func (s *Store) clearEventsTransaction(ctx context.Context, spaceID string, through int64, deleteBlobIDs []string, deleteAppIcons bool) (ClearResult, error) {
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return ClearResult{}, err
	}
	defer tx.Rollback()
	var latest int64
	if err := tx.QueryRowContext(ctx, `SELECT latest_seq FROM hub_space_meta_v2 WHERE space_id=?`, spaceID).Scan(&latest); err != nil {
		return ClearResult{}, err
	}
	if through != latest {
		return ClearResult{}, ErrEventsAdvanced
	}
	eventResult, err := tx.ExecContext(ctx, `DELETE FROM hub_events_v2 WHERE space_id=? AND hub_seq<=?`, spaceID, through)
	if err != nil {
		return ClearResult{}, err
	}
	if _, err := tx.ExecContext(ctx, `DELETE FROM hub_apply_acks_v2 WHERE space_id=? AND hub_seq<=?`, spaceID, through); err != nil {
		return ClearResult{}, err
	}
	deletedEvents, err := eventResult.RowsAffected()
	if err != nil {
		return ClearResult{}, err
	}
	var deletedBlobs int64
	if deleteBlobIDs != nil {
		blobResult, err := tx.ExecContext(ctx, `DELETE FROM hub_blobs_v2 WHERE space_id=?`, spaceID)
		if err != nil {
			return ClearResult{}, err
		}
		deletedBlobs, err = blobResult.RowsAffected()
		if err != nil {
			return ClearResult{}, err
		}
	}
	if deleteAppIcons {
		if _, err := tx.ExecContext(ctx, `DELETE FROM hub_app_icons_v2 WHERE space_id=?`, spaceID); err != nil {
			return ClearResult{}, err
		}
	}
	minimum, err := s.advanceMinAvailableTx(ctx, tx, spaceID, through)
	if err != nil {
		return ClearResult{}, err
	}
	if err := tx.Commit(); err != nil {
		return ClearResult{}, err
	}
	return ClearResult{DeletedEvents: deletedEvents, DeletedBlobs: deletedBlobs, ClearedThroughSeq: through, LatestSeq: latest, MinAvailableSeq: minimum}, nil
}

func (s *Store) beginSpaceFileOperation(ctx context.Context, spaceID, operation string) error {
	s.quotaMu.Lock()
	defer s.quotaMu.Unlock()
	result, err := s.db.ExecContext(ctx, `INSERT INTO hub_space_file_ops_v2(space_id,operation,started_at) VALUES(?,?,?) ON CONFLICT(space_id) DO NOTHING`, spaceID, operation, NowText())
	if err != nil {
		return err
	}
	affected, err := result.RowsAffected()
	if err != nil {
		return err
	}
	if affected == 0 {
		return ErrBlobBusy
	}
	if s.hasActiveUpload(spaceID) {
		return errors.Join(ErrBlobBusy, s.endSpaceFileOperation(ctx, spaceID))
	}
	var reservations int
	if err := s.db.QueryRowContext(ctx, `SELECT COUNT(*) FROM hub_upload_reservations_v2 WHERE space_id=?`, spaceID).Scan(&reservations); err != nil {
		return errors.Join(err, s.endSpaceFileOperation(ctx, spaceID))
	}
	if reservations > 0 {
		return errors.Join(ErrBlobBusy, s.endSpaceFileOperation(ctx, spaceID))
	}
	return nil
}

func (s *Store) endSpaceFileOperation(ctx context.Context, spaceID string) error {
	_, err := s.db.ExecContext(ctx, `DELETE FROM hub_space_file_ops_v2 WHERE space_id=?`, spaceID)
	return err
}

func (s *Store) CleanupExpired(ctx context.Context, maxBlobBytes int64, blobTTLDays, maxEventDays int) error {
	if err := s.retryTrashCleanup(ctx); err != nil {
		return err
	}
	if maxEventDays > 0 {
		if err := s.cleanupExpiredEvents(ctx, time.Now().UTC().AddDate(0, 0, -maxEventDays)); err != nil {
			return err
		}
	}
	if blobTTLDays > 0 {
		cutoff := time.Now().UTC().AddDate(0, 0, -blobTTLDays).Format("2006-01-02T15:04:05.000Z")
		candidates, err := s.blobCandidates(ctx, `WHERE b.last_access_at<?`, `ORDER BY b.last_access_at`, cutoff)
		if err != nil {
			return err
		}
		for _, candidate := range candidates {
			if _, err := s.tryRemoveBlob(ctx, candidate.spaceID, candidate.blobID); err != nil {
				return err
			}
		}
		icons, err := s.appIconCandidates(ctx, `WHERE last_access_at<?`, `ORDER BY last_access_at`, cutoff)
		if err != nil {
			return err
		}
		for _, icon := range icons {
			if _, err := s.tryRemoveAppIcon(ctx, icon.spaceID, icon.keyEpoch, icon.iconHash); err != nil {
				return err
			}
		}
	}
	if maxBlobBytes <= 0 {
		return nil
	}
	s.quotaMu.Lock()
	defer s.quotaMu.Unlock()
	used, err := s.totalUsedBytesLocked(ctx)
	if err != nil {
		return err
	}
	if used <= maxBlobBytes {
		return nil
	}
	target := maxBlobBytes * 85 / 100
	candidates, err := s.blobCandidates(ctx, ``, `ORDER BY b.last_access_at`)
	if err != nil {
		return err
	}
	for _, candidate := range candidates {
		if used <= target {
			break
		}
		removed, err := s.tryRemoveBlob(ctx, candidate.spaceID, candidate.blobID)
		if err != nil {
			return err
		}
		if removed {
			used -= candidate.bytes
		}
	}
	icons, err := s.appIconCandidates(ctx, ``, `ORDER BY last_access_at`)
	if err != nil {
		return err
	}
	for _, icon := range icons {
		if used <= target {
			break
		}
		removed, err := s.tryRemoveAppIcon(ctx, icon.spaceID, icon.keyEpoch, icon.iconHash)
		if err != nil {
			return err
		}
		if removed {
			used -= icon.bytes
		}
	}
	if used > maxBlobBytes {
		return ErrQuotaExceeded
	}
	return nil
}

func (s *Store) ensureQuotaAvailable(ctx context.Context, maxBytes, additional int64, protectedSpace, protectedBlob string) error {
	if maxBytes <= 0 {
		return nil
	}
	if additional < 0 || additional > maxBytes {
		return ErrQuotaExceeded
	}
	if err := s.retryTrashCleanup(ctx); err != nil {
		return err
	}
	used, err := s.totalUsedBytesLocked(ctx)
	if err != nil {
		return err
	}
	if used <= maxBytes-additional {
		return nil
	}
	candidates, err := s.blobCandidates(ctx, ``, `ORDER BY b.last_access_at`)
	if err != nil {
		return err
	}
	for _, candidate := range candidates {
		if used <= maxBytes-additional {
			return nil
		}
		if candidate.spaceID == protectedSpace && candidate.blobID == protectedBlob {
			continue
		}
		removed, err := s.tryRemoveBlob(ctx, candidate.spaceID, candidate.blobID)
		if err != nil {
			return err
		}
		if removed {
			used -= candidate.bytes
		}
	}
	icons, err := s.appIconCandidates(ctx, ``, `ORDER BY last_access_at`)
	if err != nil {
		return err
	}
	for _, icon := range icons {
		if used <= maxBytes-additional {
			return nil
		}
		removed, err := s.tryRemoveAppIcon(ctx, icon.spaceID, icon.keyEpoch, icon.iconHash)
		if err != nil {
			return err
		}
		if removed {
			used -= icon.bytes
		}
	}
	if used > maxBytes-additional {
		return ErrQuotaExceeded
	}
	return nil
}

func (s *Store) retryTrashCleanup(ctx context.Context) error {
	rows, err := s.db.QueryContext(ctx, `SELECT trash_path,space_id,blob_id FROM hub_trash_v2 ORDER BY created_at`)
	if err != nil {
		return err
	}
	type record struct{ path, spaceID, blobID string }
	var records []record
	for rows.Next() {
		var item record
		if err := rows.Scan(&item.path, &item.spaceID, &item.blobID); err != nil {
			return errors.Join(err, rows.Close())
		}
		records = append(records, item)
	}
	if err := rows.Close(); err != nil {
		return err
	}
	for _, item := range records {
		var operation string
		err := s.db.QueryRowContext(ctx, `SELECT operation FROM hub_space_file_ops_v2 WHERE space_id=?`, item.spaceID).Scan(&operation)
		if err == nil {
			continue
		}
		if !errors.Is(err, sql.ErrNoRows) {
			return err
		}
		coord := s.blobCoord(item.spaceID, item.blobID)
		if !coord.mu.TryLock() {
			continue
		}
		if err := s.reconcileTrashRecord(ctx, item.path, item.spaceID, item.blobID); err != nil {
			coord.mu.Unlock()
			return err
		}
		coord.mu.Unlock()
	}
	return nil
}

func (s *Store) reconcileTrashRecord(ctx context.Context, trashPath, spaceID, blobID string) error {
	var marker int
	err := s.db.QueryRowContext(ctx, `SELECT 1 FROM hub_blobs_v2 WHERE space_id=? AND blob_id=?`, spaceID, blobID).Scan(&marker)
	if err == nil {
		original := s.blobDir(spaceID, blobID)
		_, originalErr := os.Stat(original)
		_, trashErr := os.Stat(trashPath)
		originalExists := originalErr == nil
		trashExists := trashErr == nil
		if originalErr != nil && !errors.Is(originalErr, os.ErrNotExist) {
			return originalErr
		}
		if trashErr != nil && !errors.Is(trashErr, os.ErrNotExist) {
			return trashErr
		}
		switch {
		case originalExists && !trashExists:
		case !originalExists && trashExists:
			if err := os.Rename(trashPath, original); err != nil {
				return err
			}
		case originalExists && trashExists:
			return fmt.Errorf("both live and trash blob directories exist for %s/%s", spaceID, blobID)
		default:
			return fmt.Errorf("blob %s/%s has metadata but no recoverable directory", spaceID, blobID)
		}
	} else if errors.Is(err, sql.ErrNoRows) {
		if err := os.RemoveAll(trashPath); err != nil {
			return err
		}
	} else {
		return err
	}
	_, err = s.db.ExecContext(ctx, `DELETE FROM hub_trash_v2 WHERE trash_path=?`, trashPath)
	return err
}

func (s *Store) cleanupExpiredEvents(ctx context.Context, cutoff time.Time) error {
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	cutoffText := cutoff.UTC().Format("2006-01-02T15:04:05.000Z")
	rows, err := tx.QueryContext(ctx, `SELECT DISTINCT space_id FROM hub_events_v2 WHERE committed_at<? ORDER BY space_id`, cutoffText)
	if err != nil {
		return err
	}
	type expiredSpace struct {
		spaceID string
	}
	var spaces []expiredSpace
	for rows.Next() {
		var item expiredSpace
		if err := rows.Scan(&item.spaceID); err != nil {
			return errors.Join(err, rows.Close())
		}
		spaces = append(spaces, item)
	}
	if err := rows.Close(); err != nil {
		return err
	}
	for _, item := range spaces {
		var through int64
		if err := tx.QueryRowContext(ctx, `SELECT COALESCE(
			(SELECT MIN(hub_seq)-1 FROM hub_events_v2 WHERE space_id=? AND committed_at>=?),
			(SELECT latest_seq FROM hub_space_meta_v2 WHERE space_id=?))`, item.spaceID, cutoffText, item.spaceID).Scan(&through); err != nil {
			return err
		}
		if _, err := tx.ExecContext(ctx, `DELETE FROM hub_events_v2 WHERE space_id=? AND hub_seq<=?`, item.spaceID, through); err != nil {
			return err
		}
		if _, err := tx.ExecContext(ctx, `DELETE FROM hub_apply_acks_v2 WHERE space_id=? AND hub_seq<=?`, item.spaceID, through); err != nil {
			return err
		}
		if _, err := s.advanceMinAvailableTx(ctx, tx, item.spaceID, through); err != nil {
			return err
		}
	}
	return tx.Commit()
}

type blobCandidate struct {
	spaceID string
	blobID  string
	bytes   int64
}

type appIconCandidate struct {
	spaceID  string
	keyEpoch int
	iconHash string
	bytes    int64
}

func (s *Store) appIconCandidates(ctx context.Context, where, order string, args ...any) ([]appIconCandidate, error) {
	rows, err := s.db.QueryContext(ctx, `SELECT space_id,key_epoch,icon_hash,byte_length FROM hub_app_icons_v2 `+where+` `+order, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var candidates []appIconCandidate
	for rows.Next() {
		var candidate appIconCandidate
		if err := rows.Scan(&candidate.spaceID, &candidate.keyEpoch, &candidate.iconHash, &candidate.bytes); err != nil {
			return nil, err
		}
		candidates = append(candidates, candidate)
	}
	return candidates, rows.Err()
}

func (s *Store) blobCandidates(ctx context.Context, where, order string, args ...any) ([]blobCandidate, error) {
	rows, err := s.db.QueryContext(ctx, `SELECT b.space_id,b.blob_id,COALESCE(SUM(c.chunk_length),0)
		FROM hub_blobs_v2 b LEFT JOIN hub_blob_chunks_v2 c ON c.space_id=b.space_id AND c.blob_id=b.blob_id `+where+`
		GROUP BY b.space_id,b.blob_id,b.last_access_at `+order, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var candidates []blobCandidate
	for rows.Next() {
		var candidate blobCandidate
		if err := rows.Scan(&candidate.spaceID, &candidate.blobID, &candidate.bytes); err != nil {
			return nil, err
		}
		candidates = append(candidates, candidate)
	}
	return candidates, rows.Err()
}

func (s *Store) tryRemoveBlob(ctx context.Context, spaceID, blobID string) (bool, error) {
	coord := s.blobCoord(spaceID, blobID)
	if !coord.mu.TryLock() {
		return false, nil
	}
	defer coord.mu.Unlock()
	if s.hasLease(spaceID, blobID) {
		return false, nil
	}
	entry, err := s.stageBlobDirectory(ctx, spaceID, blobID)
	if err != nil {
		return false, err
	}
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return false, errors.Join(err, s.restoreStagedDirectories(ctx, []stagedDirectory{entry}))
	}
	defer tx.Rollback()
	if _, err := tx.ExecContext(ctx, `DELETE FROM hub_blobs_v2 WHERE space_id=? AND blob_id=?`, spaceID, blobID); err != nil {
		return false, errors.Join(err, s.restoreStagedDirectories(ctx, []stagedDirectory{entry}))
	}
	if err := tx.Commit(); err != nil {
		return false, errors.Join(err, s.restoreStagedDirectories(ctx, []stagedDirectory{entry}))
	}
	if err := s.finalizeStagedDirectories(ctx, []stagedDirectory{entry}); err != nil {
		return true, err
	}
	return true, nil
}

func (s *Store) tryRemoveAppIcon(ctx context.Context, spaceID string, keyEpoch int, iconHash string) (bool, error) {
	lock := s.iconCoord(spaceID, keyEpoch, iconHash)
	if !lock.TryLock() {
		return false, nil
	}
	defer lock.Unlock()
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return false, err
	}
	defer tx.Rollback()
	result, err := tx.ExecContext(ctx, `DELETE FROM hub_app_icons_v2 WHERE space_id=? AND key_epoch=? AND icon_hash=?`, spaceID, keyEpoch, iconHash)
	if err != nil {
		return false, err
	}
	affected, err := result.RowsAffected()
	if err != nil {
		return false, err
	}
	if affected == 0 {
		return false, nil
	}
	if err := tx.Commit(); err != nil {
		return false, err
	}
	if err := os.Remove(s.iconPath(spaceID, keyEpoch, iconHash)); err != nil && !errors.Is(err, os.ErrNotExist) {
		return true, err
	}
	return true, nil
}

func (s *Store) stageBlobDirectory(ctx context.Context, spaceID, blobID string) (stagedDirectory, error) {
	original := s.blobDir(spaceID, blobID)
	bytes, err := directorySize(original)
	if err != nil {
		return stagedDirectory{}, err
	}
	trashSpace := filepath.Join(s.dataDir, "trash-v2", safeSegment(spaceID))
	if err := os.MkdirAll(trashSpace, 0o700); err != nil {
		return stagedDirectory{}, err
	}
	trash := filepath.Join(trashSpace, fmt.Sprintf("%s.%d", safeSegment(blobID), time.Now().UnixNano()))
	entry := stagedDirectory{spaceID: spaceID, blobID: blobID, original: original, trash: trash, bytes: bytes}
	if _, err := s.db.ExecContext(ctx, `INSERT INTO hub_trash_v2(trash_path,space_id,blob_id,byte_length,created_at) VALUES(?,?,?,?,?)`, trash, spaceID, blobID, bytes, NowText()); err != nil {
		return stagedDirectory{}, err
	}
	if err := os.Rename(original, trash); err != nil {
		_, deleteErr := s.db.ExecContext(ctx, `DELETE FROM hub_trash_v2 WHERE trash_path=?`, trash)
		return stagedDirectory{}, errors.Join(err, deleteErr)
	}
	return entry, nil
}

func (s *Store) restoreStagedDirectories(ctx context.Context, entries []stagedDirectory) error {
	var result error
	for index := len(entries) - 1; index >= 0; index-- {
		entry := entries[index]
		if _, err := os.Stat(entry.trash); err == nil {
			if renameErr := os.Rename(entry.trash, entry.original); renameErr != nil {
				result = errors.Join(result, renameErr)
				continue
			}
		} else if !errors.Is(err, os.ErrNotExist) {
			result = errors.Join(result, err)
			continue
		}
		if _, err := s.db.ExecContext(ctx, `DELETE FROM hub_trash_v2 WHERE trash_path=?`, entry.trash); err != nil {
			result = errors.Join(result, err)
		}
	}
	return result
}

func (s *Store) finalizeStagedDirectories(ctx context.Context, entries []stagedDirectory) error {
	for _, entry := range entries {
		if err := os.RemoveAll(entry.trash); err != nil {
			return err
		}
		if _, err := s.db.ExecContext(ctx, `DELETE FROM hub_trash_v2 WHERE trash_path=?`, entry.trash); err != nil {
			return err
		}
	}
	return nil
}

func (s *Store) listBlobIDs(ctx context.Context, spaceID string) ([]string, error) {
	rows, err := s.db.QueryContext(ctx, `SELECT blob_id FROM hub_blobs_v2 WHERE space_id=? ORDER BY blob_id`, spaceID)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var blobIDs []string
	for rows.Next() {
		var blobID string
		if err := rows.Scan(&blobID); err != nil {
			return nil, err
		}
		blobIDs = append(blobIDs, blobID)
	}
	return blobIDs, rows.Err()
}

type appIconKey struct {
	keyEpoch int
	iconHash string
}

func (s *Store) listAppIconKeys(ctx context.Context, spaceID string) ([]appIconKey, error) {
	rows, err := s.db.QueryContext(ctx, `SELECT key_epoch,icon_hash FROM hub_app_icons_v2 WHERE space_id=? ORDER BY key_epoch,icon_hash`, spaceID)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var icons []appIconKey
	for rows.Next() {
		var icon appIconKey
		if err := rows.Scan(&icon.keyEpoch, &icon.iconHash); err != nil {
			return nil, err
		}
		icons = append(icons, icon)
	}
	return icons, rows.Err()
}

func unlockBlobCoords(coords []*blobCoord) {
	for index := len(coords) - 1; index >= 0; index-- {
		coords[index].mu.Unlock()
	}
}

func unlockIconCoords(locks []*sync.Mutex) {
	for index := len(locks) - 1; index >= 0; index-- {
		locks[index].Unlock()
	}
}

func directorySize(root string) (int64, error) {
	var total int64
	err := filepath.WalkDir(root, func(_ string, entry os.DirEntry, walkErr error) error {
		if walkErr != nil {
			return walkErr
		}
		if entry.IsDir() {
			return nil
		}
		info, err := entry.Info()
		if err != nil {
			return err
		}
		if info.Size() > 0 && total > (1<<63-1)-info.Size() {
			return fmt.Errorf("directory size overflow")
		}
		total += info.Size()
		return nil
	})
	return total, err
}
