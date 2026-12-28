/*
	Copyright (C) 2026  Orsiris de Jong <ozy@netpower.fr>

This program is free software: you can redistribute it and/or modify
it under the terms of the GNU General Public License as published by
the Free Software Foundation, either version 3 of the License, or
(at your option) any later version.

This program is distributed in the hope that it will be useful,
but WITHOUT ANY WARRANTY; without even the implied warranty of
MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
GNU General Public License for more details.

You should have received a copy of the GNU General Public License
along with this program.  If not, see <http://www.gnu.org/licenses/>.
*/

package main

import (
	"bytes"
	"errors"
	"io"
	"log"
	"os"
	"path/filepath"
	"reflect"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"

	"vmsync/pkg/libvirtsync"
)

// A frozen guest answers nothing that needs a write, and four seconds is a
// common limit for a connection: by default the freeze ends below that.
func TestTheFreezeTimeoutDefaultsToThreeSeconds(t *testing.T) {
	if defaultFreezeTimeoutSec != 3 {
		t.Errorf("defaultFreezeTimeoutSec = %d, want 3", defaultFreezeTimeoutSec)
	}
}

func TestValidateFreezeTimeout(t *testing.T) {
	for _, ok := range []int{1, 3, 30, 600} {
		if err := validateFreezeTimeout(ok); err != nil {
			t.Errorf("validateFreezeTimeout(%d) = %v, want it accepted", ok, err)
		}
	}
	for _, bad := range []int{0, -1, -30} {
		err := validateFreezeTimeout(bad)
		if err == nil {
			t.Errorf("validateFreezeTimeout(%d) accepted a time in which nothing can be frozen", bad)
			continue
		}
		for _, say := range []string{"-freeze-timeout", "at least 1"} {
			if !strings.Contains(err.Error(), say) {
				t.Errorf("validateFreezeTimeout(%d) lacks %q: %v", bad, say, err)
			}
		}
	}
}

// --- sourceFreeze: who thaws -----------------------------------------------

func TestAGuestThatWasNeverFrozenIsThawedByNobody(t *testing.T) {
	var f sourceFreeze
	if f.holds() {
		t.Error("the zero sourceFreeze holds a frozen guest")
	}
	if thawNow, unanswered := f.claim(time.Second); thawNow || unanswered {
		t.Errorf("claim on a guest never frozen = %v, %v, want false, false", thawNow, unanswered)
	}
}

func TestAFrozenGuestIsThawedByExactlyOneCaller(t *testing.T) {
	var f sourceFreeze
	if !f.begin() {
		t.Fatal("the freeze was refused though no thaw had been asked for")
	}
	if f.holds() {
		t.Error("the guest counts as frozen before the freeze has answered")
	}
	if thawNow := f.took(true); thawNow {
		t.Error("the freeze's own caller is told to thaw though nobody asked for a thaw")
	}
	if !f.holds() {
		t.Fatal("a freeze that took is not held")
	}
	if thawNow, unanswered := f.claim(time.Second); !thawNow || unanswered {
		t.Errorf("the first claim = %v, %v, want true, false", thawNow, unanswered)
	}
	if f.holds() {
		t.Error("the guest is still held after its thaw was taken on")
	}
	if thawNow, unanswered := f.claim(time.Second); thawNow || unanswered {
		t.Errorf("a second claim = %v, %v, want false, false: the guest would be thawed twice", thawNow, unanswered)
	}
}

func TestAFreezeThatFailedLeavesNothingToThaw(t *testing.T) {
	var f sourceFreeze
	f.begin()
	if thawNow := f.took(false); thawNow {
		t.Error("the caller is told to thaw a guest whose freeze failed")
	}
	if f.holds() {
		t.Error("a freeze that failed is held")
	}
	if thawNow, unanswered := f.claim(time.Second); thawNow || unanswered {
		t.Errorf("claim = %v, %v, want false, false", thawNow, unanswered)
	}
}

// The signal that arrives before the freeze: the guest must not be frozen at
// all, since the one who would have thawed it has already been and gone.
func TestNoFreezeBeginsOnceAThawHasBeenAskedFor(t *testing.T) {
	var f sourceFreeze
	f.claim(time.Second)
	if f.begin() {
		t.Error("the freeze was allowed after a thaw had been asked for: that guest stays frozen for good")
	}
}

// How long the guest was kept is counted from the moment its freeze is asked
// for, like -freeze-timeout, whatever happens to the freeze afterwards.
func TestTheTimeSinceTheFreezeWasAskedForCountsFromBegin(t *testing.T) {
	var f sourceFreeze
	if got := f.sinceAsked(); got != 0 {
		t.Errorf("sinceAsked on a guest whose freeze was never asked for = %s, want 0", got)
	}
	before := time.Now()
	f.begin()
	time.Sleep(30 * time.Millisecond)
	// Neither the answer nor the claim moves where the counting started.
	f.took(true)
	f.claim(time.Second)
	got := f.sinceAsked()
	if most := time.Since(before); got < 30*time.Millisecond || got > most {
		t.Errorf("sinceAsked = %s, want at least the 30ms slept since begin and at most the %s since before it", got, most)
	}
}

func TestAFreezeThatMayNotBeginWasNeverAskedFor(t *testing.T) {
	var f sourceFreeze
	f.claim(time.Second)
	f.begin()
	if got := f.sinceAsked(); got != 0 {
		t.Errorf("sinceAsked = %s after a freeze that was refused, want 0: nothing was asked of the guest", got)
	}
}

