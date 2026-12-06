package store

import (
	"context"
	"database/sql"
	"errors"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"
)

const evictBatchSize = 100

type blobCandidate struct {
	spaceID string
	epoch   int
	blobID  string
	bytes   int64
}

// CleanupExpired 执行 Protocol Suite v3 的周期治理：
// 1. Blob TTL 与 90%→70% LRU 滞回清理：单事务删 DB + bump 引用项 seq，提交后再删盘，并返回变更通知供 WSS 广播；
// 2. 条目 TTL 与最大条数 90%→70% 滞回清理：每批 100 行小事务，优先淘汰非受保护墓碑与旧普通项，
//    并严格以 MIN(存活 hub_items_v3.seq) - 1 重算前缀安全 pruned_through_seq。
func (s *Store) CleanupExpired(
	ctx context.Context,
	maxStorageBytes int64,
	maxItems int,
	blobTTLDays, maxItemDays int,
) ([]SpaceChangeNotification, error) {
	now := time.Now().UTC()
	var notifications []SpaceChangeNotification

	// 1. 淘汰过期 Blob 与超过 24h 未冻结的僵尸分块（BLOB_TTL_DAYS=0 时仍必须清理僵尸分块）
	blobCutoff := ""
	if blobTTLDays > 0 {
		blobCutoff = now.AddDate(0, 0, -blobTTLDays).Format("2006-01-02T15:04:05.000Z")
	}
	unfrozenCutoff := now.Add(-24 * time.Hour).Format("2006-01-02T15:04:05.000Z")
	notifs, err := s.evictExpiredBlobs(ctx, blobCutoff, unfrozenCutoff)
	if err != nil {
		return notifications, err
	}
	notifications = append(notifications, notifs...)

	// 2. 存储容量 90%→70% 滞回 LRU 清理 Blob
	if maxStorageBytes > 0 {
		notifs, err := s.evictBlobsToQuota(ctx, maxStorageBytes)
		if err != nil {
			return notifications, err
		}
		notifications = append(notifications, notifs...)
	}

	// 3. 条目 TTL 与条数配额（仅非 protected 行，每批 100 条小事务 + 前缀安全 pruned_through_seq）
	spaces, err := s.listSpaces(ctx)
	if err != nil {
		return notifications, err
	}
	for _, spaceID := range spaces {
		if ctx.Err() != nil {
			return notifications, ctx.Err()
		}
		if maxItemDays > 0 {
			cutoff := now.AddDate(0, 0, -maxItemDays).Format("2006-01-02T15:04:05.000Z")
			if err := s.evictExpiredItemsForSpace(ctx, spaceID, cutoff); err != nil {
				return notifications, err
			}
		}
		if maxItems > 0 {
			if err := s.evictExcessItemsForSpace(ctx, spaceID, maxItems); err != nil {
				return notifications, err
			}
		}
	}
	return notifications, nil
}

func (s *Store) listSpaces(ctx context.Context) ([]string, error) {
	rows, err := s.db.QueryContext(ctx, `SELECT space_id FROM hub_space_meta_v3`)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []string
	for rows.Next() {
		var id string
		if err := rows.Scan(&id); err != nil {
			return nil, err
		}
		out = append(out, id)
	}
	return out, rows.Err()
}

func (s *Store) evictExpiredBlobs(ctx context.Context, frozenCutoff, unfrozenCutoff string) ([]SpaceChangeNotification, error) {
	var notifications []SpaceChangeNotification
	for {
		if ctx.Err() != nil {
			return notifications, ctx.Err()
		}
		rows, err := s.db.QueryContext(ctx,
			`SELECT space_id, key_epoch, blob_id
			 FROM hub_blobs_v3
			 WHERE (? <> '' AND frozen=1 AND last_access_at < ?) OR (frozen=0 AND last_access_at < ?)
			 ORDER BY last_access_at ASC LIMIT ?`,
			frozenCutoff, frozenCutoff, unfrozenCutoff, evictBatchSize)
		if err != nil {
			return notifications, err
		}
		var batch []blobCandidate
		for rows.Next() {
			var c blobCandidate
			if err := rows.Scan(&c.spaceID, &c.epoch, &c.blobID); err != nil {
				_ = rows.Close()
				return notifications, err
			}
			batch = append(batch, c)
		}
		if err := errors.Join(rows.Err(), rows.Close()); err != nil {
			return notifications, err
		}
		if len(batch) == 0 {
			return notifications, nil
		}
		evictedAny := false
		for _, c := range batch {
			notif, ok, err := s.evictSingleBlob(ctx, c.spaceID, c.epoch, c.blobID)
			if err != nil {
				return notifications, err
			}
			if ok {
				evictedAny = true
				if notif != nil {
					notifications = append(notifications, *notif)
				}
			}
		}
		if !evictedAny {
			return notifications, nil
		}
	}
}

