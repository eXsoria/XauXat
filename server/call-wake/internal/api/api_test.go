package api

import (
	"bytes"
	"context"
	"crypto/aes"
	"crypto/cipher"
	"crypto/ecdh"
	"crypto/ed25519"
	"crypto/hkdf"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/eXsoria/XauXat/server/call-wake/internal/apns"
	"github.com/eXsoria/XauXat/server/call-wake/internal/limit"
	"github.com/eXsoria/XauXat/server/call-wake/internal/store"
	"github.com/eXsoria/XauXat/server/call-wake/internal/wire"
)

const testNow = 1798300000

func TestMain(m *testing.M) {
	log.SetOutput(io.Discard)
	os.Exit(m.Run())
}

type vectorKey struct {
	Seed string `json:"seed"`
	Key  string `json:"key"`
	ID   string `json:"id"`
}

type vectors struct {
	Reg        vectorKey `json:"reg"`
	Ring       vectorKey `json:"ring"`
	RingKeys   string    `json:"ring_keys"`
	Push       vectorKey `json:"push"`
	Token      string    `json:"token"`
	Env        string    `json:"env"`
	Call       string    `json:"call"`
	TS         int64     `json:"ts"`
	Signatures struct {
		Register string `json:"register"`
		Caps     string `json:"caps"`
		Ring     string `json:"ring"`
	} `json:"signatures"`
}

type pushed struct {
	token, env string
	payload    []byte
	ctx        context.Context
	expires    time.Time
	deadline   time.Duration // time left on the context, zero if it has no deadline
}

type fakePusher struct {
	calls  []pushed
	err    error
	during func() // runs while the push is in flight
}

func (p *fakePusher) Ring(ctx context.Context, token, env string, payload []byte, expires time.Time) error {
	call := pushed{ctx: ctx, token: token, env: env, payload: bytes.Clone(payload), expires: expires}
	if deadline, ok := ctx.Deadline(); ok {
		call.deadline = time.Until(deadline)
	}
	p.calls = append(p.calls, call)
	if p.during != nil {
		p.during()
	}
	return p.err
}

type harness struct {
	t       *testing.T
	v       vectors
	store   *store.Store
	pusher  *fakePusher
	handler http.Handler
	regKey  ed25519.PrivateKey
	ringKey ed25519.PrivateKey
	allowed map[string][]ed25519.PublicKey // ring keys by registration id
	now     int64                          // the clock of the service and its limiters, in Unix seconds
}

