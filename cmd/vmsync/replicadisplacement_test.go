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
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"

	"vmsync/pkg/libvirtsync"
)

// A rebuild nobody has told to stop marks the replica and goes on.
func TestARebuildThatWasNotToldToStopBeginsToReplaceTheReplica(t *testing.T) {
	var d replicaDisplacement
	if !d.begin() {
		t.Error("the stretch was refused though the run had not been told to stop: no rebuild could ever replace a replica")
	}
}

// The signal that arrives while the rebuild is still at work on the source: the
// replica must not be marked any more, by either word of the cleanup.
func TestARebuildThatWasToldToStopDoesNotBeginToReplaceTheReplica(t *testing.T) {
	for name, tell := range map[string]func(d *replicaDisplacement){
		"stop":   func(d *replicaDisplacement) { d.stop() },
		"settle": func(d *replicaDisplacement) { d.settle(time.Second) },
	} {
		var d replicaDisplacement
		tell(&d)
		if d.begin() {
			t.Errorf("after %s: the stretch began though the run had been told to stop: the replica is marked, the cleanup cancels the renames, and it stays whole under a record that calls it half-written", name)
		}
		// And it stays refused, however often it is asked.
		if d.begin() {
			t.Errorf("after %s: a second begin was allowed", name)
		}
	}
}

// A rebuild that never marked the replica has left nothing to wait for.
func TestACleanupDoesNotWaitForARebuildThatNeverMarkedTheReplica(t *testing.T) {
	for name, before := range map[string]func(d *replicaDisplacement){
		"nothing asked":   func(d *replicaDisplacement) {},
		"told to stop":    func(d *replicaDisplacement) { d.stop() },
		"a refused begin": func(d *replicaDisplacement) { d.stop(); d.begin() },
		"an end alone":    func(d *replicaDisplacement) { d.end() },
	} {
		var d replicaDisplacement
		before(&d)
		began := time.Now()
		if b, e := d.settle(10 * time.Second); b || e {
			t.Errorf("%s: settle = %v, %v, want false, false", name, b, e)
		}
		if took := time.Since(began); took > time.Second {
			t.Errorf("%s: settle waited %s for a stretch that never began", name, took)
		}
	}
}

// The signal that arrives once the replica is marked: the cleanup waits until
// the disks are set aside, because cancelling before that is what leaves the
// record on disks nobody moved.
func TestACleanupWaitsForARebuildThatHasMarkedTheReplica(t *testing.T) {
	var d replicaDisplacement
	if !d.begin() {
		t.Fatal("the stretch was refused though the run had not been told to stop")
	}
	type result struct{ began, ended bool }
	settled := make(chan result, 1)
	go func() {
		b, e := d.settle(10 * time.Second)
		settled <- result{b, e}
	}()
	// Give the cleanup time to start waiting, then check that it still is.
	time.Sleep(50 * time.Millisecond)
	select {
	case got := <-settled:
		t.Fatalf("settle returned %v before the disks were set aside: the cleanup cancels, and the rename never goes out", got)
	default:
	}
	endedAt := time.Now()
	d.end()
	select {
	case got := <-settled:
		if got != (result{true, true}) {
			t.Errorf("the waiting settle = %v, want true, true", got)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("settle did not return once the stretch had ended")
	}
	if took := time.Since(endedAt); took > time.Second {
		t.Errorf("settle returned %s after the stretch ended: it has to go on as soon as the disks are set aside, not when its wait is over", took)
	}
}

// And no longer than it is given: the process has to end.
func TestACleanupWaitsOnlyAsLongAsItIsGivenForARebuildThatDoesNotEnd(t *testing.T) {
	var d replicaDisplacement
	d.begin()
	const wait = 100 * time.Millisecond
	began := time.Now()
	b, e := d.settle(wait)
	took := time.Since(began)
	if !b || e {
		t.Errorf("settle on a stretch that has not ended = %v, %v, want true, false", b, e)
	}
	if took < wait {
		t.Errorf("settle returned after %s, before the %s it was given were over: a rebuild about to rename its first disk would be cut off", took, wait)
	} else if took > 20*wait {
		t.Errorf("settle returned after %s for a wait of %s", took, wait)
	}
	// An end that comes later is still an end, for whoever asks then.
	d.end()
	if b, e := d.settle(wait); !b || !e {
		t.Errorf("settle after the late end = %v, %v, want true, true", b, e)
	}
}

// A rebuild that has set its disks aside is not waited for.
func TestARebuildThatHasSetItsDisksAsideIsNotWaitedFor(t *testing.T) {
	var d replicaDisplacement
	d.begin()
	d.end()
	began := time.Now()
	for _, when := range []string{"the first", "a second"} {
		if b, e := d.settle(10 * time.Second); !b || !e {
			t.Errorf("%s settle on a stretch that has ended = %v, %v, want true, true", when, b, e)
		}
	}
	if took := time.Since(began); took > time.Second {
		t.Errorf("settle waited %s for a stretch that had ended already", took)
	}
}

// run() defers end right after begin and calls it again where the stretch
// ends, so it is called twice on every rebuild that goes well, and once on a
// run that never began.
func TestEndingTheStretchTwiceOrWithoutBeginningItDoesNothing(t *testing.T) {
	var never replicaDisplacement
	never.end()
	never.end()
	if !never.begin() {
		t.Error("an end before any begin refused the stretch that came after it")
	}

	var d replicaDisplacement
	d.begin()
	d.end()
	d.end()
	if b, e := d.settle(time.Second); !b || !e {
		t.Errorf("settle after two ends = %v, %v, want true, true", b, e)
	}
}

// stop is said before the cleanups that give the source back, so it must not
// wait for a rebuild that is setting its disks aside. settle does that, later.
func TestTellingARebuildToStopDoesNotWaitForIt(t *testing.T) {
	var d replicaDisplacement
	d.begin()
	began := time.Now()
	d.stop()
	if took := time.Since(began); took > time.Second {
		t.Fatalf("stop waited %s for a stretch that is still going on: the cleanups that thaw and resume the source would wait with it", took)
	}
	if b, e := d.settle(50 * time.Millisecond); !b || e {
		t.Errorf("settle after stop, on a stretch that has not ended = %v, %v, want true, false", b, e)
	}
}

// Several cleanups can ask at the same moment. All wait, and all get the answer.
func TestSeveralCleanupsAllWaitForARebuildThatHasMarkedTheReplica(t *testing.T) {
	var d replicaDisplacement
	d.begin()
	var wg sync.WaitGroup
	got := make(chan [2]bool, 8)
	for i := 0; i < 8; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			b, e := d.settle(10 * time.Second)
			got <- [2]bool{b, e}
		}()
	}
	time.Sleep(50 * time.Millisecond)
	if early := len(got); early != 0 {
		t.Fatalf("%d of 8 cleanups went on before the stretch had ended", early)
	}
	d.end()
	wg.Wait()
	close(got)
	for each := range got {
		if each != [2]bool{true, true} {
			t.Errorf("a waiting settle = %v, want [true true]", each)
		}
	}
}