func (s *Store) evictBlobsToQuota(ctx context.Context, maxStorageBytes int64) ([]SpaceChangeNotification, error) {
	highWater := (maxStorageBytes * 90) / 100
	targetWater := (maxStorageBytes * 70) / 100
	if highWater <= 0 {
		return nil, nil
	}

	s.quotaMu.Lock()
	used, err := s.totalUsedBytesLocked(ctx)
	s.quotaMu.Unlock()
	if err != nil || used < highWater {
		return nil, err
	}

	var notifications []SpaceChangeNotification
	for used > targetWater {
		if ctx.Err() != nil {
			return notifications, ctx.Err()
		}
		rows, err := s.db.QueryContext(ctx,
			`SELECT b.space_id, b.key_epoch, b.blob_id,
			        COALESCE((SELECT SUM(c.chunk_length) FROM hub_blob_chunks_v3 c
			                  WHERE c.space_id=b.space_id AND c.key_epoch=b.key_epoch AND c.blob_id=b.blob_id), 0)
			 FROM hub_blobs_v3 b
			 ORDER BY b.last_access_at ASC LIMIT ?`, evictBatchSize)
		if err != nil {
			return notifications, err
		}
		var batch []blobCandidate
		for rows.Next() {
			var c blobCandidate
			if err := rows.Scan(&c.spaceID, &c.epoch, &c.blobID, &c.bytes); err != nil {
				_ = rows.Close()
				return notifications, err
			}
			batch = append(batch, c)
		}
		if err := errors.Join(rows.Err(), rows.Close()); err != nil {
			return notifications, err
		}
		if len(batch) == 0 {
			break
		}
		evictedAny := false
		for _, c := range batch {
			if used <= targetWater {
				break
			}
			notif, ok, err := s.evictSingleBlob(ctx, c.spaceID, c.epoch, c.blobID)
			if err != nil {
				return notifications, err
			}
			if ok {
				evictedAny = true
				used -= c.bytes
				if notif != nil {
					notifications = append(notifications, *notif)
				}
			}
		}
		if !evictedAny {
			break
		}
	}
	return notifications, nil
}

func (s *Store) evictSingleBlob(ctx context.Context, spaceID string, epoch int, blobID string) (*SpaceChangeNotification, bool, error) {
	lock, releaseLock := s.borrowBlobLock(spaceID, epoch, blobID)
	defer releaseLock()
	if !lock.mu.TryLock() {
		return nil, false, nil
	}
	defer lock.mu.Unlock()

	s.quotaMu.Lock()
	busy := s.isLeasedLocked(spaceID, epoch, blobID) || s.clearingSpaces[spaceID]
	s.quotaMu.Unlock()
	if busy {
		return nil, false, nil
	}

	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return nil, false, err
	}
	defer tx.Rollback()

	res, err := tx.ExecContext(ctx,
		`DELETE FROM hub_blobs_v3 WHERE space_id=? AND key_epoch=? AND blob_id=?`,
		spaceID, epoch, blobID)
	if err != nil {
		return nil, false, err
	}
	if affected, _ := res.RowsAffected(); affected == 0 {
		return nil, false, nil
	}

	var notifPtr *SpaceChangeNotification
	notif, hasBumped, err := s.bumpReferencingItemsTx(ctx, tx, spaceID, epoch, blobID)
	if err != nil {
		return nil, false, err
	}
	if hasBumped {
		notifPtr = &notif
	}

	// 先提交 SQLite 事务再删盘
	if err := tx.Commit(); err != nil {
		return nil, false, err
	}
	if dir, err := s.blobDir(spaceID, epoch, blobID); err == nil {
		_ = os.RemoveAll(dir)
	}
	return notifPtr, true, nil
}

