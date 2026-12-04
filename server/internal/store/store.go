package store

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"

	_ "modernc.org/sqlite"
)

const ProtocolVersion = 2

var (
	ErrSenderSeqConflict = errors.New("sender sequence conflicts with a committed event")
	ErrEventIDConflict   = errors.New("event id conflicts with a committed event")
	ErrDeviceRevoked     = errors.New("device is revoked")
	ErrDeviceNotFound    = errors.New("device not found")
	ErrKeyEpochMismatch  = errors.New("key epoch mismatch")
	ErrBlobNotFound      = errors.New("blob not found")
	ErrBlobNotFrozen     = errors.New("blob is not frozen")
	ErrBlobFrozen        = errors.New("blob is frozen")
	ErrBlobBusy          = errors.New("blob has an active transfer")
	ErrChunkConflict     = errors.New("chunk conflicts with verified chunk")
	ErrChunkLength       = errors.New("chunk length mismatch")
	ErrChunkSHA256       = errors.New("chunk sha256 mismatch")
	ErrQuotaExceeded     = errors.New("storage quota exceeded")
	ErrManifestMismatch  = errors.New("blob manifest mismatch")
	ErrEventsAdvanced    = errors.New("events advanced")
)

type EventRecord struct {
	ProtocolVersion int    `json:"protocol_version"`
	CryptoProfile   int    `json:"crypto_profile"`
	EventID         string `json:"event_id"`
	SpaceID         string `json:"space_id"`
	KeyEpoch        int    `json:"key_epoch"`
	SenderDeviceID  string `json:"sender_device_id"`
	SenderSeq       int64  `json:"sender_seq"`
	SyncKey         string `json:"sync_key"`
	OpType          string `json:"op_type"`
	SourceRevision  string `json:"source_revision"`
	CreatedAt       string `json:"created_at"`
	Envelope        string `json:"envelope"`
	EnvelopeSHA256  string `json:"envelope_sha256"`
}

type StoredEvent struct {
	HubSeq      int64       `json:"hub_seq"`
	Record      EventRecord `json:"record"`
	CommittedAt string      `json:"-"`
}

type EventAck struct {
	ProtocolVersion int    `json:"protocol_version"`
	EventID         string `json:"event_id"`
	SenderDeviceID  string `json:"sender_device_id"`
	SenderSeq       int64  `json:"sender_seq"`
	SyncKey         string `json:"sync_key"`
	SourceRevision  string `json:"source_revision"`
	Route           string `json:"route"`
	Status          string `json:"status"`
	CommittedAt     string `json:"committed_at"`
	HubSeq          *int64 `json:"hub_seq,omitempty"`
	PeerDeviceID    string `json:"peer_device_id,omitempty"`
}

type Device struct {
	DeviceID   string `json:"device_id"`
	DeviceName string `json:"device_name"`
	Platform   string `json:"platform"`
	AppVersion string `json:"app_version"`
	LastSeenAt string `json:"last_seen_at"`
}

type RecordSummary struct {
	Seq       int64  `json:"seq"`
	SyncKey   string `json:"sync_key"`
	OpType    string `json:"op_type"`
	DeviceID  string `json:"device_id"`
	KeyEpoch  int    `json:"key_epoch"`
	Envelope  string `json:"envelope"`
	CreatedAt string `json:"created_at"`
}

type HubStats struct {
	UsedBytes    int64  `json:"used_bytes"`
	EventCount   int64  `json:"event_count"`
	BlobCount    int64  `json:"blob_count"`
	OldestEvent  string `json:"oldest_event_at,omitempty"`
	StagingBlobs int64  `json:"staging_blob_count"`
	FrozenBlobs  int64  `json:"frozen_blob_count"`
}

type Store struct {
	db      *sql.DB
	dataDir string

	quotaMu       sync.Mutex
	coordMu       sync.Mutex
	blobs         map[string]*blobCoord
	icons         map[string]*sync.Mutex
	leases        map[string]int
	activeUploads map[string]int
}

func Open(dataDir string) (*Store, error) {
	absoluteDataDir, err := filepath.Abs(dataDir)
	if err != nil {
		return nil, fmt.Errorf("resolve data directory: %w", err)
	}
	dataDir = absoluteDataDir
	for _, sub := range []string{"", "blobs-v2", "icons-v2", "trash-v2"} {
		if err := os.MkdirAll(filepath.Join(dataDir, sub), 0o700); err != nil {
			return nil, fmt.Errorf("create data directory: %w", err)
		}
	}
	dsn := fmt.Sprintf("file:%s?_pragma=journal_mode(WAL)&_pragma=busy_timeout(5000)&_pragma=synchronous(NORMAL)&_pragma=foreign_keys(1)", filepath.Join(dataDir, "hub.db"))
	db, err := sql.Open("sqlite", dsn)
	if err != nil {
		return nil, fmt.Errorf("open sqlite: %w", err)
	}
	db.SetMaxOpenConns(1)
	s := &Store{
		db: db, dataDir: dataDir,
		blobs: make(map[string]*blobCoord), icons: make(map[string]*sync.Mutex), leases: make(map[string]int), activeUploads: make(map[string]int),
	}
	if err := s.migrate(); err != nil {
		return nil, errors.Join(err, db.Close())
	}
	if err := s.recoverStorage(); err != nil {
		return nil, errors.Join(fmt.Errorf("recover interrupted blob cleanup: %w", err), db.Close())
	}
	return s, nil
}

