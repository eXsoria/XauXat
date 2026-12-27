package apns

import (
	"context"
	"crypto/ecdsa"
	"crypto/ed25519"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"crypto/x509"
	"encoding/base64"
	"encoding/json"
	"encoding/pem"
	"errors"
	"io"
	"math/big"
	"net/http"
	"net/http/httptest"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"
)

const (
	testKeyID  = "KEYID12345"
	testTeamID = "TEAMID1234"
	testTopic  = "pt.exsoria.xauxat.voip"
)

var (
	testToken   = strings.Repeat("0a1b2c3d", 8)
	testPayload = []byte(`{"v":1,"cap":"c","call":"d","ts":1,"sig":"s"}`)
)

type request struct {
	method, path, body string
	protoMajor         int
	header             http.Header
}

type reply struct {
	status int
	body   string
}

// fakeAPNs records requests and answers them with the queued replies, in order.
// The last reply repeats; with none queued it answers 200.
type fakeAPNs struct {
	srv *httptest.Server

	mu       sync.Mutex
	replies  []reply
	requests []request
}

func newFakeAPNs(t *testing.T, replies ...reply) *fakeAPNs {
	t.Helper()
	f := &fakeAPNs{replies: replies}
	f.srv = httptest.NewUnstartedServer(http.HandlerFunc(f.serve))
	f.srv.EnableHTTP2 = true
	f.srv.StartTLS()
	t.Cleanup(f.srv.Close)
	return f
}

func (f *fakeAPNs) serve(w http.ResponseWriter, r *http.Request) {
	body, _ := io.ReadAll(r.Body)
	f.mu.Lock()
	f.requests = append(f.requests, request{r.Method, r.URL.Path, string(body), r.ProtoMajor, r.Header.Clone()})
	rep := reply{status: http.StatusOK}
	if len(f.replies) > 0 {
		rep = f.replies[0]
		if len(f.replies) > 1 {
			f.replies = f.replies[1:]
		}
	}
	f.mu.Unlock()
	w.WriteHeader(rep.status)
	io.WriteString(w, rep.body)
}

func (f *fakeAPNs) received() []request {
	f.mu.Lock()
	defer f.mu.Unlock()
	return append([]request(nil), f.requests...)
}

type clock struct{ t time.Time }

func (c *clock) now() time.Time { return c.t }

func newKey(t *testing.T, curve elliptic.Curve) *ecdsa.PrivateKey {
	t.Helper()
	key, err := ecdsa.GenerateKey(curve, rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	return key
}

func encodeKey(t *testing.T, key any) []byte {
	t.Helper()
	der, err := x509.MarshalPKCS8PrivateKey(key)
	if err != nil {
		t.Fatal(err)
	}
	return pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: der})
}

func hostsFor(url string) map[string]string {
	return map[string]string{"production": url, "sandbox": url}
}

func newSender(t *testing.T, f *fakeAPNs) (*Sender, *ecdsa.PublicKey, *clock) {
	t.Helper()
	key := newKey(t, elliptic.P256())
	clk := &clock{t: time.Unix(1_800_000_000, 0)}
	s, err := New(encodeKey(t, key), testKeyID, testTeamID, testTopic, f.srv.Client(), hostsFor(f.srv.URL), clk.now)
	if err != nil {
		t.Fatal(err)
	}
	return s, &key.PublicKey, clk
}

func ring(s *Sender) error {
	return s.Ring(context.Background(), testToken, "production", testPayload, time.Unix(1_800_000_060, 0))
}

func bearer(t *testing.T, r request) string {
	t.Helper()
	jwt, ok := strings.CutPrefix(r.header.Get("authorization"), "bearer ")
	if !ok {
		t.Fatalf("authorization = %q, want a bearer token", r.header.Get("authorization"))
	}
	return jwt
}

