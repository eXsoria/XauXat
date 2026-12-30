package wire

import (
	"bytes"
	"crypto/ecdh"
	"crypto/ed25519"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"os"
	"slices"
	"strings"
	"testing"
)

const vectorsPath = "../../testdata/vectors.json"

// vectors mirrors testdata/vectors.json, which the iOS tests also read.
type vectors struct {
	Reg        vectorKey      `json:"reg"`
	Ring       vectorKey      `json:"ring"`
	RingKeys   string         `json:"ring_keys"`
	Push       vectorPush     `json:"push"`
	Token      string         `json:"token"`
	Env        string         `json:"env"`
	Call       string         `json:"call"`
	TS         int64          `json:"ts"`
	Messages   vectorMessages `json:"messages"`
	Signatures vectorMessages `json:"signatures"`
}

type vectorKey struct {
	Seed string `json:"seed"`
	Key  string `json:"key"`
	ID   string `json:"id"`
}

// vectorPush is a sealed push. The sender's seed is fixed only here: SealPush
// makes a new one each time.
type vectorPush struct {
	Seed       string `json:"seed"`
	Key        string `json:"key"`
	SenderSeed string `json:"sender_seed"`
	Plaintext  string `json:"plaintext"`
	Box        string `json:"box"`
}

type vectorMessages struct {
	Register string `json:"register"`
	Caps     string `json:"caps"`
	Ring     string `json:"ring"`
}

func TestIDIsFirst16BytesOfSHA256(t *testing.T) {
	pub := ed25519.NewKeyFromSeed(bytes.Repeat([]byte{1}, 32)).Public().(ed25519.PublicKey)
	sum := sha256.Sum256(pub)
	if got := ID(pub); got != base64.RawURLEncoding.EncodeToString(sum[:16]) || len(got) != 22 {
		t.Fatalf("id = %q", got)
	}
}

func digest(s string) string {
	sum := sha256.Sum256([]byte(s))
	return base64.RawURLEncoding.EncodeToString(sum[:])
}

func TestMsgLayouts(t *testing.T) {
	tests := []struct {
		name      string
		got       []byte
		wantAfter string
	}{
		{"register", RegisterMsg("REG", "TOKEN", "sandbox", "PUSH", 1798300000), "register\nREG\nTOKEN\nsandbox\nPUSH\n1798300000"},
		// SHA-256 of "KEYS".
		{"caps", CapsMsg("REG", "KEYS", 1798300000), "caps\nREG\n" + digest("KEYS") + "\n1798300000"},
	}
	for _, tt := range tests {
		if want := "xauxat-call-wake/v1/" + tt.wantAfter; string(tt.got) != want {
			t.Errorf("%s: got %q, want %q", tt.name, tt.got, want)
		}
	}
}

func TestRingMsgLayout(t *testing.T) {
	got := string(RingMsg("CAP", "0f8fad5b-d9cb-469f-a165-70867728950e", 1798300000))
	want := "xauxat-call-wake/v1/ring\nCAP\n0f8fad5b-d9cb-469f-a165-70867728950e\n1798300000"
	if got != want {
		t.Fatalf("got %q", got)
	}
}

func TestValidation(t *testing.T) {
	if !ValidToken(strings.Repeat("a", 64)) || ValidToken(strings.Repeat("A", 64)) || ValidToken(strings.Repeat("a", 63)) {
		t.Fatal("token")
	}
	if !ValidToken(strings.Repeat("0", 200)) || ValidToken(strings.Repeat("0", 201)) {
		t.Fatal("token upper bound")
	}
	if !ValidEnv("production") || !ValidEnv("sandbox") || ValidEnv("dev") {
		t.Fatal("env")
	}
	if !ValidCall("0f8fad5b-d9cb-469f-a165-70867728950e") || ValidCall("0F8FAD5B-D9CB-469F-A165-70867728950E") {
		t.Fatal("call")
	}
	if ValidCall("0f8fad5bd9cb469fa16570867728950e") || ValidCall("0f8fad5b-d9cb-469f-a165-70867728950e\n") {
		t.Fatal("call shape")
	}
}

func TestDecodeKey(t *testing.T) {
	raw := bytes.Repeat([]byte{7}, 32)
	got, err := DecodeKey(base64.RawURLEncoding.EncodeToString(raw))
	if err != nil || !bytes.Equal(got, raw) {
		t.Fatalf("got %x, %v", got, err)
	}
	for name, s := range map[string]string{
		"short":         strings.Repeat("A", 42),
		"long":          strings.Repeat("A", 44),
		"padded":        strings.Repeat("A", 43) + "=",
		"std alphabet":  strings.Repeat("A", 42) + "+",
		"newline":       strings.Repeat("A", 42) + "\n",
		"non-canonical": strings.Repeat("A", 42) + "B",
	} {
		if _, err := DecodeKey(s); err == nil {
			t.Errorf("%s key accepted", name)
		}
	}
}

