// Package store persists call wake registrations and ring capabilities in a
// bbolt database. It never logs, and its errors carry no tokens or identifiers.
package store

import (
	"bytes"
	"crypto/ed25519"
	"encoding/json"
	"errors"
	"fmt"
	"time"

	bolt "go.etcd.io/bbolt"
)

// Registration is one device that can be woken.
type Registration struct {
	ID      string // wire.ID of Key
	Key     ed25519.PublicKey
	Token   string // PushKit token
	Env     string // APNs environment
	Updated time.Time
}

// Capability lets the holder of RingKey's private key ring one registration.
type Capability struct {
	ID      string // wire.ID of RingKey
	Reg     string // Registration.ID
	RingKey ed25519.PublicKey
}

var (
	// ErrUnknownRegistration means the capability points at no registration.
	ErrUnknownRegistration = errors.New("store: unknown registration")
	// ErrCapLimit means the registration holds as many capabilities as allowed.
	ErrCapLimit = errors.New("store: capability limit reached")
	// ErrFull means the store holds as many registrations as allowed.
	ErrFull = errors.New("store: registration limit reached")

	errCorrupt = errors.New("store: corrupt record")
)

var (
	regBucket    = []byte("reg")    // registration id -> regRecord
	tokBucket    = []byte("tok")    // token -> registration id
	capBucket    = []byte("cap")    // capability id -> capRecord
	regCapBucket = []byte("regcap") // "reg/cap" -> empty, for cascading deletes
)

// lockTimeout bounds the wait for the file lock held by another process.
const lockTimeout = time.Second

type regRecord struct {
	Key     []byte `json:"key"`
	Token   string `json:"token"`
	Env     string `json:"env"`
	Updated int64  `json:"updated"` // Unix seconds
}

type capRecord struct {
	Reg     string `json:"reg"`
	RingKey []byte `json:"ring_key"`
}

// Store is a database of registrations and capabilities. It is safe for
// concurrent use; every method runs in a single transaction.
//
// The sequence number of the reg bucket holds the number of registrations.
type Store struct {
	db *bolt.DB
}

// Open opens the database at path, creating it if needed. It fails when another
// process holds the database.
func Open(path string) (*Store, error) {
	db, err := bolt.Open(path, 0o600, &bolt.Options{Timeout: lockTimeout})
	if err != nil {
		return nil, fmt.Errorf("store: open: %w", err)
	}
	err = db.Update(func(tx *bolt.Tx) error {
		for _, name := range [][]byte{regBucket, tokBucket, capBucket, regCapBucket} {
			if _, err := tx.CreateBucketIfNotExists(name); err != nil {
				return err
			}
		}
		return nil
	})
	if err != nil {
		db.Close()
		return nil, fmt.Errorf("store: create buckets: %w", err)
	}
	return &Store{db: db}, nil
}

// Close releases the database.
func (s *Store) Close() error { return s.db.Close() }

// PutRegistration creates or refreshes r. A refresh keeps the capabilities and
// reports created == false. Any other registration holding r.Token is deleted
// first. It returns ErrFull, changing nothing, when r is new and the store
// already holds maxRegistrations.
func (s *Store) PutRegistration(r Registration, maxRegistrations int) (created bool, err error) {
	err = s.db.Update(func(tx *bolt.Tx) error {
		regs, tokens := tx.Bucket(regBucket), tx.Bucket(tokBucket)
		if holder := tokens.Get([]byte(r.Token)); holder != nil && string(holder) != r.ID {
			if _, err := deleteRegistration(tx, string(holder)); err != nil {
				return err
			}
		}
		old, exists, err := getRegistration(tx, r.ID)
		if err != nil {
			return err
		}
		switch {
		case !exists:
			count := regs.Sequence()
			if int64(count) >= int64(maxRegistrations) {
				return ErrFull
			}
			if err := regs.SetSequence(count + 1); err != nil {
				return err
			}
		case old.Token != r.Token:
			if err := tokens.Delete([]byte(old.Token)); err != nil {
				return err
			}
		}
		record := regRecord{Key: r.Key, Token: r.Token, Env: r.Env, Updated: r.Updated.Unix()}
		if err := putRecord(regs, r.ID, record); err != nil {
			return err
		}
		created = !exists
		return tokens.Put([]byte(r.Token), []byte(r.ID))
	})
	if err != nil {
		return false, fmt.Errorf("store: put registration: %w", err)
	}
	return created, nil
}

