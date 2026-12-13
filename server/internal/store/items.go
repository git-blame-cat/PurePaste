package store

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
)

type SyncBatchResult struct {
	ResetRequired        bool
	SpaceResetGeneration int64
	PreWriteLatestSeq    int64
	LatestSeq            int64
	PrunedThroughSeq     int64
	LatestRemovedAtMs    int64
	Accepted             []SyncAccepted
	Conflicts            []SyncConflict
	PullItems            []WireSyncItem
	NextBeforeSeq        *int64
	HasMore              bool
	RemovedDevices       []RemovedDeviceRecord
	RemovedChanged       bool
	BroadcastItems       []WireSyncItem
}

type ResetSpaceResult struct {
	SpaceResetGeneration int64
	DeletedItems         int64
	DeletedBlobs         int64
	LatestSeq            int64
	PrunedThroughSeq     int64
}

type EpochCutoverResult struct {
	KeyEpoch         int
	LatestSeq        int64
	PrunedThroughSeq int64
	AlreadyCommitted bool
}

// SyncBatch 执行 Protocol Suite v3 的双向 CAS 推送 + 三元滑动窗口倒序拉取 + 设备撤销 CRDT 合并。
func (s *Store) SyncBatch(
	ctx context.Context,
	spaceID, deviceID string,
	epoch int,
	clientResetGen int64,
	pushItems []WirePushItem,
	pull PullRequest,
	incomingRemoved []RemovedDeviceRecord,
	includeMembers bool,
) (SyncBatchResult, error) {
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return SyncBatchResult{}, err
	}
	defer tx.Rollback()

	meta, err := readSpaceMetaTx(ctx, tx, spaceID)
	if err != nil {
		return SyncBatchResult{}, err
	}
	if meta.KeyEpoch != epoch {
		return SyncBatchResult{}, ErrKeyEpochMismatch
	}

	revoked, err := isDeviceRevokedTx(ctx, tx, spaceID, deviceID)
	if err != nil {
		return SyncBatchResult{}, err
	}
	if revoked {
		return SyncBatchResult{}, ErrDeviceRevoked
	}

	now := NowText()
	removedChanged := false
	// 仅非撤销设备允许合并 removed_devices CRDT（防止被踢设备反噬）
	if len(incomingRemoved) > 0 {
		newMaxRemoved, changed, err := mergeRemovedDevicesTx(ctx, tx, spaceID, epoch, incomingRemoved, now)
		if err != nil {
			return SyncBatchResult{}, err
		}
		removedChanged = changed
		if newMaxRemoved > meta.LatestRemovedAtMs {
			meta.LatestRemovedAtMs = newMaxRemoved
			if _, err := tx.ExecContext(ctx, `UPDATE hub_space_meta_v3 SET latest_removed_at_ms=?,updated_at=? WHERE space_id=?`,
				meta.LatestRemovedAtMs, now, spaceID); err != nil {
				return SyncBatchResult{}, err
			}
		}
	}

	allRemoved, err := listRemovedDevicesTx(ctx, tx, spaceID)
	if err != nil {
		return SyncBatchResult{}, err
	}

	res := SyncBatchResult{
		SpaceResetGeneration: meta.SpaceResetGeneration,
		PreWriteLatestSeq:    meta.LatestSeq,
		LatestSeq:            meta.LatestSeq,
		PrunedThroughSeq:     meta.PrunedThroughSeq,
		LatestRemovedAtMs:    meta.LatestRemovedAtMs,
		Accepted:             make([]SyncAccepted, 0, len(pushItems)),
		Conflicts:            make([]SyncConflict, 0),
		PullItems:            make([]WireSyncItem, 0),
		RemovedDevices:       allRemoved,
		RemovedChanged:       removedChanged,
		BroadcastItems:       make([]WireSyncItem, 0, len(pushItems)),
	}

	// 若服务端已发生云端空间重置而客户端代次落后且仍携带着旧推送，拒绝静默回推旧历史！
	if clientResetGen < meta.SpaceResetGeneration && len(pushItems) > 0 {
		res.ResetRequired = true
		if err := tx.Commit(); err != nil {
			return SyncBatchResult{}, err
		}
		return res, nil
	}

	for _, item := range pushItems {
		existing, found, err := getWireItemTx(ctx, tx, spaceID, epoch, item.ItemKey)
		if err != nil {
			return SyncBatchResult{}, err
		}
		if found {
			// 完全相同密文与外层标记：幂等重放，不自增 seq 也不产生冲突
			if existing.EnvelopeSHA256 == item.EnvelopeSHA256 &&
				existing.Deleted == item.Deleted &&
				existing.Protected == item.Protected &&
				sameStringSlice(normalizeUniqueStrings(existing.BlobIDs), normalizeUniqueStrings(item.BlobIDs)) {
				res.Accepted = append(res.Accepted, SyncAccepted{
					ItemKey:          item.ItemKey,
					HubRev:           existing.HubRev,
					Seq:              existing.Seq,
					AvailableBlobIDs: existing.AvailableBlobIDs,
				})
				continue
			}
			// CAS 冲突：返回权威现状供客户端执行 7 字段 CRDT 合并后再推
			if existing.HubRev != item.ExpectedHubRev {
				res.Conflicts = append(res.Conflicts, SyncConflict{
					ItemKey: item.ItemKey,
					Current: existing,
				})
				continue
			}
		}

		meta.LatestSeq++
		newSeq := meta.LatestSeq
		var newRev int64
		if found {
			newRev = existing.HubRev + 1
		} else if item.ExpectedHubRev > 0 {
			newRev = item.ExpectedHubRev + 1
		} else {
			newRev = 1
		}

		blobIDs := normalizeUniqueStrings(item.BlobIDs)
		reqBlobIDs := normalizeUniqueStrings(item.RequiredBlobIDs)
		blobJSON, _ := json.Marshal(blobIDs)
		reqJSON, _ := json.Marshal(reqBlobIDs)

		if _, err := tx.ExecContext(ctx,
			`INSERT INTO hub_items_v3(
				space_id,item_key,seq,entity_kind,key_epoch,hub_rev,deleted,protected,
				blob_ids_json,required_blob_ids_json,envelope,envelope_sha256,updated_at
			 ) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?)
			 ON CONFLICT(space_id,item_key) DO UPDATE SET
				seq=excluded.seq,
				entity_kind=excluded.entity_kind,
				key_epoch=excluded.key_epoch,
				hub_rev=excluded.hub_rev,
				deleted=excluded.deleted,
				protected=excluded.protected,
				blob_ids_json=excluded.blob_ids_json,
				required_blob_ids_json=excluded.required_blob_ids_json,
				envelope=excluded.envelope,
				envelope_sha256=excluded.envelope_sha256,
				updated_at=excluded.updated_at`,
			spaceID, item.ItemKey, newSeq, item.EntityKind, epoch, newRev,
			boolToInt(item.Deleted), boolToInt(item.Protected),
			string(blobJSON), string(reqJSON), item.Envelope, item.EnvelopeSHA256, now,
		); err != nil {
			return SyncBatchResult{}, err
		}

		if _, err := tx.ExecContext(ctx, `DELETE FROM hub_item_blob_refs_v3 WHERE space_id=? AND item_key=?`, spaceID, item.ItemKey); err != nil {
			return SyncBatchResult{}, err
		}
		if !item.Deleted {
			for _, bid := range blobIDs {
				if _, err := tx.ExecContext(ctx,
					`INSERT OR IGNORE INTO hub_item_blob_refs_v3(space_id,key_epoch,blob_id,item_key) VALUES(?,?,?,?)`,
					spaceID, epoch, bid, item.ItemKey); err != nil {
					return SyncBatchResult{}, err
				}
			}
		}

		avail, err := availableBlobsTx(ctx, tx, spaceID, epoch, blobIDs)
		if err != nil {
			return SyncBatchResult{}, err
		}
		res.Accepted = append(res.Accepted, SyncAccepted{
			ItemKey:          item.ItemKey,
			HubRev:           newRev,
			Seq:              newSeq,
			AvailableBlobIDs: avail,
		})
		res.BroadcastItems = append(res.BroadcastItems, WireSyncItem{
			Seq:              newSeq,
			ItemKey:          item.ItemKey,
			EntityKind:       item.EntityKind,
			KeyEpoch:         epoch,
			HubRev:           newRev,
			Deleted:          item.Deleted,
			Protected:        item.Protected,
			BlobIDs:          blobIDs,
			RequiredBlobIDs:  reqBlobIDs,
			AvailableBlobIDs: avail,
			Envelope:         item.Envelope,
			EnvelopeSHA256:   item.EnvelopeSHA256,
			UpdatedAt:        now,
		})
	}

	if meta.LatestSeq != res.PreWriteLatestSeq {
		if _, err := tx.ExecContext(ctx, `UPDATE hub_space_meta_v3 SET latest_seq=?,updated_at=? WHERE space_id=?`,
			meta.LatestSeq, now, spaceID); err != nil {
			return SyncBatchResult{}, err
		}
		res.LatestSeq = meta.LatestSeq
	}

	// 三元滑动窗口倒序拉取：严格截断于 pre_write_latest_seq 防止自写回读
	if pull.Limit > 0 && res.PreWriteLatestSeq > pull.AfterSeq {
		effectiveAfter := max(pull.AfterSeq, meta.PrunedThroughSeq)
		upperBound := res.PreWriteLatestSeq
		if pull.BeforeSeq != nil && *pull.BeforeSeq > 0 && *pull.BeforeSeq-1 < upperBound {
			upperBound = *pull.BeforeSeq - 1
		}
		if upperBound > effectiveAfter {
			pullSQL := `SELECT seq,item_key,entity_kind,key_epoch,hub_rev,deleted,protected,
				        blob_ids_json,required_blob_ids_json,envelope,envelope_sha256,updated_at
				 FROM hub_items_v3
				 WHERE space_id=? AND key_epoch=? AND seq>? AND seq<=?`
			if !includeMembers {
				pullSQL += ` AND entity_kind <> 'member'`
			}
			pullSQL += ` ORDER BY seq DESC LIMIT ?`
			rows, err := tx.QueryContext(ctx,
				pullSQL,
				spaceID, epoch, effectiveAfter, upperBound, pull.Limit+1,
			)
			if err != nil {
				return SyncBatchResult{}, err
			}
			items, err := scanWireItems(rows)
			if err != nil {
				return SyncBatchResult{}, err
			}
			if len(items) > pull.Limit {
				res.HasMore = true
				items = items[:pull.Limit]
			}
			if err := hydrateAvailableBlobsTx(ctx, tx, spaceID, epoch, items); err != nil {
				return SyncBatchResult{}, err
			}
			res.PullItems = items
			if len(items) > 0 {
				oldestSeq := items[len(items)-1].Seq
				res.NextBeforeSeq = &oldestSeq
			}
		}
	}

	if err := tx.Commit(); err != nil {
		return SyncBatchResult{}, err
	}
	return res, nil
}

