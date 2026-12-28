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
	"errors"
	"fmt"
	"io"
	"log"
	"runtime/debug"
	"sync"
	"time"

	"vmsync/pkg/libvirtsync"
	"vmsync/pkg/trace"
)

// defaultFreezeTimeoutSec is -freeze-timeout's default: the longest the source
// guest is kept frozen, counted from the moment its freeze is asked for.
//
// A frozen guest answers nothing that needs a write, and whoever is talking to
// it starts timing out: four seconds is a common limit for a connection, so the
// freeze has to end below that. Freezing and starting the backup job normally
// take a fraction of a second together. A guest that needs longer to flush is
// given a longer -freeze-timeout by its operator, who then knows what it costs.
const defaultFreezeTimeoutSec = 3

// validateFreezeTimeout refuses a -freeze-timeout that could not be honoured.
// Under a second there is no time to freeze anything, and every run of every
// guest with an agent would fail at it.
func validateFreezeTimeout(seconds int) error {
	if seconds < 1 {
		return fmt.Errorf("-freeze-timeout %d: it is the number of seconds the source guest may stay frozen, and has to be at least 1 (default %d)", seconds, defaultFreezeTimeoutSec)
	}
	return nil
}

// sourceFreeze follows one run's freeze of the source guest, so that the guest
// is thawed by exactly one of those who may have to: run() once the backup job
// has started or failed, the freeze timeout, or the signal handler.
//
// A flag and a sync.Once are too little for that, for three reasons:
//
//   - the freeze is a call that takes time, and a thaw can be asked for while
//     it is still out. A guest whose freeze has not answered cannot be thawed
//     yet, and nobody will thaw it once this process is gone, so that thaw has
//     to wait for the answer (claim);
//   - a thaw asked for BEFORE the freeze must keep the freeze from being asked
//     for at all (begin);
//   - a freeze that answers after everybody has stopped waiting has frozen a
//     guest nobody is going to thaw, unless the one who asked for it does
//     (took).
//
// The zero value is a guest that has not been frozen.
type sourceFreeze struct {
	mu sync.Mutex
	// thawAsked is set by the first claim. No freeze may begin after it.
	thawAsked bool
	// asked is when the freeze was asked for, which is where -freeze-timeout
	// starts counting. Zero until then.
	asked time.Time
	// answered is nil until the freeze is asked for, and closed once that
	// call has returned.
	answered chan struct{}
	// frozen says the freeze took and nobody has taken on its thaw yet.
	frozen bool
	// waiting counts the claims waiting for the freeze to answer.
	waiting int
}

// begin is called right before the freeze is asked for. It reports false when
// a thaw has already been asked for: the run is being stopped, and a guest
// frozen now would be frozen for nobody.
func (f *sourceFreeze) begin() bool {
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.thawAsked {
		return false
	}
	f.answered = make(chan struct{})
	f.asked = time.Now()
	return true
}

// sinceAsked reports how long ago the freeze was asked for, and zero when it
// never was. Read at the moment the thaw is sent, it is how long the guest was
// kept: the time -freeze-timeout limits. It is the one thing the run has to
// say about a freeze that took, and it is said after the thaw (see thawGuest
// in run()).
func (f *sourceFreeze) sinceAsked() time.Duration {
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.asked.IsZero() {
		return 0
	}
	return time.Since(f.asked)
}

// took records the answer of the freeze begin allowed. It reports true when
// the guest is frozen and the caller is the only one left to thaw it: a thaw
// was asked for, and whoever asked has stopped waiting for this answer.
func (f *sourceFreeze) took(frozen bool) (thawNow bool) {
	f.mu.Lock()
	defer f.mu.Unlock()
	close(f.answered)
	if !frozen {
		return false
	}
	if f.thawAsked && f.waiting == 0 {
		return true
	}
	f.frozen = true
	return false
}

