package hub

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"net/http"
	"sync"
	"sync/atomic"
	"time"

	"github.com/coder/websocket"
	"purepaste.local/server/internal/store"
)

type wsClient struct {
	deviceID    string
	spaceID     string
	helloLatest int64
	send        chan []byte
	conn        *websocket.Conn
	cancel      context.CancelFunc
	closeOnce   sync.Once
	healthy     atomic.Bool
}

func (client *wsClient) enqueue(payload []byte) bool {
	select {
	case client.send <- payload:
		return true
	default:
		client.closeAsync(websocket.StatusTryAgainLater, "resume_required")
		return false
	}
}

func (client *wsClient) closeAsync(status websocket.StatusCode, reason string) {
	client.closeOnce.Do(func() {
		client.healthy.Store(false)
		client.cancel()
		go func() { _ = client.conn.Close(status, reason) }()
	})
}

func (s *Server) handleWS(w http.ResponseWriter, r *http.Request, auth authContext) {
	connection, err := websocket.Accept(w, r, &websocket.AcceptOptions{InsecureSkipVerify: true})
	if err != nil {
		return
	}
	connection.SetReadLimit(minimumWSReadLimit)
	ctx, cancel := context.WithCancel(r.Context())
	client := &wsClient{deviceID: auth.deviceID, spaceID: auth.spaceID, send: make(chan []byte, 128), conn: connection, cancel: cancel}

	// The server mutex is the subscription generation boundary: hello is queued
	// before this client becomes visible to any broadcaster.
	s.mu.Lock()
	latest, minimum, err := s.store.SequenceRange(ctx, auth.spaceID)
	if err == nil {
		client.helloLatest = latest
		var hello []byte
		hello, err = json.Marshal(map[string]any{
			"type":              "hello",
			"protocol_version":  ProtocolVersion,
			"crypto_profile":    CryptoProfile,
			"latest_seq":        latest,
			"min_available_seq": minimum,
			"server_time":       store.NowText(),
		})
		if err == nil {
			client.send <- hello
			if s.clients[auth.spaceID] == nil {
				s.clients[auth.spaceID] = make(map[*wsClient]struct{})
			}
			s.clients[auth.spaceID][client] = struct{}{}
		}
	}
	s.mu.Unlock()
	if err != nil {
		cancel()
		_ = connection.Close(websocket.StatusInternalError, "storage_error")
		return
	}
	defer func() {
		cancel()
		client.healthy.Store(false)
		s.unregisterClient(client)
		connection.CloseNow()
	}()

	writerDone := make(chan struct{})
	go func() {
		defer close(writerDone)
		first := true
		for {
			select {
			case <-ctx.Done():
				return
			case payload := <-client.send:
				writeCtx, writeCancel := context.WithTimeout(ctx, 15*time.Second)
				err := connection.Write(writeCtx, websocket.MessageText, payload)
				writeCancel()
				if err != nil {
					cancel()
					return
				}
				if first {
					first = false
					client.healthy.Store(true)
				}
			}
		}
	}()

	for {
		messageType, payload, err := connection.Read(ctx)
		if err != nil {
			break
		}
		if messageType != websocket.MessageText {
			client.closeAsync(websocket.StatusUnsupportedData, "text_json_required")
			break
		}
		if !s.processWSFrame(ctx, client, auth, payload) {
			break
		}
	}
	cancel()
	<-writerDone
}

type incomingWSFrame struct {
	Type            string          `json:"type"`
	ProtocolVersion int             `json:"protocol_version"`
	Record          json.RawMessage `json:"record,omitempty"`
	Ack             *store.EventAck `json:"ack,omitempty"`
}