// ListRecordsBefore 返回只读端到端加密云端剪贴板记录（仅存活项 entity_kind='item' AND deleted=0）。
func (s *Store) ListRecordsBefore(ctx context.Context, spaceID string, epoch int, beforeSeq int64, limit int) ([]WireSyncItem, int64, bool, int64, error) {
	tx, err := s.db.BeginTx(ctx, &sql.TxOptions{ReadOnly: true})
	if err != nil {
		return nil, 0, false, 0, err
	}
	defer tx.Rollback()

	var total int64
	if err := tx.QueryRowContext(ctx,
		`SELECT COUNT(*) FROM hub_items_v3
		 WHERE space_id=? AND key_epoch=? AND entity_kind='item' AND deleted=0`,
		spaceID, epoch).Scan(&total); err != nil {
		return nil, 0, false, 0, err
	}

	var rows *sql.Rows
	if beforeSeq > 0 {
		rows, err = tx.QueryContext(ctx,
			`SELECT seq,item_key,entity_kind,key_epoch,hub_rev,deleted,protected,
			        blob_ids_json,required_blob_ids_json,envelope,envelope_sha256,updated_at
			 FROM hub_items_v3
			 WHERE space_id=? AND key_epoch=? AND entity_kind='item' AND deleted=0 AND seq<?
			 ORDER BY seq DESC LIMIT ?`,
			spaceID, epoch, beforeSeq, limit+1)
	} else {
		rows, err = tx.QueryContext(ctx,
			`SELECT seq,item_key,entity_kind,key_epoch,hub_rev,deleted,protected,
			        blob_ids_json,required_blob_ids_json,envelope,envelope_sha256,updated_at
			 FROM hub_items_v3
			 WHERE space_id=? AND key_epoch=? AND entity_kind='item' AND deleted=0
			 ORDER BY seq DESC LIMIT ?`,
			spaceID, epoch, limit+1)
	}
	if err != nil {
		return nil, 0, false, 0, err
	}
	items, err := scanWireItems(rows)
	if err != nil {
		return nil, 0, false, 0, err
	}
	hasMore := false
	if len(items) > limit {
		hasMore = true
		items = items[:limit]
	}
	if err := hydrateAvailableBlobsTx(ctx, tx, spaceID, epoch, items); err != nil {
		return nil, 0, false, 0, err
	}
	var nextBefore int64
	if len(items) > 0 {
		nextBefore = items[len(items)-1].Seq
	}
	return items, nextBefore, hasMore, total, nil
}

