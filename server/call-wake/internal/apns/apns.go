// Package apns sends VoIP pushes to Apple's push service, authenticated with a
// provider token.
package apns

import (
	"bytes"
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"crypto/x509"
	"encoding/base64"
	"encoding/json"
	"encoding/pem"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"strconv"
	"sync"
	"time"
)

var (
	// ErrTokenGone means APNs will never deliver to this device token again.
	ErrTokenGone = errors.New("apns: device token is no longer valid")
	// ErrTemporary means the push was not delivered, but the device token may
	// still be good.
	ErrTemporary = errors.New("apns: push failed")
)

const (
	// tokenLifetime is how long a provider token is reused. APNs rejects
	// tokens older than an hour, and also ones replaced too often.
	tokenLifetime   = 50 * time.Minute
	requestTimeout  = 10 * time.Second
	maxResponseBody = 4096

	reasonExpiredProviderToken = "ExpiredProviderToken"
)

// Sender sends VoIP pushes. It is safe for concurrent use.
type Sender struct {
	key    *ecdsa.PrivateKey
	keyID  string
	teamID string
	topic  string
	client *http.Client
	hosts  map[string]string
	now    func() time.Time

	mu       sync.Mutex
	jwt      string // cached provider token, empty if there is none
	issuedAt time.Time
}

// New returns a Sender that signs provider tokens with keyPEM, the content of
// an Apple .p8 file. hosts maps "production" and "sandbox" to the base URL of
// that environment. A nil client means one with a 10 second timeout.
func New(keyPEM []byte, keyID, teamID, topic string, client *http.Client, hosts map[string]string, now func() time.Time) (*Sender, error) {
	key, err := parseKey(keyPEM)
	if err != nil {
		return nil, err
	}
	if keyID == "" || teamID == "" || topic == "" {
		return nil, errors.New("apns: key ID, team ID and topic are required")
	}
	production, sandbox := hosts["production"], hosts["sandbox"]
	if production == "" || sandbox == "" {
		return nil, errors.New("apns: hosts for production and sandbox are required")
	}
	if client == nil {
		client = &http.Client{Timeout: requestTimeout}
	}
	return &Sender{
		key:    key,
		keyID:  keyID,
		teamID: teamID,
		topic:  topic,
		client: client,
		hosts:  map[string]string{"production": production, "sandbox": sandbox},
		now:    now,
	}, nil
}

// parseKey reads a PKCS#8 ECDSA P-256 private key in PEM form. Its errors never
// quote the input.
func parseKey(keyPEM []byte) (*ecdsa.PrivateKey, error) {
	block, _ := pem.Decode(keyPEM)
	if block == nil || block.Type != "PRIVATE KEY" {
		return nil, errors.New("apns: key is not a PEM \"PRIVATE KEY\" block")
	}
	parsed, err := x509.ParsePKCS8PrivateKey(block.Bytes)
	if err != nil {
		return nil, errors.New("apns: key is not a valid PKCS#8 private key")
	}
	key, ok := parsed.(*ecdsa.PrivateKey)
	if !ok || key.Curve != elliptic.P256() {
		return nil, errors.New("apns: key is not an ECDSA P-256 key")
	}
	return key, nil
}

// Ring sends payload as a VoIP push to the device token in env, which APNs
// drops if it cannot deliver it before expires. It returns ErrTokenGone or
// ErrTemporary, possibly wrapped, when the push is not accepted. Its errors
// never contain the token.
func (s *Sender) Ring(ctx context.Context, token, env string, payload []byte, expires time.Time) error {
	host, ok := s.hosts[env]
	if !ok {
		return fmt.Errorf("apns: unknown environment %q", env)
	}
	endpoint := host + "/3/device/" + token

	jwt, err := s.providerToken("")
	if err != nil {
		return err
	}
	status, reason, err := s.post(ctx, endpoint, jwt, payload, expires)
	if err == nil && status == http.StatusForbidden && reason == reasonExpiredProviderToken {
		if jwt, err = s.providerToken(jwt); err != nil {
			return err
		}
		// The first request or token refresh may have used the remaining lifetime.
		if !s.now().Before(expires) {
			return ErrTemporary
		}
		status, reason, err = s.post(ctx, endpoint, jwt, payload, expires)
	}
	if err != nil {
		return err
	}

	switch {
	case status == http.StatusOK:
		return nil
	case status == http.StatusGone,
		status == http.StatusBadRequest && (reason == "BadDeviceToken" || reason == "Unregistered" || reason == "DeviceTokenNotForTopic"):
		return rejection(ErrTokenGone, status, reason)
	default:
		return rejection(ErrTemporary, status, reason)
	}
}