// The rebuild and the cleanup do not wait for each other and can come at the
// same moment. Whichever is first, a stretch that began is one the cleanup
// waits for, and one the cleanup knows nothing of never began. That holds for a
// cleanup that says stop before it waits, as the signal handler does, and for
// the wait asked alone: settle closes the question and reads the answer in one
// step.
func TestAStretchThatBeganIsAlwaysOneTheCleanupWaitsFor(t *testing.T) {
	for name, cleanup := range map[string]func(d *replicaDisplacement) bool{
		"stop, then the wait": func(d *replicaDisplacement) bool {
			d.stop()
			known, _ := d.settle(10 * time.Second)
			return known
		},
		"the wait alone": func(d *replicaDisplacement) bool {
			known, _ := d.settle(10 * time.Second)
			return known
		},
	} {
		for i := 0; i < 2000; i++ {
			var d replicaDisplacement
			var began, known bool
			both := make(chan struct{})
			var wg sync.WaitGroup
			wg.Add(2)
			go func() {
				defer wg.Done()
				<-both
				if began = d.begin(); began {
					d.end()
				}
			}()
			go func() {
				defer wg.Done()
				<-both
				known = cleanup(&d)
			}()
			close(both)
			wg.Wait()
			if began != known {
				t.Fatalf("%s, round %d: the stretch began: %v, and the cleanup was told it had: %v. A stretch the cleanup knows nothing of is cut off by its cancel", name, i, began, known)
			}
		}
	}
}