// ResetSpace 清空指定空间全部云端项与 Blob，递增 space_reset_generation，推进 pruned_through_seq = latest_seq。
func (s *Store) ResetSpace(ctx context.Context, spaceID string) (ResetSpaceResult, error) {
	releaseClear, err := s.beginSpaceClear(spaceID)
	if err != nil {
		return ResetSpaceResult{}, err
	}
	defer releaseClear()

	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return ResetSpaceResult{}, err
	}
	defer tx.Rollback()

	meta, err := readSpaceMetaTx(ctx, tx, spaceID)
	if err != nil {
		return ResetSpaceResult{}, err
	}

	itemRes, err := tx.ExecContext(ctx, `DELETE FROM hub_items_v3 WHERE space_id=?`, spaceID)
	if err != nil {
		return ResetSpaceResult{}, err
	}
	deletedItems, _ := itemRes.RowsAffected()

	blobRes, err := tx.ExecContext(ctx, `DELETE FROM hub_blobs_v3 WHERE space_id=?`, spaceID)
	if err != nil {
		return ResetSpaceResult{}, err
	}
	deletedBlobs, _ := blobRes.RowsAffected()

	nextGen := meta.SpaceResetGeneration + 1
	nextPruned := meta.LatestSeq
	if _, err := tx.ExecContext(ctx,
		`UPDATE hub_space_meta_v3
		 SET space_reset_generation=?, pruned_through_seq=?, updated_at=?
		 WHERE space_id=?`,
		nextGen, nextPruned, NowText(), spaceID); err != nil {
		return ResetSpaceResult{}, err
	}

	if err := tx.Commit(); err != nil {
		return ResetSpaceResult{}, err
	}

	// 先提交 SQLite，再清磁盘目录，避免崩溃产生脏引用
	if validPathSegment(spaceID) {
		_ = os.RemoveAll(filepath.Join(s.dataDir, "blobs-v3", spaceID))
	}

	return ResetSpaceResult{
		SpaceResetGeneration: nextGen,
		DeletedItems:         deletedItems,
		DeletedBlobs:         deletedBlobs,
		LatestSeq:            meta.LatestSeq,
		PrunedThroughSeq:     nextPruned,
	}, nil
}

