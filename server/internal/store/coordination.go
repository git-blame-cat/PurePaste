package store

import (
	"context"
	"database/sql"
	"errors"
	"strconv"
	"sync"
)

type blobCoord struct {
	mu       sync.RWMutex
	chunksMu sync.Mutex
	chunks   map[int]*sync.Mutex
	uploads  chan struct{}
}

func (s *Store) blobCoord(spaceID, blobID string) *blobCoord {
	key := spaceID + ":" + blobID
	s.coordMu.Lock()
	defer s.coordMu.Unlock()
	coord := s.blobs[key]
	if coord == nil {
		coord = &blobCoord{chunks: make(map[int]*sync.Mutex), uploads: make(chan struct{}, 2)}
		s.blobs[key] = coord
	}
	return coord
}

func (coord *blobCoord) tryBeginUpload() bool {
	select {
	case coord.uploads <- struct{}{}:
		return true
	default:
		return false
	}
}

func (coord *blobCoord) endUpload() { <-coord.uploads }

func (coord *blobCoord) chunk(index int) *sync.Mutex {
	coord.chunksMu.Lock()
	defer coord.chunksMu.Unlock()
	lock := coord.chunks[index]
	if lock == nil {
		lock = &sync.Mutex{}
		coord.chunks[index] = lock
	}
	return lock
}

func (s *Store) iconCoord(spaceID string, keyEpoch int, iconHash string) *sync.Mutex {
	key := spaceID + ":" + strconv.Itoa(keyEpoch) + ":" + iconHash
	s.coordMu.Lock()
	defer s.coordMu.Unlock()
	lock := s.icons[key]
	if lock == nil {
		lock = &sync.Mutex{}
		s.icons[key] = lock
	}
	return lock
}

func (s *Store) hasLease(spaceID, blobID string) bool {
	s.coordMu.Lock()
	defer s.coordMu.Unlock()
	return s.leases[spaceID+":"+blobID] > 0
}

func (s *Store) acquireLease(spaceID, blobID string) func() {
	key := spaceID + ":" + blobID
	s.coordMu.Lock()
	s.leases[key]++
	s.coordMu.Unlock()
	var once sync.Once
	return func() {
		once.Do(func() {
			s.coordMu.Lock()
			defer s.coordMu.Unlock()
			s.leases[key]--
			if s.leases[key] <= 0 {
				delete(s.leases, key)
			}
		})
	}
}

func (s *Store) beginUpload(ctx context.Context, spaceID string) error {
	s.quotaMu.Lock()
	defer s.quotaMu.Unlock()
	var operation string
	err := s.db.QueryRowContext(ctx, `SELECT operation FROM hub_space_file_ops_v2 WHERE space_id=?`, spaceID).Scan(&operation)
	if err == nil {
		return ErrBlobBusy
	}
	if !errors.Is(err, sql.ErrNoRows) {
		return err
	}
	s.coordMu.Lock()
	s.activeUploads[spaceID]++
	s.coordMu.Unlock()
	return nil
}

func (s *Store) endUpload(spaceID string) {
	s.coordMu.Lock()
	defer s.coordMu.Unlock()
	s.activeUploads[spaceID]--
	if s.activeUploads[spaceID] <= 0 {
		delete(s.activeUploads, spaceID)
	}
}

func (s *Store) hasActiveUpload(spaceID string) bool {
	s.coordMu.Lock()
	defer s.coordMu.Unlock()
	return s.activeUploads[spaceID] > 0
}
