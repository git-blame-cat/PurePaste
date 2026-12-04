package store

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"time"

	_ "modernc.org/sqlite"
)

// EventRecord 表示 Hub 持久化的单条加密同步事件。
type EventRecord struct {
	Seq        int64  `json:"seq"`
	SpaceID    string `json:"space_id"`
	SyncKey    string `json:"sync_key"`
	OpType     string `json:"op_type"`
	DeviceID   string `json:"device_id"`
	Envelope   string `json:"envelope"`
	CreatedAt  string `json:"created_at"`
}

// BlobMeta 描述一个分块大文件在 Hub 上的元数据与状态。
type BlobMeta struct {
	SpaceID     string
	BlobID      string
	TotalBytes  int64
	TotalChunks int
	Completed   bool
	LastAccess  time.Time
}

// Store 封装 Hub 的 SQLite 元数据与磁盘密文分块存储。
type Store struct {
	db      *sql.DB
	dataDir string
}

// Open 初始化 Hub 数据目录、SQLite 数据库与表结构。
func Open(dataDir string) (*Store, error) {
	for _, sub := range []string{"", "blobs", "icons"} {
		if err := os.MkdirAll(filepath.Join(dataDir, sub), 0o700); err != nil {
			return nil, fmt.Errorf("create data dir: %w", err)
		}
	}

	dbPath := filepath.Join(dataDir, "hub.db")
	dsn := fmt.Sprintf("file:%s?_pragma=journal_mode(WAL)&_pragma=busy_timeout(5000)&_pragma=synchronous(NORMAL)", dbPath)
	db, err := sql.Open("sqlite", dsn)
	if err != nil {
		return nil, fmt.Errorf("open sqlite: %w", err)
	}
	db.SetMaxOpenConns(1)

	s := &Store{db: db, dataDir: dataDir}
	if err := s.migrate(); err != nil {
		_ = db.Close()
		return nil, err
	}
	return s, nil
}

func (s *Store) Close() error {
	return s.db.Close()
}

func (s *Store) migrate() error {
	const ddl = `
CREATE TABLE IF NOT EXISTS events (
    seq         INTEGER PRIMARY KEY AUTOINCREMENT,
    space_id    TEXT NOT NULL,
    event_id    TEXT NOT NULL,
    sync_key    TEXT NOT NULL,
    op_type     TEXT NOT NULL,
    device_id   TEXT NOT NULL,
    envelope    TEXT NOT NULL,
    created_at  TEXT NOT NULL,
    UNIQUE(space_id, event_id)
);
CREATE INDEX IF NOT EXISTS idx_events_space_seq ON events(space_id, seq);

CREATE TABLE IF NOT EXISTS blobs (
    space_id       TEXT NOT NULL,
    blob_id        TEXT NOT NULL,
    total_bytes    INTEGER NOT NULL DEFAULT 0,
    total_chunks   INTEGER NOT NULL DEFAULT 0,
    completed      INTEGER NOT NULL DEFAULT 0,
    created_at     TEXT NOT NULL,
    last_access_at TEXT NOT NULL,
    PRIMARY KEY(space_id, blob_id)
);
CREATE INDEX IF NOT EXISTS idx_blobs_lru ON blobs(completed, last_access_at);

CREATE TABLE IF NOT EXISTS space_meta (
    space_id          TEXT PRIMARY KEY,
    min_available_seq INTEGER NOT NULL DEFAULT 0,
    updated_at        TEXT NOT NULL
);
`
	_, err := s.db.Exec(ddl)
	return err
}

// AppendEvent 幂等追加一条加密事件，返回该空间单调递增的全局序号。
func (s *Store) AppendEvent(ctx context.Context, spaceID, eventID, syncKey, opType, deviceID, envelope string) (EventRecord, bool, error) {
	now := time.Now().UTC().Format(time.RFC3339Nano)
	res, err := s.db.ExecContext(ctx,
		`INSERT OR IGNORE INTO events (space_id, event_id, sync_key, op_type, device_id, envelope, created_at)
		 VALUES (?, ?, ?, ?, ?, ?, ?)`,
		spaceID, eventID, syncKey, opType, deviceID, envelope, now,
	)
	if err != nil {
		return EventRecord{}, false, err
	}
	rows, _ := res.RowsAffected()
	if rows > 0 {
		seq, _ := res.LastInsertId()
		return EventRecord{
			Seq:       seq,
			SpaceID:   spaceID,
			SyncKey:   syncKey,
			OpType:    opType,
			DeviceID:  deviceID,
			Envelope:  envelope,
			CreatedAt: now,
		}, true, nil
	}

	var rec EventRecord
	err = s.db.QueryRowContext(ctx,
		`SELECT seq, space_id, sync_key, op_type, device_id, envelope, created_at
		 FROM events WHERE space_id = ? AND event_id = ?`,
		spaceID, eventID,
	).Scan(&rec.Seq, &rec.SpaceID, &rec.SyncKey, &rec.OpType, &rec.DeviceID, &rec.Envelope, &rec.CreatedAt)
	return rec, false, err
}