// claim is called by whoever wants the guest thawed, and reports whether the
// caller has to thaw it now. Only one caller is ever told to.
//
// A freeze that is still out is waited for, up to wait. unanswered is true
// when it has not answered by then: the guest cannot be thawed yet, and took
// tells the freeze's own caller to thaw it if it ends up frozen after all.
func (f *sourceFreeze) claim(wait time.Duration) (thawNow, unanswered bool) {
	f.mu.Lock()
	f.thawAsked = true
	answered := f.answered
	if answered == nil {
		f.mu.Unlock()
		return false, false
	}
	f.waiting++
	f.mu.Unlock()

	timer := time.NewTimer(wait)
	defer timer.Stop()
	select {
	case <-answered:
	case <-timer.C:
	}

	f.mu.Lock()
	defer f.mu.Unlock()
	f.waiting--
	select {
	case <-answered:
	default:
		return false, true
	}
	thawNow = f.frozen
	f.frozen = false
	return thawNow, false
}

// holds reports whether the guest is frozen by this run right now, with its
// thaw still owed.
func (f *sourceFreeze) holds() bool {
	f.mu.Lock()
	defer f.mu.Unlock()
	return f.frozen
}

// backupStartAnswerWait is how long a cleanup waits for the start of the backup
// job to answer before it looks for what that start made.
//
// It is what a thaw waits for a freeze that is still out (freezeAnswerWait).
// With what follows it, the stop of the job or the removal of the checkpoint,
// each srcDomCallTimeout and as long again on a new connection, a cleanup that
// has to wait all of it is still over inside the thirty seconds vmsync-agent's
// unit allows a stop (TimeoutStopSec in contrib/systemd/vmsync-agent.service).
const backupStartAnswerWait = 15 * time.Second

// backupStart follows the one call that starts this run's backup job, so that
// what the call makes, the job and the checkpoint with it, is removed by this
// run's own cleanup also when the cleanup is asked for before the call has
// answered: by a stop signal, or by a run that has given up on its start at
// -freeze-timeout.
//
// A flag that says "the start was asked for" is too little for that, for two of
// the reasons sourceFreeze gives for the freeze:
//
//   - the start is a call that takes time, and until libvirt has answered it
//     there may be nothing to find: no job to stop yet, and a checkpoint that
//     cannot be removed yet. What appears after the cleanup has looked stays
//     on the source until the next run finds it, since nobody is left to
//     remove it. So the cleanup waits for the answer (settle);
//   - a cleanup asked for BEFORE the start must keep the start from being
//     asked for at all (begin).
//
// The zero value is a run that has not asked for its start.
type backupStart struct {
	mu sync.Mutex
	// settled is set by the first settle. No start may begin after it.
	settled bool
	// answer is nil until the start is asked for, and closed once libvirt has
	// answered it.
	answer chan struct{}
}

// begin is called right before libvirt is asked to start the backup job. It
// reports false when a cleanup has already been asked for: the run is being
// stopped, and a job started now would be stopped by nobody.
func (s *backupStart) begin() bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.settled {
		return false
	}
	s.answer = make(chan struct{})
	return true
}

// answered records that libvirt has answered the start begin allowed, whatever
// its answer: what the start made can be found from here on.
func (s *backupStart) answered() {
	s.mu.Lock()
	defer s.mu.Unlock()
	close(s.answer)
}

// settle is called by a cleanup before it looks for what the start made, and no
// start begins after it. asked reports whether the start was asked for: a run
// that never asked has made nothing. A start that is still out is waited for,
// up to wait, and answered reports whether libvirt has answered it by then.
func (s *backupStart) settle(wait time.Duration) (asked, answered bool) {
	s.mu.Lock()
	s.settled = true
	answer := s.answer
	s.mu.Unlock()
	if answer == nil {
		return false, false
	}

	timer := time.NewTimer(wait)
	defer timer.Stop()
	select {
	case <-answer:
	case <-timer.C:
	}
	select {
	case <-answer:
		return true, true
	default:
		return true, false
	}
}

// queuedThawWait is how long vmsync stays for a thaw it leaves queued in
// libvirt: long enough for the request to get there, and no longer, since the
// run is over and the process is leaving.
const queuedThawWait = 2 * time.Second

