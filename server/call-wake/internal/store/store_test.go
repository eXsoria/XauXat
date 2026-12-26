package store

import (
	"bytes"
	"crypto/ed25519"
	"errors"
	"os"
	"path/filepath"
	"testing"
	"time"

	bolt "go.etcd.io/bbolt"

	"github.com/eXsoria/XauXat/server/call-wake/internal/wire"
)

const (
	noLimit = 1000
	tokenA  = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
	tokenB  = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
	tokenC  = "cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc"
	tokenD  = "dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd"
)

var testTime = time.Date(2026, 12, 1, 10, 0, 0, 0, time.UTC)

func openStore(t *testing.T, path string) *Store {
	t.Helper()
	s, err := Open(path)
	if err != nil {
		t.Fatalf("Open: %v", err)
	}
	t.Cleanup(func() { s.Close() })
	return s
}

func newStore(t *testing.T) *Store {
	t.Helper()
	return openStore(t, filepath.Join(t.TempDir(), "wake.db"))
}

// testKey returns a distinct, deterministic public key for each seed.
func testKey(seed byte) ed25519.PublicKey {
	private := ed25519.NewKeyFromSeed(bytes.Repeat([]byte{seed}, ed25519.SeedSize))
	return private.Public().(ed25519.PublicKey)
}

func registration(seed byte, token string) Registration {
	key := testKey(seed)
	return Registration{ID: wire.ID(key), Key: key, Token: token, Env: "production", Updated: testTime}
}

func capability(seed byte, reg string) Capability {
	key := testKey(seed)
	return Capability{ID: wire.ID(key), Reg: reg, RingKey: key}
}

func put(t *testing.T, s *Store, r Registration) bool {
	t.Helper()
	created, err := s.PutRegistration(r, noLimit)
	if err != nil {
		t.Fatalf("PutRegistration: %v", err)
	}
	return created
}

func addCap(t *testing.T, s *Store, c Capability) {
	t.Helper()
	if err := s.AddCapability(c, noLimit); err != nil {
		t.Fatalf("AddCapability: %v", err)
	}
}

func hasRegistration(t *testing.T, s *Store, id string) bool {
	t.Helper()
	_, ok, err := s.Registration(id)
	if err != nil {
		t.Fatalf("Registration: %v", err)
	}
	return ok
}

func hasCapability(t *testing.T, s *Store, id string) bool {
	t.Helper()
	_, _, ok, err := s.Capability(id)
	if err != nil {
		t.Fatalf("Capability: %v", err)
	}
	return ok
}

func forget(t *testing.T, s *Store, token string) {
	t.Helper()
	if err := s.ForgetToken(token); err != nil {
		t.Fatalf("ForgetToken: %v", err)
	}
}

func assertRegistration(t *testing.T, got, want Registration) {
	t.Helper()
	if got.ID != want.ID || !got.Key.Equal(want.Key) || got.Token != want.Token || got.Env != want.Env {
		t.Errorf("registration = %+v, want %+v", got, want)
	}
	if !got.Updated.Equal(want.Updated) || got.Updated.Location() != time.UTC {
		t.Errorf("Updated = %v, want %v in UTC", got.Updated, want.Updated)
	}
}

// assertTokenReleased checks that the deleted registration r left no token index
// behind: after the same key registers with newToken, forgetting the old token
// must not delete it.
func assertTokenReleased(t *testing.T, s *Store, r Registration, newToken string) {
	t.Helper()
	oldToken := r.Token
	r.Token = newToken
	put(t, s, r)
	forget(t, s, oldToken)
	if !hasRegistration(t, s, r.ID) {
		t.Error("token index of the deleted registration survived")
	}
}

func TestPutRegistrationReplacesOtherHolderOfSameToken(t *testing.T) {
	s := newStore(t)
	a, b := registration(1, tokenA), registration(2, tokenA)
	c := capability(10, a.ID)
	put(t, s, a)
	addCap(t, s, c)

	if !put(t, s, b) {
		t.Error("created = false, want true")
	}
	if hasRegistration(t, s, a.ID) {
		t.Error("previous holder of the token still exists")
	}
	if hasCapability(t, s, c.ID) {
		t.Error("capability of the previous holder still exists")
	}
	if !hasRegistration(t, s, b.ID) {
		t.Error("new registration does not exist")
	}
}

func TestPutRegistrationRefreshKeepsCapabilities(t *testing.T) {
	s := newStore(t)
	a := registration(1, tokenA)
	c := capability(10, a.ID)
	if !put(t, s, a) {
		t.Error("first put: created = false, want true")
	}
	addCap(t, s, c)

	a.Token, a.Env, a.Updated = tokenB, "sandbox", testTime.Add(time.Hour)
	if put(t, s, a) {
		t.Error("refresh: created = true, want false")
	}
	gotCap, gotReg, ok, err := s.Capability(c.ID)
	if err != nil || !ok {
		t.Fatalf("Capability after refresh: ok = %v, err = %v", ok, err)
	}
	if gotCap.ID != c.ID || gotCap.Reg != a.ID || !gotCap.RingKey.Equal(c.RingKey) {
		t.Errorf("capability = %+v, want %+v", gotCap, c)
	}
	assertRegistration(t, gotReg, a)

	// The old token no longer leads to this registration.
	forget(t, s, tokenA)
	if !hasRegistration(t, s, a.ID) {
		t.Error("old token index survived the refresh")
	}
}

