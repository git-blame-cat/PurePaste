package store

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"hash/fnv"
	"net/url"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"

	_ "modernc.org/sqlite"
)

const ProtocolVersion = 3

var (
	ErrDeviceRevoked    = errors.New("device is revoked")
	ErrKeyEpochMismatch = errors.New("key epoch mismatch")
	ErrBlobNotFound     = errors.New("blob not found")
	ErrBlobNotFrozen    = errors.New("blob is not frozen")
	ErrBlobFrozen       = errors.New("blob is frozen")
	ErrBlobBusy         = errors.New("blob has an active transfer")
	ErrChunkConflict    = errors.New("chunk conflicts with verified chunk")
	ErrChunkLength      = errors.New("chunk length mismatch")
	ErrChunkSHA256      = errors.New("chunk sha256 mismatch")
	ErrQuotaExceeded    = errors.New("storage quota exceeded")
	ErrManifestMismatch = errors.New("blob manifest mismatch")
	ErrCutoverConflict  = errors.New("epoch cutover conflict")
)

// WirePushItem 表示客户端通过 POST /v3/sync 推送的一条加密状态快照。
type WirePushItem struct {
	ItemKey         string   `json:"item_key"`
	EntityKind      string   `json:"entity_kind"`
	KeyEpoch        int      `json:"key_epoch"`
	ExpectedHubRev  int64    `json:"expected_hub_rev"`
	Deleted         bool     `json:"deleted"`
	Protected       bool     `json:"protected"`
	BlobIDs         []string `json:"blob_ids"`
	RequiredBlobIDs []string `json:"required_blob_ids"`
	Envelope        string   `json:"envelope"`
	EnvelopeSHA256  string   `json:"envelope_sha256"`
}

// WireSyncItem 表示服务端返回给客户端的一条权威加密状态快照。
type WireSyncItem struct {
	Seq              int64    `json:"seq"`
	ItemKey          string   `json:"item_key"`
	EntityKind       string   `json:"entity_kind"`
	KeyEpoch         int      `json:"key_epoch"`
	HubRev           int64    `json:"hub_rev"`
	Deleted          bool     `json:"deleted"`
	Protected        bool     `json:"protected"`
	BlobIDs          []string `json:"blob_ids"`
	RequiredBlobIDs  []string `json:"required_blob_ids"`
	AvailableBlobIDs []string `json:"available_blob_ids"`
	Envelope         string   `json:"envelope"`
	EnvelopeSHA256   string   `json:"envelope_sha256"`
	UpdatedAt        string   `json:"updated_at"`
}

type SyncAccepted struct {
	ItemKey          string   `json:"item_key"`
	HubRev           int64    `json:"hub_rev"`
	Seq              int64    `json:"seq"`
	AvailableBlobIDs []string `json:"available_blob_ids"`
}

type SyncConflict struct {
	ItemKey string       `json:"item_key"`
	Current WireSyncItem `json:"current"`
}

type SyncRejected struct {
	ItemKey string `json:"item_key"`
	Code    string `json:"code"`
	Message string `json:"message"`
}

type RemovedDeviceRecord struct {
	DeviceID      string `json:"device_id"`
	TLSSPKISHA256 string `json:"tls_spki_sha256,omitempty"`
	RemovedAtMs   int64  `json:"removed_at_ms"`
	RestoredAtMs  *int64 `json:"restored_at_ms"`
}

type PullRequest struct {
	AfterSeq  int64  `json:"after_seq"`
	BeforeSeq *int64 `json:"before_seq"`
	Limit     int    `json:"limit"`
}

type SpaceMeta struct {
	SpaceID              string
	KeyEpoch             int
	LatestSeq            int64
	PrunedThroughSeq     int64
	SpaceResetGeneration int64
	LatestRemovedAtMs    int64
	LastRotationID       string
}

type Device struct {
	DeviceID      string `json:"device_id"`
	DeviceName    string `json:"device_name"`
	Platform      string `json:"platform"`
	AppVersion    string `json:"app_version"`
	TLSSPKISHA256 string `json:"tls_spki_sha256,omitempty"`
	LastSeenAt    string `json:"last_seen_at"`
	RemovedAtMs   int64  `json:"removed_at_ms"`
	RestoredAtMs  *int64 `json:"restored_at_ms"`
}