// Registration returns the registration with the given id, if there is one.
func (s *Store) Registration(id string) (r Registration, ok bool, err error) {
	err = s.db.View(func(tx *bolt.Tx) error {
		r, ok, err = getRegistration(tx, id)
		return err
	})
	if err != nil {
		return Registration{}, false, fmt.Errorf("store: get registration: %w", err)
	}
	return r, ok, nil
}

// DeleteRegistration removes a registration and its capabilities. Deleting one
// that does not exist is not an error.
func (s *Store) DeleteRegistration(id string) error {
	err := s.db.Update(func(tx *bolt.Tx) error {
		_, err := deleteRegistration(tx, id)
		return err
	})
	if err != nil {
		return fmt.Errorf("store: delete registration: %w", err)
	}
	return nil
}

// ForgetToken removes the registration holding token, if there is one, and its
// capabilities. An unknown token costs no disk write, because anyone may ask to
// forget one.
func (s *Store) ForgetToken(token string) error {
	var known bool
	err := s.db.View(func(tx *bolt.Tx) error {
		known = tx.Bucket(tokBucket).Get([]byte(token)) != nil
		return nil
	})
	if err == nil && known {
		err = s.db.Update(func(tx *bolt.Tx) error {
			// The holder may have changed since the read transaction.
			id := tx.Bucket(tokBucket).Get([]byte(token))
			if id == nil {
				return nil
			}
			_, err := deleteRegistration(tx, string(id))
			return err
		})
	}
	if err != nil {
		return fmt.Errorf("store: forget token: %w", err)
	}
	return nil
}

// AddCapability stores c. Adding one the registration already has succeeds, and
// one held by another registration moves to c.Reg. It returns
// ErrUnknownRegistration or ErrCapLimit when c cannot be added.
func (s *Store) AddCapability(c Capability, maxPerRegistration int) error {
	err := s.db.Update(func(tx *bolt.Tx) error {
		if tx.Bucket(regBucket).Get([]byte(c.Reg)) == nil {
			return ErrUnknownRegistration
		}
		caps, index := tx.Bucket(capBucket), tx.Bucket(regCapBucket)
		old, exists, err := getCapability(tx, c.ID)
		if err != nil {
			return err
		}
		if !exists || old.Reg != c.Reg {
			if len(capabilityIDs(tx, c.Reg)) >= maxPerRegistration {
				return ErrCapLimit
			}
			if exists {
				if err := index.Delete(regCapKey(old.Reg, c.ID)); err != nil {
					return err
				}
			}
			if err := index.Put(regCapKey(c.Reg, c.ID), nil); err != nil {
				return err
			}
		}
		return putRecord(caps, c.ID, capRecord{Reg: c.Reg, RingKey: c.RingKey})
	})
	if err != nil {
		return fmt.Errorf("store: add capability: %w", err)
	}
	return nil
}

// RemoveCapability removes capability cap if registration reg owns it, and does
// nothing otherwise.
func (s *Store) RemoveCapability(reg, cap string) error {
	err := s.db.Update(func(tx *bolt.Tx) error {
		c, exists, err := getCapability(tx, cap)
		if err != nil || !exists || c.Reg != reg {
			return err
		}
		if err := tx.Bucket(capBucket).Delete([]byte(cap)); err != nil {
			return err
		}
		return tx.Bucket(regCapBucket).Delete(regCapKey(reg, cap))
	})
	if err != nil {
		return fmt.Errorf("store: remove capability: %w", err)
	}
	return nil
}

