// Command xauxat-call-wake runs the call wake service. It is configured by
// environment variables; "xauxat-call-wake healthcheck" probes a running one.
package main

import (
	"context"
	"errors"
	"fmt"
	"io/fs"
	"log"
	"net"
	"net/http"
	"os"
	"os/signal"
	"syscall"
	"time"

	"github.com/eXsoria/XauXat/server/call-wake/internal/api"
	"github.com/eXsoria/XauXat/server/call-wake/internal/apns"
	"github.com/eXsoria/XauXat/server/call-wake/internal/limit"
	"github.com/eXsoria/XauXat/server/call-wake/internal/store"
)

// Exit statuses, after sysexits.h where one fits.
const (
	statusFailure = 1
	statusConfig  = 64 // the environment is incomplete or wrong
	statusNoInput = 66 // the APNs key file cannot be read
)

const (
	defaultListen = ":8080"
	voipTopic     = "pt.exsoria.xauxat.voip"

	registrationLifetime = 45 * 24 * time.Hour
	expiryInterval       = time.Hour
	shutdownTimeout      = 10 * time.Second
	healthcheckTimeout   = 3 * time.Second
)

var apnsHosts = map[string]string{
	"production": "https://api.push.apple.com",
	"sandbox":    "https://api.sandbox.push.apple.com",
}

type config struct {
	listen, db, keyFile, keyID, teamID, topic string
}

// statusError is a failure that sets the exit status of the process. Its
// message names variables, never their values.
type statusError struct {
	status  int
	message string
}

func (e *statusError) Error() string { return e.message }

func failure(status int, format string, args ...any) error {
	return &statusError{status: status, message: fmt.Sprintf(format, args...)}
}

func exitStatus(err error) int {
	var withStatus *statusError
	switch {
	case err == nil:
		return 0
	case errors.As(err, &withStatus):
		return withStatus.status
	}
	return statusFailure
}

// reason drops the path from a file error, because it is the value of a
// variable.
func reason(err error) error {
	var pathErr *fs.PathError
	if errors.As(err, &pathErr) {
		return pathErr.Err
	}
	return err
}

func listenAddress(getenv func(string) string) string {
	if listen := getenv("CALL_WAKE_LISTEN"); listen != "" {
		return listen
	}
	return defaultListen
}

func loadConfig(getenv func(string) string) (config, error) {
	cfg := config{listen: listenAddress(getenv)}
	for _, required := range []struct {
		name  string
		value *string
	}{
		{"CALL_WAKE_DB", &cfg.db},
		{"APNS_KEY_FILE", &cfg.keyFile},
		{"APNS_KEY_ID", &cfg.keyID},
		{"APNS_TEAM_ID", &cfg.teamID},
		{"APNS_VOIP_TOPIC", &cfg.topic},
	} {
		if *required.value = getenv(required.name); *required.value == "" {
			return config{}, failure(statusConfig, "%s is not set", required.name)
		}
	}
	if cfg.topic != voipTopic {
		return config{}, failure(statusConfig, "APNS_VOIP_TOPIC must be %s", voipTopic)
	}
	return cfg, nil
}

// run serves the API until ctx is cancelled.
func run(ctx context.Context, getenv func(string) string) error {
	cfg, err := loadConfig(getenv)
	if err != nil {
		return err
	}
	keyPEM, err := os.ReadFile(cfg.keyFile)
	if err != nil {
		return failure(statusNoInput, "APNS_KEY_FILE cannot be read: %v", reason(err))
	}
	sender, err := apns.New(keyPEM, cfg.keyID, cfg.teamID, cfg.topic, nil, apnsHosts, time.Now)
	if err != nil {
		return failure(statusFailure, "APNS_KEY_FILE: %v", err)
	}
	db, err := store.Open(cfg.db)
	if err != nil {
		return failure(statusFailure, "CALL_WAKE_DB cannot be opened: %v", reason(err))
	}
	defer db.Close()

	listener, err := net.Listen("tcp", cfg.listen)
	if err != nil {
		return failure(statusFailure, "CALL_WAKE_LISTEN: cannot listen on that address")
	}
	srv := &http.Server{
		Handler:           api.New(db, limit.NewRing(3, 30, 300*time.Second, time.Now), sender, time.Now),
		ReadHeaderTimeout: 5 * time.Second,
		ReadTimeout:       10 * time.Second,
		WriteTimeout:      30 * time.Second,
		IdleTimeout:       60 * time.Second,
		MaxHeaderBytes:    8192,
	}

	// The expiry loop must end before the deferred Close of the database.
	ctx, stop := context.WithCancel(ctx)
	expired := make(chan struct{})
	expire(db)
	go func() {
		defer close(expired)
		ticker := time.NewTicker(expiryInterval)
		defer ticker.Stop()
		for {
			select {
			case <-ctx.Done():
				return
			case <-ticker.C:
				expire(db)
			}
		}
	}()
	defer func() {
		stop()
		<-expired
	}()

	serveErr := make(chan error, 1)
	log.Printf("listening on %s", listener.Addr())
	go func() { serveErr <- srv.Serve(listener) }()

	select {
	case err := <-serveErr:
		return fmt.Errorf("serve: %w", err)
	case <-ctx.Done():
	}
	deadline, cancel := context.WithTimeout(context.Background(), shutdownTimeout)
	defer cancel()
	if err := srv.Shutdown(deadline); err != nil {
		srv.Close()
		log.Print("shutdown deadline passed, open connections were closed")
	}
	return nil
}

// expire removes the registrations that were not renewed in time.
func expire(db *store.Store) {
	removed, err := db.Expire(time.Now().Add(-registrationLifetime))
	switch {
	case err != nil:
		// Store errors carry no tokens or identifiers.
		log.Printf("expiry failed: %v", err)
	case removed > 0:
		log.Printf("expired %d registrations", removed)
	}
}

// healthcheck asks the service on this machine whether it is up. It exists
// because the container image has no shell or HTTP client.
func healthcheck(getenv func(string) string) error {
	_, port, err := net.SplitHostPort(listenAddress(getenv))
	if err != nil {
		return errors.New("CALL_WAKE_LISTEN is not a host:port address")
	}
	client := &http.Client{Timeout: healthcheckTimeout}
	res, err := client.Get("http://" + net.JoinHostPort("127.0.0.1", port) + "/healthz")
	if err != nil {
		return err
	}
	res.Body.Close()
	if res.StatusCode != http.StatusOK {
		return fmt.Errorf("healthz answered %d", res.StatusCode)
	}
	return nil
}

func main() {
	if len(os.Args) > 1 && os.Args[1] == "healthcheck" {
		if healthcheck(os.Getenv) != nil {
			os.Exit(statusFailure)
		}
		return
	}
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()
	if err := run(ctx, os.Getenv); err != nil {
		fmt.Fprintln(os.Stderr, "xauxat-call-wake:", err)
		stop()
		os.Exit(exitStatus(err))
	}
}