type HubStats struct {
	UsedBytes            int64  `json:"used_bytes"`
	ItemCount            int64  `json:"item_count"`
	BlobCount            int64  `json:"blob_count"`
	OldestItemAt         string `json:"oldest_item_at,omitempty"`
	LatestSeq            int64  `json:"latest_seq"`
	PrunedThroughSeq     int64  `json:"pruned_through_seq"`
	SpaceResetGeneration int64  `json:"space_reset_generation"`
}

type SpaceChangeNotification struct {
	SpaceID              string
	ExcludeDeviceID      string
	SpaceResetGeneration int64
	CursorFromSeq        int64
	LatestSeq            int64
	PrunedThroughSeq     int64
	LatestRemovedAtMs    int64
	Items                []WireSyncItem
}

type refRWMutex struct {
	mu   sync.RWMutex
	refs int
}

type Store struct {
	db      *sql.DB
	dataDir string

	epochMu     sync.Mutex
	spaceEpochs map[string]int

	touchMu   sync.Mutex
	lastTouch map[string]time.Time

	quotaMu        sync.Mutex
	reservedBytes  int64
	activeUploads  map[string]int
	clearingSpaces map[string]bool
	leases         map[string]int

	blobLockMu sync.Mutex
	blobLocks  map[string]*refRWMutex
	itemShards [64]sync.Mutex
}

func Open(dataDir string) (*Store, error) {
	absDir, err := filepath.Abs(dataDir)
	if err != nil {
		return nil, fmt.Errorf("resolve data directory: %w", err)
	}
	for _, sub := range []string{"", "blobs-v3"} {
		if err := os.MkdirAll(filepath.Join(absDir, sub), 0o700); err != nil {
			return nil, fmt.Errorf("create data directory: %w", err)
		}
	}
	dsn := (&url.URL{
		Scheme:   "file",
		Path:     filepath.Join(absDir, "hub.db"),
		RawQuery: "_pragma=journal_mode(WAL)&_pragma=busy_timeout(5000)&_pragma=synchronous(NORMAL)&_pragma=foreign_keys(1)",
	}).String()
	db, err := sql.Open("sqlite", dsn)
	if err != nil {
		return nil, fmt.Errorf("open sqlite: %w", err)
	}
	db.SetMaxOpenConns(1)

	s := &Store{
		db:             db,
		dataDir:        absDir,
		spaceEpochs:    make(map[string]int),
		lastTouch:      make(map[string]time.Time),
		activeUploads:  make(map[string]int),
		clearingSpaces: make(map[string]bool),
		leases:         make(map[string]int),
		blobLocks:      make(map[string]*refRWMutex),
	}
	if err := s.migrate(); err != nil {
		return nil, errors.Join(err, db.Close())
	}
	s.cleanOrphanFiles()
	return s, nil
}

func (s *Store) Close() error { return s.db.Close() }