func TestDecodeSig(t *testing.T) {
	raw := bytes.Repeat([]byte{7}, 64)
	got, err := DecodeSig(base64.RawURLEncoding.EncodeToString(raw))
	if err != nil || !bytes.Equal(got, raw) {
		t.Fatalf("got %x, %v", got, err)
	}
	for name, s := range map[string]string{
		"short":   strings.Repeat("A", 85),
		"long":    strings.Repeat("A", 87),
		"newline": strings.Repeat("A", 85) + "\n",
	} {
		if _, err := DecodeSig(s); err == nil {
			t.Errorf("%s signature accepted", name)
		}
	}
}

// joinedKeys returns a valid set of count ring keys that holds key.
func joinedKeys(key ed25519.PublicKey, count int) []byte {
	keys := [][]byte{key}
	for i := 1; i < count; i++ {
		seed := bytes.Repeat([]byte{byte(i), byte(i >> 8)}, ed25519.SeedSize/2)
		seed[0] = 200 // apart from the seeds of the other vectors
		keys = append(keys, ed25519.NewKeyFromSeed(seed).Public().(ed25519.PublicKey))
	}
	slices.SortFunc(keys, bytes.Compare)
	return bytes.Join(keys, nil)
}

func sealWith(t *testing.T, senderSeed, pushKey []byte, plaintext string) string {
	t.Helper()
	sender, err := ecdh.X25519().NewPrivateKey(senderSeed)
	if err != nil {
		t.Fatal(err)
	}
	box, err := sealPush(sender, pushKey, []byte(plaintext))
	if err != nil {
		t.Fatal(err)
	}
	return box
}

func TestDecodeRingKeys(t *testing.T) {
	enc := base64.RawURLEncoding.EncodeToString
	key := ed25519.NewKeyFromSeed(bytes.Repeat([]byte{2}, 32)).Public().(ed25519.PublicKey)
	for _, count := range RingKeyCounts {
		joined := joinedKeys(key, count)
		keys, err := DecodeRingKeys(enc(joined))
		if err != nil || len(keys) != count || !bytes.Equal(slices.Concat(keys...), joined) {
			t.Errorf("%d keys: got %d, %v", count, len(keys), err)
		}
	}
	valid := joinedKeys(key, 64)
	unsorted := slices.Concat(valid[32:64], valid[:32], valid[64:])
	repeated := slices.Concat(valid[:32], valid[:32], valid[64:])
	for name, s := range map[string]string{
		"none": "", "one": enc(valid[:32]), "63": enc(valid[32:]), "65": enc(joinedKeys(key, 65)),
		"1024": enc(joinedKeys(key, 1024)), "partial key": enc(valid[1:]),
		"unsorted": enc(unsorted), "repeated": enc(repeated), "padded": enc(valid) + "=",
	} {
		if _, err := DecodeRingKeys(s); err == nil {
			t.Errorf("%s accepted", name)
		}
	}
}

func TestDecodePushKeyRejectsSmallOrderPoints(t *testing.T) {
	for _, first := range []byte{0, 1} {
		point := make([]byte, 32)
		point[0] = first
		if _, err := DecodePushKey(base64.RawURLEncoding.EncodeToString(point)); err == nil {
			t.Errorf("point %d accepted", first)
		}
	}
}

func TestSealPushNeverRepeats(t *testing.T) {
	recipient, err := ecdh.X25519().NewPrivateKey(bytes.Repeat([]byte{3}, 32))
	if err != nil {
		t.Fatal(err)
	}
	seal := func(text string) string {
		box, err := SealPush(recipient.PublicKey().Bytes(), []byte(text))
		if err != nil {
			t.Fatal(err)
		}
		return box
	}
	a, b := seal("same text"), seal("same text")
	if a == b || a[:43] == b[:43] {
		t.Error("two boxes of the same text can be linked")
	}
	if len(a) != len(b) {
		t.Error("boxes of the same length differ in size")
	}
}

