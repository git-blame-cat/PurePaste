package main

import (
	"context"
	"crypto/tls"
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
	if !cfg.DevMode && cfg.HubToken == "" {
		log.Fatal("生产模式必须配置 PUREPASTE_HUB_TOKEN")
	}
	if cfg.TLSCertFile == "" || cfg.TLSKeyFile == "" {
		log.Fatal("所有 Suite v2 运行模式都必须配置 PUREPASTE_TLS_CERT_FILE 与 PUREPASTE_TLS_KEY_FILE")
	}
	st, err := store.Open(cfg.DataDir)
	if err != nil {
		log.Fatalf("failed to open hub store: %v", err)
	}
	defer func() {
		if err := st.Close(); err != nil {
			log.Printf("close hub store failed: %v", err)
		}
	}()

	srv := hub.NewServer(cfg, st)
	httpServer := &http.Server{
		Addr:              cfg.ListenAddr,
		Handler:           srv.Handler(),
		ReadHeaderTimeout: 15 * time.Second,
		TLSConfig: &tls.Config{
			MinVersion: tls.VersionTLS12,
			NextProtos: []string{"http/1.1"},
		},
		TLSNextProto: make(map[string]func(*http.Server, *tls.Conn, http.Handler)),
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
		log.Printf("PurePaste Hub HTTPS/WSS listening on %s (data=%s, tls_min=1.2, dev=%v)", cfg.ListenAddr, cfg.DataDir, cfg.DevMode)
		serveErr := httpServer.ListenAndServeTLS(cfg.TLSCertFile, cfg.TLSKeyFile)
		if serveErr != nil && serveErr != http.ErrServerClosed {
			log.Fatalf("hub server error: %v", serveErr)
		}
	}()

	<-ctx.Done()
	shutdownCtx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	if err := httpServer.Shutdown(shutdownCtx); err != nil {
		log.Printf("graceful shutdown failed: %v", err)
	}
}