func (s *Store) migrate() error {
	const ddl = `
CREATE TABLE IF NOT EXISTS hub_space_meta_v3 (
    space_id               TEXT PRIMARY KEY,
    key_epoch              INTEGER NOT NULL CHECK(key_epoch >= 1),
    latest_seq             INTEGER NOT NULL DEFAULT 0 CHECK(latest_seq >= 0),
    pruned_through_seq     INTEGER NOT NULL DEFAULT 0 CHECK(pruned_through_seq >= 0),
    space_reset_generation INTEGER NOT NULL DEFAULT 0 CHECK(space_reset_generation >= 0),
    latest_removed_at_ms   INTEGER NOT NULL DEFAULT 0 CHECK(latest_removed_at_ms >= 0),
    last_rotation_id       TEXT NOT NULL DEFAULT '',
    updated_at             TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS hub_items_v3 (
    space_id               TEXT NOT NULL,
    item_key               TEXT NOT NULL,
    seq                    INTEGER NOT NULL CHECK(seq >= 1),
    entity_kind            TEXT NOT NULL CHECK(entity_kind IN ('item', 'group', 'space', 'member')),
    key_epoch              INTEGER NOT NULL CHECK(key_epoch >= 1),
    hub_rev                INTEGER NOT NULL CHECK(hub_rev >= 1),
    deleted                INTEGER NOT NULL DEFAULT 0 CHECK(deleted IN (0, 1)),
    protected              INTEGER NOT NULL DEFAULT 0 CHECK(protected IN (0, 1)),
    blob_ids_json          TEXT NOT NULL DEFAULT '[]',
    required_blob_ids_json TEXT NOT NULL DEFAULT '[]',
    envelope               TEXT NOT NULL,
    envelope_sha256        TEXT NOT NULL,
    updated_at             TEXT NOT NULL,
    PRIMARY KEY(space_id, item_key)
);
CREATE INDEX IF NOT EXISTS idx_hub_items_v3_space_seq
    ON hub_items_v3(space_id, key_epoch, seq DESC);
CREATE INDEX IF NOT EXISTS idx_hub_items_v3_records
    ON hub_items_v3(space_id, key_epoch, entity_kind, deleted, seq DESC);
CREATE INDEX IF NOT EXISTS idx_hub_items_v3_evict
    ON hub_items_v3(space_id, protected, deleted DESC, updated_at ASC);

CREATE TABLE IF NOT EXISTS hub_item_blob_refs_v3 (
    space_id  TEXT NOT NULL,
    key_epoch INTEGER NOT NULL CHECK(key_epoch >= 1),
    blob_id   TEXT NOT NULL,
    item_key  TEXT NOT NULL,
    PRIMARY KEY(space_id, key_epoch, blob_id, item_key),
    FOREIGN KEY(space_id, item_key) REFERENCES hub_items_v3(space_id, item_key) ON DELETE CASCADE
);
CREATE INDEX IF NOT EXISTS idx_hub_item_blob_refs_v3_lookup
    ON hub_item_blob_refs_v3(space_id, key_epoch, blob_id);

CREATE TABLE IF NOT EXISTS hub_devices_v3 (
    space_id        TEXT NOT NULL,
    device_id       TEXT NOT NULL,
    device_name     TEXT NOT NULL DEFAULT '',
    platform        TEXT NOT NULL DEFAULT '',
    app_version     TEXT NOT NULL DEFAULT '',
    tls_spki_sha256 TEXT NOT NULL DEFAULT '',
    key_epoch       INTEGER NOT NULL DEFAULT 1,
    last_seen_at    TEXT NOT NULL,
    removed_at_ms   INTEGER NOT NULL DEFAULT 0 CHECK(removed_at_ms >= 0),
    restored_at_ms  INTEGER,
    PRIMARY KEY(space_id, device_id)
);

CREATE TABLE IF NOT EXISTS hub_blobs_v3 (
    space_id               TEXT NOT NULL,
    key_epoch              INTEGER NOT NULL CHECK(key_epoch >= 1),
    blob_id                TEXT NOT NULL,
    chunk_count            INTEGER NOT NULL CHECK(chunk_count >= 1),
    ciphertext_total_bytes INTEGER NOT NULL DEFAULT 0 CHECK(ciphertext_total_bytes >= 0),
    manifest_sha256        TEXT,
    frozen                 INTEGER NOT NULL DEFAULT 0 CHECK(frozen IN (0, 1)),
    created_at             TEXT NOT NULL,
    last_access_at         TEXT NOT NULL,
    PRIMARY KEY(space_id, key_epoch, blob_id)
);
CREATE INDEX IF NOT EXISTS idx_hub_blobs_v3_lru
    ON hub_blobs_v3(last_access_at);

CREATE TABLE IF NOT EXISTS hub_blob_chunks_v3 (
    space_id     TEXT NOT NULL,
    key_epoch    INTEGER NOT NULL CHECK(key_epoch >= 1),
    blob_id      TEXT NOT NULL,
    chunk_index  INTEGER NOT NULL CHECK(chunk_index >= 0),
    chunk_length INTEGER NOT NULL CHECK(chunk_length > 0),
    chunk_sha256 TEXT NOT NULL,
    verified_at  TEXT NOT NULL,
    PRIMARY KEY(space_id, key_epoch, blob_id, chunk_index),
    FOREIGN KEY(space_id, key_epoch, blob_id) REFERENCES hub_blobs_v3(space_id, key_epoch, blob_id) ON DELETE CASCADE
);
`
	if _, err := s.db.Exec(ddl); err != nil {
		return fmt.Errorf("migrate suite v3 store: %w", err)
	}
	// 既有库平滑补齐 last_rotation_id 列（幂等忽略已存在错误）
	if _, err := s.db.Exec(`ALTER TABLE hub_space_meta_v3 ADD COLUMN last_rotation_id TEXT NOT NULL DEFAULT ''`); err != nil &&
		!strings.Contains(strings.ToLower(err.Error()), "duplicate column") {
		return fmt.Errorf("migrate hub_space_meta_v3.last_rotation_id: %w", err)
	}
	// 既有库若 hub_items_v3 尚未放行 'member'，在关闭外键级联状态下原子重建放行 ('item', 'group', 'space', 'member')
	if err := s.migrateHubItemsEntityKind(); err != nil {
		return err
	}
	return nil
}

