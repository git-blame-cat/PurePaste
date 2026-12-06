package store

import (
	"context"
	"database/sql"
	"errors"
	"time"
)

func isActivelyRevoked(removedAtMs int64, restoredAtMs sql.NullInt64) bool {
	if removedAtMs <= 0 {
		return false
	}
	if !restoredAtMs.Valid {
		return true
	}
	return removedAtMs > restoredAtMs.Int64
}

func isDeviceRevokedTx(ctx context.Context, tx *sql.Tx, spaceID, deviceID string) (bool, error) {
	var removedAtMs int64
	var restoredAtMs sql.NullInt64
	err := tx.QueryRowContext(ctx,
		`SELECT removed_at_ms, restored_at_ms FROM hub_devices_v3 WHERE space_id=? AND device_id=?`,
		spaceID, deviceID).Scan(&removedAtMs, &restoredAtMs)
	if errors.Is(err, sql.ErrNoRows) {
		return false, nil
	}
	if err != nil {
		return false, err
	}
	return isActivelyRevoked(removedAtMs, restoredAtMs), nil
}

func (s *Store) IsDeviceRevoked(ctx context.Context, spaceID, deviceID string) (bool, error) {
	var removedAtMs int64
	var restoredAtMs sql.NullInt64
	err := s.db.QueryRowContext(ctx,
		`SELECT removed_at_ms, restored_at_ms FROM hub_devices_v3 WHERE space_id=? AND device_id=?`,
		spaceID, deviceID).Scan(&removedAtMs, &restoredAtMs)
	if errors.Is(err, sql.ErrNoRows) {
		return false, nil
	}
	if err != nil {
		return false, err
	}
	return isActivelyRevoked(removedAtMs, restoredAtMs), nil
}

func (s *Store) TouchDevice(ctx context.Context, spaceID, deviceID string, epoch int) error {
	key := spaceID + ":" + deviceID
	nowTime := time.Now().UTC()
	s.touchMu.Lock()
	if prev, ok := s.lastTouch[key]; ok && nowTime.Sub(prev) < 5*time.Second {
		s.touchMu.Unlock()
		return nil
	}
	s.lastTouch[key] = nowTime
	s.touchMu.Unlock()

	now := NowText()
	_, err := s.db.ExecContext(ctx,
		`INSERT INTO hub_devices_v3(space_id,device_id,key_epoch,last_seen_at) VALUES(?,?,?,?)
		 ON CONFLICT(space_id,device_id) DO UPDATE SET
			key_epoch=excluded.key_epoch,
			last_seen_at=CASE WHEN excluded.last_seen_at > hub_devices_v3.last_seen_at THEN excluded.last_seen_at ELSE hub_devices_v3.last_seen_at END`,
		spaceID, deviceID, epoch, now)
	return err
}

func (s *Store) UpsertDevice(ctx context.Context, spaceID, deviceID, name, platform, version, spkiPin string, epoch int) error {
	now := NowText()
	_, err := s.db.ExecContext(ctx,
		`INSERT INTO hub_devices_v3(space_id,device_id,device_name,platform,app_version,tls_spki_sha256,key_epoch,last_seen_at)
		 VALUES(?,?,?,?,?,?,?,?)
		 ON CONFLICT(space_id,device_id) DO UPDATE SET
			device_name=excluded.device_name,
			platform=excluded.platform,
			app_version=excluded.app_version,
			tls_spki_sha256=CASE WHEN excluded.tls_spki_sha256<>'' THEN excluded.tls_spki_sha256 ELSE hub_devices_v3.tls_spki_sha256 END,
			key_epoch=excluded.key_epoch,
			last_seen_at=CASE WHEN excluded.last_seen_at > hub_devices_v3.last_seen_at THEN excluded.last_seen_at ELSE hub_devices_v3.last_seen_at END`,
		spaceID, deviceID, name, platform, version, spkiPin, epoch, now)
	return err
}

func (s *Store) ListDevices(ctx context.Context, spaceID string) ([]Device, error) {
	rows, err := s.db.QueryContext(ctx,
		`SELECT device_id,device_name,platform,app_version,tls_spki_sha256,last_seen_at,removed_at_ms,restored_at_ms
		 FROM hub_devices_v3 WHERE space_id=? ORDER BY last_seen_at DESC, device_id ASC`, spaceID)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	devices := make([]Device, 0)
	for rows.Next() {
		var d Device
		var restored sql.NullInt64
		if err := rows.Scan(&d.DeviceID, &d.DeviceName, &d.Platform, &d.AppVersion, &d.TLSSPKISHA256, &d.LastSeenAt, &d.RemovedAtMs, &restored); err != nil {
			return nil, err
		}
		if restored.Valid {
			v := restored.Int64
			d.RestoredAtMs = &v
		}
		// 仅返回未处于活跃撤销状态的设备（与 EcoPaste / 规范一致）
		if !isActivelyRevoked(d.RemovedAtMs, restored) {
			devices = append(devices, d)
		}
	}
	return devices, rows.Err()
}

