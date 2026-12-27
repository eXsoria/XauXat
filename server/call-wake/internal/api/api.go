// Package api serves the xauxat-call-wake/v1 HTTP protocol. It logs only the
// method, route and status of each request: never tokens, identifiers or bodies.
package api

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"encoding/base64"
	"encoding/json"
	"errors"
	"io"
	"log"
	"net/http"
	"strconv"
	"sync"
	"sync/atomic"
	"time"

	"github.com/eXsoria/XauXat/server/call-wake/internal/apns"
	"github.com/eXsoria/XauXat/server/call-wake/internal/limit"
	"github.com/eXsoria/XauXat/server/call-wake/internal/store"
	"github.com/eXsoria/XauXat/server/call-wake/internal/wire"
)

// Fixed values of the protocol.
const (
	maxBody          = 2048
	registrySkew     = 300 // seconds a signed registry request may be off by
	ringSkew         = 120 // seconds a ring may be off by
	pushLifetime     = 60  // seconds after ts that APNs may still deliver
	maxCapabilities  = 512 // per registration
	maxRegistrations = 200_000

	pushTimeout = 15 * time.Second
	idSize      = 16
)

// Limits on what callers can make the service do. Keys and tokens cost nothing
// to invent and every caller arrives through the onion service, so most are
// global.
const (
	creationsPerMinute    = 20        // new registrations, all callers
	creationsPerHour      = 300       // new registrations, all callers
	capAddsPerMinute      = 100       // capability additions, all callers
	capAddsPerHour        = 6000      // capability additions, all callers
	devicePushesPerMinute = 10        // pushes to one registration
	devicePushesPerHour   = 60        // pushes to one registration
	pushesPerMinute       = 60        // pushes, all registrations
	pushesPerHour         = 1200      // pushes, all registrations
	refreshInterval       = time.Hour // an unchanged registration is not rewritten sooner
)

// Error codes of the protocol.
const (
	codeInvalid             = "invalid"
	codeStale               = "stale"
	codeBadSignature        = "bad_signature"
	codeTooLarge            = "too_large"
	codeNotFound            = "not_found"
	codeMethodNotAllowed    = "method_not_allowed"
	codeUnknownRegistration = "unknown_registration"
	codeUnknownCap          = "unknown_cap"
	codeCapLimit            = "cap_limit"
	codeFull                = "full"
	codeRateLimited         = "rate_limited"
	codePushFailed          = "push_failed"
	codeInternal            = "internal"
)

// Pusher sends a VoIP push. *apns.Sender implements it.
type Pusher interface {
	Ring(ctx context.Context, token, env string, payload []byte, expires time.Time) error
}

type server struct {
	pending          sync.Map // [capability, call] pairs awaiting the APNs result
	store            *store.Store
	limiter          *limit.Ring
	pusher           Pusher
	now              func() time.Time
	maxRegistrations int // a field so that tests can fill the store

	creations    *limit.Ring
	capAdds      *limit.Ring
	devicePushes *limit.Ring // keyed by registration id
	allPushes    *limit.Ring
	spent        atomic.Uint64 // numbers the events of the limiters above
}

// New returns the handler of the call wake API. The clock is read from now.
func New(st *store.Store, lim *limit.Ring, push Pusher, now func() time.Time) http.Handler {
	// Without a replay window a limit.Ring only counts.
	budget := func(perMinute, perHour int) *limit.Ring { return limit.NewRing(perMinute, perHour, 0, now) }
	return &server{
		store: st, limiter: lim, pusher: push, now: now, maxRegistrations: maxRegistrations,
		creations:    budget(creationsPerMinute, creationsPerHour),
		capAdds:      budget(capAddsPerMinute, capAddsPerHour),
		devicePushes: budget(devicePushesPerMinute, devicePushesPerHour),
		allPushes:    budget(pushesPerMinute, pushesPerHour),
	}
}

// spend takes one event from the budget of key and reports whether there was
// one left. Each event has its own number, so none counts as a repeat.
func (s *server) spend(budget *limit.Ring, key string) bool {
	return budget.Check(key, strconv.FormatUint(s.spent.Add(1), 10)) == limit.Allow
}