func (s *Store) migrateHubItemsEntityKind() error {
	var tableSQL string
	if err := s.db.QueryRow(`SELECT COALESCE(sql, '') FROM sqlite_master WHERE type='table' AND name='hub_items_v3'`).Scan(&tableSQL); err != nil {
		return fmt.Errorf("inspect hub_items_v3 schema: %w", err)
	}
	if strings.Contains(tableSQL, "'member'") {
		return nil
	}
	conn, err := s.db.Conn(context.Background())
	if err != nil {
		return fmt.Errorf("acquire migration conn: %w", err)
	}
	defer conn.Close()
	if _, err := conn.ExecContext(context.Background(), `PRAGMA foreign_keys = OFF`); err != nil {
		return fmt.Errorf("disable foreign_keys for hub_items_v3 migration: %w", err)
	}
	defer conn.ExecContext(context.Background(), `PRAGMA foreign_keys = ON`)

	tx, err := conn.BeginTx(context.Background(), nil)
	if err != nil {
		return fmt.Errorf("begin hub_items_v3 migration: %w", err)
	}
	defer tx.Rollback()

	stmts := []string{
		`CREATE TABLE hub_items_v3_new (
			space_id               TEXT NOT NULL,
			item_key               TEXT NOT NULL,
			seq                    INTEGER NOT NULL CHECK(seq >= 1),
			entity_kind            TEXT NOT NULL CHECK(entity_kind IN ('item', 'group', 'space', 'member')),
			key_epoch              INTEGER NOT NULL CHECK(key_epoch >= 1),
			hub_rev                INTEGER NOT NULL CHECK(hub_rev >= 1),
			deleted                INTEGER NOT NULL DEFAULT 0 CHECK(deleted IN (0, 1)),
			protected              INTEGER NOT NULL DEFAULT 0 CHECK(protected IN (0, 1)),
			blob_ids_json          TEXT NOT NULL DEFAULT '[]',
			required_blob_ids_json TEXT NOT NULL DEFAULT '[]',
			envelope               TEXT NOT NULL,
			envelope_sha256        TEXT NOT NULL,
			updated_at             TEXT NOT NULL,
			PRIMARY KEY(space_id, item_key)
		)`,
		`INSERT INTO hub_items_v3_new(
			space_id,item_key,seq,entity_kind,key_epoch,hub_rev,deleted,protected,
			blob_ids_json,required_blob_ids_json,envelope,envelope_sha256,updated_at
		 ) SELECT
			space_id,item_key,seq,entity_kind,key_epoch,hub_rev,deleted,protected,
			blob_ids_json,required_blob_ids_json,envelope,envelope_sha256,updated_at
		 FROM hub_items_v3`,
		`DROP TABLE hub_items_v3`,
		`ALTER TABLE hub_items_v3_new RENAME TO hub_items_v3`,
		`CREATE INDEX IF NOT EXISTS idx_hub_items_v3_space_seq ON hub_items_v3(space_id, key_epoch, seq DESC)`,
		`CREATE INDEX IF NOT EXISTS idx_hub_items_v3_records ON hub_items_v3(space_id, key_epoch, entity_kind, deleted, seq DESC)`,
		`CREATE INDEX IF NOT EXISTS idx_hub_items_v3_evict ON hub_items_v3(space_id, protected, deleted DESC, updated_at ASC)`,
	}
	for _, stmt := range stmts {
		if _, err := tx.ExecContext(context.Background(), stmt); err != nil {
			return fmt.Errorf("migrate hub_items_v3 to support space entity: %w", err)
		}
	}
	if err := tx.Commit(); err != nil {
		return fmt.Errorf("commit hub_items_v3 migration: %w", err)
	}
	return nil
}

