package main

import (
	"context"
	"flag"
	"log"
	"net/http"
	"os"
	"os/signal"
	"syscall"
	"time"

	"purepaste.local/server/internal/config"
	"purepaste.local/server/internal/hub"
	"purepaste.local/server/internal/store"
)

func main() {
	devMode := flag.Bool("dev", false, "run with local .dev-data directory for desktop/mobile testing")
	flag.Parse()

	cfg := config.Load(*devMode)
	st, err := store.Open(cfg.DataDir)
	if err != nil {
		log.Fatalf("failed to open hub store: %v", err)
	}
	defer st.Close()

	srv := hub.NewServer(cfg, st)
	httpServer := &http.Server{
		Addr:              cfg.ListenAddr,
		Handler:           srv.Handler(),
		ReadHeaderTimeout: 15 * time.Second,
	}

	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()

	go func() {
		ticker := time.NewTicker(30 * time.Minute)
		defer ticker.Stop()
		maxBytes := cfg.MaxBlobStorageGB * 1024 * 1024 * 1024
		for {
			select {
			case <-ctx.Done():
				return
			case <-ticker.C:
				if err := st.CleanupExpired(ctx, maxBytes, cfg.BlobTTLDays, cfg.MaxEventDays); err != nil {
					log.Printf("cleanup failed: %v", err)
				}
			}
		}
	}()

	go func() {
		log.Printf("PurePaste Hub listening on %s (data=%s, dev=%v)", cfg.ListenAddr, cfg.DataDir, cfg.DevMode)
		if err := httpServer.ListenAndServe(); err != nil && err != http.ErrServerClosed {
			log.Fatalf("http server error: %v", err)
		}
	}()

	<-ctx.Done()
	shutdownCtx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	_ = httpServer.Shutdown(shutdownCtx)
}
