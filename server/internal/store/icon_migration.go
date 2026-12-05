package store

import (
	"bytes"
	"crypto/sha256"
	"database/sql"
	"encoding/binary"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
)

type migratedAppIcon struct {
	spaceID, iconHash, ciphertextSHA256, createdAt, lastAccessAt string
	keyEpoch                                                     int
	byteLength                                                   int64
}

func (s *Store) migrateAppIconEpochSchema() error {
	var hasKeyEpoch int
	if err := s.db.QueryRow(`SELECT COUNT(*) FROM pragma_table_info('hub_app_icons_v2') WHERE name='key_epoch'`).Scan(&hasKeyEpoch); err != nil {
		return fmt.Errorf("inspect app icon schema: %w", err)
	}
	if hasKeyEpoch == 1 {
		return s.removeLegacyAppIconFiles()
	}

	rows, err := s.db.Query(`SELECT i.space_id,i.icon_hash,i.ciphertext_sha256,i.byte_length,i.created_at,i.last_access_at,m.key_epoch
		FROM hub_app_icons_v2 i LEFT JOIN hub_space_meta_v2 m ON m.space_id=i.space_id ORDER BY i.space_id,i.icon_hash`)
	if err != nil {
		return fmt.Errorf("read legacy app icons: %w", err)
	}
	var legacy []migratedAppIcon
	for rows.Next() {
		var item migratedAppIcon
		var keyEpoch sql.NullInt64
		if err := rows.Scan(&item.spaceID, &item.iconHash, &item.ciphertextSHA256, &item.byteLength, &item.createdAt, &item.lastAccessAt, &keyEpoch); err != nil {
			return errors.Join(err, rows.Close())
		}
		if !keyEpoch.Valid || keyEpoch.Int64 < 1 || keyEpoch.Int64 > 1<<31-1 {
			return errors.Join(fmt.Errorf("legacy app icon has no valid space epoch: %s/%s", item.spaceID, item.iconHash), rows.Close())
		}
		item.keyEpoch = int(keyEpoch.Int64)
		legacy = append(legacy, item)
	}
	if err := rows.Close(); err != nil {
		return err
	}
	if err := rows.Err(); err != nil {
		return err
	}

	for index := range legacy {
		item := &legacy[index]
		legacyPath := filepath.Join(s.dataDir, "icons-v2", safeSegment(item.spaceID), safeSegment(item.iconHash)+".enc")
		data, err := os.ReadFile(legacyPath)
		if err != nil {
			return fmt.Errorf("read legacy app icon %s/%s: %w", item.spaceID, item.iconHash, err)
		}
		digest := sha256.Sum256(data)
		if int64(len(data)) != item.byteLength || hex.EncodeToString(digest[:]) != item.ciphertextSHA256 {
			return fmt.Errorf("legacy app icon content changed: %s/%s", item.spaceID, item.iconHash)
		}
		if len(data) < 30 || len(data) > 131068 || data[0] != 0x01 || data[1] != 0x00 {
			return fmt.Errorf("legacy app icon envelope is invalid: %s/%s", item.spaceID, item.iconHash)
		}
		migrated := make([]byte, len(data)+4)
		copy(migrated[:2], data[:2])
		binary.BigEndian.PutUint32(migrated[2:6], uint32(item.keyEpoch))
		copy(migrated[6:], data[2:])
		newDigest := sha256.Sum256(migrated)
		item.byteLength = int64(len(migrated))
		item.ciphertextSHA256 = hex.EncodeToString(newDigest[:])
		if err := writeMigratedAppIcon(s.iconPath(item.spaceID, item.keyEpoch, item.iconHash), migrated); err != nil {
			return err
		}
	}

	tx, err := s.db.Begin()
	if err != nil {
		return err
	}
	defer tx.Rollback()
	if _, err := tx.Exec(`DROP TABLE IF EXISTS hub_app_icons_v2_epoch`); err != nil {
		return err
	}
	if _, err := tx.Exec(`CREATE TABLE hub_app_icons_v2_epoch (
		space_id TEXT NOT NULL,
		key_epoch INTEGER NOT NULL CHECK(key_epoch >= 1),
		icon_hash TEXT NOT NULL,
		ciphertext_sha256 TEXT NOT NULL,
		byte_length INTEGER NOT NULL CHECK(byte_length > 0),
		created_at TEXT NOT NULL,
		last_access_at TEXT NOT NULL,
		PRIMARY KEY(space_id,key_epoch,icon_hash)
	)`); err != nil {
		return err
	}
	for _, item := range legacy {
		if _, err := tx.Exec(`INSERT INTO hub_app_icons_v2_epoch(space_id,key_epoch,icon_hash,ciphertext_sha256,byte_length,created_at,last_access_at)
			VALUES(?,?,?,?,?,?,?)`, item.spaceID, item.keyEpoch, item.iconHash, item.ciphertextSHA256, item.byteLength, item.createdAt, item.lastAccessAt); err != nil {
			return err
		}
	}
	if _, err := tx.Exec(`DELETE FROM hub_upload_reservations_v2 WHERE resource_kind='icon'`); err != nil {
		return err
	}
	if _, err := tx.Exec(`DROP TABLE hub_app_icons_v2`); err != nil {
		return err
	}
	if _, err := tx.Exec(`ALTER TABLE hub_app_icons_v2_epoch RENAME TO hub_app_icons_v2`); err != nil {
		return err
	}
	if err := tx.Commit(); err != nil {
		return err
	}
	return s.removeLegacyAppIconFiles()
}

func writeMigratedAppIcon(path string, data []byte) error {
	if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		return err
	}
	if existing, err := os.ReadFile(path); err == nil {
		if bytes.Equal(existing, data) {
			return nil
		}
		return fmt.Errorf("migrated app icon target conflicts: %s", path)
	} else if !errors.Is(err, os.ErrNotExist) {
		return err
	}
	temporary := path + ".migrate"
	file, err := os.OpenFile(temporary, os.O_CREATE|os.O_TRUNC|os.O_WRONLY, 0o600)
	if err != nil {
		return err
	}
	written, writeErr := file.Write(data)
	if writeErr == nil && written != len(data) {
		writeErr = io.ErrShortWrite
	}
	syncErr := file.Sync()
	closeErr := file.Close()
	if err := errors.Join(writeErr, syncErr, closeErr); err != nil {
		return err
	}
	return os.Rename(temporary, path)
}

func (s *Store) removeLegacyAppIconFiles() error {
	spaces, err := os.ReadDir(filepath.Join(s.dataDir, "icons-v2"))
	if err != nil {
		return err
	}
	for _, space := range spaces {
		if !space.IsDir() {
			return fmt.Errorf("unexpected entry in icon storage: %s", space.Name())
		}
		spacePath := filepath.Join(s.dataDir, "icons-v2", space.Name())
		entries, err := os.ReadDir(spacePath)
		if err != nil {
			return err
		}
		for _, entry := range entries {
			if entry.IsDir() {
				continue
			}
			if err := os.Remove(filepath.Join(spacePath, entry.Name())); err != nil {
				return err
			}
		}
	}
	return nil
}