// leaveThawQueued asks libvirt to thaw a guest whose freeze is still out, and
// does not stay for the answer.
//
// libvirt runs one guest agent command at a time, so the thaw waits behind the
// freeze and runs the moment the freeze lands, also when this process has gone
// by then. libvirt gives up on a thaw it has kept waiting for thirty seconds,
// so this covers a freeze that lands within that time and none slower.
//
// It returns nil when the thaw took within wait, an error wrapping
// ErrCallTimedOut when the thaw was left queued, and libvirt's own error when
// it was refused. thawed is called when the thaw takes, however late.
//
// bounded is run()'s callOnSrcDom, passed in so that this can be tested
// without a source domain.
func leaveThawQueued(wait time.Duration, thaw func() error, thawed func(),
	bounded func(name string, timeout time.Duration, fn func() error) error) error {
	return bounded("leave a thaw queued behind the freeze", wait, func() error {
		err := thaw()
		if err == nil {
			thawed()
		}
		return err
	})
}

// errThawFailed marks a run whose only failure is that the source guest could
// not be thawed, or could not be seen thawed. main() does not count it toward
// -reinit-after-failures: the copy succeeded and the replica is good, which
// matters most on the day the source is the machine in trouble.
var errThawFailed = errors.New("the source guest was not thawed")

// withThawFailure makes a guest left frozen, or not known to be thawed, the
// error of the run that froze it. A run must not report success over that.
//
// A run that had already failed keeps its own error, with the thaw's outcome
// said after it. One that had succeeded fails with errThawFailed.
func withThawFailure(runErr error, thaw thawState) error {
	var what string
	switch thaw {
	case thawRefused:
		what = "the source guest's filesystems are still FROZEN: every thaw failed, on this run's connection to the source and on new ones. Run virsh domfsthaw against it"
	case thawTimedOut:
		what = "the thaw of the source guest's filesystems has not answered, so they may still be frozen. Check the guest, and run virsh domfsthaw against it if they are"
	default:
		return runErr
	}
	if runErr != nil {
		return fmt.Errorf("%w -- and %s", runErr, what)
	}
	return fmt.Errorf("%w: %s. The copy itself completed", errThawFailed, what)
}

// guarded turns a panic in fn into an error.
//
// The freeze and the start of the backup run on a goroutine of their own, so
// that they can be given up on. A panic there would end the process at once,
// with none of run()'s deferred calls and the guest frozen. Returned as an
// error, it reaches freezeStartThaw, which thaws before anything else.
func guarded(doing string, fn func() error) func() error {
	return func() (err error) {
		defer func() {
			if r := recover(); r != nil {
				trace.Error("vmsync panicked while "+doing+"; the guest is thawed before anything else is done about it",
					"panic", fmt.Sprint(r), "stack", string(debug.Stack()))
				err = fmt.Errorf("vmsync panicked while %s: %v", doing, r)
			}
		}()
		return fn()
	}
}

