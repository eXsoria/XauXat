package limit

import (
	"fmt"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

type fakeClock struct{ t time.Time }

func (c *fakeClock) now() time.Time { return c.t }

func (c *fakeClock) advance(d time.Duration) { c.t = c.t.Add(d) }

func newTestRing() (*Ring, *fakeClock) {
	clock := &fakeClock{t: time.Unix(1_800_000_000, 0)}
	return NewRing(3, 30, 300*time.Second, clock.now), clock
}

func expect(t *testing.T, r *Ring, cap, call string, want Verdict) {
	t.Helper()
	if got := r.Check(cap, call); got != want {
		t.Fatalf("Check(%q, %q) = %d, want %d", cap, call, got, want)
	}
}

func TestSameCallIsDuplicateWithinReplayWindow(t *testing.T) {
	r, clock := newTestRing()
	expect(t, r, "c", "x", Allow)
	clock.advance(10 * time.Second)
	expect(t, r, "c", "x", Duplicate)
	clock.advance(301 * time.Second)
	expect(t, r, "c", "x", Allow)
}

func TestDuplicateDoesNotExtendReplayWindow(t *testing.T) {
	r, clock := newTestRing()
	expect(t, r, "c", "x", Allow)
	clock.advance(300*time.Second - time.Nanosecond)
	expect(t, r, "c", "x", Duplicate)
	clock.advance(time.Nanosecond)
	expect(t, r, "c", "x", Allow)
}

func TestPerMinuteLimit(t *testing.T) {
	r, clock := newTestRing()
	for _, call := range []string{"a", "b", "c"} {
		expect(t, r, "cap", call, Allow)
	}
	expect(t, r, "cap", "d", Limited)
	clock.advance(61 * time.Second)
	expect(t, r, "cap", "d", Allow)
}

func TestMinuteWindowBoundary(t *testing.T) {
	r, clock := newTestRing()
	for _, call := range []string{"a", "b", "c"} {
		expect(t, r, "cap", call, Allow)
	}
	clock.advance(time.Minute - time.Nanosecond)
	expect(t, r, "cap", "d", Limited)
	clock.advance(time.Nanosecond)
	expect(t, r, "cap", "d", Allow)
}

func TestPerHourLimit(t *testing.T) {
	r, clock := newTestRing()
	for i := range 30 {
		expect(t, r, "cap", fmt.Sprint(i), Allow)
		clock.advance(61 * time.Second)
	}
	expect(t, r, "cap", "over", Limited)
}

func TestHourWindowBoundary(t *testing.T) {
	r, clock := newTestRing()
	expect(t, r, "cap", "first", Allow)
	clock.advance(time.Minute)
	for i := range 29 {
		expect(t, r, "cap", fmt.Sprint(i), Allow)
		clock.advance(61 * time.Second)
	}
	clock.advance(time.Hour - time.Minute - 29*61*time.Second - time.Nanosecond)
	expect(t, r, "cap", "over", Limited)
	clock.advance(time.Nanosecond)
	expect(t, r, "cap", "over", Allow)
}

func TestDuplicateDoesNotConsumeBudget(t *testing.T) {
	r, _ := newTestRing()
	expect(t, r, "cap", "a", Allow)
	for range 10 {
		expect(t, r, "cap", "a", Duplicate)
	}
	expect(t, r, "cap", "b", Allow)
	expect(t, r, "cap", "c", Allow)
	expect(t, r, "cap", "d", Limited)
	// A known call is still reported as a duplicate once the budget is spent.
	expect(t, r, "cap", "a", Duplicate)
}

func TestLimitedRequestRecordsNothing(t *testing.T) {
	r, clock := newTestRing()
	for _, call := range []string{"a", "b", "c"} {
		expect(t, r, "cap", call, Allow)
	}
	clock.advance(30 * time.Second)
	for range 10 {
		expect(t, r, "cap", "d", Limited)
	}
	clock.advance(30 * time.Second)
	for _, call := range []string{"d", "e", "f"} {
		expect(t, r, "cap", call, Allow)
	}
}

func TestCapsAreIndependent(t *testing.T) {
	r, _ := newTestRing()
	for _, call := range []string{"a", "b", "c"} {
		expect(t, r, "one", call, Allow)
	}
	expect(t, r, "one", "d", Limited)
	expect(t, r, "two", "a", Allow)
	expect(t, r, "two", "d", Allow)
}

func TestIdleCapsAreForgottenAfterAnHour(t *testing.T) {
	r, clock := newTestRing()
	for i := range 100 {
		expect(t, r, fmt.Sprint("idle-", i), "a", Allow)
	}
	clock.advance(time.Hour)
	expect(t, r, "active", "a", Allow)
	if len(r.caps) != 1 {
		t.Fatalf("tracked caps = %d, want 1", len(r.caps))
	}
}

func TestConcurrentChecksRespectTheLimit(t *testing.T) {
	r, _ := newTestRing()
	var allowed atomic.Int32
	var wg sync.WaitGroup
	for i := range 50 {
		wg.Go(func() {
			if r.Check("cap", fmt.Sprint(i)) == Allow {
				allowed.Add(1)
			}
		})
	}
	wg.Wait()
	if got := allowed.Load(); got != 3 {
		t.Fatalf("allowed = %d, want 3", got)
	}
}
