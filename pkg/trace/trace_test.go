/*
	Copyright (C) 2026  Michael Ablassmeier <abi@grinser.de>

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

package trace

import (
	"strings"
	"testing"
	"time"
)

// WarningCount/ErrorCount are process-lifetime counters with no reset (see
// their own doc comments), so these tests assert the *delta* Warning/Error
// calls produce rather than an absolute value -- keeping them correct
// regardless of test execution order or repeated runs (-count=N) within the
// same process.

func TestWarningCountIncrementsOnWarning(t *testing.T) {
	before := WarningCount()

	Warning("test warning one")
	Warning("test warning two", "key", "value")

	if got := WarningCount() - before; got != 2 {
		t.Errorf("WarningCount() delta = %d, want 2", got)
	}
}

func TestErrorCountIncrementsOnError(t *testing.T) {
	before := ErrorCount()

	Error("test error one")

	if got := ErrorCount() - before; got != 1 {
		t.Errorf("ErrorCount() delta = %d, want 1", got)
	}
}

func TestInfoDebugDoNotAffectWarningOrErrorCount(t *testing.T) {
	warningBefore := WarningCount()
	errorBefore := ErrorCount()

	Info("test info")
	Debug("test debug")
	DebugError("test debug error", nil)

	if got := WarningCount() - warningBefore; got != 0 {
		t.Errorf("WarningCount() delta after Info/Debug = %d, want 0", got)
	}
	if got := ErrorCount() - errorBefore; got != 0 {
		t.Errorf("ErrorCount() delta after Info/Debug = %d, want 0", got)
	}
}

// feed drives a QuietWatch with a scripted sequence of silences, one per
// tick, and reports what it did. No clock, no peer: the whole point of the
// function's shape is that its boundary is decidable from arguments alone.
func feed(t *testing.T, grace, bound time.Duration, quiets ...time.Duration) (gaveUp bool, remarks []time.Duration) {
	t.Helper()
	tick := make(chan time.Time, len(quiets))
	for range quiets {
		tick <- time.Time{}
	}
	close(tick)
	i := 0
	quietFor := func(time.Time) time.Duration {
		q := quiets[i]
		i++
		return q
	}
	gaveUp = QuietWatch(make(chan struct{}), tick, quietFor, grace, bound,
		func(q time.Duration) { remarks = append(remarks, q) })
	return gaveUp, remarks
}

// TestQuietWatchGivesUpExactlyAtTheBound pins the comparison that decides
// whether a bound is a bound.
//
// MUTATION CAUGHT: `>` for `>=`. With a strict comparison a silence sitting
// precisely on the bound is remarked on instead, and the wait runs to the
// next tick -- which turns a 3-minute bound into "3 minutes, or 4, depending
// on where the ticks happen to fall".
func TestQuietWatchGivesUpExactlyAtTheBound(t *testing.T) {
	if gaveUp, _ := feed(t, 90*time.Second, 3*time.Minute, 3*time.Minute); !gaveUp {
		t.Error("a silence exactly at the bound did not trip it")
	}
	if gaveUp, remarks := feed(t, 90*time.Second, 3*time.Minute, 3*time.Minute-time.Nanosecond); gaveUp {
		t.Error("a silence one nanosecond short of the bound tripped it")
	} else if len(remarks) != 1 {
		t.Errorf("a silence past grace but short of the bound produced %d remarks, want 1", len(remarks))
	}
}

// TestQuietWatchStaysSilentForAHealthyPass is the expensive mutation: a watch
// that remarks on, or gives up on, a peer that is reporting normally.
//
// The ladder it protects is ProgressInterval < grace < bound. A peer beating
// once per interval is never quiet for grace, so a healthy pass of any length
// produces no line from this side at all.
func TestQuietWatchStaysSilentForAHealthyPass(t *testing.T) {
	healthy := make([]time.Duration, 0, 120)
	for i := 0; i < 120; i++ {
		healthy = append(healthy, 61*time.Second) // one beat, plus a second of slack
	}
	gaveUp, remarks := feed(t, 90*time.Second, 3*time.Minute, healthy...)
	if gaveUp {
		t.Error("gave up on a peer that was beating every interval")
	}
	if len(remarks) != 0 {
		t.Errorf("remarked %d times about a peer that never went quiet", len(remarks))
	}
}

// TestQuietWatchRemarksBeforeItGivesUp keeps the operator-facing half honest:
// a failure at the bound must be preceded by the waiting having been said out
// loud, so the error is the end of a story rather than the whole of it.
func TestQuietWatchRemarksBeforeItGivesUp(t *testing.T) {
	gaveUp, remarks := feed(t, 90*time.Second, 3*time.Minute,
		time.Minute, 2*time.Minute, 3*time.Minute)
	if !gaveUp {
		t.Fatal("a silence reaching the bound did not trip it")
	}
	if len(remarks) != 1 || remarks[0] != 2*time.Minute {
		t.Errorf("remarks = %v, want exactly one at 2m: below grace must be silent, at the bound must fail rather than remark", remarks)
	}
}

// TestQuietWatchPrefersAStopOverAPendingTick is the race that fails a healthy
// run at the last instant: the answer arrives, the caller closes stop, and a
// tick is already pending. select picks between them at random, so without
// the second check the watch declares a stall on an exchange that already
// succeeded. Looped, because that is a coin flip.
func TestQuietWatchPrefersAStopOverAPendingTick(t *testing.T) {
	for i := 0; i < 200; i++ {
		tick := make(chan time.Time, 1)
		tick <- time.Time{}
		stop := make(chan struct{})
		close(stop)
		remarked := false
		gaveUp := QuietWatch(stop, tick, func(time.Time) time.Duration { return time.Hour },
			time.Second, time.Minute, func(time.Duration) { remarked = true })
		if gaveUp || remarked {
			t.Fatalf("round %d: acted on a tick after the wait had already finished (gaveUp=%v remarked=%v)", i, gaveUp, remarked)
		}
	}
}

// TestQuietWatchToleratesNoRemark keeps the remark optional, so a caller that
// only wants the bound is not forced to invent a log line for it.
func TestQuietWatchToleratesNoRemark(t *testing.T) {
	tick := make(chan time.Time, 1)
	tick <- time.Time{}
	close(tick)
	if !QuietWatch(make(chan struct{}), tick, func(time.Time) time.Duration { return time.Hour }, time.Second, time.Minute, nil) {
		t.Error("a silence past the bound did not trip it when remark was nil")
	}
}

// TestProgressRateIsThisLinesIntervalNotThePassAverage pins the question each
// progress line answers. Every reporter in both binaries shares this function,
// so one MiB/s cannot mean the interval on vmsync's copy line and the average
// on the helper's digest line in the same log.
//
// The case that earns the test is "a slow minute after a fast one". An average
// reports a healthy number there, and that is the one reading an operator
// watching a long copy must not be given -- it is the shape of a link that has
// stopped performing while the log still says it is fine. Driven as pure
// arithmetic over fixed timestamps, the way the QuietWatch tests above are: no
// clock to fake and no real minutes to wait.
func TestProgressRateIsThisLinesIntervalNotThePassAverage(t *testing.T) {
	base := time.Date(2026, 1, 1, 0, 0, 0, 0, time.UTC)
	const mib = 1024 * 1024

	cases := []struct {
		name            string
		bytesSoFar      uint64
		bytesAtLastLine uint64
		start           time.Time
		lastLine        time.Time
		now             time.Time
		done            bool
		want            string
	}{
		{
			// 60 MiB in the first minute, and lastLine == start, so the first
			// line reads the same either way -- which is what makes the
			// interval safe to adopt with no special case for line one.
			name:       "the first line is the first interval and the average at once",
			bytesSoFar: 60 * mib,
			start:      base,
			lastLine:   base,
			now:        base.Add(time.Minute),
			want:       "1.00 MiB/s",
		},
		{
			// THE CASE THIS CHANGE EXISTS FOR. 60 MiB in minute one, 6 MiB in
			// minute two. The average is 0.55 MiB/s and still looks like a
			// working link; the interval says the truth.
			name:            "a slow minute after a fast one reports the slow minute",
			bytesSoFar:      66 * mib,
			bytesAtLastLine: 60 * mib,
			start:           base,
			lastLine:        base.Add(time.Minute),
			now:             base.Add(2 * time.Minute),
			want:            "0.10 MiB/s",
		},
		{
			name:            "and a fast minute after a slow one is not dragged down by it",
			bytesSoFar:      66 * mib,
			bytesAtLastLine: 6 * mib,
			start:           base,
			lastLine:        base.Add(time.Minute),
			now:             base.Add(2 * time.Minute),
			want:            "1.00 MiB/s",
		},
		{
			name:            "the completion line is the whole pass, labelled",
			bytesSoFar:      120 * mib,
			bytesAtLastLine: 60 * mib,
			start:           base,
			lastLine:        base.Add(time.Minute),
			now:             base.Add(2 * time.Minute),
			done:            true,
			want:            "1.00 MiB/s average",
		},
		{
			// THE REASON THE COMPLETION LINE IS EXCEPTED. dueForProgressLog
			// fires on done whenever it falls, so the last line can land a
			// moment after a periodic one with nothing in between. As an
			// interval that is 0.00 MiB/s on a pass that just succeeded.
			name:            "a pass completing just after a periodic line still reports its average",
			bytesSoFar:      120 * mib,
			bytesAtLastLine: 120 * mib,
			start:           base,
			lastLine:        base.Add(2 * time.Minute),
			now:             base.Add(2*time.Minute + 10*time.Millisecond),
			done:            true,
			want:            "1.00 MiB/s average",
		},
		{
			// The same instant without done, to show the guard above is the
			// thing doing the work rather than some accident of rounding.
			name:            "which as an interval would read as a stall",
			bytesSoFar:      120 * mib,
			bytesAtLastLine: 120 * mib,
			start:           base,
			lastLine:        base.Add(2 * time.Minute),
			now:             base.Add(2*time.Minute + 10*time.Millisecond),
			want:            "0.00 MiB/s",
		},
		{
			// A clock that did not advance, or went backwards: no division by
			// zero, no +Inf in an operator's log.
			name:            "a window of no time at all does not divide by zero",
			bytesSoFar:      mib,
			bytesAtLastLine: 0,
			start:           base,
			lastLine:        base.Add(time.Minute),
			now:             base.Add(time.Minute),
			want:            "1000.00 MiB/s",
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			got := ProgressRate(tc.bytesSoFar, tc.bytesAtLastLine, tc.start, tc.lastLine, tc.now, tc.done)
			if got != tc.want {
				t.Errorf("ProgressRate(%d, %d, start, lastLine=%v, now=%v, done=%v) = %q, want %q",
					tc.bytesSoFar, tc.bytesAtLastLine, tc.lastLine.Sub(tc.start), tc.now.Sub(tc.start), tc.done, got, tc.want)
			}
			// "average" is the only thing telling the two kinds of number
			// apart, so it must appear on exactly the line that is one.
			if strings.Contains(got, "average") != tc.done {
				t.Errorf("ProgressRate(done=%v) = %q: the average label must appear on the completion line and nowhere else",
					tc.done, got)
			}
		})
	}
}