// reply is the outcome of a request: a status and, for failures, an error code.
type reply struct {
	status int
	code   string
}

var (
	created     = reply{status: http.StatusCreated}
	accepted    = reply{status: http.StatusAccepted}
	noContent   = reply{status: http.StatusNoContent}
	invalid     = reply{http.StatusBadRequest, codeInvalid}
	stale       = reply{http.StatusBadRequest, codeStale}
	forbidden   = reply{http.StatusForbidden, codeBadSignature}
	unknownCap  = reply{http.StatusNotFound, codeUnknownCap}
	unknownReg  = reply{http.StatusNotFound, codeUnknownRegistration}
	rateLimited = reply{http.StatusTooManyRequests, codeRateLimited}
	full        = reply{http.StatusServiceUnavailable, codeFull}
	internalErr = reply{http.StatusInternalServerError, codeInternal}
)

// route is one of the fixed paths of the API and the only method it accepts.
type route struct {
	method string
	handle func(*server, context.Context, []byte) reply // nil for the health check
}

var routes = map[string]route{
	"/v1/register":   {http.MethodPost, (*server).register},
	"/v1/forget":     {http.MethodPost, (*server).forget},
	"/v1/cap/add":    {http.MethodPost, (*server).capAdd},
	"/v1/cap/remove": {http.MethodPost, (*server).capRemove},
	"/v1/ring":       {http.MethodPost, (*server).ring},
	"/healthz":       {method: http.MethodGet},
}

func (s *server) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	name := r.URL.Path
	rt, known := routes[name]
	var out reply
	switch {
	case !known:
		name, out = "other", reply{http.StatusNotFound, codeNotFound}
	case r.Method != rt.method:
		w.Header().Set("Allow", rt.method)
		out = reply{http.StatusMethodNotAllowed, codeMethodNotAllowed}
	case rt.handle == nil:
		out = reply{status: http.StatusOK}
		w.Header().Set("Content-Type", "text/plain; charset=utf-8")
		io.WriteString(w, "ok")
	default:
		out = s.serve(w, r, rt)
	}

	if out.code != "" {
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(out.status)
		io.WriteString(w, `{"error":"`+out.code+`"}`)
	} else if out.status != http.StatusOK {
		w.WriteHeader(out.status)
	}
	log.Printf("%s %s %d", logMethod(r.Method), name, out.status)
}

func (s *server) serve(w http.ResponseWriter, r *http.Request, rt route) reply {
	body, err := io.ReadAll(http.MaxBytesReader(w, r.Body, maxBody))
	if err != nil {
		var tooLarge *http.MaxBytesError
		if errors.As(err, &tooLarge) {
			return reply{http.StatusRequestEntityTooLarge, codeTooLarge}
		}
		return invalid
	}
	return rt.handle(s, r.Context(), body)
}

// logMethod keeps client chosen text out of the log: any token is a legal
// method.
func logMethod(method string) string {
	switch method {
	case http.MethodGet, http.MethodHead, http.MethodPost, http.MethodPut, http.MethodPatch,
		http.MethodDelete, http.MethodConnect, http.MethodOptions, http.MethodTrace:
		return method
	}
	return "other"
}

// The request types use a pointer for ts, so that a missing one is told apart
// from zero. A missing string is empty and fails validation.