// EpochCutover 单事务清空旧 epoch 的云端项与 Blob，切换 key_epoch 并推进 pruned_through_seq = latest_seq。
// 通过 last_rotation_id 严格区分同一发起方幂等重试与双端并发轮换冲突，防止同 epoch 双主脑裂。
func (s *Store) EpochCutover(ctx context.Context, spaceID string, fromEpoch, toEpoch int, rotationID string) (EpochCutoverResult, error) {
	if toEpoch <= fromEpoch || fromEpoch < 1 || rotationID == "" {
		return EpochCutoverResult{}, ErrCutoverConflict
	}
	releaseClear, err := s.beginSpaceClear(spaceID)
	if err != nil {
		return EpochCutoverResult{}, err
	}
	defer releaseClear()

	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return EpochCutoverResult{}, err
	}
	defer tx.Rollback()

	meta, err := readSpaceMetaTx(ctx, tx, spaceID)
	if errors.Is(err, sql.ErrNoRows) {
		// 全新空间首次即执行密钥轮换：在单事务内按 fromEpoch 初始化空间元数据再切到 toEpoch
		now := NowText()
		if _, insErr := tx.ExecContext(ctx,
			`INSERT INTO hub_space_meta_v3(space_id,key_epoch,latest_seq,pruned_through_seq,space_reset_generation,latest_removed_at_ms,updated_at)
			 VALUES(?,?,0,0,0,0,?)`,
			spaceID, fromEpoch, now); insErr != nil {
			return EpochCutoverResult{}, insErr
		}
		meta = SpaceMeta{
			SpaceID:  spaceID,
			KeyEpoch: fromEpoch,
		}
	} else if err != nil {
		return EpochCutoverResult{}, err
	}
	if meta.KeyEpoch == toEpoch {
		if meta.LastRotationID != "" && meta.LastRotationID == rotationID {
			return EpochCutoverResult{
				KeyEpoch:         meta.KeyEpoch,
				LatestSeq:        meta.LatestSeq,
				PrunedThroughSeq: meta.PrunedThroughSeq,
				AlreadyCommitted: true,
			}, nil
		}
		return EpochCutoverResult{}, ErrCutoverConflict
	}
	if meta.KeyEpoch != fromEpoch {
		return EpochCutoverResult{}, ErrCutoverConflict
	}

	var oldEpochs []int
	rows, err := tx.QueryContext(ctx, `SELECT DISTINCT key_epoch FROM hub_blobs_v3 WHERE space_id=? AND key_epoch<?`, spaceID, toEpoch)
	if err == nil {
		for rows.Next() {
			var ep int
			if rows.Scan(&ep) == nil {
				oldEpochs = append(oldEpochs, ep)
			}
		}
		_ = rows.Close()
	}

	if _, err := tx.ExecContext(ctx, `DELETE FROM hub_items_v3 WHERE space_id=? AND key_epoch<?`, spaceID, toEpoch); err != nil {
		return EpochCutoverResult{}, err
	}
	if _, err := tx.ExecContext(ctx, `DELETE FROM hub_blobs_v3 WHERE space_id=? AND key_epoch<?`, spaceID, toEpoch); err != nil {
		return EpochCutoverResult{}, err
	}
	nextPruned := meta.LatestSeq
	if _, err := tx.ExecContext(ctx,
		`UPDATE hub_space_meta_v3 SET key_epoch=?, pruned_through_seq=?, last_rotation_id=?, updated_at=? WHERE space_id=?`,
		toEpoch, nextPruned, rotationID, NowText(), spaceID); err != nil {
		return EpochCutoverResult{}, err
	}
	if err := tx.Commit(); err != nil {
		return EpochCutoverResult{}, err
	}

	s.epochMu.Lock()
	s.spaceEpochs[spaceID] = toEpoch
	s.epochMu.Unlock()

	if validPathSegment(spaceID) {
		for _, ep := range oldEpochs {
			_ = os.RemoveAll(filepath.Join(s.dataDir, "blobs-v3", spaceID, strconv.Itoa(ep)))
		}
		_ = os.RemoveAll(filepath.Join(s.dataDir, "blobs-v3", spaceID, strconv.Itoa(fromEpoch)))
	}

	return EpochCutoverResult{
		KeyEpoch:         toEpoch,
		LatestSeq:        meta.LatestSeq,
		PrunedThroughSeq: nextPruned,
	}, nil
}