// Capability returns the capability with the given id and its registration. ok
// is false when either is missing.
func (s *Store) Capability(id string) (c Capability, r Registration, ok bool, err error) {
	err = s.db.View(func(tx *bolt.Tx) error {
		found, exists, err := getCapability(tx, id)
		if err != nil || !exists {
			return err
		}
		owner, exists, err := getRegistration(tx, found.Reg)
		if err != nil || !exists {
			return err
		}
		c, r, ok = found, owner, true
		return nil
	})
	if err != nil {
		return Capability{}, Registration{}, false, fmt.Errorf("store: get capability: %w", err)
	}
	return c, r, ok, nil
}

// Expire removes every registration last updated strictly before the given
// time, with its capabilities, and returns how many registrations it removed.
func (s *Store) Expire(before time.Time) (int, error) {
	var removed int
	err := s.db.Update(func(tx *bolt.Tx) error {
		// Collect first: deleting while iterating makes a cursor skip keys.
		var expired []string
		err := tx.Bucket(regBucket).ForEach(func(k, _ []byte) error {
			r, _, err := getRegistration(tx, string(k))
			if err == nil && r.Updated.Before(before) {
				expired = append(expired, r.ID)
			}
			return err
		})
		if err != nil {
			return err
		}
		for _, id := range expired {
			deleted, err := deleteRegistration(tx, id)
			if err != nil {
				return err
			}
			if deleted {
				removed++
			}
		}
		return nil
	})
	if err != nil {
		return 0, fmt.Errorf("store: expire: %w", err)
	}
	return removed, nil
}

// deleteRegistration removes a registration, its token index entry and its
// capabilities, and reports whether the registration existed.
func deleteRegistration(tx *bolt.Tx, id string) (bool, error) {
	r, exists, err := getRegistration(tx, id)
	if err != nil || !exists {
		return false, err
	}
	caps, index := tx.Bucket(capBucket), tx.Bucket(regCapBucket)
	for _, cap := range capabilityIDs(tx, id) {
		if err := caps.Delete([]byte(cap)); err != nil {
			return false, err
		}
		if err := index.Delete(regCapKey(id, cap)); err != nil {
			return false, err
		}
	}
	if err := tx.Bucket(tokBucket).Delete([]byte(r.Token)); err != nil {
		return false, err
	}
	regs := tx.Bucket(regBucket)
	if err := regs.Delete([]byte(id)); err != nil {
		return false, err
	}
	return true, regs.SetSequence(regs.Sequence() - 1)
}

func getRegistration(tx *bolt.Tx, id string) (Registration, bool, error) {
	var record regRecord
	exists, err := get(tx.Bucket(regBucket), id, &record)
	if err != nil || !exists {
		return Registration{}, false, err
	}
	return Registration{
		ID:      id,
		Key:     record.Key,
		Token:   record.Token,
		Env:     record.Env,
		Updated: time.Unix(record.Updated, 0).UTC(),
	}, true, nil
}

func getCapability(tx *bolt.Tx, id string) (Capability, bool, error) {
	var record capRecord
	exists, err := get(tx.Bucket(capBucket), id, &record)
	if err != nil || !exists {
		return Capability{}, false, err
	}
	return Capability{ID: id, Reg: record.Reg, RingKey: record.RingKey}, true, nil
}

// capabilityIDs lists the capabilities of registration reg.
func capabilityIDs(tx *bolt.Tx, reg string) []string {
	var ids []string
	prefix := regCapKey(reg, "")
	c := tx.Bucket(regCapBucket).Cursor()
	for k, _ := c.Seek(prefix); k != nil && bytes.HasPrefix(k, prefix); k, _ = c.Next() {
		ids = append(ids, string(k[len(prefix):]))
	}
	return ids
}

func regCapKey(reg, cap string) []byte { return []byte(reg + "/" + cap) }

func putRecord(b *bolt.Bucket, key string, record any) error {
	value, err := json.Marshal(record)
	if err != nil {
		return err
	}
	return b.Put([]byte(key), value)
}

// get decodes the record at key into record and reports whether it exists. The
// decoding error is dropped because it may quote the stored data.
func get(b *bolt.Bucket, key string, record any) (bool, error) {
	value := b.Get([]byte(key))
	if value == nil {
		return false, nil
	}
	if json.Unmarshal(value, record) != nil {
		return false, errCorrupt
	}
	return true, nil
}