// The signal that arrives while the freeze call is out: the thaw waits for the
// answer, and then it is the one that thaws.
func TestAThawAskedForDuringTheFreezeWaitsForItsAnswer(t *testing.T) {
	var f sourceFreeze
	f.begin()
	type answer struct{ thawNow, unanswered bool }
	claimed := make(chan answer, 1)
	go func() {
		thawNow, unanswered := f.claim(10 * time.Second)
		claimed <- answer{thawNow, unanswered}
	}()
	// Give the claim time to start waiting, then check that it still is.
	time.Sleep(50 * time.Millisecond)
	select {
	case got := <-claimed:
		t.Fatalf("claim returned %v before the freeze had answered: the guest is frozen a moment later, with nobody left to thaw it", got)
	default:
	}
	if thawNow := f.took(true); thawNow {
		t.Error("the freeze's caller is told to thaw though a claim is waiting to: the guest would be thawed twice")
	}
	if got := <-claimed; got != (answer{true, false}) {
		t.Errorf("the waiting claim = %v, want it to thaw", got)
	}
	if f.holds() {
		t.Error("the guest is still held after the waiting claim took its thaw on")
	}
}

// And when nobody waits any longer, the freeze's own caller is the last one
// who can thaw.
func TestAFreezeThatAnswersAfterEverybodyGaveUpIsThawedByItsCaller(t *testing.T) {
	var f sourceFreeze
	f.begin()
	if thawNow, unanswered := f.claim(20 * time.Millisecond); thawNow || !unanswered {
		t.Fatalf("claim on a freeze that never answered = %v, %v, want false, true", thawNow, unanswered)
	}
	if thawNow := f.took(true); !thawNow {
		t.Error("a freeze that took after everybody stopped waiting is thawed by nobody")
	}
	if f.holds() {
		t.Error("the guest is held for a later claim as well: it would be thawed twice")
	}
	if thawNow, unanswered := f.claim(time.Second); thawNow || unanswered {
		t.Errorf("a later claim = %v, %v, want false, false", thawNow, unanswered)
	}

	var failed sourceFreeze
	failed.begin()
	failed.claim(20 * time.Millisecond)
	if thawNow := failed.took(false); thawNow {
		t.Error("a freeze that failed after everybody stopped waiting is thawed")
	}
}

func TestOfSeveralThawsAskedForDuringTheFreezeOnlyOneThaws(t *testing.T) {
	var f sourceFreeze
	f.begin()
	var wg sync.WaitGroup
	var mu sync.Mutex
	thaws := 0
	for i := 0; i < 8; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			if thawNow, _ := f.claim(10 * time.Second); thawNow {
				mu.Lock()
				thaws++
				mu.Unlock()
			}
		}()
	}
	time.Sleep(50 * time.Millisecond)
	if f.took(true) {
		thaws++
	}
	wg.Wait()
	if thaws != 1 {
		t.Errorf("%d callers were told to thaw, want exactly one", thaws)
	}
}

// --- backupStart: who removes what the start made --------------------------

func TestARunThatNeverAskedForItsStartHasMadeNothing(t *testing.T) {
	var s backupStart
	began := time.Now()
	if asked, answered := s.settle(10 * time.Second); asked || answered {
		t.Errorf("settle on a start that was never asked for = %v, %v, want false, false", asked, answered)
	}
	if took := time.Since(began); took > time.Second {
		t.Errorf("settle waited %s for a start that was never asked for", took)
	}
}

// The signal that arrives before the start: no job may be started at all, since
// the cleanup that would have stopped it has already been and gone.
func TestNoBackupStartBeginsOnceACleanupHasBeenAskedFor(t *testing.T) {
	var s backupStart
	s.settle(time.Second)
	if s.begin() {
		t.Error("the start was allowed after a cleanup had been asked for: its job stays open on the source until the next run finds it")
	}
	if asked, answered := s.settle(time.Second); asked || answered {
		t.Errorf("settle after a start that was refused = %v, %v, want false, false: nothing was asked of libvirt, so there is nothing to remove", asked, answered)
	}
}

func TestAStartThatHasAnsweredIsNotWaitedFor(t *testing.T) {
	var s backupStart
	if !s.begin() {
		t.Fatal("the start was refused though no cleanup had been asked for")
	}
	s.answered()
	began := time.Now()
	for _, when := range []string{"the first", "a second"} {
		if asked, answered := s.settle(10 * time.Second); !asked || !answered {
			t.Errorf("%s settle on a start that has answered = %v, %v, want true, true", when, asked, answered)
		}
	}
	if took := time.Since(began); took > time.Second {
		t.Errorf("settle waited %s for a start that had answered already", took)
	}
}

