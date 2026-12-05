package store

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
)

type AppendResult struct {
	Event    StoredEvent
	Inserted bool
}

func (s *Store) AppendEvent(ctx context.Context, record EventRecord) (AppendResult, error) {
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return AppendResult{}, err
	}
	defer tx.Rollback()

	existing, found, err := receiptBySenderSeq(ctx, tx, record.SpaceID, record.SenderDeviceID, record.SenderSeq)
	if err != nil {
		return AppendResult{}, err
	}
	if found {
		if existing.Record.KeyEpoch != record.KeyEpoch || existing.Record.EventID != record.EventID || existing.Record.EnvelopeSHA256 != record.EnvelopeSHA256 {
			return AppendResult{}, ErrSenderSeqConflict
		}
		if err := tx.Commit(); err != nil {
			return AppendResult{}, err
		}
		return AppendResult{Event: existing, Inserted: false}, nil
	}

	var otherSender string
	err = tx.QueryRowContext(ctx, `SELECT sender_device_id FROM hub_event_receipts_v2 WHERE space_id=? AND event_id=?`, record.SpaceID, record.EventID).Scan(&otherSender)
	if err == nil {
		return AppendResult{}, ErrEventIDConflict
	}
	if !errors.Is(err, sql.ErrNoRows) {
		return AppendResult{}, err
	}

	var latest, epoch int64
	if err := tx.QueryRowContext(ctx, `SELECT latest_seq,key_epoch FROM hub_space_meta_v2 WHERE space_id=?`, record.SpaceID).Scan(&latest, &epoch); err != nil {
		return AppendResult{}, err
	}
	if int(epoch) != record.KeyEpoch {
		return AppendResult{}, ErrKeyEpochMismatch
	}
	hubSeq := latest + 1
	committedAt := NowText()
	if _, err := tx.ExecContext(ctx, `INSERT INTO hub_events_v2(
		space_id,hub_seq,protocol_version,crypto_profile,event_id,key_epoch,sender_device_id,sender_seq,
		sync_key,op_type,source_revision,created_at,envelope,envelope_sha256,committed_at)
		VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)`, record.SpaceID, hubSeq, record.ProtocolVersion, record.CryptoProfile,
		record.EventID, record.KeyEpoch, record.SenderDeviceID, record.SenderSeq, record.SyncKey, record.OpType,
		record.SourceRevision, record.CreatedAt, record.Envelope, record.EnvelopeSHA256, committedAt); err != nil {
		return AppendResult{}, fmt.Errorf("insert event: %w", err)
	}
	if _, err := tx.ExecContext(ctx, `INSERT INTO hub_event_receipts_v2(
		space_id,sender_device_id,sender_seq,key_epoch,event_id,envelope_sha256,sync_key,source_revision,hub_seq,committed_at)
		VALUES(?,?,?,?,?,?,?,?,?,?)`, record.SpaceID, record.SenderDeviceID, record.SenderSeq, record.KeyEpoch,
		record.EventID, record.EnvelopeSHA256, record.SyncKey, record.SourceRevision, hubSeq, committedAt); err != nil {
		return AppendResult{}, fmt.Errorf("insert event receipt: %w", err)
	}
	if _, err := tx.ExecContext(ctx, `UPDATE hub_space_meta_v2 SET latest_seq=?,updated_at=? WHERE space_id=?`, hubSeq, committedAt, record.SpaceID); err != nil {
		return AppendResult{}, err
	}
	if err := tx.Commit(); err != nil {
		return AppendResult{}, err
	}
	return AppendResult{Event: StoredEvent{HubSeq: hubSeq, Record: record, CommittedAt: committedAt}, Inserted: true}, nil
}

func receiptBySenderSeq(ctx context.Context, q interface {
	QueryRowContext(context.Context, string, ...any) *sql.Row
}, spaceID, senderID string, senderSeq int64) (StoredEvent, bool, error) {
	var event StoredEvent
	event.Record.ProtocolVersion = ProtocolVersion
	event.Record.CryptoProfile = 1
	event.Record.SpaceID = spaceID
	event.Record.SenderDeviceID = senderID
	event.Record.SenderSeq = senderSeq
	err := q.QueryRowContext(ctx, `SELECT key_epoch,event_id,envelope_sha256,sync_key,source_revision,hub_seq,committed_at
		FROM hub_event_receipts_v2 WHERE space_id=? AND sender_device_id=? AND sender_seq=?`, spaceID, senderID, senderSeq).
		Scan(&event.Record.KeyEpoch, &event.Record.EventID, &event.Record.EnvelopeSHA256, &event.Record.SyncKey,
			&event.Record.SourceRevision, &event.HubSeq, &event.CommittedAt)
	if errors.Is(err, sql.ErrNoRows) {
		return StoredEvent{}, false, nil
	}
	return event, err == nil, err
}