func (s *server) register(_ context.Context, body []byte) reply {
	var req struct {
		RegKey string `json:"reg_key"`
		Token  string `json:"token"`
		Env    string `json:"env"`
		TS     *int64 `json:"ts"`
		Sig    string `json:"sig"`
	}
	if !parse(body, &req) || req.TS == nil {
		return invalid
	}
	key, keyErr := wire.DecodeKey(req.RegKey)
	sig, sigErr := wire.DecodeSig(req.Sig)
	if keyErr != nil || sigErr != nil || !wire.ValidToken(req.Token) || !wire.ValidEnv(req.Env) {
		return invalid
	}
	id := wire.ID(key)
	if !ed25519.Verify(key, wire.RegisterMsg(id, req.Token, req.Env, *req.TS), sig) {
		return forbidden
	}
	if s.skewed(*req.TS, registrySkew) {
		return stale
	}
	old, exists, err := s.store.Registration(id)
	if err != nil {
		return internalErr
	}
	// Concurrent first registrations of one key may each pass this check; the
	// budget is a bound, not a count.
	if !exists && !s.spend(s.creations, "") {
		return full
	}
	// Apps register on every launch; rewriting the same record costs a disk
	// write and gains nothing.
	if exists && old.Token == req.Token && old.Env == req.Env && s.now().Sub(old.Updated) < refreshInterval {
		return noContent
	}
	isNew, err := s.store.PutRegistration(store.Registration{
		ID: id, Key: key, Token: req.Token, Env: req.Env, Updated: s.now(),
	}, s.maxRegistrations)
	switch {
	case errors.Is(err, store.ErrFull):
		return full
	case err != nil:
		return internalErr
	case isNew:
		return created
	}
	return noContent
}

func (s *server) forget(_ context.Context, body []byte) reply {
	var req struct {
		Token string `json:"token"`
	}
	if !parse(body, &req) || !wire.ValidToken(req.Token) {
		return invalid
	}
	if s.store.ForgetToken(req.Token) != nil {
		return internalErr
	}
	return noContent
}

func (s *server) capAdd(_ context.Context, body []byte) reply {
	var req struct {
		Reg     string `json:"reg"`
		RingKey string `json:"ring_key"`
		TS      *int64 `json:"ts"`
		Sig     string `json:"sig"`
	}
	if !parse(body, &req) || req.TS == nil {
		return invalid
	}
	ringKey, keyErr := wire.DecodeKey(req.RingKey)
	sig, sigErr := wire.DecodeSig(req.Sig)
	if keyErr != nil || sigErr != nil || !validID(req.Reg) {
		return invalid
	}
	reg, ok, err := s.store.Registration(req.Reg)
	if err != nil {
		return internalErr
	}
	if !ok {
		return unknownReg
	}
	id := wire.ID(ringKey)
	if !ed25519.Verify(reg.Key, wire.CapAddMsg(req.Reg, id, req.RingKey, *req.TS), sig) {
		return forbidden
	}
	if s.skewed(*req.TS, registrySkew) {
		return stale
	}
	if !s.spend(s.capAdds, "") {
		return rateLimited
	}
	err = s.store.AddCapability(store.Capability{ID: id, Reg: req.Reg, RingKey: ringKey}, maxCapabilities)
	switch {
	case errors.Is(err, store.ErrCapLimit):
		return reply{http.StatusConflict, codeCapLimit}
	case errors.Is(err, store.ErrUnknownRegistration):
		return unknownReg
	case err != nil:
		return internalErr
	}
	return noContent
}

func (s *server) capRemove(_ context.Context, body []byte) reply {
	var req struct {
		Reg string `json:"reg"`
		Cap string `json:"cap"`
		TS  *int64 `json:"ts"`
		Sig string `json:"sig"`
	}
	if !parse(body, &req) || req.TS == nil {
		return invalid
	}
	sig, sigErr := wire.DecodeSig(req.Sig)
	if sigErr != nil || !validID(req.Reg) || !validID(req.Cap) {
		return invalid
	}
	reg, ok, err := s.store.Registration(req.Reg)
	if err != nil {
		return internalErr
	}
	// Without a registration there is no key that could verify the request.
	if !ok || !ed25519.Verify(reg.Key, wire.CapRemoveMsg(req.Reg, req.Cap, *req.TS), sig) {
		return forbidden
	}
	if s.skewed(*req.TS, registrySkew) {
		return stale
	}
	if s.store.RemoveCapability(req.Reg, req.Cap) != nil {
		return internalErr
	}
	return noContent
}

// ringPayload is the body of the VoIP push: the signed ring request, which the
// device verifies again. The field order is part of the protocol.
type ringPayload struct {
	V    int    `json:"v"`
	Cap  string `json:"cap"`
	Call string `json:"call"`
	TS   int64  `json:"ts"`
	Sig  string `json:"sig"`
}

