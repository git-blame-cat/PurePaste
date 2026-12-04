package hub

import (
	"context"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"log"
	"net/http"
	"os"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/coder/websocket"
	"purepaste.local/server/internal/config"
	"purepaste.local/server/internal/store"
)

const ProtocolVersion = 1

type wsClient struct {
	deviceID string
	spaceID  string
	send     chan []byte
}

type Server struct {
	cfg     config.Config
	store   *store.Store
	mu      sync.RWMutex
	clients map[string]map[*wsClient]struct{}
}

func NewServer(cfg config.Config, st *store.Store) *Server {
	return &Server{cfg: cfg, store: st, clients: make(map[string]map[*wsClient]struct{})}
}

func (s *Server) Handler() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /v1/health", s.handleHealth)
	mux.HandleFunc("GET /v1/ws", s.withAuth(s.handleWS))
	mux.HandleFunc("POST /v1/events", s.withAuth(s.handlePostEvents))
	mux.HandleFunc("GET /v1/events", s.withAuth(s.handleGetEvents))
	mux.HandleFunc("HEAD /v1/blobs/{blob_id}", s.withAuth(s.handleHeadBlob))
	mux.HandleFunc("PUT /v1/blobs/{blob_id}/chunks/{index}", s.withAuth(s.handlePutBlobChunk))
	mux.HandleFunc("POST /v1/blobs/{blob_id}/complete", s.withAuth(s.handleCompleteBlob))
	mux.HandleFunc("GET /v1/blobs/{blob_id}/chunks/{index}", s.withAuth(s.handleGetBlobChunk))
	mux.HandleFunc("PUT /v1/assets/app-icon/{icon_hash}", s.withAuth(s.handlePutAppIcon))
	mux.HandleFunc("GET /v1/assets/app-icon/{icon_hash}", s.withAuth(s.handleGetAppIcon))
	return mux
}

type authContext struct {
	spaceID  string
	deviceID string
}

func (s *Server) withAuth(next func(http.ResponseWriter, *http.Request, authContext)) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		if s.cfg.HubToken != "" {
			authz := strings.TrimSpace(r.Header.Get("Authorization"))
			const prefix = "Bearer "
			if !strings.HasPrefix(authz, prefix) {
				http.Error(w, "missing bearer token", http.StatusUnauthorized)
				return
			}
			got := strings.TrimPrefix(authz, prefix)
			if subtle.ConstantTimeCompare([]byte(got), []byte(s.cfg.HubToken)) != 1 {
				http.Error(w, "invalid token", http.StatusUnauthorized)
				return
			}
		}
		spaceID := strings.TrimSpace(r.Header.Get("X-Space-Id"))
		deviceID := strings.TrimSpace(r.Header.Get("X-Device-Id"))
		if spaceID == "" || deviceID == "" {
			http.Error(w, "missing X-Space-Id or X-Device-Id", http.StatusBadRequest)
			return
		}
		next(w, r, authContext{spaceID: spaceID, deviceID: deviceID})
	}
}

func (s *Server) handleHealth(w http.ResponseWriter, r *http.Request) {
	spaceID := strings.TrimSpace(r.Header.Get("X-Space-Id"))
	resp := map[string]any{
		"status":              "ok",
		"protocol_version":    ProtocolVersion,
		"max_blob_storage_gb": s.cfg.MaxBlobStorageGB,
		"blob_ttl_days":       s.cfg.BlobTTLDays,
	}
	if spaceID != "" {
		events, blobs, bytes, _ := s.store.StorageStats(r.Context(), spaceID)
		resp["space_events"] = events
		resp["space_blobs"] = blobs
		resp["space_blob_bytes"] = bytes
	}
	writeJSON(w, http.StatusOK, resp)
}

type postEventsRequest struct {
	Events []struct {
		EventID  string `json:"event_id"`
		SyncKey  string `json:"sync_key"`
		OpType   string `json:"op_type"`
		Envelope string `json:"envelope"`
	} `json:"events"`
}

func (s *Server) handlePostEvents(w http.ResponseWriter, r *http.Request, ac authContext) {
	var req postEventsRequest
	if err := json.NewDecoder(io.LimitReader(r.Body, 4*1024*1024)).Decode(&req); err != nil {
		http.Error(w, "invalid json", http.StatusBadRequest)
		return
	}
	results := make([]map[string]any, 0, len(req.Events))
	for _, ev := range req.Events {
		if ev.EventID == "" || ev.SyncKey == "" || ev.OpType == "" || ev.Envelope == "" {
			http.Error(w, "incomplete event fields", http.StatusBadRequest)
			return
		}
		rec, inserted, err := s.store.AppendEvent(r.Context(), ac.spaceID, ev.EventID, ev.SyncKey, ev.OpType, ac.deviceID, ev.Envelope)
		if err != nil {
			http.Error(w, "store error", http.StatusInternalServerError)
			return
		}
		results = append(results, map[string]any{"event_id": ev.EventID, "sync_key": ev.SyncKey, "seq": rec.Seq})
		if inserted {
			s.broadcastEvent(rec)
		}
	}
	writeJSON(w, http.StatusOK, map[string]any{"acked": results})
}