// freezeStartThaw freezes the guest, starts its backup job and thaws it, and
// keeps it frozen for limit at the most, counted from the moment the freeze is
// asked for.
//
// The thaw comes the moment the start is over, whichever way it went, and
// before anything else the run does about the outcome. A refused start is
// diagnosed and cleaned up by the caller afterwards, with the guest running
// again.
//
// At limit the run gives up and fails without copying. It cannot go on: a
// start that completes after the thaw fixes a disk that is no longer the
// frozen one. Neither call can be cancelled, so what is still out may complete
// on libvirt's side later:
//
//   - a freeze still out cannot be undone before it answers. thaw waits for
//     that answer, and the guest is thawed as soon as it comes (sourceFreeze).
//     When it has not come by the time the run leaves, a thaw is left queued
//     in libvirt for it (leaveThawQueued);
//   - a start still out may make a checkpoint and a backup job when it
//     answers. The caller's cleanups wait for that answer, for
//     backupStartAnswerWait (see backupStart), and remove what it made. What
//     appears later than that is what a killed run leaves, and the next run
//     treats it as such: the job is stopped by its mark (EnsureSourceIdle)
//     and the checkpoint is undone from the intent recorded on the target
//     (planCheckpointRecovery).
//
// NOTHING IS WRITTEN TO THE LOG FROM THE FREEZE TO THE THAW, here or in what
// this is handed. The log is written as the run goes, and a write waits for as
// long as whatever reads the log does not read: a full pipe, a paused
// terminal, a disk that does not answer. A line written with the guest frozen
// keeps it frozen for that long. So a freeze that took says nothing, the thaw
// says nothing before it is sent, and one line after the thaw says both (see
// thawGuest in run()). What freeze and start do log, on a refusal or a panic,
// is written on the goroutine the limit gives up on, so it can cost the guest
// the limit and no more.
//
// freeze is nil for a guest that is not to be frozen. It returns nil when the
// freeze took and when it failed, since a guest that cannot be frozen is
// copied anyway, and holds then says which. Such a guest has nothing to thaw
// and nothing to protect, so its start is not limited: a slow start costs it
// time and nothing else.
//
// bounded is run()'s callOnSrcDom, passed in so that this can be tested
// without a source domain.
func freezeStartThaw(limit time.Duration, freeze func() error, holds func() bool, start func() error, thaw func(trigger string),
	bounded func(name string, timeout time.Duration, fn func() error) error) error {
	if freeze == nil {
		return start()
	}
	deadline := time.Now().Add(limit)
	if err := bounded("freeze the guest", limit, guarded("freezing the guest", freeze)); err != nil {
		if errors.Is(err, ErrCallTimedOut) {
			thaw("the guest's freeze did not take in time")
			return fmt.Errorf("the guest's filesystems were still not frozen %s after the freeze was asked for (-freeze-timeout), so the run stopped there and nothing was copied. A freeze cannot be taken back: the guest is thawed when it answers, and the lines above say whether it has. A guest this slow to freeze needs a longer -freeze-timeout: %w", limit, err)
		}
		thaw("freezing the guest was cut short")
		return err
	}
	if !holds() {
		return start()
	}

	err := ErrCallTimedOut
	if left := time.Until(deadline); left > 0 {
		err = bounded("start the backup job", left, guarded("starting the backup job", start))
	}
	switch {
	case err == nil:
		thaw("the backup job has started")
	case errors.Is(err, ErrCallTimedOut):
		thaw("the backup job did not start in time")
		return fmt.Errorf("the backup job had not started %s after the freeze was asked for (-freeze-timeout), so the guest's thaw was asked for and nothing was copied: a frozen guest is not kept waiting. Something else is holding the source domain or its storage; sync again once it has finished: %w", limit, err)
	default:
		thaw("starting the backup job failed")
	}
	return err
}

// testStallAfterBackupStart is how long -test=stall-after-backup-start holds the
// run still: long enough for a harness to ask the source a few questions over
// ssh, short enough that nobody mistakes it for a hang.
const testStallAfterBackupStart = 20 * time.Second

// injectFreezeFault is where -test=slow-freeze takes effect: right before the
// freeze is asked for, on the goroutine the freeze timeout gives up on. Any
// other fault, and no fault, returns at once.
//
// See libvirtsync.TestFaultSlowFreeze.
func injectFreezeFault(fault string, limit time.Duration) {
	if fault != libvirtsync.TestFaultSlowFreeze {
		return
	}
	trace.Warning("TEST FAULT slow-freeze: the freeze will not be asked for until twice as long as a guest is allowed to stay frozen has passed, as if it took that long to take",
		"limit_seconds", limit.Seconds(), "waiting_seconds", (2 * limit).Seconds())
	time.Sleep(2 * limit)
}

// testFreezeAnswerWait is how long a thaw waits for a freeze's answer under
// -test=late-freeze-answer, in place of thawCallTimeout. The fault keeps the
// guest frozen for as long as that wait lasts, and a test guest is not kept
// frozen for a quarter of a minute to prove a point.
const testFreezeAnswerWait = 2 * time.Second