func (s *Store) Close() error { return s.db.Close() }

func (s *Store) migrate() error {
	// Suite v1 rows do not contain enough authenticated metadata to be converted.
	// Dedicated v2 tables preserve them without exposing them through v2 routes.
	const ddl = `
CREATE TABLE IF NOT EXISTS hub_space_meta_v2 (
    space_id TEXT PRIMARY KEY,
    key_epoch INTEGER NOT NULL CHECK(key_epoch >= 1),
    latest_seq INTEGER NOT NULL DEFAULT 0 CHECK(latest_seq >= 0),
    min_available_seq INTEGER NOT NULL DEFAULT 0 CHECK(min_available_seq >= 0),
    updated_at TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS hub_events_v2 (
    space_id TEXT NOT NULL,
    hub_seq INTEGER NOT NULL CHECK(hub_seq >= 1),
    protocol_version INTEGER NOT NULL CHECK(protocol_version = 2),
    crypto_profile INTEGER NOT NULL CHECK(crypto_profile = 1),
    event_id TEXT NOT NULL,
    key_epoch INTEGER NOT NULL CHECK(key_epoch >= 1),
    sender_device_id TEXT NOT NULL,
    sender_seq INTEGER NOT NULL CHECK(sender_seq >= 1),
    sync_key TEXT NOT NULL,
    op_type TEXT NOT NULL,
    source_revision TEXT NOT NULL,
    created_at TEXT NOT NULL,
    envelope TEXT NOT NULL,
    envelope_sha256 TEXT NOT NULL,
    committed_at TEXT NOT NULL,
    PRIMARY KEY(space_id, hub_seq),
    UNIQUE(space_id, sender_device_id, sender_seq),
    UNIQUE(space_id, event_id)
);
CREATE INDEX IF NOT EXISTS idx_hub_events_v2_space_created ON hub_events_v2(space_id, committed_at);
CREATE TABLE IF NOT EXISTS hub_event_receipts_v2 (
    space_id TEXT NOT NULL,
    sender_device_id TEXT NOT NULL,
    sender_seq INTEGER NOT NULL,
    key_epoch INTEGER NOT NULL,
    event_id TEXT NOT NULL,
    envelope_sha256 TEXT NOT NULL,
    sync_key TEXT NOT NULL,
    source_revision TEXT NOT NULL,
    hub_seq INTEGER NOT NULL,
    committed_at TEXT NOT NULL,
    PRIMARY KEY(space_id, sender_device_id, sender_seq),
    UNIQUE(space_id, event_id)
);
CREATE TABLE IF NOT EXISTS hub_apply_acks_v2 (
    space_id TEXT NOT NULL,
    hub_seq INTEGER NOT NULL,
    peer_device_id TEXT NOT NULL,
    event_id TEXT NOT NULL,
    sender_device_id TEXT NOT NULL,
    sender_seq INTEGER NOT NULL,
    sync_key TEXT NOT NULL,
    source_revision TEXT NOT NULL,
    committed_at TEXT NOT NULL,
    PRIMARY KEY(space_id, hub_seq, peer_device_id)
);
CREATE TABLE IF NOT EXISTS hub_devices_v2 (
    space_id TEXT NOT NULL,
    device_id TEXT NOT NULL,
    device_name TEXT NOT NULL DEFAULT '',
    platform TEXT NOT NULL DEFAULT '',
    app_version TEXT NOT NULL DEFAULT '',
    key_epoch INTEGER NOT NULL,
    last_seen_at TEXT NOT NULL,
    revoked_at TEXT,
    PRIMARY KEY(space_id, device_id)
);
CREATE TABLE IF NOT EXISTS hub_blobs_v2 (
    space_id TEXT NOT NULL,
    blob_id TEXT NOT NULL,
    key_epoch INTEGER NOT NULL,
    chunk_count INTEGER NOT NULL CHECK(chunk_count >= 1),
    ciphertext_total_bytes INTEGER NOT NULL DEFAULT 0 CHECK(ciphertext_total_bytes >= 0),
    manifest_sha256 TEXT,
    frozen INTEGER NOT NULL DEFAULT 0 CHECK(frozen IN (0,1)),
    created_at TEXT NOT NULL,
    last_access_at TEXT NOT NULL,
    PRIMARY KEY(space_id, blob_id)
);
CREATE INDEX IF NOT EXISTS idx_hub_blobs_v2_lru ON hub_blobs_v2(last_access_at);
CREATE TABLE IF NOT EXISTS hub_blob_chunks_v2 (
    space_id TEXT NOT NULL,
    blob_id TEXT NOT NULL,
    chunk_index INTEGER NOT NULL CHECK(chunk_index >= 0),
    chunk_length INTEGER NOT NULL CHECK(chunk_length > 0),
    chunk_sha256 TEXT NOT NULL,
    verified_at TEXT NOT NULL,
    PRIMARY KEY(space_id, blob_id, chunk_index),
    FOREIGN KEY(space_id, blob_id) REFERENCES hub_blobs_v2(space_id, blob_id) ON DELETE CASCADE
);
CREATE TABLE IF NOT EXISTS hub_app_icons_v2 (
    space_id TEXT NOT NULL,
    icon_hash TEXT NOT NULL,
    ciphertext_sha256 TEXT NOT NULL,
    byte_length INTEGER NOT NULL CHECK(byte_length > 0),
    created_at TEXT NOT NULL,
    last_access_at TEXT NOT NULL,
    PRIMARY KEY(space_id, icon_hash)
);
CREATE TABLE IF NOT EXISTS hub_upload_reservations_v2 (
    reservation_id TEXT PRIMARY KEY,
    resource_kind TEXT NOT NULL CHECK(resource_kind IN ('chunk','icon')),
    space_id TEXT NOT NULL,
    resource_id TEXT NOT NULL,
    chunk_index INTEGER NOT NULL,
    expected_bytes INTEGER NOT NULL CHECK(expected_bytes > 0),
    expected_sha256 TEXT NOT NULL,
    temp_path TEXT NOT NULL,
    final_path TEXT NOT NULL,
    state TEXT NOT NULL CHECK(state IN ('reserved','verified')),
    created_at TEXT NOT NULL,
    updated_at TEXT NOT NULL,
    UNIQUE(resource_kind,space_id,resource_id,chunk_index)
);
CREATE TABLE IF NOT EXISTS hub_trash_v2 (
    trash_path TEXT PRIMARY KEY,
    space_id TEXT NOT NULL,
    blob_id TEXT NOT NULL,
    byte_length INTEGER NOT NULL CHECK(byte_length >= 0),
    created_at TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS hub_space_file_ops_v2 (
    space_id TEXT PRIMARY KEY,
    operation TEXT NOT NULL,
    started_at TEXT NOT NULL
);
`
	if _, err := s.db.Exec(ddl); err != nil {
		return fmt.Errorf("migrate suite v2 store: %w", err)
	}
	return nil
}