func (s *Server) handleGetEvents(w http.ResponseWriter, r *http.Request, ac authContext) {
	afterSeq, _ := strconv.ParseInt(r.URL.Query().Get("after"), 10, 64)
	limit, _ := strconv.Atoi(r.URL.Query().Get("limit"))
	items, nextSeq, hasMore, minAvail, err := s.store.ListEventsAfter(r.Context(), ac.spaceID, afterSeq, limit)
	if err != nil {
		http.Error(w, "query error", http.StatusInternalServerError)
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"events":            items,
		"next_seq":          nextSeq,
		"has_more":          hasMore,
		"min_available_seq": minAvail,
	})
}

func (s *Server) handleHeadBlob(w http.ResponseWriter, r *http.Request, ac authContext) {
	blobID := r.PathValue("blob_id")
	exists, completed, ranges, err := s.store.BlobStatus(r.Context(), ac.spaceID, blobID)
	if err != nil {
		http.Error(w, "blob status error", http.StatusInternalServerError)
		return
	}
	if !exists {
		w.WriteHeader(http.StatusNotFound)
		return
	}
	if completed {
		w.WriteHeader(http.StatusOK)
		return
	}
	w.Header().Set("X-Uploaded-Ranges", ranges)
	w.WriteHeader(http.StatusPartialContent)
}

func (s *Server) handlePutBlobChunk(w http.ResponseWriter, r *http.Request, ac authContext) {
	blobID := r.PathValue("blob_id")
	index, err := strconv.Atoi(r.PathValue("index"))
	if err != nil || index < 0 {
		http.Error(w, "invalid chunk index", http.StatusBadRequest)
		return
	}
	expectedHash := strings.ToLower(strings.TrimSpace(r.Header.Get("X-Chunk-Sha256")))
	hasher := sha256.New()
	reader := io.TeeReader(r.Body, hasher)
	n, err := s.store.PutBlobChunk(r.Context(), ac.spaceID, blobID, index, reader, s.cfg.MaxChunkBytes)
	if err != nil {
		http.Error(w, err.Error(), http.StatusBadRequest)
		return
	}
	gotHash := hex.EncodeToString(hasher.Sum(nil))
	if expectedHash != "" && expectedHash != gotHash {
		http.Error(w, "chunk sha256 mismatch", http.StatusBadRequest)
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"blob_id": blobID, "index": index, "bytes": n, "sha256": gotHash})
}

func (s *Server) handleCompleteBlob(w http.ResponseWriter, r *http.Request, ac authContext) {
	blobID := r.PathValue("blob_id")
	var req struct {
		TotalChunks int   `json:"total_chunks"`
		TotalBytes  int64 `json:"total_bytes"`
	}
	if err := json.NewDecoder(io.LimitReader(r.Body, 64*1024)).Decode(&req); err != nil {
		http.Error(w, "invalid json", http.StatusBadRequest)
		return
	}
	if err := s.store.CompleteBlob(r.Context(), ac.spaceID, blobID, req.TotalChunks, req.TotalBytes); err != nil {
		http.Error(w, err.Error(), http.StatusBadRequest)
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"blob_id": blobID, "completed": true})
}

func (s *Server) handleGetBlobChunk(w http.ResponseWriter, r *http.Request, ac authContext) {
	blobID := r.PathValue("blob_id")
	index, err := strconv.Atoi(r.PathValue("index"))
	if err != nil || index < 0 {
		http.Error(w, "invalid chunk index", http.StatusBadRequest)
		return
	}
	f, err := s.store.OpenBlobChunk(r.Context(), ac.spaceID, blobID, index)
	if errors.Is(err, os.ErrNotExist) {
		http.NotFound(w, r)
		return
	}
	if err != nil {
		http.Error(w, "open chunk error", http.StatusInternalServerError)
		return
	}
	defer f.Close()
	w.Header().Set("Content-Type", "application/octet-stream")
	_, _ = io.Copy(w, f)
}