// The signal that arrives while the start is out: the cleanup waits for
// libvirt's answer, because until then there is nothing for it to find.
func TestACleanupAskedForDuringTheStartWaitsForItsAnswer(t *testing.T) {
	var s backupStart
	s.begin()
	type result struct{ asked, answered bool }
	settled := make(chan result, 1)
	go func() {
		asked, answered := s.settle(10 * time.Second)
		settled <- result{asked, answered}
	}()
	// Give the cleanup time to start waiting, then check that it still is.
	time.Sleep(50 * time.Millisecond)
	select {
	case got := <-settled:
		t.Fatalf("settle returned %v before libvirt had answered the start: the job appears a moment later, with nobody left to stop it", got)
	default:
	}
	answeredAt := time.Now()
	s.answered()
	select {
	case got := <-settled:
		if got != (result{true, true}) {
			t.Errorf("the waiting settle = %v, want true, true", got)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("settle did not return once libvirt had answered the start")
	}
	if took := time.Since(answeredAt); took > time.Second {
		t.Errorf("settle returned %s after libvirt's answer: it has to go on as soon as the answer is there, not when its wait is over", took)
	}
}

// And no longer than it is given: the process has to end.
func TestACleanupWaitsOnlyAsLongAsItIsGivenForAStartThatDoesNotAnswer(t *testing.T) {
	var s backupStart
	s.begin()
	const wait = 100 * time.Millisecond
	began := time.Now()
	asked, answered := s.settle(wait)
	took := time.Since(began)
	if !asked || answered {
		t.Errorf("settle on a start that has not answered = %v, %v, want true, false", asked, answered)
	}
	if took < wait {
		t.Errorf("settle returned after %s, before the %s it was given were over: a start about to answer would leave its job behind", took, wait)
	} else if took > 20*wait {
		t.Errorf("settle returned after %s for a wait of %s", took, wait)
	}
	// An answer that comes later is still an answer, for whoever asks then.
	s.answered()
	if asked, answered := s.settle(wait); !asked || !answered {
		t.Errorf("settle after the late answer = %v, %v, want true, true", asked, answered)
	}
}

// The two cleanups ask at the same moment, each on its own. Both wait, and both
// get the answer.
func TestSeveralCleanupsAskedForDuringTheStartAllWaitForItsAnswer(t *testing.T) {
	var s backupStart
	s.begin()
	var wg sync.WaitGroup
	got := make(chan [2]bool, 8)
	for i := 0; i < 8; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			asked, answered := s.settle(10 * time.Second)
			got <- [2]bool{asked, answered}
		}()
	}
	time.Sleep(50 * time.Millisecond)
	if early := len(got); early != 0 {
		t.Fatalf("%d of 8 cleanups went on before libvirt had answered the start", early)
	}
	s.answered()
	wg.Wait()
	close(got)
	for each := range got {
		if each != [2]bool{true, true} {
			t.Errorf("a waiting settle = %v, want [true true]", each)
		}
	}
}

// The start and the cleanup do not wait for each other and can come at the same
// moment. Whichever is first, a start that began is one the cleanup knows of,
// and a start the cleanup does not know of never began.
func TestAStartThatBeganIsAlwaysOneTheCleanupKnowsOf(t *testing.T) {
	for i := 0; i < 2000; i++ {
		var s backupStart
		var began, asked bool
		both := make(chan struct{})
		var wg sync.WaitGroup
		wg.Add(2)
		go func() {
			defer wg.Done()
			<-both
			if began = s.begin(); began {
				s.answered()
			}
		}()
		go func() {
			defer wg.Done()
			<-both
			asked, _ = s.settle(10 * time.Second)
		}()
		close(both)
		wg.Wait()
		if began != asked {
			t.Fatalf("round %d: the start began: %v, and the cleanup was told it had been asked for: %v. A start the cleanup knows nothing of leaves its job on the source", i, began, asked)
		}
	}
}

// What a cleanup waits for a start, and what it then has to do, must be over
// inside the time vmsync-agent's unit allows a stop: past it systemd kills the
// run, and nothing more is cleaned up.
func TestACleanupThatWaitsForTheStartEndsInsideTheUnitsStopTimeout(t *testing.T) {
	if backupStartAnswerWait != 15*time.Second {
		t.Errorf("backupStartAnswerWait = %s, want 15s", backupStartAnswerWait)
	}
	if backupStartAnswerWait != freezeAnswerWait("") {
		t.Errorf("backupStartAnswerWait = %s and a thaw waits %s for a freeze that is still out: one wait for a libvirt call that has not answered, as backupStartAnswerWait's comment says", backupStartAnswerWait, freezeAnswerWait(""))
	}
	unit, err := os.ReadFile(filepath.Join("..", "..", "contrib", "systemd", "vmsync-agent.service"))
	if err != nil {
		t.Fatalf("cannot read the shipped systemd unit: %v", err)
	}
	var allowed time.Duration
	for _, line := range strings.Split(string(unit), "\n") {
		if value, ok := strings.CutPrefix(strings.TrimSpace(line), "TimeoutStopSec="); ok {
			seconds, err := strconv.Atoi(value)
			if err != nil {
				t.Fatalf("the unit's TimeoutStopSec is %q, not a number of seconds", value)
			}
			allowed = time.Duration(seconds) * time.Second
		}
	}
	if allowed == 0 {
		t.Fatal("the shipped unit has no TimeoutStopSec line")
	}
	// The removal of the checkpoint is the longer of the two cleanups: the
	// wait, the grace run() is given to keep its checkpoint, the call, and the
	// call once more on a new connection.
	if longest := backupStartAnswerWait + checkpointKeepGrace + 2*srcDomCallTimeout; longest >= allowed {
		t.Errorf("a cleanup that waits for the start can take %s and the unit allows a stop %s: systemd would kill the run before it has removed what the start made", longest, allowed)
	}
}

// --- freezeStartThaw ------------------------------------------------------------

// freezeRecorder plays the freeze, the start and the thaw, and notes their order.
type freezeRecorder struct {
	mu     sync.Mutex
	events []string
	limits []time.Duration
	frozen bool
}

func (r *freezeRecorder) note(event string) {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.events = append(r.events, event)
}

func (r *freezeRecorder) seen() []string {
	r.mu.Lock()
	defer r.mu.Unlock()
	return append([]string(nil), r.events...)
}

// freeze returns a freeze that ends as told: took says whether the guest is
// frozen afterwards, err is what the freeze returns.
func (r *freezeRecorder) freeze(took bool, err error) func() error {
	return func() error {
		r.note("freeze")
		r.mu.Lock()
		r.frozen = took
		r.mu.Unlock()
		return err
	}
}

