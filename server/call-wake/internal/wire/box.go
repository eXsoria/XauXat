package wire

import (
	"crypto/aes"
	"crypto/cipher"
	"crypto/ecdh"
	"crypto/hkdf"
	"crypto/rand"
	"crypto/sha256"
	"errors"
)

const (
	pushKeySize  = 32
	boxKeySize   = 32
	boxNonceSize = 12
)

var errPushKey = errors.New("wire: invalid push key")

// DecodePushKey parses the X25519 public key that pushes to a device are sealed
// for, from 43 base64url characters. It rejects the points of small order, for
// which the box could be opened by anyone.
func DecodePushKey(s string) ([]byte, error) {
	b, ok := decode(s, pushKeySize)
	if !ok {
		return nil, errPushKey
	}
	if _, err := SealPush(b, nil); err != nil {
		return nil, errPushKey
	}
	return b, nil
}

// SealPush encrypts plaintext so that only the holder of pushKey's private key
// can read it, and returns the box in unpadded base64url. Apple delivers the
// push but learns nothing from it.
//
// A box is a fresh X25519 public key followed by the AES-256-GCM ciphertext and
// tag. The AES key and nonce come from HKDF-SHA256 over the shared secret, with
// both public keys in the info, so each pair is used once.
func SealPush(pushKey, plaintext []byte) (string, error) {
	ephemeral, err := ecdh.X25519().GenerateKey(rand.Reader)
	if err != nil {
		return "", errPushKey
	}
	return sealPush(ephemeral, pushKey, plaintext)
}

func sealPush(ephemeral *ecdh.PrivateKey, pushKey, plaintext []byte) (string, error) {
	recipient, err := ecdh.X25519().NewPublicKey(pushKey)
	if err != nil {
		return "", errPushKey
	}
	secret, err := ephemeral.ECDH(recipient)
	if err != nil {
		return "", errPushKey
	}
	sender := ephemeral.PublicKey().Bytes()
	info := prefix + "push\n" + string(sender) + string(pushKey)
	material, err := hkdf.Key(sha256.New, secret, nil, info, boxKeySize+boxNonceSize)
	if err != nil {
		return "", err
	}
	block, err := aes.NewCipher(material[:boxKeySize])
	if err != nil {
		return "", err
	}
	gcm, err := cipher.NewGCM(block)
	if err != nil {
		return "", err
	}
	return encoding.EncodeToString(gcm.Seal(sender, material[boxKeySize:], plaintext, nil)), nil
}
