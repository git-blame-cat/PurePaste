package store

import (
	"fmt"
	"log"
	"os"
	"path/filepath"
)

func (s *Store) migrateAppIconEpochSchema() error {
	var hasKeyEpoch int
	if err := s.db.QueryRow(`SELECT COUNT(*) FROM pragma_table_info('hub_app_icons_v2') WHERE name='key_epoch'`).Scan(&hasKeyEpoch); err != nil {
		return fmt.Errorf("inspect app icon schema: %w", err)
	}
	if hasKeyEpoch == 1 {
		s.removeLegacyAppIconFiles()
		return nil
	}

	// Legacy icon envelopes did not carry their original key epoch. The current
	// space epoch cannot authenticate ciphertext produced before a rotation, so
	// these derivative caches must be invalidated instead of being relabelled.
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

	// Files use a layout distinct from epoch-scoped icons, so cleanup failures
	// cannot block valid uploads and must not prevent the Hub from starting.
	s.removeLegacyAppIconFiles()
	return nil
}

func (s *Store) removeLegacyAppIconFiles() {
	root := filepath.Join(s.dataDir, "icons-v2")
	spaces, err := os.ReadDir(root)
	if err != nil {
		log.Printf("warning: cannot inspect legacy app icon cache %s: %v", root, err)
		return
	}
	for _, space := range spaces {
		if !space.IsDir() {
			log.Printf("warning: ignoring unexpected entry in app icon cache: %s", filepath.Join(root, space.Name()))
			continue
		}
		spacePath := filepath.Join(root, space.Name())
		entries, err := os.ReadDir(spacePath)
		if err != nil {
			log.Printf("warning: cannot inspect legacy app icon cache %s: %v", spacePath, err)
			continue
		}
		for _, entry := range entries {
			if entry.IsDir() {
				continue
			}
			path := filepath.Join(spacePath, entry.Name())
			if err := os.Remove(path); err != nil {
				log.Printf("warning: cannot remove invalid legacy app icon cache %s: %v", path, err)
			}
		}
	}
}
