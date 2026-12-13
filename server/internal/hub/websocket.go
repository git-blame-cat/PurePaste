package hub

import (
	"context"
	"encoding/json"
	"net/http"
	"sync"
	"sync/atomic"
	"time"

	"github.com/coder/websocket"
	"purepaste.local/server/internal/store"
)

const (
	wsPingInterval = 30 * time.Second
	wsPingTimeout  = 10 * time.Second
)

type wsOutbound struct {
	data        []byte
	closeReason string
}

type wsClient struct {
	deviceID             string
	spaceID              string
	keyEpoch             int
	supportsMemberEntity bool
	helloLatest          int64
	send                 chan wsOutbound
	conn                 *websocket.Conn
	cancel               context.CancelFunc
	closeOnce            sync.Once
	healthy              atomic.Bool
}

func (client *wsClient) enqueue(payload []byte) bool {
	return client.enqueueMessage(wsOutbound{data: payload})
}

func (client *wsClient) enqueueAndClose(payload []byte, reason string) bool {
	return client.enqueueMessage(wsOutbound{data: payload, closeReason: reason})
}

func (client *wsClient) enqueueMessage(msg wsOutbound) bool {
	select {
	case client.send <- msg:
		return true
	default:
		reason := msg.closeReason
		if reason == "" {
			reason = "resume_required"
		}
		client.closeAsync(websocket.StatusTryAgainLater, reason)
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

func (s *Server) CloseAllWS(status websocket.StatusCode, reason string) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	for _, peers := range s.clients {
		for client := range peers {
			client.closeAsync(status, reason)
		}
	}
}

func (s *Server) WaitWS() {
	s.wsWG.Wait()
}

func (s *Server) handleWS(w http.ResponseWriter, r *http.Request, auth authContext) {
	connection, err := websocket.Accept(w, r, &websocket.AcceptOptions{InsecureSkipVerify: true})
	if err != nil {
		return
	}
	s.wsWG.Add(1)
	defer s.wsWG.Done()

	connection.SetReadLimit(minimumWSReadLimit)
	ctx, cancel := context.WithCancel(r.Context())
	client := &wsClient{
		deviceID:             auth.deviceID,
		spaceID:              auth.spaceID,
		keyEpoch:             auth.keyEpoch,
		supportsMemberEntity: auth.supportsMemberEntity,
		send:                 make(chan wsOutbound, 128),
		conn:                 connection,
		cancel:               cancel,
	}

	// 持锁读空间水位 + 入队 hello，确保订阅边界严格一致，不遗漏也不重放。
	s.mu.Lock()
	meta, err := s.store.SpaceMeta(ctx, auth.spaceID)
	if err == nil {
		client.helloLatest = meta.LatestSeq
		var hello []byte
		hello, err = json.Marshal(map[string]any{
			"type":                   "hello",
			"protocol_version":       ProtocolVersion,
			"crypto_profile":         CryptoProfile,
			"space_id":               auth.spaceID,
			"key_epoch":              meta.KeyEpoch,
			"space_reset_generation": meta.SpaceResetGeneration,
			"latest_seq":             meta.LatestSeq,
			"pruned_through_seq":     meta.PrunedThroughSeq,
			"latest_removed_at_ms":   meta.LatestRemovedAtMs,
			"server_time":            store.NowText(),
		})
		if err == nil {
			client.send <- wsOutbound{data: hello}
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
			case msg := <-client.send:
				writeCtx, writeCancel := context.WithTimeout(ctx, 15*time.Second)
				err := connection.Write(writeCtx, websocket.MessageText, msg.data)
				writeCancel()
				if err != nil {
					cancel()
					return
				}
				if first {
					first = false
					client.healthy.Store(true)
				}
				if msg.closeReason != "" {
					client.closeAsync(websocket.StatusPolicyViolation, msg.closeReason)
					return
				}
			}
		}
	}()

	pingDone := make(chan struct{})
	go func() {
		defer close(pingDone)
		ticker := time.NewTicker(wsPingInterval)
		defer ticker.Stop()
		for {
			select {
			case <-ctx.Done():
				return
			case <-ticker.C:
				pingCtx, pingCancel := context.WithTimeout(ctx, wsPingTimeout)
				err := connection.Ping(pingCtx)
				pingCancel()
				if err != nil {
					cancel()
					return
				}
				_ = s.store.TouchDevice(ctx, auth.spaceID, auth.deviceID, auth.keyEpoch)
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
		_ = s.store.TouchDevice(ctx, auth.spaceID, auth.deviceID, auth.keyEpoch)
		if !s.processWSFrame(client, payload) {
			break
		}
	}
	cancel()
	<-writerDone
	<-pingDone
}

type incomingWSFrame struct {
	Type            string `json:"type"`
	ProtocolVersion int    `json:"protocol_version"`
}

func (s *Server) processWSFrame(client *wsClient, payload []byte) bool {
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
		response, _ := json.Marshal(map[string]any{
			"type":             "pong",
			"protocol_version": ProtocolVersion,
			"server_time":      store.NowText(),
		})
		client.enqueue(response)
	case "pong":
		client.healthy.Store(true)
	default:
		// Protocol Suite v3 允许忽略未知控制帧类型；数据同步统一走 POST /v3/sync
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

// BroadcastChange 推送 hub_changed 通知；仅当条数 <= 16 且总字节 <= 128 KiB 时内联 items，
// 否则推送轻量通知（items: []）引导客户端调用 POST /v3/sync 补洞。
func (s *Server) BroadcastChange(change store.SpaceChangeNotification) {
	items := change.Items
	if len(items) > wsInlineMaxItems {
		items = nil
	}
	makePayload := func(inline []store.WireSyncItem) ([]byte, error) {
		if inline == nil {
			inline = []store.WireSyncItem{}
		}
		return json.Marshal(map[string]any{
			"type":                   "hub_changed",
			"protocol_version":       ProtocolVersion,
			"space_reset_generation": change.SpaceResetGeneration,
			"cursor_from_seq":        change.CursorFromSeq,
			"latest_seq":             change.LatestSeq,
			"pruned_through_seq":     change.PrunedThroughSeq,
			"latest_removed_at_ms":   change.LatestRemovedAtMs,
			"items":                  inline,
		})
	}
	payload, err := makePayload(items)
	if err != nil {
		return
	}
	if len(payload) > wsInlineMaxBytes && len(items) > 0 {
		payload, err = makePayload(nil)
		if err != nil {
			return
		}
	}

	// 若本次变更包含 entity_kind='member'，为未声明 member_entity 能力的旧端单独构造过滤载荷，避免旧端解析失败
	legacyPayload := payload
	hasMember := false
	for _, item := range items {
		if item.EntityKind == "member" {
			hasMember = true
			break
		}
	}
	if hasMember {
		filtered := make([]store.WireSyncItem, 0, len(items))
		for _, item := range items {
			if item.EntityKind != "member" {
				filtered = append(filtered, item)
			}
		}
		if lp, lerr := makePayload(filtered); lerr == nil {
			if len(lp) > wsInlineMaxBytes && len(filtered) > 0 {
				if emptyLP, eerr := makePayload(nil); eerr == nil {
					legacyPayload = emptyLP
				}
			} else {
				legacyPayload = lp
			}
		}
	}

	s.mu.RLock()
	defer s.mu.RUnlock()
	for client := range s.clients[change.SpaceID] {
		if change.ExcludeDeviceID != "" && client.deviceID == change.ExcludeDeviceID {
			continue
		}
		if change.LatestSeq > 0 && change.LatestSeq <= client.helloLatest && change.LatestRemovedAtMs == 0 {
			continue
		}
		if client.supportsMemberEntity {
			client.enqueue(payload)
		} else {
			client.enqueue(legacyPayload)
		}
	}
}

func (s *Server) BroadcastChanges(changes []store.SpaceChangeNotification) {
	for _, c := range changes {
		s.BroadcastChange(c)
	}
}

func (s *Server) broadcastSpaceReset(spaceID string, res store.ResetSpaceResult) {
	payload, err := json.Marshal(map[string]any{
		"type":                   "space_reset",
		"protocol_version":       ProtocolVersion,
		"space_reset_generation": res.SpaceResetGeneration,
		"latest_seq":             res.LatestSeq,
		"pruned_through_seq":     res.PrunedThroughSeq,
		"server_time":            store.NowText(),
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

func (s *Server) broadcastEpochCutover(spaceID string, res store.EpochCutoverResult) {
	payload, err := json.Marshal(map[string]any{
		"type":               "epoch_cutover",
		"protocol_version":   ProtocolVersion,
		"key_epoch":          res.KeyEpoch,
		"latest_seq":         res.LatestSeq,
		"pruned_through_seq": res.PrunedThroughSeq,
		"server_time":        store.NowText(),
	})
	if err != nil {
		return
	}
	s.mu.RLock()
	defer s.mu.RUnlock()
	for client := range s.clients[spaceID] {
		if client.keyEpoch < res.KeyEpoch {
			// 旧代次连接先投递 epoch_cutover 通知再主动断开，防止保活心跳持续回写旧 key_epoch
			client.enqueueAndClose(payload, "epoch_cutover")
		} else {
			client.enqueue(payload)
		}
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