func NowText() string { return time.Now().UTC().Format("2006-01-02T15:04:05.000Z") }

func (s *Store) EnsureSpaceEpoch(ctx context.Context, spaceID string, epoch int, allowConfiguredAdvance bool) error {
	now := NowText()
	result, err := s.db.ExecContext(ctx, `INSERT INTO hub_space_meta_v2(space_id,key_epoch,latest_seq,min_available_seq,updated_at)
		VALUES(?,?,0,0,?) ON CONFLICT(space_id) DO NOTHING`, spaceID, epoch, now)
	if err != nil {
		return err
	}
	if affected, err := result.RowsAffected(); err != nil {
		return err
	} else if affected == 1 {
		return nil
	}
	var current int
	if err := s.db.QueryRowContext(ctx, `SELECT key_epoch FROM hub_space_meta_v2 WHERE space_id=?`, spaceID).Scan(&current); err != nil {
		return err
	}
	if current != epoch {
		if allowConfiguredAdvance && epoch > current {
			result, err := s.db.ExecContext(ctx, `UPDATE hub_space_meta_v2 SET key_epoch=?,updated_at=? WHERE space_id=? AND key_epoch=?`, epoch, NowText(), spaceID, current)
			if err != nil {
				return err
			}
			if affected, err := result.RowsAffected(); err != nil {
				return err
			} else if affected == 1 {
				return nil
			}
		}
		return ErrKeyEpochMismatch
	}
	return nil
}

func (s *Store) SequenceRange(ctx context.Context, spaceID string) (int64, int64, error) {
	var latest, minimum int64
	err := s.db.QueryRowContext(ctx, `SELECT latest_seq,min_available_seq FROM hub_space_meta_v2 WHERE space_id=?`, spaceID).Scan(&latest, &minimum)
	if errors.Is(err, sql.ErrNoRows) {
		return 0, 0, nil
	}
	return latest, minimum, err
}