func (s *server) ring(ctx context.Context, body []byte) reply {
	var req struct {
		Cap  string `json:"cap"`
		Call string `json:"call"`
		TS   *int64 `json:"ts"`
		Sig  string `json:"sig"`
	}
	if !parse(body, &req) || req.TS == nil {
		return invalid
	}
	sig, sigErr := wire.DecodeSig(req.Sig)
	if sigErr != nil || !validID(req.Cap) || !wire.ValidCall(req.Call) {
		return invalid
	}
	capability, reg, ok, err := s.store.Capability(req.Cap)
	if err != nil {
		return internalErr
	}
	if !ok {
		return unknownCap
	}
	if !ed25519.Verify(capability.RingKey, wire.RingMsg(req.Cap, req.Call, *req.TS), sig) {
		return forbidden
	}
	now := s.now().Unix()
	if *req.TS <= now-pushLifetime || *req.TS > now+ringSkew {
		return stale
	}
	// Do not acknowledge a replay until its first push has succeeded.
	// Keep the reservation through rollback on every failure path.
	key := [2]string{req.Cap, req.Call}
	if _, busy := s.pending.LoadOrStore(key, struct{}{}); busy {
		return reply{http.StatusServiceUnavailable, "in_progress"}
	}
	defer s.pending.Delete(key)
	switch s.limiter.Check(req.Cap, req.Call) {
	case limit.Duplicate:
		return accepted
	case limit.Limited:
		return rateLimited
	}
	// The ring is now recorded as a duplicate to come, and 202 promises that a
	// push reached APNs: take the record back unless one does. The budgets
	// below are never refunded, as they bound what may be sent to Apple.
	delivered := false
	defer func() {
		if !delivered {
			s.limiter.Forget(req.Cap, req.Call)
		}
	}()
	// Only new calls reach these, so duplicates cost nothing.
	if !s.spend(s.devicePushes, reg.ID) || !s.spend(s.allPushes, "") {
		return rateLimited
	}

	payload, err := json.Marshal(ringPayload{V: 1, Cap: req.Cap, Call: req.Call, TS: *req.TS, Sig: req.Sig})
	if err != nil {
		return internalErr
	}
	// The caller's Tor circuit may drop while APNs answers. The push must still
	// go through: a concurrent retry is told to try again.
	ctx, cancel := context.WithTimeout(context.WithoutCancel(ctx), pushTimeout)
	defer cancel()
	expires := time.Unix(*req.TS+pushLifetime, 0)
	if !s.now().Before(expires) {
		return stale
	}
	err = s.pusher.Ring(ctx, reg.Token, reg.Env, payload, expires)
	switch {
	case errors.Is(err, apns.ErrTokenGone):
		// APNs rejected this token, not the device's key: a registration that
		// took a new token while the push was in flight must survive.
		if s.store.ForgetToken(reg.Token) != nil {
			return internalErr
		}
		return unknownCap
	case err != nil:
		return reply{http.StatusBadGateway, codePushFailed}
	}
	delivered = true
	return accepted
}

// skewed reports whether ts is more than tolerance seconds away from now.
func (s *server) skewed(ts, tolerance int64) bool {
	now := s.now().Unix()
	// Compared this way round, no value of ts can overflow.
	return ts < now-tolerance || ts > now+tolerance
}

// parse decodes body, which must hold exactly one JSON value with no unknown
// fields, into req.
func parse(body []byte, req any) bool {
	dec := json.NewDecoder(bytes.NewReader(body))
	dec.DisallowUnknownFields()
	if dec.Decode(req) != nil {
		return false
	}
	_, err := dec.Token()
	return err == io.EOF
}

// validID reports whether s is an identifier as made by wire.ID: 16 bytes in
// canonical unpadded base64url.
func validID(s string) bool {
	encoding := base64.RawURLEncoding.Strict()
	if len(s) != encoding.EncodedLen(idSize) {
		return false
	}
	// The decoded length is checked because the decoder skips newlines.
	b, err := encoding.DecodeString(s)
	return err == nil && len(b) == idSize
}