func TestAddCapabilityIsIdempotentAndBounded(t *testing.T) {
	s := newStore(t)
	a := registration(1, tokenA)
	put(t, s, a)
	first, second, third := capability(10, a.ID), capability(11, a.ID), capability(12, a.ID)

	for _, c := range []Capability{first, first, second, first} {
		if err := s.AddCapability(c, 2); err != nil {
			t.Fatalf("AddCapability: %v", err)
		}
	}
	if err := s.AddCapability(third, 2); !errors.Is(err, ErrCapLimit) {
		t.Errorf("third capability: err = %v, want ErrCapLimit", err)
	}
	if hasCapability(t, s, third.ID) {
		t.Error("capability over the limit was stored")
	}
}

func TestAddCapabilityMovesToNewRegistration(t *testing.T) {
	s := newStore(t)
	a, b := registration(1, tokenA), registration(2, tokenB)
	put(t, s, a)
	put(t, s, b)
	c := capability(10, a.ID)
	addCap(t, s, c)

	c.Reg = b.ID
	if err := s.AddCapability(c, 1); err != nil {
		t.Fatalf("AddCapability: %v", err)
	}
	_, gotReg, ok, err := s.Capability(c.ID)
	if err != nil || !ok || gotReg.ID != b.ID {
		t.Fatalf("Capability: reg = %q, ok = %v, err = %v; want %q", gotReg.ID, ok, err, b.ID)
	}
	// The old owner has a free slot again and no longer cascades to it.
	if err := s.AddCapability(capability(11, a.ID), 1); err != nil {
		t.Errorf("old owner still counts the moved capability: %v", err)
	}
	if err := s.DeleteRegistration(a.ID); err != nil {
		t.Fatalf("DeleteRegistration: %v", err)
	}
	if !hasCapability(t, s, c.ID) {
		t.Error("deleting the old owner removed the moved capability")
	}
}

func TestAddCapabilityUnknownRegistration(t *testing.T) {
	s := newStore(t)
	c := capability(10, registration(1, tokenA).ID)

	if err := s.AddCapability(c, noLimit); !errors.Is(err, ErrUnknownRegistration) {
		t.Errorf("err = %v, want ErrUnknownRegistration", err)
	}
	if hasCapability(t, s, c.ID) {
		t.Error("capability was stored")
	}
}

func TestDeleteRegistrationCascades(t *testing.T) {
	s := newStore(t)
	a := registration(1, tokenA)
	first, second := capability(10, a.ID), capability(11, a.ID)
	put(t, s, a)
	addCap(t, s, first)
	addCap(t, s, second)

	for range 2 { // the second call has nothing to delete
		if err := s.DeleteRegistration(a.ID); err != nil {
			t.Fatalf("DeleteRegistration: %v", err)
		}
	}
	if hasRegistration(t, s, a.ID) || hasCapability(t, s, first.ID) || hasCapability(t, s, second.ID) {
		t.Error("registration or capabilities survived")
	}

	// Registering the same key again starts without the old capabilities.
	if !put(t, s, a) {
		t.Error("created = false after delete, want true")
	}
	if hasCapability(t, s, first.ID) {
		t.Error("old capability came back")
	}
	if err := s.DeleteRegistration(a.ID); err != nil {
		t.Fatalf("DeleteRegistration: %v", err)
	}
	assertTokenReleased(t, s, a, tokenB)
}

func TestForgetTokenDeletesItsRegistration(t *testing.T) {
	s := newStore(t)
	a, b := registration(1, tokenA), registration(2, tokenB)
	c := capability(10, a.ID)
	put(t, s, a)
	put(t, s, b)
	addCap(t, s, c)

	forget(t, s, tokenC) // unknown token
	forget(t, s, tokenA)

	if hasRegistration(t, s, a.ID) || hasCapability(t, s, c.ID) {
		t.Error("registration of the forgotten token survived")
	}
	if !hasRegistration(t, s, b.ID) {
		t.Error("unrelated registration was deleted")
	}
	assertTokenReleased(t, s, a, tokenC)
}

// lastWriteTx returns the id of the newest committed write transaction, which
// every commit advances, even one that changes no key.
func lastWriteTx(t *testing.T, s *Store) (id int) {
	t.Helper()
	if err := s.db.View(func(tx *bolt.Tx) error {
		id = tx.ID()
		return nil
	}); err != nil {
		t.Fatalf("View: %v", err)
	}
	return id
}