func TestRingSendsVoipHeadersAndBody(t *testing.T) {
	for _, env := range []string{"production", "sandbox"} {
		t.Run(env, func(t *testing.T) {
			used, other := newFakeAPNs(t), newFakeAPNs(t)
			s, _, _ := newSender(t, used)
			// Both test servers share one certificate, so one client trusts both.
			s.hosts = map[string]string{"production": other.srv.URL, "sandbox": other.srv.URL}
			s.hosts[env] = used.srv.URL

			expires := time.Unix(1_800_000_060, 0)
			if err := s.Ring(context.Background(), testToken, env, testPayload, expires); err != nil {
				t.Fatalf("Ring: %v", err)
			}
			if n := len(other.received()); n != 0 {
				t.Errorf("other environment got %d requests", n)
			}
			reqs := used.received()
			if len(reqs) != 1 {
				t.Fatalf("got %d requests, want 1", len(reqs))
			}
			r := reqs[0]
			if r.method != http.MethodPost || r.path != "/3/device/"+testToken {
				t.Errorf("request = %s %s", r.method, r.path)
			}
			if r.protoMajor != 2 {
				t.Errorf("ProtoMajor = %d, want 2", r.protoMajor)
			}
			for name, want := range map[string]string{
				"apns-push-type":  "voip",
				"apns-topic":      testTopic,
				"apns-priority":   "10",
				"apns-expiration": strconv.FormatInt(expires.Unix(), 10),
				"content-type":    "application/json",
			} {
				if got := r.header.Get(name); got != want {
					t.Errorf("%s = %q, want %q", name, got, want)
				}
			}
			if r.body != string(testPayload) {
				t.Errorf("body = %q, want %q", r.body, testPayload)
			}
		})
	}
}

func TestProviderTokenIsValidES256(t *testing.T) {
	f := newFakeAPNs(t)
	s, pub, clk := newSender(t, f)
	// Repeat so that some r or s values are short and need zero padding.
	for i := range 600 {
		clk.t = clk.t.Add(time.Hour)
		if err := ring(s); err != nil {
			t.Fatalf("Ring: %v", err)
		}
		parts := strings.Split(bearer(t, f.received()[i]), ".")
		if len(parts) != 3 {
			t.Fatalf("JWT has %d parts, want 3", len(parts))
		}
		decoded := make([][]byte, 3)
		for j, part := range parts {
			b, err := base64.RawURLEncoding.DecodeString(part)
			if err != nil {
				t.Fatalf("part %d is not unpadded base64url: %v", j, err)
			}
			decoded[j] = b
		}

		var header, claims map[string]any
		if err := json.Unmarshal(decoded[0], &header); err != nil {
			t.Fatal(err)
		}
		if err := json.Unmarshal(decoded[1], &claims); err != nil {
			t.Fatal(err)
		}
		if len(header) != 2 || header["alg"] != "ES256" || header["kid"] != testKeyID {
			t.Fatalf("header = %v", header)
		}
		if len(claims) != 2 || claims["iss"] != testTeamID || claims["iat"] != float64(clk.t.Unix()) {
			t.Fatalf("claims = %v", claims)
		}

		sig := decoded[2]
		if len(sig) != 64 {
			t.Fatalf("signature is %d bytes, want 64", len(sig))
		}
		digest := sha256.Sum256([]byte(parts[0] + "." + parts[1]))
		if !ecdsa.Verify(pub, digest[:], new(big.Int).SetBytes(sig[:32]), new(big.Int).SetBytes(sig[32:])) {
			t.Fatal("signature does not verify")
		}
	}
}

func TestProviderTokenReusedFor50Minutes(t *testing.T) {
	f := newFakeAPNs(t)
	s, _, clk := newSender(t, f)
	start := clk.t
	for _, age := range []time.Duration{0, 50*time.Minute - time.Second, 50 * time.Minute, 51 * time.Minute} {
		clk.t = start.Add(age)
		if err := ring(s); err != nil {
			t.Fatalf("Ring at %v: %v", age, err)
		}
	}
	reqs := f.received()
	if bearer(t, reqs[1]) != bearer(t, reqs[0]) {
		t.Error("token was not reused before 50 minutes")
	}
	if bearer(t, reqs[2]) == bearer(t, reqs[1]) {
		t.Error("token was reused at 50 minutes")
	}
	if bearer(t, reqs[3]) != bearer(t, reqs[2]) {
		t.Error("renewed token was not cached")
	}
}

func TestRingIsSafeForConcurrentUse(t *testing.T) {
	f := newFakeAPNs(t)
	s, _, _ := newSender(t, f)
	var wg sync.WaitGroup
	for range 20 {
		wg.Go(func() {
			if err := ring(s); err != nil {
				t.Errorf("Ring: %v", err)
			}
		})
	}
	wg.Wait()
	reqs := f.received()
	for _, r := range reqs {
		if bearer(t, r) != bearer(t, reqs[0]) {
			t.Fatal("concurrent rings used different provider tokens")
		}
	}
}

