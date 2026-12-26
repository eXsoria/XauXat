package wire

import (
	"bytes"
	"crypto/ed25519"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"os"
	"strings"
	"testing"
)

const vectorsPath = "../../testdata/vectors.json"

// vectors mirrors testdata/vectors.json, which the iOS tests also read.
type vectors struct {
	Reg        vectorKey      `json:"reg"`
	Ring       vectorKey      `json:"ring"`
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

type vectorMessages struct {
	Register  string `json:"register"`
	CapAdd    string `json:"cap_add"`
	CapRemove string `json:"cap_remove"`
	Ring      string `json:"ring"`
}

func TestIDIsFirst16BytesOfSHA256(t *testing.T) {
	pub := ed25519.NewKeyFromSeed(bytes.Repeat([]byte{1}, 32)).Public().(ed25519.PublicKey)
	sum := sha256.Sum256(pub)
	if got := ID(pub); got != base64.RawURLEncoding.EncodeToString(sum[:16]) || len(got) != 22 {
		t.Fatalf("id = %q", got)
	}
}

func TestMsgLayouts(t *testing.T) {
	tests := []struct {
		name      string
		got       []byte
		wantAfter string
	}{
		{"register", RegisterMsg("REG", "TOKEN", "sandbox", 1798300000), "register\nREG\nTOKEN\nsandbox\n1798300000"},
		{"cap-add", CapAddMsg("REG", "CAP", "KEY", 1798300000), "cap-add\nREG\nCAP\nKEY\n1798300000"},
		{"cap-remove", CapRemoveMsg("REG", "CAP", 1798300000), "cap-remove\nREG\nCAP\n1798300000"},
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
	v.Messages = vectorMessages{
		Register:  string(RegisterMsg(reg.ID, v.Token, v.Env, v.TS)),
		CapAdd:    string(CapAddMsg(reg.ID, ring.ID, ring.Key, v.TS)),
		CapRemove: string(CapRemoveMsg(reg.ID, ring.ID, v.TS)),
		Ring:      string(RingMsg(ring.ID, v.Call, v.TS)),
	}
	sign := func(priv ed25519.PrivateKey, msg string) string {
		return enc(ed25519.Sign(priv, []byte(msg)))
	}
	v.Signatures = vectorMessages{
		Register:  sign(regPriv, v.Messages.Register),
		CapAdd:    sign(regPriv, v.Messages.CapAdd),
		CapRemove: sign(regPriv, v.Messages.CapRemove),
		Ring:      sign(ringPriv, v.Messages.Ring),
	}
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

	for _, m := range []struct {
		name      string
		text, sig string
		want      []byte
		key       ed25519.PublicKey
	}{
		{"register", v.Messages.Register, v.Signatures.Register, RegisterMsg(v.Reg.ID, v.Token, v.Env, v.TS), reg},
		{"cap_add", v.Messages.CapAdd, v.Signatures.CapAdd, CapAddMsg(v.Reg.ID, v.Ring.ID, v.Ring.Key, v.TS), reg},
		{"cap_remove", v.Messages.CapRemove, v.Signatures.CapRemove, CapRemoveMsg(v.Reg.ID, v.Ring.ID, v.TS), reg},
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
