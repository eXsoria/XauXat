// Package wire defines the xauxat-call-wake/v1 formats: identifiers, field
// validation and the messages that clients sign. The iOS app implements the
// same rules; testdata/vectors.json keeps both sides in agreement.
package wire

import (
	"bytes"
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

	errRingKeys = errors.New("wire: invalid ring keys")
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

// RingKeyCounts are the only sizes a set of ring keys may have. Devices fill
// theirs up with keys nobody holds, so that the size says little about how many
// contacts may ring them.
var RingKeyCounts = []int{64, 128, 256, 512}

// DecodeRingKeys parses a set of Ed25519 public keys, joined and in base64url.
// The keys have to be in strictly ascending order: a set has one spelling, and
// the order says nothing about which keys belong to contacts.
func DecodeRingKeys(s string) ([]ed25519.PublicKey, error) {
	for _, count := range RingKeyCounts {
		b, ok := decode(s, count*ed25519.PublicKeySize)
		if !ok {
			continue
		}
		keys := make([]ed25519.PublicKey, count)
		for i := range keys {
			keys[i] = b[i*ed25519.PublicKeySize : (i+1)*ed25519.PublicKeySize]
			if i > 0 && bytes.Compare(keys[i-1], keys[i]) >= 0 {
				return nil, errRingKeys
			}
		}
		return keys, nil
	}
	return nil, errRingKeys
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
// device token and the key its pushes are sealed for.
func RegisterMsg(reg, token, env, pushKey string, ts int64) []byte {
	return message("register", ts, reg, token, env, pushKey)
}

// CapsMsg is the message signed with the registration key to replace the ring
// keys of a device. ringKeys is the field as sent.
func CapsMsg(reg, ringKeys string, ts int64) []byte {
	sum := sha256.Sum256([]byte(ringKeys))
	return message("caps", ts, reg, encoding.EncodeToString(sum[:]))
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