func NowText() string { return time.Now().UTC().Format("2006-01-02T15:04:05.000Z") }
func NowMs() int64    { return time.Now().UTC().UnixMilli() }

// EnsureSpaceEpoch 校验空间当前 key_epoch；仅对尚未初始化的新空间按首次请求 epoch 建行。
// 轮换 epoch 必须走显式 EpochCutover，严禁默默放行过期或跳代请求。
func (s *Store) EnsureSpaceEpoch(ctx context.Context, spaceID string, epoch int) (int, error) {
	s.epochMu.Lock()
	if current, ok := s.spaceEpochs[spaceID]; ok {
		s.epochMu.Unlock()
		if current == epoch {
			return current, nil
		}
		return current, ErrKeyEpochMismatch
	}
	s.epochMu.Unlock()

	now := NowText()
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return 0, err
	}
	defer tx.Rollback()

	var current int
	err = tx.QueryRowContext(ctx, `SELECT key_epoch FROM hub_space_meta_v3 WHERE space_id=?`, spaceID).Scan(&current)
	if errors.Is(err, sql.ErrNoRows) {
		if _, err := tx.ExecContext(ctx,
			`INSERT INTO hub_space_meta_v3(space_id,key_epoch,latest_seq,pruned_through_seq,space_reset_generation,latest_removed_at_ms,updated_at)
			 VALUES(?,?,0,0,0,0,?)`, spaceID, epoch, now); err != nil {
			return 0, err
		}
		current = epoch
	} else if err != nil {
		return 0, err
	} else if current != epoch {
		s.epochMu.Lock()
		s.spaceEpochs[spaceID] = current
		s.epochMu.Unlock()
		return current, ErrKeyEpochMismatch
	}

	if err := tx.Commit(); err != nil {
		return 0, err
	}
	s.epochMu.Lock()
	s.spaceEpochs[spaceID] = current
	s.epochMu.Unlock()
	return current, nil
}

func (s *Store) SpaceMeta(ctx context.Context, spaceID string) (SpaceMeta, error) {
	meta := SpaceMeta{SpaceID: spaceID}
	err := s.db.QueryRowContext(ctx,
		`SELECT key_epoch,latest_seq,pruned_through_seq,space_reset_generation,latest_removed_at_ms,COALESCE(last_rotation_id,'')
		 FROM hub_space_meta_v3 WHERE space_id=?`, spaceID).
		Scan(&meta.KeyEpoch, &meta.LatestSeq, &meta.PrunedThroughSeq, &meta.SpaceResetGeneration, &meta.LatestRemovedAtMs, &meta.LastRotationID)
	if errors.Is(err, sql.ErrNoRows) {
		return meta, nil
	}
	return meta, err
}

func (s *Store) StorageStats(ctx context.Context, spaceID string) (HubStats, error) {
	tx, err := s.db.BeginTx(ctx, &sql.TxOptions{ReadOnly: true})
	if err != nil {
		return HubStats{}, err
	}
	defer tx.Rollback()

	var stats HubStats
	var keyEpoch int
	err = tx.QueryRowContext(ctx,
		`SELECT key_epoch,latest_seq,pruned_through_seq,space_reset_generation
		 FROM hub_space_meta_v3 WHERE space_id=?`, spaceID).
		Scan(&keyEpoch, &stats.LatestSeq, &stats.PrunedThroughSeq, &stats.SpaceResetGeneration)
	if errors.Is(err, sql.ErrNoRows) {
		return stats, nil
	}
	if err != nil {
		return HubStats{}, err
	}
	// 配额条数仅统计存活且未删除的剪贴板项（entity_kind='item' AND deleted=0）
	if err := tx.QueryRowContext(ctx,
		`SELECT COUNT(*), COALESCE(MIN(updated_at),'') FROM hub_items_v3
		 WHERE space_id=? AND key_epoch=? AND entity_kind='item' AND deleted=0`, spaceID, keyEpoch).
		Scan(&stats.ItemCount, &stats.OldestItemAt); err != nil {
		return HubStats{}, err
	}
	if err := tx.QueryRowContext(ctx,
		`SELECT COUNT(*) FROM hub_blobs_v3 WHERE space_id=? AND key_epoch=? AND frozen=1`, spaceID, keyEpoch).
		Scan(&stats.BlobCount); err != nil {
		return HubStats{}, err
	}
	if err := tx.QueryRowContext(ctx,
		`SELECT
			COALESCE((SELECT SUM(chunk_length) FROM hub_blob_chunks_v3 WHERE space_id=? AND key_epoch=?), 0) +
			COALESCE((SELECT SUM(length(envelope)) FROM hub_items_v3 WHERE space_id=? AND key_epoch=?), 0)`,
		spaceID, keyEpoch, spaceID, keyEpoch).
		Scan(&stats.UsedBytes); err != nil {
		return HubStats{}, err
	}
	return stats, nil
}