func newHarness(t *testing.T) *harness {
	t.Helper()
	data, err := os.ReadFile("../../testdata/vectors.json")
	if err != nil {
		t.Fatal(err)
	}
	h := &harness{t: t, pusher: &fakePusher{}, allowed: map[string][]ed25519.PublicKey{}, now: testNow}
	if err := json.Unmarshal(data, &h.v); err != nil {
		t.Fatal(err)
	}
	h.regKey = keyFromSeed(t, h.v.Reg.Seed)
	h.ringKey = keyFromSeed(t, h.v.Ring.Seed)

	h.store, err = store.Open(filepath.Join(t.TempDir(), "wake.db"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { h.store.Close() })
	clock := func() time.Time { return time.Unix(h.now, 0) }
	h.handler = New(h.store, limit.NewRing(3, 30, 300*time.Second, clock), h.pusher, clock)
	return h
}

func keyFromSeed(t *testing.T, seed string) ed25519.PrivateKey {
	t.Helper()
	b, err := base64.RawURLEncoding.DecodeString(seed)
	if err != nil {
		t.Fatal(err)
	}
	return ed25519.NewKeyFromSeed(b)
}

func sign(key ed25519.PrivateKey, msg []byte) string {
	return base64.RawURLEncoding.EncodeToString(ed25519.Sign(key, msg))
}

func publicKey(key ed25519.PrivateKey) (string, ed25519.PublicKey) {
	pub := key.Public().(ed25519.PublicKey)
	return base64.RawURLEncoding.EncodeToString(pub), pub
}

func (h *harness) do(method, path, body string) *httptest.ResponseRecorder {
	h.t.Helper()
	req := httptest.NewRequest(method, path, strings.NewReader(body))
	res := httptest.NewRecorder()
	h.handler.ServeHTTP(res, req)
	return res
}

func (h *harness) post(path string, body map[string]any) *httptest.ResponseRecorder {
	h.t.Helper()
	data, err := json.Marshal(body)
	if err != nil {
		h.t.Fatal(err)
	}
	return h.do(http.MethodPost, path, string(data))
}

// expect checks the status and the body: the error object for a code, nothing
// for an empty one.
func (h *harness) expect(res *httptest.ResponseRecorder, status int, code string) {
	h.t.Helper()
	want := ""
	if code != "" {
		want = fmt.Sprintf(`{"error":%q}`, code)
		if got := res.Header().Get("Content-Type"); got != "application/json" {
			h.t.Errorf("Content-Type = %q, want application/json", got)
		}
	}
	if res.Code != status || res.Body.String() != want {
		h.t.Fatalf("response = %d %q, want %d %q", res.Code, res.Body.String(), status, want)
	}
}

// vectorRegister, vectorCaps and vectorRing are the requests of the shared
// test vectors, signatures included.
func (h *harness) vectorRegister() map[string]any {
	return map[string]any{"reg_key": h.v.Reg.Key, "token": h.v.Token, "env": h.v.Env, "push_key": h.v.Push.Key, "ts": h.v.TS, "sig": h.v.Signatures.Register}
}

func (h *harness) vectorCaps() map[string]any {
	return map[string]any{"reg": h.v.Reg.ID, "ring_keys": h.v.RingKeys, "ts": h.v.TS, "sig": h.v.Signatures.Caps}
}

func (h *harness) vectorRing() map[string]any {
	return map[string]any{"cap": h.v.Ring.ID, "call": h.v.Call, "ts": h.v.TS, "sig": h.v.Signatures.Ring}
}

func (h *harness) ringRequest(call string, ts int64) map[string]any {
	return map[string]any{"cap": h.v.Ring.ID, "call": call, "ts": ts, "sig": sign(h.ringKey, wire.RingMsg(h.v.Ring.ID, call, ts))}
}

func (h *harness) registerRequest(key ed25519.PrivateKey, token string, ts int64) map[string]any {
	encoded, pub := publicKey(key)
	return map[string]any{"reg_key": encoded, "token": token, "env": h.v.Env, "push_key": h.v.Push.Key, "ts": ts,
		"sig": sign(key, wire.RegisterMsg(wire.ID(pub), token, h.v.Env, h.v.Push.Key, ts))}
}

// capsRequest is signed by device and allows the given ring keys, filled up to
// count with others.
func (h *harness) capsRequest(device ed25519.PrivateKey, count int, ts int64, ringKeys ...ed25519.PrivateKey) map[string]any {
	keys := make([][]byte, 0, count)
	for _, key := range ringKeys {
		_, pub := publicKey(key)
		keys = append(keys, pub)
	}
	for i := len(keys); i < count; i++ {
		_, pub := publicKey(deviceKey(100_000 + i))
		keys = append(keys, pub)
	}
	slices.SortFunc(keys, bytes.Compare)
	joined := base64.RawURLEncoding.EncodeToString(bytes.Join(keys, nil))
	_, pub := publicKey(device)
	return map[string]any{"reg": wire.ID(pub), "ring_keys": joined, "ts": ts,
		"sig": sign(device, wire.CapsMsg(wire.ID(pub), joined, ts))}
}

func (h *harness) pushKey() []byte {
	h.t.Helper()
	key, err := wire.DecodePushKey(h.v.Push.Key)
	if err != nil {
		h.t.Fatal(err)
	}
	return key
}

// setUp registers the vector device and allows the vector ring key.
func (h *harness) setUp() {
	h.t.Helper()
	h.expect(h.post("/v1/register", h.vectorRegister()), 201, "")
	h.expect(h.post("/v1/caps", h.vectorCaps()), 204, "")
}

func (h *harness) expectPushes(n int) {
	h.t.Helper()
	if len(h.pusher.calls) != n {
		h.t.Fatalf("pushes = %d, want %d", len(h.pusher.calls), n)
	}
}

func TestRegisterThenRingPushesSignedPayload(t *testing.T) {
	h := newHarness(t)
	h.setUp()
	h.expect(h.post("/v1/ring", h.vectorRing()), 202, "")

	h.expectPushes(1)
	got := h.pusher.calls[0]
	if got.token != h.v.Token || got.env != h.v.Env {
		t.Errorf("push went to %q in %q, want the vector's token and env", got.token, got.env)
	}
	if want := time.Unix(h.v.TS+60, 0); !got.expires.Equal(want) {
		t.Errorf("expires = %v, want %v", got.expires, want)
	}
	if got.deadline <= 14*time.Second || got.deadline > 15*time.Second {
		t.Errorf("push context deadline in %v, want 15s", got.deadline)
	}
	want := fmt.Sprintf(`{"v":1,"cap":"%s","call":"%s","ts":%d,"sig":"%s"}`, h.v.Ring.ID, h.v.Call, h.v.TS, h.v.Signatures.Ring)
	if opened := h.open(got.payload); opened != want {
		t.Errorf("payload holds %s, want %s", opened, want)
	}
}

// open decrypts a push as the device does, without the code of the service.
func (h *harness) open(payload []byte) string {
	h.t.Helper()
	var push struct {
		V   int    `json:"v"`
		Box string `json:"box"`
	}
	dec := json.NewDecoder(bytes.NewReader(payload))
	dec.DisallowUnknownFields()
	if err := dec.Decode(&push); err != nil || push.V != 1 {
		h.t.Fatalf("push = %s: %v", payload, err)
	}
	box, err := base64.RawURLEncoding.DecodeString(push.Box)
	if err != nil || len(box) < 32 {
		h.t.Fatalf("box: %v", err)
	}
	seed, err := base64.RawURLEncoding.DecodeString(h.v.Push.Seed)
	if err != nil {
		h.t.Fatal(err)
	}
	device, err := ecdh.X25519().NewPrivateKey(seed)
	if err != nil {
		h.t.Fatal(err)
	}
	sender, err := ecdh.X25519().NewPublicKey(box[:32])
	if err != nil {
		h.t.Fatal(err)
	}
	secret, err := device.ECDH(sender)
	if err != nil {
		h.t.Fatal(err)
	}
	info := "xauxat-call-wake/v1/push\n" + string(box[:32]) + string(device.PublicKey().Bytes())
	material, err := hkdf.Key(sha256.New, secret, nil, info, 44)
	if err != nil {
		h.t.Fatal(err)
	}
	block, err := aes.NewCipher(material[:32])
	if err != nil {
		h.t.Fatal(err)
	}
	gcm, err := cipher.NewGCM(block)
	if err != nil {
		h.t.Fatal(err)
	}
	opened, err := gcm.Open(nil, material[32:], box[32:], nil)
	if err != nil {
		h.t.Fatalf("the device cannot open the push: %v", err)
	}
	return string(opened)
}

func TestPushesCannotBeLinked(t *testing.T) {
	h := newHarness(t)
	h.setUp()
	h.expect(h.ringWith(h.ringKey, 1), 202, "")
	h.expect(h.ringWith(h.ringKey, 2), 202, "")
	h.expectPushes(2)
	a, b := h.pusher.calls[0].payload, h.pusher.calls[1].payload
	if len(a) != len(b) {
		t.Errorf("pushes of %d and %d bytes", len(a), len(b))
	}
	for _, payload := range [][]byte{a, b} {
		for name, secret := range map[string]string{"cap": h.v.Ring.ID, "call": "00000000-0000", "ring key": h.v.Ring.Key} {
			if bytes.Contains(payload, []byte(secret)) {
				t.Errorf("Apple can read the %s", name)
			}
		}
	}
}

func TestRegisterChangesPushKey(t *testing.T) {
	h := newHarness(t)
	h.setUp()
	// A new key with the same token has to be written, however recent the last one.
	key, err := ecdh.X25519().NewPrivateKey(bytes.Repeat([]byte{8}, 32))
	if err != nil {
		t.Fatal(err)
	}
	h.v.Push.Seed = base64.RawURLEncoding.EncodeToString(key.Bytes())
	h.v.Push.Key = base64.RawURLEncoding.EncodeToString(key.PublicKey().Bytes())
	h.expect(h.post("/v1/register", h.registerRequest(h.regKey, h.v.Token, testNow)), 204, "")
	h.expect(h.post("/v1/ring", h.vectorRing()), 202, "")
	h.open(h.pusher.calls[0].payload)
}

func TestRingUnknownCap(t *testing.T) {
	h := newHarness(t)
	h.expect(h.post("/v1/ring", h.vectorRing()), 404, "unknown_cap")
	h.expectPushes(0)
}

func TestRingBadSignature(t *testing.T) {
	h := newHarness(t)
	h.setUp()
	body := h.vectorRing()
	body["sig"] = sign(h.regKey, wire.RingMsg(h.v.Ring.ID, h.v.Call, h.v.TS))
	h.expect(h.post("/v1/ring", body), 403, "bad_signature")

	// The signature is checked before the timestamp.
	body = h.ringRequest(h.v.Call, testNow-1000)
	body["sig"] = h.v.Signatures.Ring
	h.expect(h.post("/v1/ring", body), 403, "bad_signature")
	h.expectPushes(0)
}

func TestRingStale(t *testing.T) {
	h := newHarness(t)
	h.setUp()
	for _, ts := range []int64{testNow - 121, testNow - 90, testNow - 60, testNow + 121} {
		h.expect(h.post("/v1/ring", h.ringRequest(h.v.Call, ts)), 400, "stale")
	}
	h.expectPushes(0)
	// The limit of the tolerance is still accepted.
	h.expect(h.post("/v1/ring", h.ringRequest(h.v.Call, testNow-59)), 202, "")
	h.expect(h.post("/v1/ring", h.ringRequest("11111111-1111-1111-1111-111111111111", testNow+120)), 202, "")
}

func TestRingRetryDuringFailedPush(t *testing.T) {
	h := newHarness(t)
	h.setUp()
	h.pusher.err = errors.New("temporary failure")
	h.pusher.during = func() {
		h.pusher.during = nil
		h.expect(h.post("/v1/ring", h.vectorRing()), 503, "in_progress")
	}
	h.expect(h.post("/v1/ring", h.vectorRing()), 502, "push_failed")
	h.expectPushes(1)
	h.pusher.err = nil
	h.expect(h.post("/v1/ring", h.vectorRing()), 202, "")
	h.expect(h.post("/v1/ring", h.vectorRing()), 202, "")
	h.expectPushes(2)
}

func TestRingDuplicateDoesNotPushTwice(t *testing.T) {
	h := newHarness(t)
	h.setUp()
	h.expect(h.post("/v1/ring", h.vectorRing()), 202, "")
	h.expect(h.post("/v1/ring", h.vectorRing()), 202, "")
	h.expectPushes(1)
}

func TestRingRateLimited(t *testing.T) {
	h := newHarness(t)
	h.setUp()
	for i := 1; i <= 3; i++ {
		call := fmt.Sprintf("00000000-0000-0000-0000-%012d", i)
		h.expect(h.post("/v1/ring", h.ringRequest(call, testNow)), 202, "")
	}
	h.expect(h.post("/v1/ring", h.ringRequest("00000000-0000-0000-0000-000000000004", testNow)), 429, "rate_limited")
	h.expectPushes(3)
}

func TestRingTokenGoneDropsRegistration(t *testing.T) {
	h := newHarness(t)
	h.setUp()
	h.pusher.err = fmt.Errorf("%w: status 410", apns.ErrTokenGone)
	h.expect(h.post("/v1/ring", h.vectorRing()), 404, "unknown_cap")
	h.expect(h.post("/v1/register", h.vectorRegister()), 201, "")
}

func TestRingTokenGoneKeepsRefreshedRegistration(t *testing.T) {
	h := newHarness(t)
	h.setUp()
	fresh := "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
	h.pusher.err = fmt.Errorf("%w: status 410", apns.ErrTokenGone)
	// The device renews its token after the ring has read the old one.
	h.pusher.during = func() {
		h.expect(h.post("/v1/register", h.registerRequest(h.regKey, fresh, testNow)), 204, "")
	}
	h.expect(h.post("/v1/ring", h.vectorRing()), 404, "unknown_cap")

	_, reg, ok, err := h.store.Capability(h.v.Ring.ID)
	if err != nil || !ok {
		t.Fatalf("capability lost with its registration: ok = %v, err = %v", ok, err)
	}
	if reg.ID != h.v.Reg.ID || reg.Token != fresh {
		t.Errorf("registration %s holds token %s, want %s with the new token", reg.ID, reg.Token, h.v.Reg.ID)
	}
}

func TestRegisterRefreshIs204AndKeepsCaps(t *testing.T) {
	h := newHarness(t)
	h.setUp()
	h.expect(h.post("/v1/register", h.vectorRegister()), 204, "")
	h.expect(h.post("/v1/ring", h.vectorRing()), 202, "")
}

func TestRingPushFailure(t *testing.T) {
	for name, err := range map[string]error{
		"temporary":    fmt.Errorf("%w: status 500", apns.ErrTemporary),
		"not sentinel": errors.New("apns: unknown environment"),
	} {
		t.Run(name, func(t *testing.T) {
			h := newHarness(t)
			h.setUp()
			h.pusher.err = err
			h.expect(h.post("/v1/ring", h.vectorRing()), 502, "push_failed")
			h.expect(h.post("/v1/register", h.vectorRegister()), 204, "")
		})
	}
}

func TestRegisterRejectsMismatchedSignature(t *testing.T) {
	h := newHarness(t)
	body := h.vectorRegister()
	body["sig"] = sign(h.ringKey, wire.RegisterMsg(h.v.Reg.ID, h.v.Token, h.v.Env, h.v.Push.Key, h.v.TS))
	h.expect(h.post("/v1/register", body), 403, "bad_signature")
}

func TestRegisterStale(t *testing.T) {
	h := newHarness(t)
	for _, ts := range []int64{testNow - 301, testNow + 301} {
		h.expect(h.post("/v1/register", h.registerRequest(h.regKey, h.v.Token, ts)), 400, "stale")
	}
	h.expect(h.post("/v1/register", h.registerRequest(h.regKey, h.v.Token, testNow-300)), 201, "")
	h.expect(h.post("/v1/register", h.registerRequest(h.regKey, h.v.Token, testNow+300)), 204, "")
}

func TestRegisterStoreFull(t *testing.T) {
	h := newHarness(t)
	h.handler.(*server).maxRegistrations = 1
	h.expect(h.post("/v1/register", h.vectorRegister()), 201, "")
	other := "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
	h.expect(h.post("/v1/register", h.registerRequest(h.ringKey, other, testNow)), 503, "full")
}

func TestCapsUnknownRegistration(t *testing.T) {
	h := newHarness(t)
	h.expect(h.post("/v1/caps", h.vectorCaps()), 404, "unknown_registration")
}

func TestCapsRejectsBadSignatureAndStale(t *testing.T) {
	h := newHarness(t)
	h.expect(h.post("/v1/register", h.vectorRegister()), 201, "")
	body := h.vectorCaps()
	body["sig"] = h.v.Signatures.Register
	h.expect(h.post("/v1/caps", body), 403, "bad_signature")
	// The signature covers the keys.
	body = h.vectorCaps()
	body["ring_keys"] = h.capsRequest(h.regKey, 64, testNow)["ring_keys"]
	h.expect(h.post("/v1/caps", body), 403, "bad_signature")
	for _, ts := range []int64{testNow - 301, testNow + 301} {
		h.expect(h.post("/v1/caps", h.capsRequest(h.regKey, 64, ts, h.ringKey)), 400, "stale")
	}
	h.expect(h.post("/v1/ring", h.vectorRing()), 404, "unknown_cap")
}

func TestCapsReplaceTheSet(t *testing.T) {
	h := newHarness(t)
	h.setUp()
	added := deviceKey(1)
	h.expect(h.post("/v1/caps", h.capsRequest(h.regKey, 64, testNow, added)), 204, "")
	h.expect(h.ringWith(h.ringKey, 1), 404, "unknown_cap")
	h.expect(h.ringWith(added, 2), 202, "")
	// Up to the largest set.
	h.expect(h.post("/v1/caps", h.capsRequest(h.regKey, 512, testNow, added, h.ringKey)), 204, "")
	h.expect(h.ringWith(h.ringKey, 3), 202, "")
}

func TestCapsOnlyInFixedSizes(t *testing.T) {
	h := newHarness(t)
	h.setUp()
	for _, count := range []int{1, 63, 65, 511} {
		h.expect(h.post("/v1/caps", h.capsRequest(h.regKey, count, testNow, h.ringKey)), 400, "invalid")
	}
	h.expect(h.post("/v1/ring", h.vectorRing()), 202, "")
}

func TestCapsPerRegistrationLimit(t *testing.T) {
	h := newHarness(t)
	h.setUp()
	for range 5 {
		h.expect(h.post("/v1/caps", h.capsRequest(h.regKey, 64, h.now, h.ringKey)), 204, "")
	}
	h.expect(h.post("/v1/caps", h.capsRequest(h.regKey, 64, h.now)), 429, "rate_limited")
	h.expect(h.ringWith(h.ringKey, 1), 202, "")
	h.now += 61
	h.expect(h.post("/v1/caps", h.capsRequest(h.regKey, 64, h.now)), 204, "")
}

func TestForgetAlways204(t *testing.T) {
	h := newHarness(t)
	h.setUp()
	unknown := "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
	h.expect(h.post("/v1/forget", map[string]any{"token": unknown}), 204, "")
	h.expect(h.post("/v1/forget", map[string]any{"token": h.v.Token}), 204, "")
	h.expect(h.post("/v1/ring", h.vectorRing()), 404, "unknown_cap")
}

func TestInvalidRequests(t *testing.T) {
	h := newHarness(t)
	h.setUp()
	requests := map[string]map[string]any{
		"/v1/register": h.vectorRegister(),
		"/v1/forget":   {"token": h.v.Token},
		"/v1/caps":     h.vectorCaps(),
		"/v1/ring":     h.vectorRing(),
	}
	// Each of these is wrong for every field: missing, null, the wrong type or
	// badly formatted.
	for path, valid := range requests {
		for field := range valid {
			for name, value := range map[string]any{"missing": nil, "null": json.RawMessage("null"), "bool": true, "malformed": "x"} {
				body := map[string]any{}
				for k, v := range valid {
					body[k] = v
				}
				if name == "missing" {
					delete(body, field)
				} else {
					body[field] = value
				}
				res := h.post(path, body)
				if res.Code != 400 || res.Body.String() != `{"error":"invalid"}` {
					t.Errorf("%s with %s %s = %d %s, want 400 invalid", path, name, field, res.Code, res.Body)
				}
			}
		}
		data, err := json.Marshal(valid)
		if err != nil {
			t.Fatal(err)
		}
		extra := strings.TrimSuffix(string(data), "}") + `,"extra":1}`
		for _, body := range []string{extra, string(data) + "{}", string(data) + "x", "", "null", "[]", "{"} {
			res := h.do(http.MethodPost, path, body)
			if res.Code != 400 || res.Body.String() != `{"error":"invalid"}` {
				t.Errorf("%s with body %q = %d %s, want 400 invalid", path, body, res.Code, res.Body)
			}
		}
	}
	// Non-canonical identifiers and fractional timestamps.
	body := h.vectorRing()
	body["cap"] = h.v.Ring.ID[:21] + "h" // same 16 bytes, non-zero trailing bits
	h.expect(h.post("/v1/ring", body), 400, "invalid")
	body = h.vectorRing()
	body["ts"] = 1798300000.5
	h.expect(h.post("/v1/ring", body), 400, "invalid")
	h.expectPushes(0)
}

func TestBodyTooLarge(t *testing.T) {
	h := newHarness(t)
	for _, path := range []string{"/v1/register", "/v1/forget", "/v1/ring"} {
		h.expect(h.do(http.MethodPost, path, strings.Repeat(" ", 2049)), 413, "too_large")
	}
	h.expect(h.do(http.MethodPost, "/v1/caps", strings.Repeat(" ", 24*1024+1)), 413, "too_large")
	// 2048 bytes is within the limit.
	body := `{"token":"` + h.v.Token + `"}`
	h.expect(h.do(http.MethodPost, "/v1/forget", body+strings.Repeat(" ", 2048-len(body))), 204, "")
}

func TestOnlyPostAndHealth(t *testing.T) {
	h := newHarness(t)
	for _, path := range []string{"/v1/register", "/v1/forget", "/v1/caps", "/v1/ring"} {
		res := h.do(http.MethodGet, path, "")
		h.expect(res, 405, "method_not_allowed")
		if got := res.Header().Get("Allow"); got != "POST" {
			t.Errorf("GET %s: Allow = %q, want POST", path, got)
		}
	}
	res := h.do(http.MethodPost, "/healthz", "")
	h.expect(res, 405, "method_not_allowed")
	if got := res.Header().Get("Allow"); got != "GET" {
		t.Errorf("POST /healthz: Allow = %q, want GET", got)
	}

	res = h.do(http.MethodGet, "/healthz", "")
	if res.Code != 200 || res.Body.String() != "ok" || !strings.HasPrefix(res.Header().Get("Content-Type"), "text/plain") {
		t.Errorf("GET /healthz = %d %q %q", res.Code, res.Body, res.Header().Get("Content-Type"))
	}

	for _, path := range []string{"/", "/v1", "/v1/ring/", "//v1/ring", "/v1/../v1/ring", "/healthz/", "/nope"} {
		h.expect(h.do(http.MethodPost, path, ""), 404, "not_found")
	}
}

func TestStoreFailureIsInternal(t *testing.T) {
	h := newHarness(t)
	h.store.Close()
	for path, body := range map[string]map[string]any{
		"/v1/register": h.vectorRegister(),
		"/v1/forget":   {"token": h.v.Token},
		"/v1/caps":     h.vectorCaps(),
		"/v1/ring":     h.vectorRing(),
	} {
		h.expect(h.post(path, body), 500, "internal")
	}
}

func TestNothingSensitiveLogged(t *testing.T) {
	var logged bytes.Buffer
	log.SetOutput(&logged)
	t.Cleanup(func() { log.SetOutput(io.Discard) })

	h := newHarness(t)
	h.setUp()
	h.expect(h.post("/v1/ring", h.vectorRing()), 202, "")
	h.expect(h.post("/v1/ring", h.vectorRing()), 202, "")
	h.expect(h.post("/v1/forget", map[string]any{"token": h.v.Token}), 204, "")
	h.expect(h.do(http.MethodPost, "/v1/register", `{"token":"`+h.v.Token+`"}`), 400, "invalid")
	h.expect(h.do(http.MethodPost, "/v1/ring/"+h.v.Token+"?cap="+h.v.Ring.ID, ""), 404, "not_found")
	// A method is client input too.
	h.expect(h.do(h.v.Token, "/v1/ring", ""), 405, "method_not_allowed")

	out := logged.String()
	for name, secret := range map[string]string{
		"token": h.v.Token, "reg": h.v.Reg.ID, "cap": h.v.Ring.ID, "call": h.v.Call,
		"register sig": h.v.Signatures.Register, "caps sig": h.v.Signatures.Caps, "ring keys": h.v.RingKeys, "push key": h.v.Push.Key, "ring sig": h.v.Signatures.Ring,
		"reg key": h.v.Reg.Key, "ring key": h.v.Ring.Key,
	} {
		if strings.Contains(out, secret) {
			t.Errorf("log contains the %s", name)
		}
	}

	want := []string{
		"POST /v1/register 201", "POST /v1/caps 204", "POST /v1/ring 202", "POST /v1/ring 202",
		"POST /v1/forget 204", "POST /v1/register 400", "POST other 404", "other /v1/ring 405",
	}
	lines := strings.Split(strings.TrimSuffix(out, "\n"), "\n")
	if len(lines) != len(want) {
		t.Fatalf("logged %d lines, want %d:\n%s", len(lines), len(want), out)
	}
	for i, line := range lines {
		if !strings.HasSuffix(line, " "+want[i]) {
			t.Errorf("line %d = %q, want it to end in %q", i, line, want[i])
		}
	}
}

// testToken returns a distinct well formed token for each n.
func testToken(n int) string { return fmt.Sprintf("%064x", n+1) }

// deviceKey returns a distinct deterministic private key for each n.
func deviceKey(n int) ed25519.PrivateKey {
	return ed25519.NewKeyFromSeed(fmt.Appendf(nil, "%032d", n))
}

// addRingKeys allows n more ring keys on registration reg, through the store so
// that the limit on additions does not apply.
func (h *harness) addRingKeys(reg string, first, n int) []ed25519.PrivateKey {
	h.t.Helper()
	keys := make([]ed25519.PrivateKey, n)
	for i := range keys {
		keys[i] = deviceKey(first + i)
		_, pub := publicKey(keys[i])
		h.allowed[reg] = append(h.allowed[reg], pub)
	}
	if err := h.store.SetCapabilities(reg, h.allowed[reg]); err != nil {
		h.t.Fatal(err)
	}
	return keys
}

// ringWith rings the capability of key with the n-th call, at the current time.
func (h *harness) ringWith(key ed25519.PrivateKey, n int) *httptest.ResponseRecorder {
	h.t.Helper()
	_, pub := publicKey(key)
	cap, call := wire.ID(pub), fmt.Sprintf("00000000-0000-0000-0000-%012d", n)
	return h.post("/v1/ring", map[string]any{"cap": cap, "call": call, "ts": h.now,
		"sig": sign(key, wire.RingMsg(cap, call, h.now))})
}

func (h *harness) registration(key ed25519.PrivateKey) (store.Registration, bool) {
	h.t.Helper()
	_, pub := publicKey(key)
	reg, ok, err := h.store.Registration(wire.ID(pub))
	if err != nil {
		h.t.Fatal(err)
	}
	return reg, ok
}

func TestRegisterCreationLimit(t *testing.T) {
	h := newHarness(t)
	register := func(n, token int) *httptest.ResponseRecorder {
		return h.post("/v1/register", h.registerRequest(deviceKey(n), testToken(token), h.now))
	}
	for i := range 20 {
		h.expect(register(i, i), 201, "")
	}
	h.expect(register(20, 20), 503, "full")
	if _, ok := h.registration(deviceKey(20)); ok {
		t.Error("the limited registration was stored")
	}
	// A refresh is not a creation, even one that writes.
	h.expect(register(0, 100), 204, "")

	h.now += 61
	h.expect(register(20, 20), 201, "")
}

func TestUnchangedRefreshDoesNotWrite(t *testing.T) {
	h := newHarness(t)
	register := func(token, env string, status int) {
		t.Helper()
		encoded, pub := publicKey(h.regKey)
		h.expect(h.post("/v1/register", map[string]any{"reg_key": encoded, "token": token, "env": env, "push_key": h.v.Push.Key, "ts": h.now,
			"sig": sign(h.regKey, wire.RegisterMsg(wire.ID(pub), token, env, h.v.Push.Key, h.now))}), status, "")
	}
	// expectStored checks the record; Updated moves on every write.
	expectStored := func(token, env string, updated int64) {
		t.Helper()
		reg, ok := h.registration(h.regKey)
		if !ok || reg.Token != token || reg.Env != env || reg.Updated.Unix() != updated {
			t.Fatalf("stored %v %s %s at %d, want %s %s at %d", ok, reg.Token, reg.Env, reg.Updated.Unix(), token, env, updated)
		}
	}
	register(testToken(1), "sandbox", 201)

	h.now += 3599
	register(testToken(1), "sandbox", 204)
	expectStored(testToken(1), "sandbox", testNow)

	h.now++
	register(testToken(1), "sandbox", 204)
	expectStored(testToken(1), "sandbox", testNow+3600)

	h.now++
	register(testToken(2), "sandbox", 204)
	expectStored(testToken(2), "sandbox", testNow+3601)

	h.now++
	register(testToken(2), "production", 204)
	expectStored(testToken(2), "production", testNow+3602)
}

func TestRingPerRegistrationLimit(t *testing.T) {
	h := newHarness(t)
	h.expect(h.post("/v1/register", h.vectorRegister()), 201, "")
	keys := h.addRingKeys(h.v.Reg.ID, 0, 4)
	for i := range 10 {
		h.expect(h.ringWith(keys[i%4], i), 202, "")
	}
	h.expect(h.ringWith(keys[2], 10), 429, "rate_limited")
	h.expectPushes(10)

	h.now += 61
	h.expect(h.ringWith(keys[2], 11), 202, "")
}

// ringKeysOfSevenDevices registers seven devices with three ring keys each, so
// that nine rings per device reach the global push limit and no other.
func (h *harness) ringKeysOfSevenDevices() [][]ed25519.PrivateKey {
	h.t.Helper()
	var keys [][]ed25519.PrivateKey
	for device := range 7 {
		_, pub := publicKey(deviceKey(1000 + device))
		reg := store.Registration{ID: wire.ID(pub), Key: pub, Token: testToken(device), Env: "sandbox", PushKey: h.pushKey(), Updated: time.Unix(h.now, 0)}
		if _, err := h.store.PutRegistration(reg, 100); err != nil {
			h.t.Fatal(err)
		}
		keys = append(keys, h.addRingKeys(reg.ID, 3*device, 3))
	}
	return keys
}

func TestRingGlobalLimit(t *testing.T) {
	h := newHarness(t)
	keys := h.ringKeysOfSevenDevices()
	for i := range 60 {
		h.expect(h.ringWith(keys[i/9][i%3], i), 202, "")
	}
	h.expect(h.ringWith(keys[6][0], 60), 429, "rate_limited")
	h.expectPushes(60)
	// A call already allowed still succeeds, without a push.
	h.expect(h.ringWith(keys[0][0], 0), 202, "")
	h.expectPushes(60)
}

func TestCapsGlobalLimit(t *testing.T) {
	h := newHarness(t)
	for device := range 101 {
		_, pub := publicKey(deviceKey(device))
		reg := store.Registration{ID: wire.ID(pub), Key: pub, Token: testToken(device), Env: "sandbox", PushKey: h.pushKey(), Updated: time.Unix(h.now, 0)}
		if _, err := h.store.PutRegistration(reg, 200); err != nil {
			t.Fatal(err)
		}
	}
	for device := range 100 {
		h.expect(h.post("/v1/caps", h.capsRequest(deviceKey(device), 64, h.now)), 204, "")
	}
	h.expect(h.post("/v1/caps", h.capsRequest(deviceKey(100), 64, h.now)), 429, "rate_limited")
	h.now += 61
	h.expect(h.post("/v1/caps", h.capsRequest(deviceKey(100), 64, h.now)), 204, "")
}

func TestRejectedRingsSpendNoBudget(t *testing.T) {
	h := newHarness(t)
	h.setUp()
	// More of each than any push limit allows in a minute.
	for i := range 70 {
		call := fmt.Sprintf("11111111-0000-0000-0000-%012d", i)
		forged := h.ringRequest(call, testNow)
		forged["sig"] = h.v.Signatures.Ring
		h.expect(h.post("/v1/ring", forged), 403, "bad_signature")
		h.expect(h.post("/v1/ring", h.ringRequest(call, testNow-121)), 400, "stale")
	}
	for i := range 3 {
		h.expect(h.ringWith(h.ringKey, i), 202, "")
	}
	h.expectPushes(3)
}

func TestPushSurvivesCallerDisconnect(t *testing.T) {
	h := newHarness(t)
	h.setUp()
	inFlight, release := make(chan struct{}), make(chan struct{})
	h.pusher.during = func() {
		close(inFlight)
		<-release
	}
	body, err := json.Marshal(h.vectorRing())
	if err != nil {
		t.Fatal(err)
	}
	ctx, hangUp := context.WithCancel(context.Background())
	req := httptest.NewRequest(http.MethodPost, "/v1/ring", bytes.NewReader(body)).WithContext(ctx)
	res := httptest.NewRecorder()
	done := make(chan struct{})
	go func() {
		defer close(done)
		h.handler.ServeHTTP(res, req)
	}()

	<-inFlight
	hangUp()
	if err := h.pusher.calls[0].ctx.Err(); err != nil {
		t.Errorf("push context after the caller hung up: %v", err)
	}
	close(release)
	<-done
	h.expect(res, 202, "")
}

func TestRingRefusedPerRegistrationCanBeRetried(t *testing.T) {
	h := newHarness(t)
	h.expect(h.post("/v1/register", h.vectorRegister()), 201, "")
	keys := h.addRingKeys(h.v.Reg.ID, 0, 4)
	for i := range 10 {
		h.expect(h.ringWith(keys[i%4], i), 202, "")
	}
	h.expect(h.ringWith(keys[2], 10), 429, "rate_limited")

	h.now += 61
	h.expect(h.ringWith(keys[2], 10), 202, "")
	h.expectPushes(11)
}

func TestRingRefusedGloballyCanBeRetried(t *testing.T) {
	h := newHarness(t)
	keys := h.ringKeysOfSevenDevices()
	for i := range 60 {
		h.expect(h.ringWith(keys[i/9][i%3], i), 202, "")
	}
	h.expect(h.ringWith(keys[6][0], 60), 429, "rate_limited")

	h.now += 61
	h.expect(h.ringWith(keys[6][0], 60), 202, "")
	h.expectPushes(61)
}

func TestFailedPushCanBeRetried(t *testing.T) {
	h := newHarness(t)
	h.setUp()
	h.pusher.err = errors.New("apns: push failed")
	h.expect(h.post("/v1/ring", h.vectorRing()), 502, "push_failed")

	h.pusher.err = nil
	h.expect(h.post("/v1/ring", h.vectorRing()), 202, "")
	h.expectPushes(2)
	// Once delivered, a repeat is a duplicate again.
	h.expect(h.post("/v1/ring", h.vectorRing()), 202, "")
	h.expectPushes(2)
}

func TestFailedPushesSpendTheRegistrationBudget(t *testing.T) {
	h := newHarness(t)
	h.setUp()
	h.pusher.err = errors.New("apns: push failed")
	// One ring key: its own limit of 3 a minute does not count failures.
	for i := range 10 {
		h.expect(h.ringWith(h.ringKey, i), 502, "push_failed")
	}
	h.expect(h.ringWith(h.ringKey, 10), 429, "rate_limited")
	h.expectPushes(10)
}
