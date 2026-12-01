package main

import (
	"context"
	"flag"
	"log"
	"os"
	"os/signal"
	"strings"
	"syscall"
	"time"

	"sshmon/mesh/server"
)

func main() {
	cfg := server.DefaultConfig()
	allowedOriginsFlag := strings.Join(cfg.AllowedOrigins, ",")

	flag.StringVar(&cfg.ListenAddr, "listen", cfg.ListenAddr, "HTTP/HTTPS listen address (default :8090)")
	flag.StringVar(&cfg.TLSCertFile, "tls-cert", cfg.TLSCertFile, "Path to TLS certificate file for HTTPS")
	flag.StringVar(&cfg.TLSKeyFile, "tls-key", cfg.TLSKeyFile, "Path to TLS private key file for HTTPS")
	flag.StringVar(&cfg.DBDriver, "db-driver", cfg.DBDriver, "Database driver: sqlite or mysql")
	flag.StringVar(&cfg.DBDSN, "db-dsn", cfg.DBDSN, "Database DSN (file path for sqlite, standard DSN for mysql)")
	flag.IntVar(&cfg.STUNPort1, "stun-port-1", cfg.STUNPort1, "Primary UDP STUN port (0 for ephemeral, <0 to disable)")
	flag.IntVar(&cfg.STUNPort2, "stun-port-2", cfg.STUNPort2, "Secondary UDP STUN port (0 for ephemeral, <0 to disable)")
	flag.IntVar(&cfg.UDPRelayPort, "udp-relay-port", cfg.UDPRelayPort, "Stateless UDP relay port (0 for ephemeral, <0 to disable)")
	flag.StringVar(&cfg.StaticDir, "static-dir", cfg.StaticDir, "Optional path to built SPA directory (e.g. mesh/web/dist)")
	flag.StringVar(&cfg.AdminUser, "admin-user", cfg.AdminUser, "Optional bootstrap admin username")
	flag.StringVar(&cfg.AdminPass, "admin-pass", cfg.AdminPass, "Optional bootstrap admin password")
	flag.StringVar(&cfg.PublicServerURL, "public-url", cfg.PublicServerURL, "Optional public server URL for share links")
	flag.StringVar(&allowedOriginsFlag, "allowed-origins", allowedOriginsFlag, "Optional comma-separated allowed CORS browser origins (e.g. https://sshmon.com,https://www.sshmon.com)")
	flag.BoolVar(&cfg.RequireNodeApproval, "require-node-approval", cfg.RequireNodeApproval, "Opt-in quarantine requiring approval for subsequent new devices (default false)")
	flag.Parse()

	if strings.TrimSpace(allowedOriginsFlag) != "" {
		parts := strings.Split(allowedOriginsFlag, ",")
		origins := make([]string, 0, len(parts))
		for _, p := range parts {
			if trimmed := strings.TrimSpace(p); trimmed != "" {
				origins = append(origins, trimmed)
			}
		}
		cfg.AllowedOrigins = origins
	}

	srv, err := server.New(cfg)
	if err != nil {
		log.Fatalf("sshmon-server init failed: %v", err)
	}

	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()

	errCh := make(chan error, 1)
	go func() {
		log.Printf("sshmon-server listening on %s (db=%s stun=%d/%d udpRelay=%d)",
			cfg.ListenAddr, cfg.DBDriver, srv.STUNPort1(), srv.STUNPort2(), srv.UDPRelayPort())
		errCh <- srv.ListenAndServe()
	}()

	select {
	case <-ctx.Done():
		log.Printf("shutting down sshmon-server...")
		shutCtx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
		defer cancel()
		_ = srv.Shutdown(shutCtx)
	case err := <-errCh:
		if err != nil {
			log.Fatalf("sshmon-server exited with error: %v", err)
		}
	}
}
