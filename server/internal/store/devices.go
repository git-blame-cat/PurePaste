package store

import (
	"context"
	"database/sql"
	"errors"
)

func (s *Store) IsDeviceRevoked(ctx context.Context, spaceID, deviceID string) (bool, error) {
	var revoked sql.NullString
	err := s.db.QueryRowContext(ctx, `SELECT revoked_at FROM hub_devices_v2 WHERE space_id=? AND device_id=?`, spaceID, deviceID).Scan(&revoked)
	if errors.Is(err, sql.ErrNoRows) {
		return false, nil
	}
	return revoked.Valid, err
}

func (s *Store) TouchDevice(ctx context.Context, spaceID, deviceID string, epoch int) error {
	_, err := s.db.ExecContext(ctx, `UPDATE hub_devices_v2 SET last_seen_at=CASE WHEN last_seen_at<? THEN ? ELSE last_seen_at END,key_epoch=?
		WHERE space_id=? AND device_id=? AND revoked_at IS NULL`, NowText(), NowText(), epoch, spaceID, deviceID)
	return err
}

func (s *Store) UpsertDevice(ctx context.Context, spaceID, deviceID, name, platform, appVersion string, epoch int) (Device, error) {
	now := NowText()
	_, err := s.db.ExecContext(ctx, `INSERT INTO hub_devices_v2(space_id,device_id,device_name,platform,app_version,key_epoch,last_seen_at,revoked_at)
		VALUES(?,?,?,?,?,?,?,NULL)
		ON CONFLICT(space_id,device_id) DO UPDATE SET
		device_name=excluded.device_name,platform=excluded.platform,app_version=excluded.app_version,key_epoch=excluded.key_epoch,
		last_seen_at=CASE WHEN hub_devices_v2.last_seen_at<excluded.last_seen_at THEN excluded.last_seen_at ELSE hub_devices_v2.last_seen_at END
		WHERE hub_devices_v2.revoked_at IS NULL`, spaceID, deviceID, name, platform, appVersion, epoch, now)
	if err != nil {
		return Device{}, err
	}
	revoked, err := s.IsDeviceRevoked(ctx, spaceID, deviceID)
	if err != nil {
		return Device{}, err
	}
	if revoked {
		return Device{}, ErrDeviceRevoked
	}
	return Device{DeviceID: deviceID, DeviceName: name, Platform: platform, AppVersion: appVersion, LastSeenAt: now}, nil
}

func (s *Store) ListDevices(ctx context.Context, spaceID string) ([]Device, error) {
	rows, err := s.db.QueryContext(ctx, `SELECT device_id,device_name,platform,app_version,last_seen_at
		FROM hub_devices_v2 WHERE space_id=? AND revoked_at IS NULL ORDER BY device_name,device_id`, spaceID)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	devices := make([]Device, 0)
	for rows.Next() {
		var device Device
		if err := rows.Scan(&device.DeviceID, &device.DeviceName, &device.Platform, &device.AppVersion, &device.LastSeenAt); err != nil {
			return nil, err
		}
		devices = append(devices, device)
	}
	return devices, rows.Err()
}

type RevokeResult int

const (
	RevokeMissing RevokeResult = iota
	RevokeAlready
	RevokeDone
)

func (s *Store) RevokeDevice(ctx context.Context, spaceID, deviceID string) (RevokeResult, error) {
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return RevokeMissing, err
	}
	defer tx.Rollback()
	var revoked sql.NullString
	err = tx.QueryRowContext(ctx, `SELECT revoked_at FROM hub_devices_v2 WHERE space_id=? AND device_id=?`, spaceID, deviceID).Scan(&revoked)
	if errors.Is(err, sql.ErrNoRows) {
		return RevokeMissing, nil
	}
	if err != nil {
		return RevokeMissing, err
	}
	if revoked.Valid {
		if err := tx.Commit(); err != nil {
			return RevokeMissing, err
		}
		return RevokeAlready, nil
	}
	if _, err := tx.ExecContext(ctx, `UPDATE hub_devices_v2 SET revoked_at=?,last_seen_at=? WHERE space_id=? AND device_id=?`, NowText(), NowText(), spaceID, deviceID); err != nil {
		return RevokeMissing, err
	}
	if err := tx.Commit(); err != nil {
		return RevokeMissing, err
	}
	return RevokeDone, nil
}