func (r *freezeRecorder) holds() bool {
	r.mu.Lock()
	defer r.mu.Unlock()
	return r.frozen
}

func (r *freezeRecorder) start(answer error) func() error {
	return func() error {
		r.note("start")
		return answer
	}
}

func (r *freezeRecorder) thaw(trigger string) { r.note("thaw: " + trigger) }

// bounded lets every call finish, and notes the time each was given.
func (r *freezeRecorder) bounded(_ string, timeout time.Duration, fn func() error) error {
	r.mu.Lock()
	r.limits = append(r.limits, timeout)
	r.mu.Unlock()
	return fn()
}

func TestFreezeStartThaw(t *testing.T) {
	refused := errors.New("libvirt refused the start")
	stopped := errors.New("this run is being stopped")
	const limit = 7 * time.Second

	for _, tc := range []struct {
		name       string
		noFreeze   bool // the guest is not to be frozen at all
		took       bool
		freezeErr  error
		startErr   error
		wantErr    error
		wantEvents []string
		wantCalls  int // how many of the freeze and the start were given a time limit
	}{
		{name: "a guest that is not to be frozen is started with nothing to thaw and no limit", noFreeze: true,
			wantEvents: []string{"start"}},
		{name: "and its refusal comes back as it is", noFreeze: true, startErr: refused, wantErr: refused,
			wantEvents: []string{"start"}},
		{name: "a frozen guest is thawed once, right after the start", took: true,
			wantEvents: []string{"freeze", "start", "thaw: the backup job has started"}, wantCalls: 2},
		{name: "and right after a refusal, which comes back as it is", took: true, startErr: refused, wantErr: refused,
			wantEvents: []string{"freeze", "start", "thaw: starting the backup job failed"}, wantCalls: 2},
		{name: "a guest whose freeze failed is copied all the same, with no limit on its start and nothing to thaw",
			wantEvents: []string{"freeze", "start"}, wantCalls: 1},
		{name: "a freeze cut short ends the run there, thawed and not started", freezeErr: stopped, wantErr: stopped,
			wantEvents: []string{"freeze", "thaw: freezing the guest was cut short"}, wantCalls: 1},
	} {
		t.Run(tc.name, func(t *testing.T) {
			rec := &freezeRecorder{}
			var freeze func() error
			if !tc.noFreeze {
				freeze = rec.freeze(tc.took, tc.freezeErr)
			}
			err := freezeStartThaw(limit, freeze, rec.holds, rec.start(tc.startErr), rec.thaw, rec.bounded)
			if err != tc.wantErr {
				t.Errorf("err = %v, want exactly %v", err, tc.wantErr)
			}
			if got := rec.seen(); !reflect.DeepEqual(got, tc.wantEvents) {
				t.Errorf("events = %q, want %q", got, tc.wantEvents)
			}
			if len(rec.limits) != tc.wantCalls {
				t.Fatalf("%d calls were given a time limit, want %d", len(rec.limits), tc.wantCalls)
			}
			if tc.wantCalls > 0 && rec.limits[0] != limit {
				t.Errorf("the freeze was given %s, want the whole limit, %s", rec.limits[0], limit)
			}
			if tc.wantCalls > 1 && (rec.limits[1] <= 0 || rec.limits[1] > limit) {
				t.Errorf("the start was given %s, want what is left of %s", rec.limits[1], limit)
			}
		})
	}
}

// The limit is counted from the moment the freeze is asked for: the start gets
// what the freeze left of it, not a limit of its own.
func TestTheStartGetsWhatTheFreezeLeftOfTheLimit(t *testing.T) {
	const limit, freezeTakes = 600 * time.Millisecond, 400 * time.Millisecond
	rec := &freezeRecorder{}
	slowFreeze := func() error {
		time.Sleep(freezeTakes)
		return rec.freeze(true, nil)()
	}
	release := make(chan struct{})
	defer close(release)
	start := func() error {
		rec.note("start")
		<-release
		return nil
	}
	timed := func(name string, timeout time.Duration, fn func() error) error {
		rec.mu.Lock()
		rec.limits = append(rec.limits, timeout)
		rec.mu.Unlock()
		return callWithTimeout(name, timeout, fn)
	}

	began := time.Now()
	err := freezeStartThaw(limit, slowFreeze, rec.holds, start, rec.thaw, timed)
	gaveUpAfter := time.Since(began)

	if !errors.Is(err, ErrCallTimedOut) {
		t.Fatalf("err = %v, want the start given up on", err)
	}
	if len(rec.limits) != 2 || rec.limits[1] > limit-freezeTakes {
		t.Errorf("the calls were given %v: the start must get at most %s, what the freeze left of %s", rec.limits, limit-freezeTakes, limit)
	}
	// A start with a limit of its own would be given up on after freezeTakes + limit.
	if gaveUpAfter < limit-20*time.Millisecond || gaveUpAfter > limit+freezeTakes/2 {
		t.Errorf("gave up %s after the freeze was asked for, want about %s", gaveUpAfter, limit)
	}
	if want := []string{"freeze", "start", "thaw: the backup job did not start in time"}; !reflect.DeepEqual(rec.seen(), want) {
		t.Errorf("events = %q, want %q", rec.seen(), want)
	}
}

// A freeze that used the whole limit leaves no time for a start: the guest is
// thawed without one.
func TestAFreezeThatUsedTheWholeLimitIsNotFollowedByAStart(t *testing.T) {
	const limit = 30 * time.Millisecond
	rec := &freezeRecorder{}
	lateFreeze := func() error {
		time.Sleep(limit + 20*time.Millisecond)
		return rec.freeze(true, nil)()
	}
	err := freezeStartThaw(limit, lateFreeze, rec.holds, rec.start(nil), rec.thaw, rec.bounded)
	if !errors.Is(err, ErrCallTimedOut) {
		t.Errorf("err = %v, want one that wraps ErrCallTimedOut", err)
	}
	if want := []string{"freeze", "thaw: the backup job did not start in time"}; !reflect.DeepEqual(rec.seen(), want) {
		t.Errorf("events = %q, want %q", rec.seen(), want)
	}
}

