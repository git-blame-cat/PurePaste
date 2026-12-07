package main

import (
	"context"
	"crypto/tls"
	"errors"
	"flag"
	"log"
	"net/http"
	"os"
	"os/signal"
	"sync"
	"syscall"
	"time"

	"github.com/coder/websocket"
	"purepaste.local/server/internal/config"
	"purepaste.local/server/internal/hub"
	"purepaste.local/server/internal/store"
)

func main() {
	devMode := flag.Bool("dev", false, "run with local .dev-data directory for desktop/mobile testing")
	flag.Parse()

	cfg := config.Load(*devMode)
	if cfg.HubToken == "" {
		log.Fatal("必须配置 PUREPASTE_HUB_TOKEN")
	}
	hasExternalTLS := cfg.TLSCertFile != "" || cfg.TLSKeyFile != ""
	useHTTPProxyMode := !hasExternalTLS && cfg.AllowInsecureHTTP
	var certFile, keyFile, spkiPin string
	var autoSelfSigned bool
	if !useHTTPProxyMode {
		var err error
		certFile, keyFile, spkiPin, autoSelfSigned, err = hub.EnsureTLSFiles(cfg.DataDir, cfg.TLSCertFile, cfg.TLSKeyFile)
		if err != nil {
			log.Fatalf("初始化 Hub TLS 证书失败: %v", err)
		}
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

	var bgWG sync.WaitGroup
	bgWG.Add(1)
	go func() {
		defer bgWG.Done()
		runCleanup := func() {
			changes, err := st.CleanupExpired(ctx, cfg.MaxBlobStorageBytes(), cfg.MaxItems, cfg.EffectiveBlobTTLDays(), cfg.EffectiveMaxItemDays())
			if err != nil && !errors.Is(err, context.Canceled) {
				log.Printf("cleanup failed: %v", err)
				return
			}
			if len(changes) > 0 {
				srv.BroadcastChanges(changes)
			}
		}
		initialTimer := time.NewTimer(1 * time.Minute)
		defer initialTimer.Stop()
		ticker := time.NewTicker(30 * time.Minute)
		defer ticker.Stop()
		for {
			select {
			case <-ctx.Done():
				return
			case <-initialTimer.C:
				runCleanup()
			case <-ticker.C:
				runCleanup()
			}
		}
	}()

	serveErrCh := make(chan error, 1)
	go func() {
		var err error
		if !useHTTPProxyMode {
			if autoSelfSigned {
				log.Printf("PurePaste Hub v3 HTTPS/WSS listening on %s (data=%s, tls=auto-self-signed, cert=%s, dev=%v)", cfg.ListenAddr, cfg.DataDir, certFile, cfg.DevMode)
				log.Printf("PurePaste Hub v3 TLS SPKI Pin (无域名/纯IP直连请填到客户端「证书指纹」): %s", spkiPin)
			} else {
				log.Printf("PurePaste Hub v3 HTTPS/WSS listening on %s (data=%s, tls_min=1.2, tls_spki_sha256=%s, dev=%v)", cfg.ListenAddr, cfg.DataDir, spkiPin, cfg.DevMode)
			}
			err = httpServer.ListenAndServeTLS(certFile, keyFile)
		} else {
			log.Printf("WARNING: PurePaste Hub v3 listening in HTTP/WS reverse-proxy mode on %s (PUREPASTE_ALLOW_INSECURE_HTTP=true; ensure HTTPS/WSS TLS termination at reverse proxy)", cfg.ListenAddr)
			err = httpServer.ListenAndServe()
		}
		if err != nil && !errors.Is(err, http.ErrServerClosed) {
			serveErrCh <- err
		}
		close(serveErrCh)
	}()

	var exitErr error
	select {
	case <-ctx.Done():
	case err := <-serveErrCh:
		exitErr = err
		stop()
	}

	shutdownCtx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	if err := httpServer.Shutdown(shutdownCtx); err != nil {
		log.Printf("graceful http shutdown failed: %v", err)
	}
	srv.CloseAllWS(websocket.StatusGoingAway, "server_shutdown")
	srv.WaitWS()
	bgWG.Wait()

	if exitErr != nil {
		log.Printf("hub server error: %v", exitErr)
		os.Exit(1)
	}
}