// bumpReferencingItemsTx 在 Blob 冻结完成或被淘汰时，同事务 bump 所有引用该 blob_id 的存活条目 seq（不改 hub_rev）。
func (s *Store) bumpReferencingItemsTx(ctx context.Context, tx *sql.Tx, spaceID string, epoch int, blobID string) (SpaceChangeNotification, bool, error) {
	rows, err := tx.QueryContext(ctx,
		`SELECT r.item_key
		 FROM hub_item_blob_refs_v3 AS r
		 JOIN hub_items_v3 AS i ON i.space_id=r.space_id AND i.item_key=r.item_key
		 WHERE r.space_id=? AND r.key_epoch=? AND r.blob_id=? AND i.deleted=0
		 ORDER BY i.seq ASC`,
		spaceID, epoch, blobID)
	if err != nil {
		return SpaceChangeNotification{}, false, err
	}
	var itemKeys []string
	for rows.Next() {
		var key string
		if err := rows.Scan(&key); err != nil {
			_ = rows.Close()
			return SpaceChangeNotification{}, false, err
		}
		itemKeys = append(itemKeys, key)
	}
	if err := errors.Join(rows.Err(), rows.Close()); err != nil {
		return SpaceChangeNotification{}, false, err
	}
	if len(itemKeys) == 0 {
		return SpaceChangeNotification{}, false, nil
	}

	meta, err := readSpaceMetaTx(ctx, tx, spaceID)
	if err != nil {
		return SpaceChangeNotification{}, false, err
	}
	cursorFrom := meta.LatestSeq
	now := NowText()
	updated := make([]WireSyncItem, 0, len(itemKeys))
	for _, key := range itemKeys {
		meta.LatestSeq++
		if _, err := tx.ExecContext(ctx,
			`UPDATE hub_items_v3 SET seq=?, updated_at=? WHERE space_id=? AND item_key=?`,
			meta.LatestSeq, now, spaceID, key); err != nil {
			return SpaceChangeNotification{}, false, err
		}
		item, found, err := getWireItemTx(ctx, tx, spaceID, epoch, key)
		if err != nil {
			return SpaceChangeNotification{}, false, err
		}
		if found {
			updated = append(updated, item)
		}
	}
	if _, err := tx.ExecContext(ctx, `UPDATE hub_space_meta_v3 SET latest_seq=?, updated_at=? WHERE space_id=?`,
		meta.LatestSeq, now, spaceID); err != nil {
		return SpaceChangeNotification{}, false, err
	}
	return SpaceChangeNotification{
		SpaceID:              spaceID,
		SpaceResetGeneration: meta.SpaceResetGeneration,
		CursorFromSeq:        cursorFrom,
		LatestSeq:            meta.LatestSeq,
		PrunedThroughSeq:     meta.PrunedThroughSeq,
		LatestRemovedAtMs:    meta.LatestRemovedAtMs,
		Items:                updated,
	}, true, nil
}