// The case the limit exists for: the start has not answered, and the guest is
// thawed anyway, while the start is still out.
func TestFreezeStartThawGivesUpOnAStartThatDoesNotAnswer(t *testing.T) {
	rec := &freezeRecorder{}
	release := make(chan struct{})
	defer close(release)
	start := func() error {
		<-release
		return nil
	}
	thaw := func(trigger string) {
		select {
		case <-release:
			t.Error("the guest was thawed only once the start had returned")
		default:
		}
		rec.thaw(trigger)
	}

	began := time.Now()
	err := freezeStartThaw(60*time.Millisecond, rec.freeze(true, nil), rec.holds, start, thaw, callWithTimeout)
	if waited := time.Since(began); waited > 2*time.Second {
		t.Errorf("gave up after %s, want about the 60ms limit", waited)
	}

	if want := []string{"freeze", "thaw: the backup job did not start in time"}; !reflect.DeepEqual(rec.seen(), want) {
		t.Errorf("events = %q, want %q", rec.seen(), want)
	}
	if !errors.Is(err, ErrCallTimedOut) {
		t.Fatalf("err = %v, want one that wraps ErrCallTimedOut: the source handle may still be in use", err)
	}
	for _, say := range []string{"60ms", "-freeze-timeout", "thaw was asked for", "nothing was copied", "backup job had not started"} {
		if !strings.Contains(err.Error(), say) {
			t.Errorf("err lacks %q: %v", say, err)
		}
	}
	// What came of the thaw is not known here: withThawFailure says it.
	if strings.Contains(err.Error(), "was thawed") {
		t.Errorf("err says the guest was thawed, which nobody knows yet: %v", err)
	}
}

// And the one counting from the freeze request adds: a freeze that has not
// taken by the limit. No start is made, and the thaw is asked for at once.
func TestFreezeStartThawGivesUpOnAFreezeThatDoesNotAnswer(t *testing.T) {
	rec := &freezeRecorder{}
	release := make(chan struct{})
	defer close(release)
	freeze := func() error {
		<-release
		return nil
	}

	err := freezeStartThaw(60*time.Millisecond, freeze, rec.holds, rec.start(nil), rec.thaw, callWithTimeout)

	if want := []string{"thaw: the guest's freeze did not take in time"}; !reflect.DeepEqual(rec.seen(), want) {
		t.Errorf("events = %q, want %q: no start, and a thaw asked for", rec.seen(), want)
	}
	if !errors.Is(err, ErrCallTimedOut) {
		t.Fatalf("err = %v, want one that wraps ErrCallTimedOut", err)
	}
	// It cannot promise a thaw: the freeze may land after this process has gone.
	if strings.Contains(err.Error(), "is thawed as soon as") {
		t.Errorf("err promises a thaw nobody can promise: %v", err)
	}
	for _, say := range []string{"60ms", "-freeze-timeout", "not frozen", "nothing was copied", "cannot be taken back", "say whether it has", "longer -freeze-timeout"} {
		if !strings.Contains(err.Error(), say) {
			t.Errorf("err lacks %q: %v", say, err)
		}
	}
}

// A refusal within the limit is a refusal, not a start given up on.
func TestFreezeStartThawTellsARefusalFromAStartGivenUpOn(t *testing.T) {
	refused := errors.New("libvirt refused the start")
	rec := &freezeRecorder{}
	err := freezeStartThaw(time.Second, rec.freeze(true, nil), rec.holds, rec.start(refused), rec.thaw, callWithTimeout)
	if err != refused {
		t.Errorf("err = %v, want exactly %v", err, refused)
	}
	if want := []string{"freeze", "start", "thaw: starting the backup job failed"}; !reflect.DeepEqual(rec.seen(), want) {
		t.Errorf("events = %q, want %q", rec.seen(), want)
	}
}

// A panic in the freeze or in the start happens on a goroutine of its own.
// Left alone it ends the process with the guest frozen.
func TestAPanicInTheFreezeOrTheStartStillThawsTheGuest(t *testing.T) {
	t.Run("in the start", func(t *testing.T) {
		rec := &freezeRecorder{}
		start := func() error { panic("a bug in the start") }
		err := freezeStartThaw(time.Second, rec.freeze(true, nil), rec.holds, start, rec.thaw, callWithTimeout)
		if err == nil || !strings.Contains(err.Error(), "panicked while starting the backup job") || !strings.Contains(err.Error(), "a bug in the start") {
			t.Errorf("err = %v, want the panic reported as the start's failure", err)
		}
		if want := []string{"freeze", "thaw: starting the backup job failed"}; !reflect.DeepEqual(rec.seen(), want) {
			t.Errorf("events = %q, want %q", rec.seen(), want)
		}
	})
	t.Run("in the freeze", func(t *testing.T) {
		rec := &freezeRecorder{}
		freeze := func() error { panic("a bug in the freeze") }
		err := freezeStartThaw(time.Second, freeze, rec.holds, rec.start(nil), rec.thaw, callWithTimeout)
		if err == nil || !strings.Contains(err.Error(), "panicked while freezing the guest") || !strings.Contains(err.Error(), "a bug in the freeze") {
			t.Errorf("err = %v, want the panic reported as the freeze's failure", err)
		}
		if want := []string{"thaw: freezing the guest was cut short"}; !reflect.DeepEqual(rec.seen(), want) {
			t.Errorf("events = %q, want %q", rec.seen(), want)
		}
	})
}