// assertRejected checks that err wraps want and no other sentinel, and that it
// says why without naming the device.
func assertRejected(t *testing.T, err, want error, status int, reason string) {
	t.Helper()
	if !errors.Is(err, want) {
		t.Fatalf("error = %v, want %v", err, want)
	}
	other := ErrTemporary
	if want == ErrTemporary {
		other = ErrTokenGone
	}
	if errors.Is(err, other) {
		t.Errorf("error %v also wraps %v", err, other)
	}
	for _, part := range []string{"status " + strconv.Itoa(status), "reason " + strconv.Quote(reason)} {
		if !strings.Contains(err.Error(), part) {
			t.Errorf("error %q does not contain %q", err, part)
		}
	}
	if strings.Contains(err.Error(), testToken) {
		t.Errorf("error %q contains the device token", err)
	}
}

func checkMapping(t *testing.T, want error, cases []struct {
	status int
	body   string
	reason string
}) {
	t.Helper()
	for _, c := range cases {
		t.Run(strconv.Itoa(c.status)+" "+c.reason, func(t *testing.T) {
			f := newFakeAPNs(t, reply{c.status, c.body})
			s, _, _ := newSender(t, f)
			assertRejected(t, ring(s), want, c.status, c.reason)
			if n := len(f.received()); n != 1 {
				t.Errorf("sent %d requests, want 1", n)
			}
		})
	}
}

func TestTokenGoneMapping(t *testing.T) {
	checkMapping(t, ErrTokenGone, []struct {
		status int
		body   string
		reason string
	}{
		{410, `{"reason":"Unregistered","timestamp":1}`, "Unregistered"},
		{410, ``, ""},
		{400, `{"reason":"BadDeviceToken"}`, "BadDeviceToken"},
		{400, `{"reason":"Unregistered"}`, "Unregistered"},
		{400, `{"reason":"DeviceTokenNotForTopic"}`, "DeviceTokenNotForTopic"},
	})
}

func TestServerErrorIsTemporary(t *testing.T) {
	checkMapping(t, ErrTemporary, []struct {
		status int
		body   string
		reason string
	}{
		{500, `{"reason":"InternalServerError"}`, "InternalServerError"},
		{503, `not json`, ""},
		{429, `{"reason":"TooManyRequests"}`, "TooManyRequests"},
		{400, `{"reason":"BadTopic"}`, "BadTopic"},
		{400, ``, ""},
		{403, `{"reason":"InvalidProviderToken"}`, "InvalidProviderToken"},
		// Only the first 4096 bytes are read, so this reason is cut off.
		{400, `{"reason":"BadDeviceToken","x":"` + strings.Repeat("a", 5000) + `"}`, ""},
	})
}

var expired = reply{403, `{"reason":"ExpiredProviderToken"}`}

func TestExpiredProviderTokenDoesNotRetryExpiredWake(t *testing.T) {
	f := newFakeAPNs(t, expired, reply{status: 200})
	s, _, clk := newSender(t, f)
	s.now = func() time.Time {
		if len(f.received()) != 0 {
			return clk.t.Add(time.Minute)
		}
		return clk.t
	}
	if err := ring(s); !errors.Is(err, ErrTemporary) || len(f.received()) != 1 {
		t.Fatalf("expired wake: err = %v, requests = %d", err, len(f.received()))
	}
}

func TestExpiredProviderTokenRetriesOnce(t *testing.T) {
	cases := []struct {
		name    string
		replies []reply
		want    error
		status  int
		reason  string
	}{
		{"then accepted", []reply{expired, {status: 200}}, nil, 0, ""},
		{"then expired again", []reply{expired}, ErrTemporary, 403, "ExpiredProviderToken"},
		{"then token gone", []reply{expired, {410, `{"reason":"Unregistered"}`}}, ErrTokenGone, 410, "Unregistered"},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			f := newFakeAPNs(t, c.replies...)
			s, _, _ := newSender(t, f)
			err := ring(s)
			if c.want == nil {
				if err != nil {
					t.Fatalf("Ring: %v", err)
				}
			} else {
				assertRejected(t, err, c.want, c.status, c.reason)
			}
			reqs := f.received()
			if len(reqs) != 2 {
				t.Fatalf("sent %d requests, want 2", len(reqs))
			}
			if bearer(t, reqs[0]) == bearer(t, reqs[1]) {
				t.Error("retry reused the expired provider token")
			}
			if reqs[1].body != string(testPayload) || reqs[1].path != reqs[0].path {
				t.Errorf("retry = %s %q", reqs[1].path, reqs[1].body)
			}
		})
	}
}