func (s *Store) totalUsedBytesLocked(ctx context.Context) (int64, error) {
	var persisted int64
	if err := s.db.QueryRowContext(ctx,
		`SELECT
			COALESCE((SELECT SUM(chunk_length) FROM hub_blob_chunks_v3), 0) +
			COALESCE((SELECT SUM(length(envelope)) FROM hub_items_v3), 0)`).Scan(&persisted); err != nil {
		return 0, err
	}
	return persisted + s.reservedBytes, nil
}

// recomputeSafePrunedSeqTx 严格遵守前缀安全不变式：
// pruned_through_seq 严禁超过 MIN(存活 hub_items_v3.seq) - 1（空表时推进至 latest_seq）。
func (s *Store) recomputeSafePrunedSeqTx(ctx context.Context, tx *sql.Tx, spaceID string) (int64, error) {
	var latest, currentPruned int64
	if err := tx.QueryRowContext(ctx, `SELECT latest_seq,pruned_through_seq FROM hub_space_meta_v3 WHERE space_id=?`, spaceID).
		Scan(&latest, &currentPruned); err != nil {
		return 0, err
	}
	var minSeq sql.NullInt64
	if err := tx.QueryRowContext(ctx, `SELECT MIN(seq) FROM hub_items_v3 WHERE space_id=?`, spaceID).Scan(&minSeq); err != nil {
		return 0, err
	}
	safeFloor := latest
	if minSeq.Valid {
		if minSeq.Int64 > 0 {
			safeFloor = minSeq.Int64 - 1
		} else {
			safeFloor = 0
		}
	}
	if safeFloor > latest {
		safeFloor = latest
	}
	next := max(currentPruned, safeFloor)
	if next != currentPruned {
		if _, err := tx.ExecContext(ctx, `UPDATE hub_space_meta_v3 SET pruned_through_seq=?,updated_at=? WHERE space_id=?`, next, NowText(), spaceID); err != nil {
			return 0, err
		}
	}
	return next, nil
}

// --- Zero-leak locking & lease helpers ---

func (s *Store) borrowBlobLock(spaceID string, epoch int, blobID string) (*refRWMutex, func()) {
	key := spaceID + ":" + strconv.Itoa(epoch) + ":" + blobID
	s.blobLockMu.Lock()
	entry := s.blobLocks[key]
	if entry == nil {
		entry = &refRWMutex{}
		s.blobLocks[key] = entry
	}
	entry.refs++
	s.blobLockMu.Unlock()
	released := false
	return entry, func() {
		s.blobLockMu.Lock()
		if !released {
			released = true
			entry.refs--
			if entry.refs == 0 {
				delete(s.blobLocks, key)
			}
		}
		s.blobLockMu.Unlock()
	}
}

func (s *Store) shardLock(key string) *sync.Mutex {
	h := fnv.New32a()
	_, _ = h.Write([]byte(key))
	return &s.itemShards[h.Sum32()%uint32(len(s.itemShards))]
}

func (s *Store) leaseKey(spaceID string, epoch int, blobID string) string {
	return spaceID + ":" + strconv.Itoa(epoch) + ":" + blobID
}