func (s *Store) ListEventsAfter(ctx context.Context, spaceID string, after int64, limit int) ([]StoredEvent, int64, bool, int64, int64, error) {
	latest, minimum, err := s.SequenceRange(ctx, spaceID)
	if err != nil {
		return nil, after, false, 0, 0, err
	}
	effectiveAfter := after
	if effectiveAfter < minimum {
		effectiveAfter = minimum
	}
	rows, err := s.db.QueryContext(ctx, `SELECT hub_seq,protocol_version,crypto_profile,event_id,space_id,key_epoch,
		sender_device_id,sender_seq,sync_key,op_type,source_revision,created_at,envelope,envelope_sha256,committed_at
		FROM hub_events_v2 WHERE space_id=? AND hub_seq>? ORDER BY hub_seq ASC LIMIT ?`, spaceID, effectiveAfter, limit+1)
	if err != nil {
		return nil, after, false, latest, minimum, err
	}
	defer rows.Close()
	items := make([]StoredEvent, 0, limit)
	for rows.Next() {
		var item StoredEvent
		if err := scanStoredEvent(rows, &item); err != nil {
			return nil, after, false, latest, minimum, err
		}
		items = append(items, item)
	}
	if err := rows.Err(); err != nil {
		return nil, after, false, latest, minimum, err
	}
	hasMore := len(items) > limit
	if hasMore {
		items = items[:limit]
	}
	// The retention boundary is reported separately. Suite v2 requires an empty
	// page to echo the caller's original cursor, even when the query itself was
	// clamped to min_available_seq.
	next := after
	if len(items) > 0 {
		next = items[len(items)-1].HubSeq
	}
	return items, next, hasMore, latest, minimum, nil
}

type rowScanner interface{ Scan(...any) error }

func scanStoredEvent(row rowScanner, event *StoredEvent) error {
	return row.Scan(&event.HubSeq, &event.Record.ProtocolVersion, &event.Record.CryptoProfile, &event.Record.EventID,
		&event.Record.SpaceID, &event.Record.KeyEpoch, &event.Record.SenderDeviceID, &event.Record.SenderSeq,
		&event.Record.SyncKey, &event.Record.OpType, &event.Record.SourceRevision, &event.Record.CreatedAt,
		&event.Record.Envelope, &event.Record.EnvelopeSHA256, &event.CommittedAt)
}

func (s *Store) IngestAck(event StoredEvent, already bool) EventAck {
	status := "committed"
	if already {
		status = "already_committed"
	}
	seq := event.HubSeq
	return EventAck{
		ProtocolVersion: ProtocolVersion,
		EventID:         event.Record.EventID,
		SenderDeviceID:  event.Record.SenderDeviceID,
		SenderSeq:       event.Record.SenderSeq,
		SyncKey:         event.Record.SyncKey,
		SourceRevision:  event.Record.SourceRevision,
		Route:           "hub_ingest",
		Status:          status,
		CommittedAt:     event.CommittedAt,
		HubSeq:          &seq,
	}
}