// freezeAnswerWait is how long a thaw waits for a freeze that is still out,
// before it leaves a thaw queued for it.
func freezeAnswerWait(fault string) time.Duration {
	if fault == libvirtsync.TestFaultLateFreezeAnswer {
		return testFreezeAnswerWait
	}
	return thawCallTimeout
}

// lateFreezeAnswerAfter is how long -test=late-freeze-answer keeps a freeze's
// answer back: past the freeze timeout, and past the wait for the answer that
// follows it.
func lateFreezeAnswerAfter(limit time.Duration) time.Duration {
	return limit + testFreezeAnswerWait + 2*time.Second
}

// injectLateFreezeAnswer is where -test=late-freeze-answer takes effect: after
// a freeze that took, and before anybody is told that it has. Any other fault,
// no fault, and a freeze that failed return at once.
//
// See libvirtsync.TestFaultLateFreezeAnswer.
func injectLateFreezeAnswer(fault string, frozen bool, late time.Duration) {
	if fault != libvirtsync.TestFaultLateFreezeAnswer || !frozen {
		return
	}
	trace.Warning("TEST FAULT late-freeze-answer: the guest is frozen, and nobody is told until the run has given up on the freeze and stopped waiting for its answer",
		"answer_in_seconds", late.Seconds())
	time.Sleep(late)
}

// testLogStall is how long -test=stalled-log keeps the run's log from taking
// anything. Twice the default -freeze-timeout, so that a line written with the
// guest frozen shows as a guest frozen for seconds. And well under
// thawCallTimeout: once the guest is thawed, the line that says so waits like
// every other, and must not make that thaw look as if it never answered.
const testLogStall = 6 * time.Second

// stalledLog is a log output that takes nothing until a moment has come, and
// hands everything on to out from then. It stands for whatever reads the run's
// log having stopped reading, which makes a write to the log wait.
type stalledLog struct {
	until time.Time
	out   io.Writer
}

func (s stalledLog) Write(p []byte) (int, error) {
	time.Sleep(time.Until(s.until))
	return s.out.Write(p)
}

// injectLogStall is where -test=stalled-log takes effect: after a freeze that
// took, and before anybody is told that it has. From then on, and for stall,
// nothing this process logs gets through. Any other fault, no fault, and a
// freeze that failed return at once.
//
// See libvirtsync.TestFaultStalledLog.
func injectLogStall(fault string, frozen bool, stall time.Duration) {
	if fault != libvirtsync.TestFaultStalledLog || !frozen {
		return
	}
	trace.Warning("TEST FAULT stalled-log: the guest is frozen, and from now on nothing this run writes to its log gets through, as if whatever reads the log had stopped reading",
		"stalled_seconds", stall.Seconds())
	log.SetOutput(stalledLog{until: time.Now().Add(stall), out: log.Writer()})
}

// injectStartFault is where the two -test faults about the start of the backup
// job take effect. It is called once libvirt has accepted the start, so the
// checkpoint and the job exist whatever this returns, and it runs inside the
// start that freezeStartThaw bounds, so the guest is still frozen.
//
// See libvirtsync.TestFaultFailBackupStart and TestFaultSlowBackupStart. Any
// other fault, and no fault, is nil at once.
func injectStartFault(fault string, frozen bool, limit time.Duration) error {
	switch fault {
	case libvirtsync.TestFaultFailBackupStart:
		trace.Warning("TEST FAULT fail-backup-start: libvirt has started the backup job and made its checkpoint, and the start is now reported as refused")
		return fmt.Errorf("-test=%s: deliberate failure of the backup job's start, after libvirt accepted it", fault)
	case libvirtsync.TestFaultSlowBackupStart:
		if !frozen {
			return fmt.Errorf("-test=%s needs a guest that could be frozen: the limit it outwaits protects a frozen guest and does not apply to any other", fault)
		}
		trace.Warning("TEST FAULT slow-backup-start: libvirt has started the backup job and made its checkpoint, and the start will not return for twice as long as a frozen guest is allowed to wait",
			"limit_seconds", limit.Seconds(), "waiting_seconds", (2 * limit).Seconds())
		time.Sleep(2 * limit)
	}
	return nil
}