// SequenceRange 返回空间的最新序号与最小可用序号。
func (s *Store) SequenceRange(ctx context.Context, spaceID string) (latestSeq int64, minAvailableSeq int64, err error) {
	err = s.db.QueryRowContext(ctx, `SELECT COALESCE(MAX(seq), 0) FROM events WHERE space_id = ?`, spaceID).Scan(&latestSeq)
	if err != nil {
		return 0, 0, err
	}
	err = s.db.QueryRowContext(ctx, `SELECT COALESCE(min_available_seq, 0) FROM space_meta WHERE space_id = ?`, spaceID).Scan(&minAvailableSeq)
	if errors.Is(err, sql.ErrNoRows) {
		minAvailableSeq = 0
		err = nil
	}
	return latestSeq, minAvailableSeq, err
}

// ListEventsAfter 按游标分页拉取事件。
func (s *Store) ListEventsAfter(ctx context.Context, spaceID string, afterSeq int64, limit int) ([]EventRecord, int64, bool, int64, error) {
	if limit <= 0 || limit > 200 {
		limit = 100
	}
	_, minAvail, err := s.SequenceRange(ctx, spaceID)
	if err != nil {
		return nil, afterSeq, false, 0, err
	}
	rows, err := s.db.QueryContext(ctx,
		`SELECT seq, space_id, sync_key, op_type, device_id, envelope, created_at
		 FROM events WHERE space_id = ? AND seq > ? ORDER BY seq ASC LIMIT ?`,
		spaceID, afterSeq, limit+1,
	)
	if err != nil {
		return nil, afterSeq, false, minAvail, err
	}
	defer rows.Close()

	items := make([]EventRecord, 0, limit)
	for rows.Next() {
		var rec EventRecord
		if err := rows.Scan(&rec.Seq, &rec.SpaceID, &rec.SyncKey, &rec.OpType, &rec.DeviceID, &rec.Envelope, &rec.CreatedAt); err != nil {
			return nil, afterSeq, false, minAvail, err
		}
		items = append(items, rec)
	}
	hasMore := len(items) > limit
	if hasMore {
		items = items[:limit]
	}
	nextSeq := afterSeq
	if len(items) > 0 {
		nextSeq = items[len(items)-1].Seq
	}
	return items, nextSeq, hasMore, minAvail, rows.Err()
}

func (s *Store) blobDir(spaceID, blobID string) string {
	return filepath.Join(s.dataDir, "blobs", sanitizeSegment(spaceID), sanitizeSegment(blobID))
}

func (s *Store) chunkPath(spaceID, blobID string, index int) string {
	return filepath.Join(s.blobDir(spaceID, blobID), fmt.Sprintf("%06d.chunk", index))
}

// BlobStatus 返回 Blob 是否已完整存在以及已上传的分块区间压缩串（如 "0-15,18"）。
func (s *Store) BlobStatus(ctx context.Context, spaceID, blobID string) (exists bool, completed bool, ranges string, err error) {
	var done int
	err = s.db.QueryRowContext(ctx,
		`SELECT completed FROM blobs WHERE space_id = ? AND blob_id = ?`,
		spaceID, blobID,
	).Scan(&done)
	if err == nil && done == 1 {
		_, _ = s.db.ExecContext(ctx, `UPDATE blobs SET last_access_at = ? WHERE space_id = ? AND blob_id = ?`,
			time.Now().UTC().Format(time.RFC3339Nano), spaceID, blobID)
		return true, true, "", nil
	}
	if err != nil && !errors.Is(err, sql.ErrNoRows) {
		return false, false, "", err
	}

	entries, readErr := os.ReadDir(s.blobDir(spaceID, blobID))
	if errors.Is(readErr, os.ErrNotExist) {
		return false, false, "", nil
	}
	if readErr != nil {
		return false, false, "", readErr
	}
	indices := make([]int, 0, len(entries))
	for _, e := range entries {
		name := e.Name()
		if !strings.HasSuffix(name, ".chunk") {
			continue
		}
		idx, parseErr := strconv.Atoi(strings.TrimSuffix(name, ".chunk"))
		if parseErr == nil && idx >= 0 {
			indices = append(indices, idx)
		}
	}
	if len(indices) == 0 {
		return false, false, "", nil
	}
	return true, false, CompressRanges(indices), nil
}