func (s *Server) handlePutAppIcon(w http.ResponseWriter, r *http.Request, ac authContext) {
	iconHash := r.PathValue("icon_hash")
	data, err := io.ReadAll(io.LimitReader(r.Body, 128*1024+1))
	if err != nil || len(data) == 0 || len(data) > 128*1024 {
		http.Error(w, "icon must be 1..131072 bytes", http.StatusBadRequest)
		return
	}
	if err := s.store.PutAppIcon(ac.spaceID, iconHash, data); err != nil {
		http.Error(w, "save icon error", http.StatusInternalServerError)
		return
	}
	w.WriteHeader(http.StatusNoContent)
}

func (s *Server) handleGetAppIcon(w http.ResponseWriter, r *http.Request, ac authContext) {
	iconHash := r.PathValue("icon_hash")
	data, err := s.store.GetAppIcon(ac.spaceID, iconHash)
	if errors.Is(err, os.ErrNotExist) {
		http.NotFound(w, r)
		return
	}
	if err != nil {
		http.Error(w, "read icon error", http.StatusInternalServerError)
		return
	}
	w.Header().Set("Content-Type", "application/octet-stream")
	_, _ = w.Write(data)
}

func (s *Server) handleWS(w http.ResponseWriter, r *http.Request, ac authContext) {
	conn, err := websocket.Accept(w, r, &websocket.AcceptOptions{InsecureSkipVerify: true})
	if err != nil {
		return
	}
	defer conn.CloseNow()

	ctx, cancel := context.WithCancel(r.Context())
	defer cancel()

	client := &wsClient{deviceID: ac.deviceID, spaceID: ac.spaceID, send: make(chan []byte, 128)}
	s.registerClient(client)
	defer s.unregisterClient(client)

	latestSeq, minAvail, _ := s.store.SequenceRange(ctx, ac.spaceID)
	hello, _ := json.Marshal(map[string]any{
		"type":              "hello",
		"protocol_version":  ProtocolVersion,
		"latest_seq":        latestSeq,
		"min_available_seq": minAvail,
	})
	client.send <- hello

	go func() {
		defer cancel()
		for {
			select {
			case <-ctx.Done():
				return
			case msg, ok := <-client.send:
				if !ok {
					return
				}
				writeCtx, wCancel := context.WithTimeout(ctx, 15*time.Second)
				err := conn.Write(writeCtx, websocket.MessageText, msg)
				wCancel()
				if err != nil {
					return
				}
			}
		}
	}()

	for {
		_, data, err := conn.Read(ctx)
		if err != nil {
			return
		}
		var frame struct {
			Type     string `json:"type"`
			EventID  string `json:"event_id"`
			SyncKey  string `json:"sync_key"`
			OpType   string `json:"op_type"`
			Envelope string `json:"envelope"`
		}
		if json.Unmarshal(data, &frame) != nil {
			continue
		}
		switch frame.Type {
		case "ping":
			pong, _ := json.Marshal(map[string]any{"type": "pong", "ts": time.Now().UnixMilli()})
			select {
			case client.send <- pong:
			default:
			}
		case "push_event":
			if frame.EventID == "" || frame.SyncKey == "" || frame.OpType == "" || frame.Envelope == "" {
				continue
			}
			rec, inserted, err := s.store.AppendEvent(ctx, ac.spaceID, frame.EventID, frame.SyncKey, frame.OpType, ac.deviceID, frame.Envelope)
			if err != nil {
				log.Printf("ws append event failed: %v", err)
				continue
			}
			ack, _ := json.Marshal(map[string]any{"type": "ack", "event_id": frame.EventID, "sync_key": frame.SyncKey, "seq": rec.Seq})
			select {
			case client.send <- ack:
			default:
			}
			if inserted {
				s.broadcastEvent(rec)
			}
		}
	}
}

func (s *Server) registerClient(c *wsClient) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.clients[c.spaceID] == nil {
		s.clients[c.spaceID] = make(map[*wsClient]struct{})
	}
	s.clients[c.spaceID][c] = struct{}{}
}

func (s *Server) unregisterClient(c *wsClient) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if peers := s.clients[c.spaceID]; peers != nil {
		delete(peers, c)
		if len(peers) == 0 {
			delete(s.clients, c.spaceID)
		}
	}
}

func (s *Server) broadcastEvent(rec store.EventRecord) {
	payload, err := json.Marshal(map[string]any{"type": "event", "event": rec})
	if err != nil {
		return
	}
	s.mu.RLock()
	defer s.mu.RUnlock()
	for c := range s.clients[rec.SpaceID] {
		if c.deviceID == rec.DeviceID {
			continue
		}
		select {
		case c.send <- payload:
		default:
		}
	}
}

func writeJSON(w http.ResponseWriter, status int, body any) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(body)
}