func (s *Store) StorageStats(ctx context.Context, spaceID string) (HubStats, error) {
	var stats HubStats
	if err := s.db.QueryRowContext(ctx, `SELECT COUNT(*),COALESCE(MIN(committed_at),'') FROM hub_events_v2 WHERE space_id=?`, spaceID).Scan(&stats.EventCount, &stats.OldestEvent); err != nil {
		return HubStats{}, err
	}
	if err := s.db.QueryRowContext(ctx, `SELECT COUNT(*),COALESCE(SUM(CASE WHEN frozen=0 THEN 1 ELSE 0 END),0),COALESCE(SUM(CASE WHEN frozen=1 THEN 1 ELSE 0 END),0) FROM hub_blobs_v2 WHERE space_id=?`, spaceID).Scan(&stats.BlobCount, &stats.StagingBlobs, &stats.FrozenBlobs); err != nil {
		return HubStats{}, err
	}
	if err := s.db.QueryRowContext(ctx, `SELECT
		COALESCE((SELECT SUM(chunk_length) FROM hub_blob_chunks_v2 WHERE space_id=?),0)+
		COALESCE((SELECT SUM(byte_length) FROM hub_app_icons_v2 WHERE space_id=?),0)+
		COALESCE((SELECT SUM(expected_bytes) FROM hub_upload_reservations_v2 WHERE space_id=?),0)+
		COALESCE((SELECT SUM(t.byte_length) FROM hub_trash_v2 t
			WHERE t.space_id=? AND NOT EXISTS (
				SELECT 1 FROM hub_blobs_v2 b WHERE b.space_id=t.space_id AND b.blob_id=t.blob_id
			)),0)`, spaceID, spaceID, spaceID, spaceID).Scan(&stats.UsedBytes); err != nil {
		return HubStats{}, err
	}
	return stats, nil
}

func (s *Store) totalUsedBytesLocked(ctx context.Context) (int64, error) {
	var used int64
	if err := s.db.QueryRowContext(ctx, `SELECT
		COALESCE((SELECT SUM(chunk_length) FROM hub_blob_chunks_v2),0)+
		COALESCE((SELECT SUM(byte_length) FROM hub_app_icons_v2),0)+
		COALESCE((SELECT SUM(expected_bytes) FROM hub_upload_reservations_v2),0)+
		COALESCE((SELECT SUM(t.byte_length) FROM hub_trash_v2 t
			WHERE NOT EXISTS (
				SELECT 1 FROM hub_blobs_v2 b WHERE b.space_id=t.space_id AND b.blob_id=t.blob_id
			)),0)`).Scan(&used); err != nil {
		return 0, err
	}
	return used, nil
}

// advanceMinAvailableTx advances the persisted pruned-through boundary. Events
// at or below this boundary may remain for cloud-record management, but are no
// longer part of cursor backfill. This deliberately sacrifices an older prefix
// when a hole is created, so clients never wait forever for a deleted sequence.
func (s *Store) advanceMinAvailableTx(ctx context.Context, tx *sql.Tx, spaceID string, deletedThrough int64) (int64, error) {
	var latest, current int64
	if err := tx.QueryRowContext(ctx, `SELECT latest_seq,min_available_seq FROM hub_space_meta_v2 WHERE space_id=?`, spaceID).Scan(&latest, &current); err != nil {
		return 0, err
	}
	if deletedThrough > latest {
		deletedThrough = latest
	}
	next := current
	if deletedThrough > next {
		next = deletedThrough
	}
	if _, err := tx.ExecContext(ctx, `UPDATE hub_space_meta_v2 SET min_available_seq=?,updated_at=? WHERE space_id=?`, next, NowText(), spaceID); err != nil {
		return 0, err
	}
	return next, nil
}

func CompressRanges(indices []int) string {
	if len(indices) == 0 {
		return ""
	}
	sort.Ints(indices)
	parts := make([]string, 0)
	start, previous := indices[0], indices[0]
	for _, value := range indices[1:] {
		if value == previous {
			continue
		}
		if value == previous+1 {
			previous = value
			continue
		}
		parts = append(parts, formatRange(start, previous))
		start, previous = value, value
	}
	return strings.Join(append(parts, formatRange(start, previous)), ",")
}

func formatRange(start, end int) string {
	if start == end {
		return strconv.Itoa(start)
	}
	return fmt.Sprintf("%d-%d", start, end)
}

func safeSegment(value string) string {
	for _, char := range value {
		if !((char >= 'a' && char <= 'z') || (char >= '0' && char <= '9') || char == '-') {
			return "invalid"
		}
	}
	if value == "" {
		return "invalid"
	}
	return value
}
