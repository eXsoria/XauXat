package main

import (
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/x509"
	"encoding/pem"
	"io"
	"log"
	"maps"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestMain(m *testing.M) {
	log.SetOutput(io.Discard)
	os.Exit(m.Run())
}

func validEnv() map[string]string {
	return map[string]string{
		"CALL_WAKE_LISTEN": "127.0.0.1:9999",
		"CALL_WAKE_DB":     "/data/wake.db",
		"APNS_KEY_FILE":    "/run/secrets/apns.p8",
		"APNS_KEY_ID":      "KEYID12345",
		"APNS_TEAM_ID":     "TEAMID1234",
		"APNS_VOIP_TOPIC":  "pt.exsoria.xauxat.voip",
	}
}

func getenv(env map[string]string) func(string) string {
	return func(name string) string { return env[name] }
}

func TestLoadConfig(t *testing.T) {
	cfg, err := loadConfig(getenv(validEnv()))
	if err != nil {
		t.Fatal(err)
	}
	want := config{
		listen: "127.0.0.1:9999", db: "/data/wake.db", keyFile: "/run/secrets/apns.p8",
		keyID: "KEYID12345", teamID: "TEAMID1234", topic: "pt.exsoria.xauxat.voip",
	}
	if cfg != want {
		t.Errorf("config = %+v, want %+v", cfg, want)
	}

	env := validEnv()
	delete(env, "CALL_WAKE_LISTEN")
	if cfg, err := loadConfig(getenv(env)); err != nil || cfg.listen != ":8080" {
		t.Errorf("default listen = %q, %v, want :8080", cfg.listen, err)
	}

	for _, name := range []string{"CALL_WAKE_DB", "APNS_KEY_FILE", "APNS_KEY_ID", "APNS_TEAM_ID", "APNS_VOIP_TOPIC"} {
		env := validEnv()
		delete(env, name)
		assertConfigError(t, env, name)
	}

	env = validEnv()
	env["APNS_VOIP_TOPIC"] = "pt.exsoria.other"
	assertConfigError(t, env, "APNS_VOIP_TOPIC")
}

// assertConfigError checks that env is rejected with one line that names the
// variable and quotes no value.
func assertConfigError(t *testing.T, env map[string]string, name string) {
	t.Helper()
	_, err := loadConfig(getenv(env))
	if err == nil {
		t.Fatalf("loadConfig accepted a bad %s", name)
	}
	if status := exitStatus(err); status != 64 {
		t.Errorf("%s: exit status = %d, want 64", name, status)
	}
	msg := err.Error()
	if !strings.Contains(msg, name) || strings.Contains(msg, "\n") {
		t.Errorf("error %q does not name %s on one line", msg, name)
	}
	for variable, value := range env {
		// The required topic is a fixed public value that the message may state.
		if value != "" && value != "pt.exsoria.xauxat.voip" && strings.Contains(msg, value) {
			t.Errorf("error %q quotes the value of %s", msg, variable)
		}
	}
}

func testKeyPEM(t *testing.T) []byte {
	t.Helper()
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	der, err := x509.MarshalPKCS8PrivateKey(key)
	if err != nil {
		t.Fatal(err)
	}
	return pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: der})
}

func TestExitStatus(t *testing.T) {
	dir := t.TempDir()
	keyFile := filepath.Join(dir, "key.p8")
	if err := os.WriteFile(keyFile, testKeyPEM(t), 0o600); err != nil {
		t.Fatal(err)
	}
	badKeyFile := filepath.Join(dir, "bad.p8")
	if err := os.WriteFile(badKeyFile, []byte("not a key"), 0o600); err != nil {
		t.Fatal(err)
	}
	env := validEnv()
	env["CALL_WAKE_LISTEN"] = "127.0.0.1:0"
	env["CALL_WAKE_DB"] = filepath.Join(dir, "wake.db")
	env["APNS_KEY_FILE"] = keyFile

	// A cancelled context stops the service as soon as it has started.
	ctx, cancel := context.WithCancel(context.Background())
	cancel()

	for _, test := range []struct {
		name        string
		change      map[string]string
		status      int
		mentionsVar string
	}{
		{name: "clean shutdown", status: 0},
		{name: "missing variable", change: map[string]string{"APNS_KEY_ID": ""}, status: 64, mentionsVar: "APNS_KEY_ID"},
		{name: "wrong topic", change: map[string]string{"APNS_VOIP_TOPIC": "wrong"}, status: 64, mentionsVar: "APNS_VOIP_TOPIC"},
		{name: "unreadable key", change: map[string]string{"APNS_KEY_FILE": filepath.Join(dir, "absent.p8")}, status: 66, mentionsVar: "APNS_KEY_FILE"},
		{name: "unparsable key", change: map[string]string{"APNS_KEY_FILE": badKeyFile}, status: 1, mentionsVar: "APNS_KEY_FILE"},
		{name: "database", change: map[string]string{"CALL_WAKE_DB": filepath.Join(dir, "absent", "wake.db")}, status: 1, mentionsVar: "CALL_WAKE_DB"},
		{name: "listen address", change: map[string]string{"CALL_WAKE_LISTEN": "nonsense"}, status: 1, mentionsVar: "CALL_WAKE_LISTEN"},
	} {
		t.Run(test.name, func(t *testing.T) {
			changed := maps.Clone(env)
			maps.Copy(changed, test.change)
			err := run(ctx, getenv(changed))
			if status := exitStatus(err); status != test.status {
				t.Fatalf("exit status = %d (%v), want %d", status, err, test.status)
			}
			if err == nil {
				return
			}
			if !strings.Contains(err.Error(), test.mentionsVar) || strings.Contains(err.Error(), dir) {
				t.Errorf("error %q must name %s and no path", err, test.mentionsVar)
			}
		})
	}
}

func TestHealthcheck(t *testing.T) {
	status := http.StatusOK
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodGet || r.URL.Path != "/healthz" {
			t.Errorf("healthcheck sent %s %s", r.Method, r.URL.Path)
		}
		w.WriteHeader(status)
	}))
	defer srv.Close()

	// Only the port of the listen address is used, and nothing else is needed.
	env := map[string]string{"CALL_WAKE_LISTEN": "0.0.0.0:" + srv.URL[strings.LastIndex(srv.URL, ":")+1:]}
	if err := healthcheck(getenv(env)); err != nil {
		t.Errorf("healthy service: %v", err)
	}
	status = http.StatusServiceUnavailable
	if healthcheck(getenv(env)) == nil {
		t.Error("status 503 was reported healthy")
	}
	srv.Close()
	if healthcheck(getenv(env)) == nil {
		t.Error("closed server was reported healthy")
	}
}