func (s *Store) evictExpiredItemsForSpace(ctx context.Context, spaceID, cutoff string) error {
	for {
		if ctx.Err() != nil {
			return ctx.Err()
		}
		tx, err := s.db.BeginTx(ctx, nil)
		if err != nil {
			return err
		}
		res, err := tx.ExecContext(ctx,
			`DELETE FROM hub_items_v3
			 WHERE rowid IN (
			     SELECT rowid FROM hub_items_v3
			     WHERE space_id=? AND protected=0 AND updated_at < ?
			     ORDER BY deleted DESC, updated_at ASC
			     LIMIT ?
			 )`, spaceID, cutoff, evictBatchSize)
		if err != nil {
			_ = tx.Rollback()
			return err
		}
		affected, _ := res.RowsAffected()
		if affected > 0 {
			if _, err := s.recomputeSafePrunedSeqTx(ctx, tx, spaceID); err != nil {
				_ = tx.Rollback()
				return err
			}
		}
		if err := tx.Commit(); err != nil {
			return err
		}
		if affected < evictBatchSize {
			return nil
		}
	}
}

func (s *Store) evictExcessItemsForSpace(ctx context.Context, spaceID string, maxItems int) error {
	highWater := (maxItems * 90) / 100
	targetWater := (maxItems * 70) / 100
	if highWater <= 0 {
		highWater = maxItems
	}
	if targetWater <= 0 {
		targetWater = maxItems
	}

	var total int
	if err := s.db.QueryRowContext(ctx,
		`SELECT COUNT(*) FROM hub_items_v3 WHERE space_id=? AND entity_kind='item'`, spaceID).Scan(&total); err != nil {
		return err
	}
	if total < highWater {
		return nil
	}

	for total > targetWater {
		if ctx.Err() != nil {
			return ctx.Err()
		}
		toDelete := min(evictBatchSize, total-targetWater)
		tx, err := s.db.BeginTx(ctx, nil)
		if err != nil {
			return err
		}
		res, err := tx.ExecContext(ctx,
			`DELETE FROM hub_items_v3
			 WHERE rowid IN (
			     SELECT rowid FROM hub_items_v3
			     WHERE space_id=? AND entity_kind='item' AND protected=0
			     ORDER BY deleted DESC, updated_at ASC
			     LIMIT ?
			 )`, spaceID, toDelete)
		if err != nil {
			_ = tx.Rollback()
			return err
		}
		affected, _ := res.RowsAffected()
		if affected > 0 {
			if _, err := s.recomputeSafePrunedSeqTx(ctx, tx, spaceID); err != nil {
				_ = tx.Rollback()
				return err
			}
		}
		if err := tx.Commit(); err != nil {
			return err
		}
		if affected == 0 {
			return nil
		}
		total -= int(affected)
	}
	return nil
}

func (s *Store) cleanOrphanFiles() {
	root := filepath.Join(s.dataDir, "blobs-v3")
	spaces, err := os.ReadDir(root)
	if err != nil {
		return
	}
	for _, sp := range spaces {
		if !sp.IsDir() {
			continue
		}
		epochs, err := os.ReadDir(filepath.Join(root, sp.Name()))
		if err != nil {
			continue
		}
		for _, ep := range epochs {
			if !ep.IsDir() {
				continue
			}
			epochInt, err := strconv.Atoi(ep.Name())
			if err != nil || epochInt < 1 {
				continue
			}
			blobs, err := os.ReadDir(filepath.Join(root, sp.Name(), ep.Name()))
			if err != nil {
				continue
			}
			for _, b := range blobs {
				if !b.IsDir() {
					continue
				}
				bDir := filepath.Join(root, sp.Name(), ep.Name(), b.Name())
				var exists int
				err := s.db.QueryRow(
					`SELECT 1 FROM hub_blobs_v3 WHERE space_id=? AND key_epoch=? AND blob_id=?`,
					sp.Name(), epochInt, b.Name()).Scan(&exists)
				if errors.Is(err, sql.ErrNoRows) {
					_ = os.RemoveAll(bDir)
					continue
				}
				files, err := os.ReadDir(bDir)
				if err != nil {
					continue
				}
				for _, f := range files {
					if strings.HasSuffix(f.Name(), ".tmp") {
						_ = os.Remove(filepath.Join(bDir, f.Name()))
					}
				}
			}
		}
	}
}