func (s *Store) CommitApplyAck(ctx context.Context, spaceID, authenticatedDevice string, ack EventAck) (EventAck, string, error) {
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return EventAck{}, "", err
	}
	defer tx.Rollback()
	var eventID, senderID, syncKey, sourceRevision string
	var senderSeq int64
	err = tx.QueryRowContext(ctx, `SELECT event_id,sender_device_id,sender_seq,sync_key,source_revision
		FROM hub_event_receipts_v2 WHERE space_id=? AND hub_seq=?`, spaceID, derefInt64(ack.HubSeq)).
		Scan(&eventID, &senderID, &senderSeq, &syncKey, &sourceRevision)
	if errors.Is(err, sql.ErrNoRows) {
		return EventAck{}, "", sql.ErrNoRows
	}
	if err != nil {
		return EventAck{}, "", err
	}
	if ack.EventID != eventID || ack.SenderDeviceID != senderID || ack.SenderSeq != senderSeq || ack.SyncKey != syncKey || ack.SourceRevision != sourceRevision || ack.PeerDeviceID != authenticatedDevice {
		return EventAck{}, "", ErrManifestMismatch
	}
	result, err := tx.ExecContext(ctx, `INSERT INTO hub_apply_acks_v2(space_id,hub_seq,peer_device_id,event_id,sender_device_id,sender_seq,sync_key,source_revision,committed_at)
		VALUES(?,?,?,?,?,?,?,?,?) ON CONFLICT(space_id,hub_seq,peer_device_id) DO NOTHING`, spaceID, derefInt64(ack.HubSeq), authenticatedDevice,
		eventID, senderID, senderSeq, syncKey, sourceRevision, ack.CommittedAt)
	if err != nil {
		return EventAck{}, "", err
	}
	affected, err := result.RowsAffected()
	if err != nil {
		return EventAck{}, "", err
	}
	if affected == 0 {
		ack.Status = "already_committed"
		if err := tx.QueryRowContext(ctx, `SELECT committed_at FROM hub_apply_acks_v2 WHERE space_id=? AND hub_seq=? AND peer_device_id=?`, spaceID, derefInt64(ack.HubSeq), authenticatedDevice).Scan(&ack.CommittedAt); err != nil {
			return EventAck{}, "", err
		}
	} else {
		ack.Status = "committed"
	}
	ack.ProtocolVersion = ProtocolVersion
	ack.Route = "hub_apply"
	if err := tx.Commit(); err != nil {
		return EventAck{}, "", err
	}
	return ack, senderID, nil
}

func derefInt64(value *int64) int64 {
	if value == nil {
		return 0
	}
	return *value
}

func (s *Store) ListRecordsBefore(ctx context.Context, spaceID string, before int64, limit int) ([]RecordSummary, int64, bool, int64, error) {
	var total int64
	if err := s.db.QueryRowContext(ctx, `SELECT COUNT(*) FROM hub_events_v2 WHERE space_id=?`, spaceID).Scan(&total); err != nil {
		return nil, before, false, 0, err
	}
	query := `SELECT hub_seq,sync_key,op_type,sender_device_id,key_epoch,envelope,created_at FROM hub_events_v2 WHERE space_id=?`
	args := []any{spaceID}
	if before > 0 {
		query += ` AND hub_seq<?`
		args = append(args, before)
	}
	query += ` ORDER BY hub_seq DESC LIMIT ?`
	args = append(args, limit+1)
	rows, err := s.db.QueryContext(ctx, query, args...)
	if err != nil {
		return nil, before, false, total, err
	}
	defer rows.Close()
	items := make([]RecordSummary, 0, limit)
	for rows.Next() {
		var item RecordSummary
		if err := rows.Scan(&item.Seq, &item.SyncKey, &item.OpType, &item.DeviceID, &item.KeyEpoch, &item.Envelope, &item.CreatedAt); err != nil {
			return nil, before, false, total, err
		}
		items = append(items, item)
	}
	if err := rows.Err(); err != nil {
		return nil, before, false, total, err
	}
	hasMore := len(items) > limit
	if hasMore {
		items = items[:limit]
	}
	next := before
	if len(items) > 0 {
		next = items[len(items)-1].Seq
	}
	return items, next, hasMore, total, nil
}

func (s *Store) DeleteEvent(ctx context.Context, spaceID string, seq int64) (int64, error) {
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return 0, err
	}
	defer tx.Rollback()
	result, err := tx.ExecContext(ctx, `DELETE FROM hub_events_v2 WHERE space_id=? AND hub_seq=?`, spaceID, seq)
	if err != nil {
		return 0, err
	}
	affected, err := result.RowsAffected()
	if err != nil {
		return 0, err
	}
	if affected == 0 {
		return 0, sql.ErrNoRows
	}
	if _, err := tx.ExecContext(ctx, `DELETE FROM hub_apply_acks_v2 WHERE space_id=? AND hub_seq=?`, spaceID, seq); err != nil {
		return 0, err
	}
	var minimum int64
	if err := tx.QueryRowContext(ctx, `SELECT min_available_seq FROM hub_space_meta_v2 WHERE space_id=?`, spaceID).Scan(&minimum); err != nil {
		return 0, err
	}
	if err := tx.Commit(); err != nil {
		return 0, err
	}
	return minimum, nil
}