func rejection(sentinel error, status int, reason string) error {
	return fmt.Errorf("%w: status %d, reason %q", sentinel, status, reason)
}

// post makes one push request and returns the status and the APNs reason, which
// is empty if the response does not carry one.
func (s *Sender) post(ctx context.Context, endpoint, jwt string, payload []byte, expires time.Time) (int, string, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, endpoint, bytes.NewReader(payload))
	if err != nil {
		return 0, "", fmt.Errorf("apns: build request: %w", withoutURL(err))
	}
	req.Header.Set("authorization", "bearer "+jwt)
	req.Header.Set("apns-push-type", "voip")
	req.Header.Set("apns-topic", s.topic)
	req.Header.Set("apns-priority", "10")
	req.Header.Set("apns-expiration", strconv.FormatInt(expires.Unix(), 10))
	req.Header.Set("content-type", "application/json")

	res, err := s.client.Do(req)
	if err != nil {
		return 0, "", fmt.Errorf("%w: %w", ErrTemporary, withoutURL(err))
	}
	defer res.Body.Close()

	// The status alone decides the outcome if the body cannot be read or parsed.
	body, _ := io.ReadAll(io.LimitReader(res.Body, maxResponseBody))
	io.Copy(io.Discard, res.Body)
	var parsed struct {
		Reason string `json:"reason"`
	}
	if json.Unmarshal(body, &parsed) != nil {
		parsed.Reason = ""
	}
	return res.StatusCode, parsed.Reason, nil
}

// withoutURL drops the URL from a *url.Error, because it holds the device token.
func withoutURL(err error) error {
	var urlErr *url.Error
	if errors.As(err, &urlErr) {
		return urlErr.Err
	}
	return err
}

// providerToken returns the cached JWT, making a new one if it is too old or
// is the rejected one. Passing the rejected token, rather than clearing the
// cache, lets concurrent callers share a single replacement.
func (s *Sender) providerToken(rejected string) (string, error) {
	s.mu.Lock()
	defer s.mu.Unlock()

	now := s.now()
	if s.jwt != "" && s.jwt != rejected && now.Sub(s.issuedAt) < tokenLifetime {
		return s.jwt, nil
	}
	jwt, err := s.sign(now)
	if err != nil {
		return "", err
	}
	s.jwt, s.issuedAt = jwt, now
	return jwt, nil
}

// sign makes an ES256 JWT issued at now.
func (s *Sender) sign(now time.Time) (string, error) {
	header, err := json.Marshal(map[string]string{"alg": "ES256", "kid": s.keyID})
	if err != nil {
		return "", fmt.Errorf("apns: encode token header: %w", err)
	}
	claims, err := json.Marshal(map[string]any{"iss": s.teamID, "iat": now.Unix()})
	if err != nil {
		return "", fmt.Errorf("apns: encode token claims: %w", err)
	}
	encoding := base64.RawURLEncoding
	signed := encoding.EncodeToString(header) + "." + encoding.EncodeToString(claims)

	digest := sha256.Sum256([]byte(signed))
	r, sigS, err := ecdsa.Sign(rand.Reader, s.key, digest[:])
	if err != nil {
		return "", fmt.Errorf("apns: sign provider token: %w", err)
	}
	// JWS wants r and s as fixed 32 byte integers, not ASN.1.
	var signature [64]byte
	r.FillBytes(signature[:32])
	sigS.FillBytes(signature[32:])
	return signed + "." + encoding.EncodeToString(signature[:]), nil
}