// What the cleanup waits for a rebuild comes after the cleanups that give the
// source back, and both must be over inside the time vmsync-agent's unit
// allows a stop: past it systemd kills the run in the middle of its renames.
func TestTheWaitForARebuildEndsInsideTheUnitsStopTimeout(t *testing.T) {
	if displacementWait != 15*time.Second {
		t.Errorf("displacementWait = %s, want 15s", displacementWait)
	}
	if displacementWait != backupStartAnswerWait {
		t.Errorf("displacementWait = %s and a cleanup waits %s for a start that is out: one wait for what a cleanup cannot go on without, as displacementWait's comment says", displacementWait, backupStartAnswerWait)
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
	// A rebuild sets its disks aside before it freezes the guest or starts a
	// backup job, so the longest cleanup ahead of this wait is a call on the
	// source, and the call once more on a new connection.
	if longest := 2*srcDomCallTimeout + displacementWait; longest >= allowed {
		t.Errorf("the cleanups and the wait for a rebuild can take %s and the unit allows a stop %s: systemd would kill the run before its disks are set aside", longest, allowed)
	}
}

// A hold lets go the moment it is over, holds as long as it is not, and lets
// go by itself at its limit.
func TestAHoldEndsWhenItIsOverAndAtItsLimit(t *testing.T) {
	// held runs a hold and reports how long it took, or false when it had not
	// returned after patience.
	held := func(limit, slice, patience time.Duration, over func() bool) (time.Duration, bool) {
		done := make(chan time.Duration, 1)
		began := time.Now()
		go func() {
			holdUntil(limit, slice, over)
			done <- time.Since(began)
		}()
		select {
		case took := <-done:
			return took, true
		case <-time.After(patience):
			return 0, false
		}
	}

	if took, ok := held(10*time.Second, time.Millisecond, 5*time.Second, func() bool { return true }); !ok || took > time.Second {
		t.Errorf("a hold that is over when it begins took %s (returned: %v): it must not hold at all", took, ok)
	}

	var mu sync.Mutex
	over := false
	asked := 0
	go func() {
		time.Sleep(100 * time.Millisecond)
		mu.Lock()
		over = true
		mu.Unlock()
	}()
	took, ok := held(10*time.Second, 5*time.Millisecond, 5*time.Second, func() bool {
		mu.Lock()
		defer mu.Unlock()
		asked++
		return over
	})
	if !ok || took < 100*time.Millisecond {
		t.Errorf("a hold that was over after 100ms returned after %s (returned: %v): it let go before it was over", took, ok)
	} else if took > time.Second {
		t.Errorf("a hold that was over after 100ms returned after %s: it has to let go when it is over, not at its limit", took)
	}
	mu.Lock()
	times := asked
	mu.Unlock()
	if times < 3 || times > 60 {
		t.Errorf("a hold of 100ms that asks every 5ms asked %d times: it either sleeps through the moment it is over or does not sleep at all", times)
	}

	if took, ok := held(100*time.Millisecond, 5*time.Millisecond, 5*time.Second, func() bool { return false }); !ok {
		t.Error("a hold that is never over had not ended five seconds after its limit of 100ms: a run nobody signals would hang")
	} else if took < 100*time.Millisecond {
		t.Errorf("a hold that is never over ended after %s, before its limit of 100ms", took)
	}
}

// The two faults that hold a rebuild are refused for a run that is none, and
// no other fault is.
func TestOnlyTheTwoFaultsThatHoldARebuildAreKnownAsSuch(t *testing.T) {
	for _, fault := range libvirtsync.TestFaults {
		want := fault == libvirtsync.TestFaultStallAfterChainDrop || fault == libvirtsync.TestFaultStallAfterRecord
		if got := holdsARebuild(fault); got != want {
			t.Errorf("holdsARebuild(%q) = %v, want %v", fault, got, want)
		}
	}
	if holdsARebuild("") {
		t.Error("a run with no fault at all is taken for one that holds a rebuild: every sync that is no rebuild would be refused")
	}
	for _, fault := range []string{libvirtsync.TestFaultStallAfterChainDrop, libvirtsync.TestFaultStallAfterRecord} {
		if !holdsARebuild(fault) {
			t.Errorf("holdsARebuild(%q) is false", fault)
		}
	}
}

// The hold after the record has to outlast the cleanups of a stop signal, which
// take two rounds of 200ms when nothing is in their way, and to end inside the
// time the cleanup then waits for the rebuild.
func TestTheHoldAfterTheRecordOutlastsTheCleanupsAndEndsInsideTheWait(t *testing.T) {
	if testStallAfterRecord < 2*time.Second {
		t.Errorf("the hold after the record lasts %s: a cleanup that does not wait for the rebuild could end after it, and the rebuild would set its disks aside all the same", testStallAfterRecord)
	}
	if 2*testStallAfterRecord > displacementWait {
		t.Errorf("the hold after the record lasts %s and the cleanup waits %s for the rebuild: the wait would run out on a rebuild that is only held", testStallAfterRecord, displacementWait)
	}
	if testStallSlice <= 0 || testStallSlice > 20*time.Millisecond {
		t.Errorf("a hold asks every %s whether it is over: with the cleanups running beside it, a rebuild that is let go that late comes to its question after they have ended", testStallSlice)
	}
}

// The hold of -test=stall-after-chain-drop has to outlast the time a harness
// needs to read it in the log and send its signal, and a run nobody signals
// has to go on by itself.
func TestTheHoldAfterTheChainDropIsLongEnoughToSignalAndEnds(t *testing.T) {
	if testStallAfterChainDrop < 10*time.Second {
		t.Errorf("the hold lasts %s: a harness that watches the log from another host may not have sent its signal by then, and the stop would land on a rebuild that has gone on", testStallAfterChainDrop)
	}
	if testStallAfterChainDrop > time.Minute {
		t.Errorf("the hold lasts %s: a run nobody signals looks like a hang", testStallAfterChainDrop)
	}
}
