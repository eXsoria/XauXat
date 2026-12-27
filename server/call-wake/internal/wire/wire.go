// Package wire defines the xauxat-call-wake/v1 formats: identifiers, field
// validation and the messages that clients sign. The iOS app implements the
// same rules; testdata/vectors.json keeps both sides in agreement.
package wire

import (
	"crypto/ed25519"
	"crypto/sha256"
	"encoding/base64"
	"errors"
	"regexp"
	"strconv"
	"strings"
)

const (
	prefix = "xauxat-call-wake/v1/"
	idSize = 16
)

var (
	tokenPattern = regexp.MustCompile(`^[0-9a-f]{64,200}$`)
	callPattern  = regexp.MustCompile(`^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$`)

	// Strict rejects non-zero trailing bits, so each value has one spelling.
	encoding = base64.RawURLEncoding.Strict()

	errKey = errors.New("wire: invalid key")
	errSig = errors.New("wire: invalid signature")
)

// ID returns the identifier of a public key: the first 16 bytes of its SHA-256
// digest in unpadded base64url.
func ID(pub ed25519.PublicKey) string {
	sum := sha256.Sum256(pub)
	return encoding.EncodeToString(sum[:idSize])
}

// DecodeKey parses an Ed25519 public key from 43 base64url characters.
func DecodeKey(s string) (ed25519.PublicKey, error) {
	b, ok := decode(s, ed25519.PublicKeySize)
	if !ok {
		return nil, errKey
	}
	return ed25519.PublicKey(b), nil
}

// DecodeSig parses an Ed25519 signature from 86 base64url characters.
func DecodeSig(s string) ([]byte, error) {
	b, ok := decode(s, ed25519.SignatureSize)
	if !ok {
		return nil, errSig
	}
	return b, nil
}

// decode accepts only the unpadded base64url form of exactly size bytes. The
// decoded length is checked because the decoder skips newlines.
func decode(s string, size int) ([]byte, bool) {
	if len(s) != encoding.EncodedLen(size) {
		return nil, false
	}
	b, err := encoding.DecodeString(s)
	if err != nil || len(b) != size {
		return nil, false
	}
	return b, true
}

// ValidToken reports whether s is a PushKit token in lowercase hexadecimal.
func ValidToken(s string) bool { return tokenPattern.MatchString(s) }

// ValidEnv reports whether s names an APNs environment.
func ValidEnv(s string) bool { return s == "production" || s == "sandbox" }

// ValidCall reports whether s is a lowercase canonical UUID.
func ValidCall(s string) bool { return callPattern.MatchString(s) }

// RegisterMsg is the message signed with the registration key to register a
// device token.
func RegisterMsg(reg, token, env string, ts int64) []byte {
	return message("register", ts, reg, token, env)
}

// CapAddMsg is the message signed with the registration key to allow a ring key.
func CapAddMsg(reg, cap, ringKey string, ts int64) []byte {
	return message("cap-add", ts, reg, cap, ringKey)
}

// CapRemoveMsg is the message signed with the registration key to revoke a ring
// key.
func CapRemoveMsg(reg, cap string, ts int64) []byte {
	return message("cap-remove", ts, reg, cap)
}

// RingMsg is the message signed with a ring key to ring a device.
func RingMsg(cap, call string, ts int64) []byte {
	return message("ring", ts, cap, call)
}

// message joins the operation, its fields and the timestamp with newlines,
// without a trailing one.
func message(op string, ts int64, fields ...string) []byte {
	parts := append([]string{prefix + op}, fields...)
	parts = append(parts, strconv.FormatInt(ts, 10))
	return []byte(strings.Join(parts, "\n"))
}