// PutBlobChunk 流式写入单个加密分块并原子替换落盘。
func (s *Store) PutBlobChunk(ctx context.Context, spaceID, blobID string, index int, r io.Reader, maxBytes int64) (int64, error) {
	dir := s.blobDir(spaceID, blobID)
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return 0, err
	}
	tmpPath := fmt.Sprintf("%s.tmp.%d", s.chunkPath(spaceID, blobID, index), time.Now().UnixNano())
	f, err := os.OpenFile(tmpPath, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0o600)
	if err != nil {
		return 0, err
	}
	n, copyErr := io.Copy(f, io.LimitReader(r, maxBytes+1))
	closeErr := f.Close()
	if copyErr != nil {
		_ = os.Remove(tmpPath)
		return 0, copyErr
	}
	if closeErr != nil {
		_ = os.Remove(tmpPath)
		return 0, closeErr
	}
	if n > maxBytes {
		_ = os.Remove(tmpPath)
		return 0, fmt.Errorf("chunk exceeds limit %d bytes", maxBytes)
	}
	if err := os.Rename(tmpPath, s.chunkPath(spaceID, blobID, index)); err != nil {
		_ = os.Remove(tmpPath)
		return 0, err
	}
	now := time.Now().UTC().Format(time.RFC3339Nano)
	_, err = s.db.ExecContext(ctx,
		`INSERT INTO blobs (space_id, blob_id, completed, created_at, last_access_at)
		 VALUES (?, ?, 0, ?, ?)
		 ON CONFLICT(space_id, blob_id) DO UPDATE SET last_access_at = excluded.last_access_at`,
		spaceID, blobID, now, now,
	)
	return n, err
}

// CompleteBlob 校验分块完整性并标记 Blob 原子生效。
func (s *Store) CompleteBlob(ctx context.Context, spaceID, blobID string, totalChunks int, totalBytes int64) error {
	if totalChunks <= 0 {
		return errors.New("total_chunks must be positive")
	}
	for i := 0; i < totalChunks; i++ {
		if _, err := os.Stat(s.chunkPath(spaceID, blobID, i)); err != nil {
			return fmt.Errorf("missing chunk %d", i)
		}
	}
	now := time.Now().UTC().Format(time.RFC3339Nano)
	_, err := s.db.ExecContext(ctx,
		`INSERT INTO blobs (space_id, blob_id, total_bytes, total_chunks, completed, created_at, last_access_at)
		 VALUES (?, ?, ?, ?, 1, ?, ?)
		 ON CONFLICT(space_id, blob_id) DO UPDATE SET
		   total_bytes = excluded.total_bytes,
		   total_chunks = excluded.total_chunks,
		   completed = 1,
		   last_access_at = excluded.last_access_at`,
		spaceID, blobID, totalBytes, totalChunks, now, now,
	)
	return err
}

// OpenBlobChunk 打开已存储的密文分块供流式下载。
func (s *Store) OpenBlobChunk(ctx context.Context, spaceID, blobID string, index int) (*os.File, error) {
	f, err := os.Open(s.chunkPath(spaceID, blobID, index))
	if err != nil {
		return nil, err
	}
	_, _ = s.db.ExecContext(ctx, `UPDATE blobs SET last_access_at = ? WHERE space_id = ? AND blob_id = ?`,
		time.Now().UTC().Format(time.RFC3339Nano), spaceID, blobID)
	return f, nil
}

// PutAppIcon 保存加密的来源应用图标（上限 128 KiB）。
func (s *Store) PutAppIcon(spaceID, iconHash string, data []byte) error {
	dir := filepath.Join(s.dataDir, "icons", sanitizeSegment(spaceID))
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return err
	}
	return os.WriteFile(filepath.Join(dir, sanitizeSegment(iconHash)+".enc"), data, 0o600)
}

// GetAppIcon 读取加密的来源应用图标。
func (s *Store) GetAppIcon(spaceID, iconHash string) ([]byte, error) {
	return os.ReadFile(filepath.Join(s.dataDir, "icons", sanitizeSegment(spaceID), sanitizeSegment(iconHash)+".enc"))
}