// TestWriteVectors regenerates the shared vectors. It only writes when
// UPDATE_VECTORS=1.
func TestWriteVectors(t *testing.T) {
	if os.Getenv("UPDATE_VECTORS") != "1" {
		t.Skip("set UPDATE_VECTORS=1 to regenerate " + vectorsPath)
	}
	enc := base64.RawURLEncoding.EncodeToString
	newKey := func(b byte) (ed25519.PrivateKey, vectorKey) {
		seed := bytes.Repeat([]byte{b}, ed25519.SeedSize)
		priv := ed25519.NewKeyFromSeed(seed)
		pub := priv.Public().(ed25519.PublicKey)
		return priv, vectorKey{Seed: enc(seed), Key: enc(pub), ID: ID(pub)}
	}
	regPriv, reg := newKey(1)
	ringPriv, ring := newKey(2)
	v := vectors{
		Reg:   reg,
		Ring:  ring,
		Token: strings.Repeat("a", 64),
		Env:   "sandbox",
		Call:  "0f8fad5b-d9cb-469f-a165-70867728950e",
		TS:    1798300000,
	}
	pushSeed, senderSeed := bytes.Repeat([]byte{3}, 32), bytes.Repeat([]byte{4}, 32)
	push, err := ecdh.X25519().NewPrivateKey(pushSeed)
	if err != nil {
		t.Fatal(err)
	}
	v.RingKeys = enc(joinedKeys(ringPriv.Public().(ed25519.PublicKey), 64))
	v.Messages = vectorMessages{
		Register: string(RegisterMsg(reg.ID, v.Token, v.Env, enc(push.PublicKey().Bytes()), v.TS)),
		Caps:     string(CapsMsg(reg.ID, v.RingKeys, v.TS)),
		Ring:     string(RingMsg(ring.ID, v.Call, v.TS)),
	}
	sign := func(priv ed25519.PrivateKey, msg string) string {
		return enc(ed25519.Sign(priv, []byte(msg)))
	}
	v.Signatures = vectorMessages{
		Register: sign(regPriv, v.Messages.Register),
		Caps:     sign(regPriv, v.Messages.Caps),
		Ring:     sign(ringPriv, v.Messages.Ring),
	}
	v.Push = vectorPush{
		Seed: enc(pushSeed), Key: enc(push.PublicKey().Bytes()), SenderSeed: enc(senderSeed),
		Plaintext: fmt.Sprintf(`{"v":1,"cap":"%s","call":"%s","ts":%d,"sig":"%s"}`, ring.ID, v.Call, v.TS, v.Signatures.Ring),
	}
	v.Push.Box = sealWith(t, senderSeed, push.PublicKey().Bytes(), v.Push.Plaintext)
	data, err := json.MarshalIndent(v, "", "  ")
	if err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll("../../testdata", 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(vectorsPath, append(data, '\n'), 0o644); err != nil {
		t.Fatal(err)
	}
}

func TestVectorsFileMatches(t *testing.T) {
	data, err := os.ReadFile(vectorsPath)
	if err != nil {
		t.Fatal(err)
	}
	var v vectors
	if err := json.Unmarshal(data, &v); err != nil {
		t.Fatal(err)
	}

	checkKey := func(name string, k vectorKey) ed25519.PublicKey {
		seed, err := base64.RawURLEncoding.DecodeString(k.Seed)
		if err != nil || len(seed) != ed25519.SeedSize {
			t.Fatalf("%s seed: %v", name, err)
		}
		pub, err := DecodeKey(k.Key)
		if err != nil {
			t.Fatalf("%s key: %v", name, err)
		}
		if !pub.Equal(ed25519.NewKeyFromSeed(seed).Public()) {
			t.Fatalf("%s key is not the public key of its seed", name)
		}
		if k.ID != ID(pub) {
			t.Fatalf("%s id = %q, want %q", name, k.ID, ID(pub))
		}
		return pub
	}
	reg := checkKey("reg", v.Reg)
	ring := checkKey("ring", v.Ring)

	ringKeys, err := DecodeRingKeys(v.RingKeys)
	if err != nil || !slices.ContainsFunc(ringKeys, func(k ed25519.PublicKey) bool { return k.Equal(ring) }) {
		t.Fatalf("ring keys do not hold the ring key: %v", err)
	}
	pushKey, err := DecodePushKey(v.Push.Key)
	if err != nil {
		t.Fatalf("push key: %v", err)
	}
	sender, err := base64.RawURLEncoding.DecodeString(v.Push.SenderSeed)
	if err != nil {
		t.Fatal(err)
	}
	if box := sealWith(t, sender, pushKey, v.Push.Plaintext); box != v.Push.Box {
		t.Errorf("box = %q, want %q", box, v.Push.Box)
	}

	for _, m := range []struct {
		name      string
		text, sig string
		want      []byte
		key       ed25519.PublicKey
	}{
		{"register", v.Messages.Register, v.Signatures.Register, RegisterMsg(v.Reg.ID, v.Token, v.Env, v.Push.Key, v.TS), reg},
		{"caps", v.Messages.Caps, v.Signatures.Caps, CapsMsg(v.Reg.ID, v.RingKeys, v.TS), reg},
		{"ring", v.Messages.Ring, v.Signatures.Ring, RingMsg(v.Ring.ID, v.Call, v.TS), ring},
	} {
		if m.text != string(m.want) {
			t.Errorf("%s message = %q, want %q", m.name, m.text, m.want)
		}
		sig, err := DecodeSig(m.sig)
		if err != nil {
			t.Errorf("%s signature: %v", m.name, err)
			continue
		}
		if !ed25519.Verify(m.key, []byte(m.text), sig) {
			t.Errorf("%s signature does not verify", m.name)
		}
	}
}
