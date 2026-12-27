// Package limit rate limits call wake rings per capability and detects
// repeated rings.
package limit

import (
	"slices"
	"sync"
	"time"
)

// Verdict says what to do with a ring request.
type Verdict int

const (
	// Allow means the ring is new and within budget: send a push.
	Allow Verdict = iota
	// Duplicate means this call was already allowed: report success without
	// sending another push.
	Duplicate
	// Limited means the capability has spent its budget: reject the request.
	Limited
)

const (
	// retention is how long an allowed ring is remembered. It is also the
	// longest window any limit looks back over.
	retention     = time.Hour
	sweepInterval = time.Minute
)

type allowedRing struct {
	call string
	at   time.Time
}

// Ring tracks the allowed rings of each capability in memory. It is safe for
// concurrent use.
type Ring struct {
	perMinute int
	perHour   int
	replay    time.Duration
	now       func() time.Time

	mu        sync.Mutex
	caps      map[string][]allowedRing // allowed rings younger than retention
	lastSweep time.Time
}

// NewRing returns a Ring that allows each capability at most perMinute rings in
// any sliding minute and perHour rings in any sliding hour, and reports a call
// allowed less than replay ago as a Duplicate. Rings are forgotten after one
// hour, so replay must not be longer than that. The clock is read from now.
func NewRing(perMinute, perHour int, replay time.Duration, now func() time.Time) *Ring {
	return &Ring{
		perMinute: perMinute,
		perHour:   perHour,
		replay:    replay,
		now:       now,
		caps:      make(map[string][]allowedRing),
		lastSweep: now(),
	}
}

// Check decides what to do with a ring of call on cap. Only an Allow verdict is
// recorded, so duplicates and limited requests neither consume budget nor
// extend the replay window.
func (r *Ring) Check(cap, call string) Verdict {
	r.mu.Lock()
	defer r.mu.Unlock()

	now := r.now()
	if now.Sub(r.lastSweep) >= sweepInterval {
		for other := range r.caps {
			r.prune(other, now)
		}
		r.lastSweep = now
	}
	rings := r.prune(cap, now)

	lastMinute := 0
	for _, past := range rings {
		age := now.Sub(past.at)
		if past.call == call && age < r.replay {
			return Duplicate
		}
		if age < time.Minute {
			lastMinute++
		}
	}
	// Everything left after pruning is within the last hour.
	if lastMinute >= r.perMinute || len(rings) >= r.perHour {
		return Limited
	}

	r.caps[cap] = append(rings, allowedRing{call: call, at: now})
	return Allow
}

// Forget takes back the latest allowed ring of call on cap, if there is one, so
// that it is no longer a Duplicate and no longer counts against the budget of
// cap. It is for a ring that was allowed but could not be delivered.
func (r *Ring) Forget(cap, call string) {
	r.mu.Lock()
	defer r.mu.Unlock()

	rings := r.caps[cap]
	// Entries are in the order they were allowed.
	for i := len(rings) - 1; i >= 0; i-- {
		if rings[i].call != call {
			continue
		}
		if rings = slices.Delete(rings, i, i+1); len(rings) == 0 {
			delete(r.caps, cap)
		} else {
			r.caps[cap] = rings
		}
		return
	}
}

// prune drops the rings of cap that are older than retention, forgets cap when
// none are left and returns the rest. The caller must hold r.mu.
func (r *Ring) prune(cap string, now time.Time) []allowedRing {
	rings := slices.DeleteFunc(r.caps[cap], func(past allowedRing) bool {
		return now.Sub(past.at) >= retention
	})
	if len(rings) == 0 {
		delete(r.caps, cap)
		return nil
	}
	r.caps[cap] = rings
	return rings
}