func TestForgetUnknownTokenDoesNotWrite(t *testing.T) {
	s := newStore(t)
	put(t, s, registration(1, tokenA))
	before := lastWriteTx(t, s)

	forget(t, s, tokenB)

	if after := lastWriteTx(t, s); after != before {
		t.Errorf("unknown token committed a write transaction: id %d, want %d", after, before)
	}
	forget(t, s, tokenA)
	if after := lastWriteTx(t, s); after == before {
		t.Error("forgetting a known token committed no write transaction")
	}
}

func TestRemoveCapabilityOnlyForOwner(t *testing.T) {
	s := newStore(t)
	a, b := registration(1, tokenA), registration(2, tokenB)
	c := capability(10, a.ID)
	put(t, s, a)
	put(t, s, b)
	addCap(t, s, c)

	if err := s.RemoveCapability(b.ID, c.ID); err != nil {
		t.Fatalf("RemoveCapability by another registration: %v", err)
	}
	if !hasCapability(t, s, c.ID) {
		t.Fatal("another registration removed the capability")
	}
	for range 2 { // the second call has nothing to delete
		if err := s.RemoveCapability(a.ID, c.ID); err != nil {
			t.Fatalf("RemoveCapability: %v", err)
		}
	}
	if hasCapability(t, s, c.ID) {
		t.Error("owner could not remove the capability")
	}
	if err := s.AddCapability(capability(11, a.ID), 1); err != nil {
		t.Errorf("removed capability still counts: %v", err)
	}
}

func TestExpireRemovesOnlyOlder(t *testing.T) {
	s := newStore(t)
	old, edge, recent := registration(1, tokenA), registration(2, tokenB), registration(3, tokenC)
	old.Updated = testTime.Add(-time.Second)
	recent.Updated = testTime.Add(time.Hour)
	c := capability(10, old.ID)
	put(t, s, old)
	put(t, s, edge)
	put(t, s, recent)
	addCap(t, s, c)

	n, err := s.Expire(testTime)
	if err != nil || n != 1 {
		t.Fatalf("Expire = %d, %v; want 1, nil", n, err)
	}
	if hasRegistration(t, s, old.ID) || hasCapability(t, s, c.ID) {
		t.Error("expired registration or capability survived")
	}
	if !hasRegistration(t, s, edge.ID) || !hasRegistration(t, s, recent.ID) {
		t.Error("a registration that was not older was removed")
	}
	assertTokenReleased(t, s, old, tokenD)
}

func TestPutRegistrationFull(t *testing.T) {
	s := newStore(t)
	a, b := registration(1, tokenA), registration(2, tokenB)
	if _, err := s.PutRegistration(a, 1); err != nil {
		t.Fatalf("first registration: %v", err)
	}

	created, err := s.PutRegistration(b, 1)
	if !errors.Is(err, ErrFull) || created {
		t.Errorf("second registration: created = %v, err = %v; want false, ErrFull", created, err)
	}
	if hasRegistration(t, s, b.ID) {
		t.Error("registration over the limit was stored")
	}
	if created, err := s.PutRegistration(a, 1); err != nil || created {
		t.Errorf("refresh when full: created = %v, err = %v", created, err)
	}

	// Replacing the holder of the same token frees its slot first.
	b.Token = tokenA
	if created, err := s.PutRegistration(b, 1); err != nil || !created {
		t.Errorf("replacement when full: created = %v, err = %v", created, err)
	}

	// Deleting frees the slot.
	if err := s.DeleteRegistration(b.ID); err != nil {
		t.Fatalf("DeleteRegistration: %v", err)
	}
	if _, err := s.PutRegistration(a, 1); err != nil {
		t.Errorf("registration after delete: %v", err)
	}
}

func TestSurvivesReopen(t *testing.T) {
	path := filepath.Join(t.TempDir(), "wake.db")
	a := registration(1, tokenA)
	a.Updated = time.Date(2026, 12, 1, 11, 0, 0, 999_999_999, time.FixedZone("CET", 3600))
	c := capability(10, a.ID)

	s := openStore(t, path)
	put(t, s, a)
	addCap(t, s, c)
	if err := s.Close(); err != nil {
		t.Fatalf("Close: %v", err)
	}

	s = openStore(t, path)
	a.Updated = testTime // second precision, UTC
	got, ok, err := s.Registration(a.ID)
	if err != nil || !ok {
		t.Fatalf("Registration: ok = %v, err = %v", ok, err)
	}
	assertRegistration(t, got, a)
	if !hasCapability(t, s, c.ID) {
		t.Error("capability was lost")
	}
	if _, err := s.PutRegistration(registration(2, tokenB), 1); !errors.Is(err, ErrFull) {
		t.Errorf("registration count was lost: err = %v, want ErrFull", err)
	}
}

func TestOpenIsPrivateAndExclusive(t *testing.T) {
	path := filepath.Join(t.TempDir(), "wake.db")
	openStore(t, path)

	info, err := os.Stat(path)
	if err != nil {
		t.Fatalf("Stat: %v", err)
	}
	if perm := info.Mode().Perm(); perm != 0o600 {
		t.Errorf("mode = %o, want 600", perm)
	}
	if second, err := Open(path); err == nil {
		second.Close()
		t.Error("second Open succeeded while the database was locked")
	}
}