func readSpaceMetaTx(ctx context.Context, tx *sql.Tx, spaceID string) (SpaceMeta, error) {
	meta := SpaceMeta{SpaceID: spaceID}
	err := tx.QueryRowContext(ctx,
		`SELECT key_epoch,latest_seq,pruned_through_seq,space_reset_generation,latest_removed_at_ms,COALESCE(last_rotation_id,'')
		 FROM hub_space_meta_v3 WHERE space_id=?`, spaceID).
		Scan(&meta.KeyEpoch, &meta.LatestSeq, &meta.PrunedThroughSeq, &meta.SpaceResetGeneration, &meta.LatestRemovedAtMs, &meta.LastRotationID)
	return meta, err
}

func getWireItemTx(ctx context.Context, tx *sql.Tx, spaceID string, epoch int, itemKey string) (WireSyncItem, bool, error) {
	var item WireSyncItem
	var deleted, protected int
	var blobJSON, reqJSON string
	err := tx.QueryRowContext(ctx,
		`SELECT seq,item_key,entity_kind,key_epoch,hub_rev,deleted,protected,
		        blob_ids_json,required_blob_ids_json,envelope,envelope_sha256,updated_at
		 FROM hub_items_v3 WHERE space_id=? AND item_key=?`,
		spaceID, itemKey).
		Scan(&item.Seq, &item.ItemKey, &item.EntityKind, &item.KeyEpoch, &item.HubRev,
			&deleted, &protected, &blobJSON, &reqJSON, &item.Envelope, &item.EnvelopeSHA256, &item.UpdatedAt)
	if errors.Is(err, sql.ErrNoRows) {
		return WireSyncItem{}, false, nil
	}
	if err != nil {
		return WireSyncItem{}, false, err
	}
	item.Deleted = deleted == 1
	item.Protected = protected == 1
	item.BlobIDs = decodeStringSlice(blobJSON)
	item.RequiredBlobIDs = decodeStringSlice(reqJSON)
	avail, err := availableBlobsTx(ctx, tx, spaceID, epoch, item.BlobIDs)
	if err != nil {
		return WireSyncItem{}, false, err
	}
	item.AvailableBlobIDs = avail
	return item, true, nil
}