func TestGuarded(t *testing.T) {
	failed := errors.New("it failed")
	if err := guarded("doing it", func() error { return failed })(); err != failed {
		t.Errorf("guarded changed an error: %v, want exactly %v", err, failed)
	}
	if err := guarded("doing it", func() error { return nil })(); err != nil {
		t.Errorf("guarded made an error of a success: %v", err)
	}
	err := guarded("doing it", func() error { panic("boom") })()
	if err == nil || !strings.Contains(err.Error(), "panicked while doing it") || !strings.Contains(err.Error(), "boom") {
		t.Errorf("guarded let a panic through as %v", err)
	}
}

// --- a thaw left queued in libvirt ------------------------------------------

// The run is leaving: it stays for the queued thaw no longer than it takes
// the request to reach libvirt.
func TestAQueuedThawIsNotWaitedForLong(t *testing.T) {
	if queuedThawWait < time.Second || queuedThawWait > 5*time.Second {
		t.Errorf("queuedThawWait = %s, want between 1s and 5s", queuedThawWait)
	}
}

func TestLeaveThawQueued(t *testing.T) {
	t.Run("a thaw that takes at once is reported as taken", func(t *testing.T) {
		thawed, waits := 0, []time.Duration(nil)
		bounded := func(_ string, timeout time.Duration, fn func() error) error {
			waits = append(waits, timeout)
			return fn()
		}
		err := leaveThawQueued(7*time.Second, func() error { return nil }, func() { thawed++ }, bounded)
		if err != nil || thawed != 1 {
			t.Errorf("err = %v, thawed told %d times, want nil and once", err, thawed)
		}
		if !reflect.DeepEqual(waits, []time.Duration{7 * time.Second}) {
			t.Errorf("the thaw was stayed for %v, want the wait given, 7s", waits)
		}
	})
	t.Run("a thaw libvirt refuses is the error, and nothing is said to have thawed", func(t *testing.T) {
		refused := errors.New("libvirt refused the thaw")
		thawed := 0
		err := leaveThawQueued(time.Second, func() error { return refused }, func() { thawed++ }, callWithTimeout)
		if err != refused || thawed != 0 {
			t.Errorf("err = %v, thawed told %d times, want exactly %v and never", err, thawed, refused)
		}
	})
	t.Run("a thaw still waiting is left there, and is reported when it takes", func(t *testing.T) {
		lands := make(chan struct{})
		thawed := make(chan struct{}, 1)
		thaw := func() error {
			<-lands
			return nil
		}
		began := time.Now()
		err := leaveThawQueued(40*time.Millisecond, thaw, func() { thawed <- struct{}{} }, callWithTimeout)
		if !errors.Is(err, ErrCallTimedOut) {
			t.Fatalf("err = %v, want one that wraps ErrCallTimedOut: the thaw is still queued", err)
		}
		if stayed := time.Since(began); stayed > 2*time.Second {
			t.Errorf("stayed %s for a thaw that was to be left queued", stayed)
		}
		select {
		case <-thawed:
			t.Fatal("the guest is said to be thawed before the thaw has run")
		default:
		}
		// The freeze lands, libvirt runs the queued thaw, and this process is still there to hear of it.
		close(lands)
		select {
		case <-thawed:
		case <-time.After(5 * time.Second):
			t.Error("a queued thaw that took was never reported")
		}
	})
}

// --- a guest that was not thawed -------------------------------------------

func TestWithThawFailure(t *testing.T) {
	copyFailed := errors.New("the copy failed")
	for _, tc := range []struct {
		name       string
		runErr     error
		thaw       thawState
		wantNil    bool
		wantIs     error // the result is, or wraps, this
		wantNotIs  error // and does not wrap this
		wantSays   []string
		wantSilent []string
	}{
		{name: "a run that thawed its guest keeps its success", thaw: thawOK, wantNil: true},
		{name: "a run that froze nothing keeps its success", thaw: thawUnknown, wantNil: true},
		{name: "a failed run that thawed its guest keeps its own error", runErr: copyFailed, thaw: thawOK,
			wantIs: copyFailed, wantNotIs: errThawFailed, wantSilent: []string{"FROZEN", "domfsthaw"}},
		{name: "a run that succeeded and left its guest frozen fails", thaw: thawRefused,
			wantIs: errThawFailed, wantSays: []string{"still FROZEN", "every thaw failed", "on new ones", "virsh domfsthaw", "The copy itself completed"},
			// It may be the connection that failed, with the agent never asked.
			wantSilent: []string{"agent refused"}},
		{name: "a run that succeeded and never saw the thaw answer fails too", thaw: thawTimedOut,
			wantIs: errThawFailed, wantSays: []string{"has not answered", "may still be frozen", "virsh domfsthaw"}, wantSilent: []string{"still FROZEN"}},
		{name: "a failed run that left its guest frozen says both, and stays the failure it was", runErr: copyFailed, thaw: thawRefused,
			wantIs: copyFailed, wantNotIs: errThawFailed, wantSays: []string{"the copy failed", "still FROZEN", "virsh domfsthaw"}, wantSilent: []string{"The copy itself completed"}},
		{name: "and the same when the thaw never answered", runErr: copyFailed, thaw: thawTimedOut,
			wantIs: copyFailed, wantNotIs: errThawFailed, wantSays: []string{"the copy failed", "may still be frozen"}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			err := withThawFailure(tc.runErr, tc.thaw)
			if tc.wantNil {
				if err != nil {
					t.Fatalf("err = %v, want nil", err)
				}
				return
			}
			if err == nil {
				t.Fatal("the run reports success")
			}
			if !errors.Is(err, tc.wantIs) {
				t.Errorf("err = %v, which does not wrap %v", err, tc.wantIs)
			}
			if tc.wantNotIs != nil && errors.Is(err, tc.wantNotIs) {
				t.Errorf("err = %v wraps %v: main() would stop counting a run that really failed", err, tc.wantNotIs)
			}
			for _, say := range tc.wantSays {
				if !strings.Contains(err.Error(), say) {
					t.Errorf("err lacks %q: %v", say, err)
				}
			}
			for _, silent := range tc.wantSilent {
				if strings.Contains(err.Error(), silent) {
					t.Errorf("err says %q, which is not what happened: %v", silent, err)
				}
			}
		})
	}
}