// RevokeDevice 写入设备撤销时间戳并推进 space latest_removed_at_ms。
func (s *Store) RevokeDevice(ctx context.Context, spaceID, deviceID string) (SpaceMeta, error) {
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return SpaceMeta{}, err
	}
	defer tx.Rollback()

	var removedAtMs int64
	var restoredAtMs sql.NullInt64
	err = tx.QueryRowContext(ctx, `SELECT removed_at_ms, restored_at_ms FROM hub_devices_v3 WHERE space_id=? AND device_id=?`,
		spaceID, deviceID).Scan(&removedAtMs, &restoredAtMs)
	if errors.Is(err, sql.ErrNoRows) {
		return SpaceMeta{}, sql.ErrNoRows
	}
	if err != nil {
		return SpaceMeta{}, err
	}

	nowMs := NowMs()
	if restoredAtMs.Valid && nowMs <= restoredAtMs.Int64 {
		nowMs = restoredAtMs.Int64 + 1
	}
	if nowMs < removedAtMs {
		nowMs = removedAtMs
	}
	effectiveRemovedMs := removedAtMs
	if !isActivelyRevoked(removedAtMs, restoredAtMs) {
		effectiveRemovedMs = nowMs
		if _, err := tx.ExecContext(ctx, `UPDATE hub_devices_v3 SET removed_at_ms=? WHERE space_id=? AND device_id=?`,
			effectiveRemovedMs, spaceID, deviceID); err != nil {
			return SpaceMeta{}, err
		}
	}
	meta, err := readSpaceMetaTx(ctx, tx, spaceID)
	if err != nil {
		return SpaceMeta{}, err
	}
	if effectiveRemovedMs > meta.LatestRemovedAtMs {
		meta.LatestRemovedAtMs = effectiveRemovedMs
		if _, err := tx.ExecContext(ctx, `UPDATE hub_space_meta_v3 SET latest_removed_at_ms=?, updated_at=? WHERE space_id=?`,
			meta.LatestRemovedAtMs, NowText(), spaceID); err != nil {
			return SpaceMeta{}, err
		}
	}
	if err := tx.Commit(); err != nil {
		return SpaceMeta{}, err
	}
	return meta, nil
}

func mergeRemovedDevicesTx(ctx context.Context, tx *sql.Tx, spaceID string, epoch int, incoming []RemovedDeviceRecord, nowText string) (int64, bool, error) {
	var maxRemoved int64
	changed := false
	for _, rec := range incoming {
		if rec.DeviceID == "" || rec.RemovedAtMs <= 0 {
			continue
		}
		var existingRemoved int64
		var existingRestored sql.NullInt64
		var existingSPKI string
		err := tx.QueryRowContext(ctx,
			`SELECT removed_at_ms, restored_at_ms, tls_spki_sha256 FROM hub_devices_v3 WHERE space_id=? AND device_id=?`,
			spaceID, rec.DeviceID).Scan(&existingRemoved, &existingRestored, &existingSPKI)
		if errors.Is(err, sql.ErrNoRows) {
			var restVal any
			if rec.RestoredAtMs != nil {
				restVal = *rec.RestoredAtMs
			}
			if _, err := tx.ExecContext(ctx,
				`INSERT INTO hub_devices_v3(space_id,device_id,tls_spki_sha256,key_epoch,last_seen_at,removed_at_ms,restored_at_ms)
				 VALUES(?,?,?,?,?,?,?)`,
				spaceID, rec.DeviceID, rec.TLSSPKISHA256, epoch, nowText, rec.RemovedAtMs, restVal); err != nil {
				return 0, false, err
			}
			changed = true
			if rec.RemovedAtMs > maxRemoved {
				maxRemoved = rec.RemovedAtMs
			}
			if rec.RestoredAtMs != nil && *rec.RestoredAtMs > maxRemoved {
				maxRemoved = *rec.RestoredAtMs
			}
			continue
		}
		if err != nil {
			return 0, false, err
		}
		mergedRemoved := max(existingRemoved, rec.RemovedAtMs)
		var mergedRestored sql.NullInt64
		if existingRestored.Valid {
			mergedRestored = existingRestored
		}
		if rec.RestoredAtMs != nil && (!mergedRestored.Valid || *rec.RestoredAtMs > mergedRestored.Int64) {
			mergedRestored = sql.NullInt64{Int64: *rec.RestoredAtMs, Valid: true}
		}
		spki := existingSPKI
		if spki == "" && rec.TLSSPKISHA256 != "" {
			spki = rec.TLSSPKISHA256
		}
		if mergedRemoved != existingRemoved || mergedRestored != existingRestored || spki != existingSPKI {
			var restVal any
			if mergedRestored.Valid {
				restVal = mergedRestored.Int64
			}
			if _, err := tx.ExecContext(ctx,
				`UPDATE hub_devices_v3 SET removed_at_ms=?, restored_at_ms=?, tls_spki_sha256=? WHERE space_id=? AND device_id=?`,
				mergedRemoved, restVal, spki, spaceID, rec.DeviceID); err != nil {
				return 0, false, err
			}
			if mergedRemoved != existingRemoved || mergedRestored != existingRestored {
				changed = true
			}
		}
		if mergedRemoved > maxRemoved {
			maxRemoved = mergedRemoved
		}
		if mergedRestored.Valid && mergedRestored.Int64 > maxRemoved {
			maxRemoved = mergedRestored.Int64
		}
	}
	return maxRemoved, changed, nil
}

func listRemovedDevicesTx(ctx context.Context, tx *sql.Tx, spaceID string) ([]RemovedDeviceRecord, error) {
	rows, err := tx.QueryContext(ctx,
		`SELECT device_id, tls_spki_sha256, removed_at_ms, restored_at_ms
		 FROM hub_devices_v3 WHERE space_id=? AND removed_at_ms > 0 ORDER BY removed_at_ms DESC, device_id ASC`,
		spaceID)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := make([]RemovedDeviceRecord, 0)
	for rows.Next() {
		var rec RemovedDeviceRecord
		var restored sql.NullInt64
		if err := rows.Scan(&rec.DeviceID, &rec.TLSSPKISHA256, &rec.RemovedAtMs, &restored); err != nil {
			return nil, err
		}
		if restored.Valid {
			v := restored.Int64
			rec.RestoredAtMs = &v
		}
		out = append(out, rec)
	}
	return out, rows.Err()
}