func (s *Store) acquireLease(spaceID string, epoch int, blobID string) func() {
	key := s.leaseKey(spaceID, epoch, blobID)
	s.quotaMu.Lock()
	s.leases[key]++
	s.quotaMu.Unlock()
	released := false
	return func() {
		s.quotaMu.Lock()
		if !released {
			released = true
			if s.leases[key] <= 1 {
				delete(s.leases, key)
			} else {
				s.leases[key]--
			}
		}
		s.quotaMu.Unlock()
	}
}

func (s *Store) isLeasedLocked(spaceID string, epoch int, blobID string) bool {
	return s.leases[s.leaseKey(spaceID, epoch, blobID)] > 0
}

func (s *Store) beginSpaceUpload(spaceID string) (func(), error) {
	s.quotaMu.Lock()
	if s.clearingSpaces[spaceID] {
		s.quotaMu.Unlock()
		return nil, ErrBlobBusy
	}
	s.activeUploads[spaceID]++
	s.quotaMu.Unlock()
	released := false
	return func() {
		s.quotaMu.Lock()
		if !released {
			released = true
			if s.activeUploads[spaceID] <= 1 {
				delete(s.activeUploads, spaceID)
			} else {
				s.activeUploads[spaceID]--
			}
		}
		s.quotaMu.Unlock()
	}, nil
}

func (s *Store) beginSpaceClear(spaceID string) (func(), error) {
	s.quotaMu.Lock()
	if s.clearingSpaces[spaceID] || s.activeUploads[spaceID] > 0 {
		s.quotaMu.Unlock()
		return nil, ErrBlobBusy
	}
	prefix := spaceID + ":"
	for key, count := range s.leases {
		if count > 0 && strings.HasPrefix(key, prefix) {
			s.quotaMu.Unlock()
			return nil, ErrBlobBusy
		}
	}
	s.clearingSpaces[spaceID] = true
	s.quotaMu.Unlock()
	released := false
	return func() {
		s.quotaMu.Lock()
		if !released {
			released = true
			delete(s.clearingSpaces, spaceID)
		}
		s.quotaMu.Unlock()
	}, nil
}

func (s *Store) reserveQuota(ctx context.Context, bytesNeeded, maxStorageBytes int64, spaceID string, epoch int, blobID string) (func(), error) {
	if bytesNeeded < 0 {
		return nil, ErrChunkLength
	}
	key := s.leaseKey(spaceID, epoch, blobID)
	s.quotaMu.Lock()
	if maxStorageBytes > 0 {
		used, err := s.totalUsedBytesLocked(ctx)
		if err != nil {
			s.quotaMu.Unlock()
			return nil, err
		}
		if used+bytesNeeded > maxStorageBytes {
			s.quotaMu.Unlock()
			return nil, ErrQuotaExceeded
		}
	}
	s.reservedBytes += bytesNeeded
	s.leases[key]++
	s.quotaMu.Unlock()
	released := false
	return func() {
		s.quotaMu.Lock()
		if !released {
			released = true
			s.reservedBytes -= bytesNeeded
			if s.reservedBytes < 0 {
				s.reservedBytes = 0
			}
			if s.leases[key] <= 1 {
				delete(s.leases, key)
			} else {
				s.leases[key]--
			}
		}
		s.quotaMu.Unlock()
	}, nil
}

func validPathSegment(value string) bool {
	if value == "" || value == "." || value == ".." || strings.ContainsAny(value, `/\`) {
		return false
	}
	for _, r := range value {
		if !((r >= '0' && r <= '9') || (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') || r == '-' || r == '_') {
			return false
		}
	}
	return true
}

func CompressRanges(indices []int) string {
	if len(indices) == 0 {
		return ""
	}
	sorted := append([]int(nil), indices...)
	sort.Ints(sorted)
	var parts []string
	start := sorted[0]
	prev := sorted[0]
	for _, idx := range sorted[1:] {
		if idx == prev {
			continue
		}
		if idx == prev+1 {
			prev = idx
			continue
		}
		parts = append(parts, formatRange(start, prev))
		start = idx
		prev = idx
	}
	parts = append(parts, formatRange(start, prev))
	return strings.Join(parts, ",")
}

func formatRange(start, end int) string {
	if start == end {
		return strconv.Itoa(start)
	}
	return strconv.Itoa(start) + "-" + strconv.Itoa(end)
}

func boolToInt(v bool) int {
	if v {
		return 1
	}
	return 0
}