// --- the test faults -----------------------------------------------------------

func TestInjectStartFault(t *testing.T) {
	const limit = 30 * time.Millisecond
	for _, tc := range []struct {
		name      string
		fault     string
		frozen    bool
		wantSays  []string // nil for a nil error
		wantWaits time.Duration
	}{
		{"a real run", "", true, nil, 0},
		{"a fault that is about something else", libvirtsync.TestFaultRelayGap, true, nil, 0},
		{"the stall happens after the start, not in it", libvirtsync.TestFaultStallAfterBackupStart, true, nil, 0},
		{"the slow freeze happens before the start, not in it", libvirtsync.TestFaultSlowFreeze, true, nil, 0},
		{"a start reported as refused", libvirtsync.TestFaultFailBackupStart, true,
			[]string{"-test=" + libvirtsync.TestFaultFailBackupStart, "after libvirt accepted it"}, 0},
		{"and the same for a guest that is not frozen", libvirtsync.TestFaultFailBackupStart, false,
			[]string{"-test=" + libvirtsync.TestFaultFailBackupStart}, 0},
		{"a slow start outwaits the limit", libvirtsync.TestFaultSlowBackupStart, true, nil, 2 * limit},
		{"and is refused for a guest that is not frozen", libvirtsync.TestFaultSlowBackupStart, false,
			[]string{"-test=" + libvirtsync.TestFaultSlowBackupStart, "frozen"}, 0},
	} {
		t.Run(tc.name, func(t *testing.T) {
			began := time.Now()
			err := injectStartFault(tc.fault, tc.frozen, limit)
			waited := time.Since(began)
			if (err != nil) != (len(tc.wantSays) > 0) {
				t.Fatalf("err = %v, want an error: %v", err, len(tc.wantSays) > 0)
			}
			for _, say := range tc.wantSays {
				if !strings.Contains(err.Error(), say) {
					t.Errorf("err lacks %q: %v", say, err)
				}
			}
			if waited < tc.wantWaits {
				t.Errorf("returned after %s, want it to outwait the limit: at least %s", waited, tc.wantWaits)
			}
			if tc.wantWaits == 0 && waited > limit {
				t.Errorf("returned after %s, want at once", waited)
			}
		})
	}
}

// How long a thaw waits for a freeze that is out, before it leaves a thaw
// queued: as long as for a thaw itself, and two seconds under the fault that
// keeps a test guest frozen for that long.
func TestFreezeAnswerWait(t *testing.T) {
	for _, fault := range []string{"", libvirtsync.TestFaultSlowFreeze, libvirtsync.TestFaultSlowBackupStart} {
		if got := freezeAnswerWait(fault); got != thawCallTimeout {
			t.Errorf("freezeAnswerWait(%q) = %s, want thawCallTimeout, %s", fault, got, thawCallTimeout)
		}
	}
	if got := freezeAnswerWait(libvirtsync.TestFaultLateFreezeAnswer); got != testFreezeAnswerWait {
		t.Errorf("freezeAnswerWait under the fault = %s, want testFreezeAnswerWait, %s", got, testFreezeAnswerWait)
	}
	if testFreezeAnswerWait > 3*time.Second || testFreezeAnswerWait >= thawCallTimeout {
		t.Errorf("testFreezeAnswerWait = %s: the fault keeps a test guest frozen that long, so it stays at 3s or under", testFreezeAnswerWait)
	}
}

// The fault's answer has to come after the run has given up on the freeze and
// has stopped waiting for its answer, or it shows nothing.
func TestTheLateFreezeAnswerComesAfterTheRunStoppedWaiting(t *testing.T) {
	for _, limit := range []time.Duration{time.Second, 3 * time.Second, 30 * time.Second} {
		if late := lateFreezeAnswerAfter(limit); late <= limit+testFreezeAnswerWait {
			t.Errorf("lateFreezeAnswerAfter(%s) = %s, want more than the limit and the wait for the answer, %s", limit, late, limit+testFreezeAnswerWait)
		}
	}
}

func TestInjectLateFreezeAnswer(t *testing.T) {
	const late = 60 * time.Millisecond
	for _, tc := range []struct {
		name      string
		fault     string
		frozen    bool
		wantWaits time.Duration
	}{
		{"a real run", "", true, 0},
		{"a fault that is about something else", libvirtsync.TestFaultSlowFreeze, true, 0},
		{"a freeze that failed has no answer to keep back", libvirtsync.TestFaultLateFreezeAnswer, false, 0},
		{"a freeze that took is told late", libvirtsync.TestFaultLateFreezeAnswer, true, late},
	} {
		t.Run(tc.name, func(t *testing.T) {
			began := time.Now()
			injectLateFreezeAnswer(tc.fault, tc.frozen, late)
			waited := time.Since(began)
			if waited < tc.wantWaits {
				t.Errorf("returned after %s, want the answer kept back for %s", waited, tc.wantWaits)
			}
			if tc.wantWaits == 0 && waited > late/2 {
				t.Errorf("returned after %s, want at once", waited)
			}
		})
	}
}