func scanWireItems(rows *sql.Rows) ([]WireSyncItem, error) {
	defer rows.Close()
	items := make([]WireSyncItem, 0)
	for rows.Next() {
		var item WireSyncItem
		var deleted, protected int
		var blobJSON, reqJSON string
		if err := rows.Scan(&item.Seq, &item.ItemKey, &item.EntityKind, &item.KeyEpoch, &item.HubRev,
			&deleted, &protected, &blobJSON, &reqJSON, &item.Envelope, &item.EnvelopeSHA256, &item.UpdatedAt); err != nil {
			return nil, err
		}
		item.Deleted = deleted == 1
		item.Protected = protected == 1
		item.BlobIDs = decodeStringSlice(blobJSON)
		item.RequiredBlobIDs = decodeStringSlice(reqJSON)
		item.AvailableBlobIDs = []string{}
		items = append(items, item)
	}
	return items, rows.Err()
}

func hydrateAvailableBlobsTx(ctx context.Context, tx *sql.Tx, spaceID string, epoch int, items []WireSyncItem) error {
	uniqueSet := make(map[string]struct{})
	for _, it := range items {
		for _, bid := range it.BlobIDs {
			uniqueSet[bid] = struct{}{}
		}
	}
	if len(uniqueSet) == 0 {
		return nil
	}
	allIDs := make([]string, 0, len(uniqueSet))
	for bid := range uniqueSet {
		allIDs = append(allIDs, bid)
	}
	frozenList, err := availableBlobsTx(ctx, tx, spaceID, epoch, allIDs)
	if err != nil {
		return err
	}
	frozenSet := make(map[string]struct{}, len(frozenList))
	for _, bid := range frozenList {
		frozenSet[bid] = struct{}{}
	}
	for i := range items {
		avail := make([]string, 0, len(items[i].BlobIDs))
		for _, bid := range items[i].BlobIDs {
			if _, ok := frozenSet[bid]; ok {
				avail = append(avail, bid)
			}
		}
		items[i].AvailableBlobIDs = avail
	}
	return nil
}

func availableBlobsTx(ctx context.Context, tx *sql.Tx, spaceID string, epoch int, blobIDs []string) ([]string, error) {
	if len(blobIDs) == 0 {
		return []string{}, nil
	}
	placeholders := strings.TrimRight(strings.Repeat("?,", len(blobIDs)), ",")
	args := make([]any, 0, len(blobIDs)+2)
	args = append(args, spaceID, epoch)
	for _, bid := range blobIDs {
		args = append(args, bid)
	}
	rows, err := tx.QueryContext(ctx,
		`SELECT blob_id FROM hub_blobs_v3 WHERE space_id=? AND key_epoch=? AND frozen=1 AND blob_id IN (`+placeholders+`)`,
		args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	frozen := make(map[string]struct{})
	for rows.Next() {
		var bid string
		if err := rows.Scan(&bid); err != nil {
			return nil, err
		}
		frozen[bid] = struct{}{}
	}
	if err := rows.Err(); err != nil {
		return nil, err
	}
	out := make([]string, 0, len(frozen))
	for _, bid := range blobIDs {
		if _, ok := frozen[bid]; ok {
			out = append(out, bid)
		}
	}
	return out, nil
}

func decodeStringSlice(raw string) []string {
	var out []string
	if err := json.Unmarshal([]byte(raw), &out); err != nil || out == nil {
		return []string{}
	}
	return out
}

func normalizeUniqueStrings(in []string) []string {
	if len(in) == 0 {
		return []string{}
	}
	seen := make(map[string]struct{}, len(in))
	out := make([]string, 0, len(in))
	for _, s := range in {
		if _, ok := seen[s]; !ok {
			seen[s] = struct{}{}
			out = append(out, s)
		}
	}
	sort.Strings(out)
	return out
}

func sameStringSlice(a, b []string) bool {
	if len(a) != len(b) {
		return false
	}
	for i := range a {
		if a[i] != b[i] {
			return false
		}
	}
	return true
}