func TestTransportErrorIsTemporaryAndHidesToken(t *testing.T) {
	f := newFakeAPNs(t)
	s, _, _ := newSender(t, f)
	f.srv.Close()
	err := ring(s)
	if !errors.Is(err, ErrTemporary) {
		t.Fatalf("error = %v, want ErrTemporary", err)
	}
	if strings.Contains(err.Error(), testToken) {
		t.Errorf("error %q contains the device token", err)
	}
}

func TestInvalidHostURLHidesToken(t *testing.T) {
	f := newFakeAPNs(t)
	s, _, _ := newSender(t, f)
	s.hosts["production"] = "://bad"
	err := ring(s)
	if err == nil {
		t.Fatal("Ring succeeded with an invalid host")
	}
	if strings.Contains(err.Error(), testToken) {
		t.Errorf("error %q contains the device token", err)
	}
}

func TestCanceledContextStopsRing(t *testing.T) {
	f := newFakeAPNs(t)
	s, _, _ := newSender(t, f)
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	err := s.Ring(ctx, testToken, "production", testPayload, time.Unix(0, 0))
	if !errors.Is(err, context.Canceled) || !errors.Is(err, ErrTemporary) {
		t.Errorf("error = %v, want context.Canceled and ErrTemporary", err)
	}
	if n := len(f.received()); n != 0 {
		t.Errorf("sent %d requests, want 0", n)
	}
}

func TestUnknownEnvRejected(t *testing.T) {
	f := newFakeAPNs(t)
	s, _, _ := newSender(t, f)
	err := s.Ring(context.Background(), testToken, "staging", testPayload, time.Unix(0, 0))
	if err == nil || errors.Is(err, ErrTokenGone) || errors.Is(err, ErrTemporary) {
		t.Errorf("error = %v, want a plain error", err)
	}
	if n := len(f.received()); n != 0 {
		t.Errorf("sent %d requests, want 0", n)
	}
}

func TestNewRejectsBadConfiguration(t *testing.T) {
	good := encodeKey(t, newKey(t, elliptic.P256()))
	_, edKey, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	block, _ := pem.Decode(good)
	hosts := hostsFor("https://apns.invalid")

	cases := []struct {
		name                 string
		keyPEM               []byte
		keyID, teamID, topic string
		hosts                map[string]string
	}{
		{"no PEM block", []byte("nonsense"), testKeyID, testTeamID, testTopic, hosts},
		{"wrong PEM type", pem.EncodeToMemory(&pem.Block{Type: "EC PRIVATE KEY", Bytes: block.Bytes}), testKeyID, testTeamID, testTopic, hosts},
		{"bad DER", pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: []byte("junk")}), testKeyID, testTeamID, testTopic, hosts},
		{"other key type", encodeKey(t, edKey), testKeyID, testTeamID, testTopic, hosts},
		{"other curve", encodeKey(t, newKey(t, elliptic.P384())), testKeyID, testTeamID, testTopic, hosts},
		{"empty keyID", good, "", testTeamID, testTopic, hosts},
		{"empty teamID", good, testKeyID, "", testTopic, hosts},
		{"empty topic", good, testKeyID, testTeamID, "", hosts},
		{"no production host", good, testKeyID, testTeamID, testTopic, map[string]string{"sandbox": "https://a"}},
		{"no sandbox host", good, testKeyID, testTeamID, testTopic, map[string]string{"production": "https://a"}},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			s, err := New(c.keyPEM, c.keyID, c.teamID, c.topic, nil, c.hosts, time.Now)
			if err == nil || s != nil {
				t.Fatalf("New = %v, %v, want an error", s, err)
			}
			if body := strings.Split(string(c.keyPEM), "\n"); len(body) > 1 && strings.Contains(err.Error(), body[1]) {
				t.Errorf("error %q contains key material", err)
			}
		})
	}
}

func TestNewDefaultsToClientWithTimeout(t *testing.T) {
	s, err := New(encodeKey(t, newKey(t, elliptic.P256())), testKeyID, testTeamID, testTopic, nil, hostsFor("https://apns.invalid"), time.Now)
	if err != nil {
		t.Fatal(err)
	}
	if s.client == nil || s.client.Timeout != 10*time.Second {
		t.Errorf("client = %+v, want a 10s timeout", s.client)
	}
}