func (s *Server) processWSFrame(ctx context.Context, client *wsClient, auth authContext, payload []byte) bool {
	var frame incomingWSFrame
	if err := json.Unmarshal(payload, &frame); err != nil {
		s.sendWSError(client, "invalid_json", "WebSocket 消息必须是有效 JSON")
		return true
	}
	if frame.ProtocolVersion != ProtocolVersion {
		client.closeAsync(websocket.StatusProtocolError, "unsupported_protocol_version")
		return false
	}
	switch frame.Type {
	case "ping":
		client.healthy.Store(true)
		response, _ := json.Marshal(map[string]any{"type": "pong", "protocol_version": ProtocolVersion, "server_time": store.NowText()})
		client.enqueue(response)
	case "pong":
		client.healthy.Store(true)
	case "push_event":
		if len(frame.Record) == 0 || len(frame.Record) > maxEventRecordBytes {
			s.sendWSError(client, "invalid_event_record", "push_event 缺少 record")
			return true
		}
		var record store.EventRecord
		if err := json.Unmarshal(frame.Record, &record); err != nil {
			s.sendWSError(client, "invalid_event_record", "push_event 的 record JSON 无效")
			return true
		}
		if apiErr := validateEventRecord(record, auth.spaceID, auth.deviceID, auth.keyEpoch); apiErr != nil {
			s.sendWSError(client, apiErr.Code, apiErr.Message)
			return true
		}
		result, err := s.store.AppendEvent(ctx, record)
		if err != nil {
			code, message := "storage_error", "Hub 无法持久化事件"
			if errors.Is(err, store.ErrSenderSeqConflict) {
				code, message = "sender_seq_conflict", "发送序号已绑定到另一事件"
			} else if errors.Is(err, store.ErrEventIDConflict) {
				code, message = "event_id_conflict", "事件 ID 已绑定到另一发送序号"
			}
			s.sendWSError(client, code, message)
			return true
		}
		ack := s.store.IngestAck(result.Event, !result.Inserted)
		ackFrame, _ := json.Marshal(map[string]any{"type": "ack", "protocol_version": ProtocolVersion, "ack": ack})
		client.enqueue(ackFrame)
		if result.Inserted {
			s.broadcastEvent(result.Event)
		}
	case "ack":
		if frame.Ack == nil {
			s.sendWSError(client, "invalid_ack", "ack 消息缺少 ack 对象")
			return true
		}
		if apiErr := validateApplyAck(*frame.Ack, auth.deviceID); apiErr != nil {
			s.sendWSError(client, apiErr.Code, apiErr.Message)
			return true
		}
		committed, senderID, err := s.store.CommitApplyAck(ctx, auth.spaceID, auth.deviceID, *frame.Ack)
		if errors.Is(err, sql.ErrNoRows) {
			s.sendWSError(client, "event_not_found", "ACK 对应的 Hub 事件不存在")
			return true
		}
		if errors.Is(err, store.ErrManifestMismatch) {
			s.sendWSError(client, "ack_event_mismatch", "ACK 与 Hub 事件身份不一致")
			return true
		}
		if err != nil {
			s.sendWSError(client, "storage_error", "无法持久化 Hub apply ACK")
			return true
		}
		s.sendAckToDevice(auth.spaceID, senderID, committed)
	default:
		// Suite v2 explicitly permits ignoring unknown message types.
	}
	return true
}

func (s *Server) sendWSError(client *wsClient, code, message string) {
	payload, err := json.Marshal(map[string]any{
		"type":             "error",
		"protocol_version": ProtocolVersion,
		"error":            map[string]string{"code": code, "message": message},
	})
	if err == nil {
		client.enqueue(payload)
	}
}

func (s *Server) unregisterClient(client *wsClient) {
	s.mu.Lock()
	defer s.mu.Unlock()
	peers := s.clients[client.spaceID]
	delete(peers, client)
	if len(peers) == 0 {
		delete(s.clients, client.spaceID)
	}
}

func (s *Server) broadcastEvent(event store.StoredEvent) {
	payload, err := json.Marshal(map[string]any{
		"type":             "event",
		"protocol_version": ProtocolVersion,
		"hub_seq":          event.HubSeq,
		"record":           event.Record,
	})
	if err != nil {
		return
	}
	s.mu.RLock()
	defer s.mu.RUnlock()
	for client := range s.clients[event.Record.SpaceID] {
		if client.deviceID == event.Record.SenderDeviceID || event.HubSeq <= client.helloLatest {
			continue
		}
		client.enqueue(payload)
	}
}

func (s *Server) sendAckToDevice(spaceID, deviceID string, ack store.EventAck) {
	payload, err := json.Marshal(map[string]any{"type": "ack", "protocol_version": ProtocolVersion, "ack": ack})
	if err != nil {
		return
	}
	s.mu.RLock()
	defer s.mu.RUnlock()
	for client := range s.clients[spaceID] {
		if client.deviceID == deviceID {
			client.enqueue(payload)
		}
	}
}

func (s *Server) broadcastRecordsCleared(spaceID string, result store.ClearResult) {
	payload, err := json.Marshal(map[string]any{
		"type":                "records_cleared",
		"protocol_version":    ProtocolVersion,
		"cleared_through_seq": result.ClearedThroughSeq,
		"latest_seq":          result.LatestSeq,
		"min_available_seq":   result.MinAvailableSeq,
	})
	if err != nil {
		return
	}
	s.mu.RLock()
	defer s.mu.RUnlock()
	for client := range s.clients[spaceID] {
		client.enqueue(payload)
	}
}

func (s *Server) deviceOnline(spaceID, deviceID string) bool {
	s.mu.RLock()
	defer s.mu.RUnlock()
	for client := range s.clients[spaceID] {
		if client.deviceID == deviceID && client.healthy.Load() {
			return true
		}
	}
	return false
}

func (s *Server) closeDeviceConnections(spaceID, deviceID, reason string) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	for client := range s.clients[spaceID] {
		if client.deviceID == deviceID {
			client.closeAsync(websocket.StatusPolicyViolation, reason)
		}
	}
}