// CleanupExpired 执行事件 TTL 清理与 Blob LRU 配额淘汰，并推进 min_available_seq。
func (s *Store) CleanupExpired(ctx context.Context, maxBlobBytes int64, blobTTLDays, maxEventDays int) error {
	now := time.Now().UTC()
	if maxEventDays > 0 {
		cutoff := now.AddDate(0, 0, -maxEventDays).Format(time.RFC3339Nano)
		rows, err := s.db.QueryContext(ctx,
			`SELECT space_id, MAX(seq) FROM events WHERE created_at < ? GROUP BY space_id`, cutoff)
		if err == nil {
			type pair struct {
				space string
				seq   int64
			}
			var updates []pair
			for rows.Next() {
				var p pair
				if rows.Scan(&p.space, &p.seq) == nil {
					updates = append(updates, p)
				}
			}
			_ = rows.Close()
			for _, u := range updates {
				_, _ = s.db.ExecContext(ctx,
					`INSERT INTO space_meta (space_id, min_available_seq, updated_at) VALUES (?, ?, ?)
					 ON CONFLICT(space_id) DO UPDATE SET
					   min_available_seq = MAX(min_available_seq, excluded.min_available_seq),
					   updated_at = excluded.updated_at`,
					u.space, u.seq, now.Format(time.RFC3339Nano),
				)
			}
		}
		_, _ = s.db.ExecContext(ctx, `DELETE FROM events WHERE created_at < ?`, cutoff)
	}

	if blobTTLDays > 0 {
		cutoff := now.AddDate(0, 0, -blobTTLDays).Format(time.RFC3339Nano)
		s.evictBlobsByQuery(ctx, `SELECT space_id, blob_id FROM blobs WHERE last_access_at < ?`, cutoff)
	}

	if maxBlobBytes > 0 {
		var used int64
		if err := s.db.QueryRowContext(ctx, `SELECT COALESCE(SUM(total_bytes), 0) FROM blobs`).Scan(&used); err == nil && used > maxBlobBytes {
			target := int64(float64(maxBlobBytes) * 0.85)
			rows, err := s.db.QueryContext(ctx, `SELECT space_id, blob_id, total_bytes FROM blobs ORDER BY last_access_at ASC`)
			if err == nil {
				type victim struct {
					space, blob string
					size        int64
				}
				var victims []victim
				for rows.Next() && used > target {
					var v victim
					if rows.Scan(&v.space, &v.blob, &v.size) == nil {
						victims = append(victims, v)
						used -= v.size
					}
				}
				_ = rows.Close()
				for _, v := range victims {
					_ = os.RemoveAll(s.blobDir(v.space, v.blob))
					_, _ = s.db.ExecContext(ctx, `DELETE FROM blobs WHERE space_id = ? AND blob_id = ?`, v.space, v.blob)
				}
			}
		}
	}
	return nil
}

func (s *Store) evictBlobsByQuery(ctx context.Context, query string, args ...any) {
	rows, err := s.db.QueryContext(ctx, query, args...)
	if err != nil {
		return
	}
	type pair struct{ space, blob string }
	var list []pair
	for rows.Next() {
		var p pair
		if rows.Scan(&p.space, &p.blob) == nil {
			list = append(list, p)
		}
	}
	_ = rows.Close()
	for _, p := range list {
		_ = os.RemoveAll(s.blobDir(p.space, p.blob))
		_, _ = s.db.ExecContext(ctx, `DELETE FROM blobs WHERE space_id = ? AND blob_id = ?`, p.space, p.blob)
	}
}

// StorageStats 返回当前空间或全局的密文存储使用统计。
func (s *Store) StorageStats(ctx context.Context, spaceID string) (eventCount int64, blobCount int64, blobBytes int64, err error) {
	_ = s.db.QueryRowContext(ctx, `SELECT COUNT(*) FROM events WHERE space_id = ?`, spaceID).Scan(&eventCount)
	_ = s.db.QueryRowContext(ctx, `SELECT COUNT(*), COALESCE(SUM(total_bytes), 0) FROM blobs WHERE space_id = ? AND completed = 1`, spaceID).Scan(&blobCount, &blobBytes)
	return eventCount, blobCount, blobBytes, nil
}

// CompressRanges 将有序或无序分块序号压缩为区间字符串，如 "0-15,18"。
func CompressRanges(indices []int) string {
	if len(indices) == 0 {
		return ""
	}
	sort.Ints(indices)
	var parts []string
	start := indices[0]
	prev := indices[0]
	for _, v := range indices[1:] {
		if v == prev {
			continue
		}
		if v == prev+1 {
			prev = v
			continue
		}
		parts = append(parts, formatRange(start, prev))
		start, prev = v, v
	}
	parts = append(parts, formatRange(start, prev))
	return strings.Join(parts, ",")
}

func formatRange(start, end int) string {
	if start == end {
		return strconv.Itoa(start)
	}
	return fmt.Sprintf("%d-%d", start, end)
}

func sanitizeSegment(v string) string {
	var b strings.Builder
	for _, r := range v {
		if (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') || (r >= '0' && r <= '9') || r == '-' || r == '_' {
			b.WriteRune(r)
		}
	}
	if b.Len() == 0 {
		return "default"
	}
	return b.String()
}