func TestInjectFreezeFault(t *testing.T) {
	const limit = 30 * time.Millisecond
	for _, tc := range []struct {
		name      string
		fault     string
		wantWaits time.Duration
	}{
		{"a real run", "", 0},
		{"a fault that is about the start", libvirtsync.TestFaultSlowBackupStart, 0},
		{"a slow freeze outwaits the limit", libvirtsync.TestFaultSlowFreeze, 2 * limit},
	} {
		t.Run(tc.name, func(t *testing.T) {
			began := time.Now()
			injectFreezeFault(tc.fault, limit)
			waited := time.Since(began)
			if waited < tc.wantWaits {
				t.Errorf("returned after %s, want it to outwait the limit: at least %s", waited, tc.wantWaits)
			}
			if tc.wantWaits == 0 && waited > limit {
				t.Errorf("returned after %s, want at once", waited)
			}
		})
	}
}

// A line written with the guest frozen has to show as a guest frozen for
// seconds, so the stall outlasts the default limit twice over. It stays under
// the thaw's own patience: the line that says the guest is thawed waits like
// every other, and must not make that thaw look as if it never answered.
func TestTheLogStallOutlastsTheFreezeTimeoutAndNotTheThaw(t *testing.T) {
	if limit := defaultFreezeTimeoutSec * time.Second; testLogStall < 2*limit {
		t.Errorf("testLogStall = %s, want at least twice the default -freeze-timeout, %s", testLogStall, 2*limit)
	}
	if testLogStall >= thawCallTimeout {
		t.Errorf("testLogStall = %s, want less than thawCallTimeout, %s", testLogStall, thawCallTimeout)
	}
}

// refusingWriter is an output that takes nothing and says so.
type refusingWriter struct{ err error }

func (w refusingWriter) Write([]byte) (int, error) { return 0, w.err }

func TestAStalledLogTakesNothingUntilItsTimeAndEverythingAfter(t *testing.T) {
	const stall = 80 * time.Millisecond
	var out bytes.Buffer
	s := stalledLog{until: time.Now().Add(stall), out: &out}

	began := time.Now()
	n, err := s.Write([]byte("held\n"))
	if waited := time.Since(began); waited < stall-10*time.Millisecond {
		t.Errorf("a write during the stall returned after %s, want it held for %s", waited, stall)
	}
	if n != 5 || err != nil || out.String() != "held\n" {
		t.Errorf("the held write = %d, %v and left %q, want 5, nil and the line itself", n, err, out.String())
	}

	began = time.Now()
	s.Write([]byte("free\n"))
	if waited := time.Since(began); waited > stall/2 {
		t.Errorf("a write after the stall returned after %s, want at once", waited)
	}
	if out.String() != "held\nfree\n" {
		t.Errorf("the output holds %q, want both lines in order", out.String())
	}

	// What the output answers is what the writer of the line is told.
	refused := errors.New("no room")
	if n, err := (stalledLog{out: refusingWriter{refused}}).Write([]byte("lost\n")); n != 0 || !errors.Is(err, refused) {
		t.Errorf("a write the output refused = %d, %v, want 0 and its error", n, err)
	}
}

func TestInjectLogStall(t *testing.T) {
	const stall = 3 * time.Second
	for _, tc := range []struct {
		name   string
		fault  string
		frozen bool
		stalls bool
	}{
		{"a real run", "", true, false},
		{"a fault that is about something else", libvirtsync.TestFaultLateFreezeAnswer, true, false},
		{"a freeze that failed holds no guest a line could keep frozen", libvirtsync.TestFaultStalledLog, false, false},
		{"a freeze that took", libvirtsync.TestFaultStalledLog, true, true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			var out bytes.Buffer
			log.SetOutput(&out)
			t.Cleanup(func() { log.SetOutput(os.Stderr) })

			began := time.Now()
			injectLogStall(tc.fault, tc.frozen, stall)
			// Also under the fault: its own line is written before the log
			// stops taking any, or nobody would know that it took.
			if took := time.Since(began); took > stall/3 {
				t.Errorf("returned after %s, want at once", took)
			}
			s, stalled := log.Writer().(stalledLog)
			if stalled != tc.stalls {
				t.Fatalf("the log is stalled: %v, want %v", stalled, tc.stalls)
			}
			if !tc.stalls {
				if out.Len() != 0 {
					t.Errorf("said %q, want nothing", out.String())
				}
				return
			}
			for _, say := range []string{"TEST FAULT stalled-log", "stalled_seconds=3"} {
				if !strings.Contains(out.String(), say) {
					t.Errorf("the fault's own line lacks %q: %q", say, out.String())
				}
			}
			if s.out != io.Writer(&out) {
				t.Error("the stalled log does not hand on to the output the run had")
			}
			if s.until.Before(began.Add(stall)) || s.until.After(time.Now().Add(stall)) {
				t.Errorf("the log is stalled until %s after the fault took, want %s", s.until.Sub(began), stall)
			}
		})
	}
}

// The stall has to leave a harness the time for a few questions over ssh.
func TestTheStallAfterTheStartIsLongEnoughToLook(t *testing.T) {
	if testStallAfterBackupStart < 15*time.Second || testStallAfterBackupStart > time.Minute {
		t.Errorf("testStallAfterBackupStart = %s, want between 15s and a minute", testStallAfterBackupStart)
	}
}
