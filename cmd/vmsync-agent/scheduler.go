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
	"context"
	"errors"
	"fmt"
	"hash/fnv"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"syscall"
	"time"

	"vmsync/pkg/inventory"
	"vmsync/pkg/libvirtsync"
	"vmsync/pkg/runresult"
	"vmsync/pkg/schedcal"
	"vmsync/pkg/trace"
	"vmsync/pkg/util"
)

// SyncResult is the outcome of one scheduled run, reported to the UI so an
// operator can see what happened without reading a journal on the host.
type SyncResult struct {
	VM             string `json:"vm"`
	TargetHost     string `json:"target_host,omitempty"`
	StartedAtUnix  int64  `json:"started_at_unix"`
	FinishedAtUnix int64  `json:"finished_at_unix"`
	DurationSecs   int64  `json:"duration_seconds"`
	// ExitCode is a POINTER so "never observed" is a different value from
	// "exited 0". An adopted run -- one a previous instance of this agent
	// started and this one merely found still going -- is not this process's
	// child, so its status can never be read; reporting that as 0 would put a
	// green tick on a run whose outcome nobody knows.
	ExitCode *int   `json:"exit_code,omitempty"`
	Error    string `json:"error,omitempty"`
	// LogTail is the last few lines of vmsync's own output. Bounded on
	// purpose: enough to see why a run failed, not so much that a chatty
	// failure loop fills the UI's disk.
	LogTail string `json:"log_tail,omitempty"`

	// RunID joins this result to the run log on the host, and to the identity
	// vmsync stamped on its run lock.
	RunID string `json:"run_id,omitempty"`
	// Outcome is this agent's own word for how it went, carried rather than
	// left for the console to re-derive: "busy" in particular is neither a
	// success nor a failure, and an exit code alone cannot say so.
	Outcome string `json:"outcome,omitempty"`

	// Degraded is a run that SUCCEEDED and still needs a person.
	//
	// Orthogonal to Outcome, not a fourth value of it, because it can be true
	// alongside any of them -- and the combination that matters most is
	// success plus degraded: a guest whose filesystems a failed thaw left
	// frozen is blocking on every write, while the sync that froze it is
	// reported as a clean green tick. That is precisely the case an outcome
	// enum cannot express.
	Degraded bool `json:"degraded,omitempty"`
	// DegradedReason is what to tell the operator, phrased as an instruction
	// rather than a code to look up. Comes from vmsync, which is the only
	// party that knows which degradation happened.
	DegradedReason string `json:"degraded_reason,omitempty"`
}

// Outcome values. Shared vocabulary with the run log and the console.
const (
	outcomeSuccess = "success"
	outcomeFailure = "failure"
	outcomeBusy    = "busy"
	outcomeUnknown = "unknown"
)

const (
	// defaultMaxConcurrent is what the agent runs with when nothing has said
	// otherwise. vmsync is heavy -- NBD, compression, disk and network at
	// once -- so this stays well below what a modern hypervisor could
	// manage: a default that saturates the host is one every operator has to
	// notice and turn down, whereas one that is merely conservative costs
	// only a longer cycle on hosts nobody has tuned.
	defaultMaxConcurrent = 4
	// hardMaxConcurrent clamps whatever is asked for, from any source. It is
	// a backstop against a nonsense value -- a mistyped 5000, or a UI of a
	// different vintage -- not a recommendation: a host that genuinely wants
	// this many parallel syncs is unusual, and the number it should actually
	// run is a property of its disks and NICs, set deliberately with
	// -max-concurrent-syncs rather than arrived at by hitting this ceiling.
	hardMaxConcurrent = 128
	// logTailBytes bounds what is kept from a run's output.
	logTailBytes = 4000
	// resultsKept is how many recent outcomes ride along in reports.
	resultsKept = 50
	// tickInterval is how often the scheduler re-examines what is due.
	// Nothing here needs second-level precision; a replication cadence is
	// minutes at best.
	tickInterval = 10 * time.Second
)

// Scheduler runs the schedule the UI distributes.
//
// It keeps running from the cached schedule when the UI is unreachable,
// which is the control plane's central invariant: the UI lives at the DR
// site and a partition is an ordinary event, so replication must not stop
// just because nobody can currently change it.
type Scheduler struct {
	// lv, not a captured agentConfig value. A copy taken at construction can
	// never observe a reload, and the scheduler is the component whose
	// settings an operator is most likely to change while it runs.
	lv    *live
	state *sharedState
	// lockDir is util.RunLockDir in a running agent. A field only so a test
	// can point adoption at a temp directory: the constant is a contract
	// between two binaries and must not become configurable in production.
	lockDir string

	mu      sync.Mutex
	nextRun map[string]time.Time
	// nextVerify is the second due-time: when this VM's next sync should
	// ALSO carry -verify. Separate from nextRun because the two cadences are
	// independent -- minutes for the copy, hours or days for the read-back.
	nextVerify map[string]time.Time
	// lastVerified is the calendar form's equivalent: the START of the verify
	// occurrence this VM was last verified in. A start rather than a timestamp
	// because that is what makes a ten-hour window fire once instead of on
	// every sync inside it -- see verifyDueByCalendar.
	lastVerified map[string]time.Time
	// syncable is the cached list of VMs a default template may cover, with
	// the time it was taken. See syncableVMs.
	syncable   []string
	syncableAt time.Time
	// excluded is filled by the same scan syncable comes from, so the two
	// cannot disagree and the second answer costs no extra libvirt work.
	excluded map[string]bool
	inFlight map[string]bool // by VM
	hostLoad map[string]int  // concurrent syncs INTO each target host
	metrics  *agentMetrics   // nil is safe: every call is nil-guarded
	results  []SyncResult
}

func NewScheduler(lv *live, state *sharedState) *Scheduler {
	return &Scheduler{
		lv:           lv,
		state:        state,
		lockDir:      util.RunLockDir,
		nextRun:      map[string]time.Time{},
		nextVerify:   map[string]time.Time{},
		lastVerified: map[string]time.Time{},
		inFlight:     map[string]bool{},
		hostLoad:     map[string]int{},
		metrics:      lv.get().metrics,
	}
}

// Results returns the recent outcomes for inclusion in a report.
func (s *Scheduler) Results() []SyncResult {
	s.mu.Lock()
	defer s.mu.Unlock()
	out := make([]SyncResult, len(s.results))
	copy(out, s.results)
	return out
}

func (s *Scheduler) record(r SyncResult) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.results = append(s.results, r)
	if len(s.results) > resultsKept {
		s.results = s.results[len(s.results)-resultsKept:]
	}
}

// Run is the scheduler loop. It returns when ctx is cancelled, after
// waiting for any sync still in flight to finish unwinding.
func (s *Scheduler) Run(ctx context.Context) {
	var wg sync.WaitGroup
	ticker := time.NewTicker(tickInterval)
	defer ticker.Stop()

	for {
		s.launchDue(ctx, &wg)
		select {
		case <-ctx.Done():
			// vmsync's own SIGTERM handling unwinds a run cleanly -- it
			// stops the backup job, deletes the verify-window checkpoint,
			// tears down exports and resumes a suspended source. systemd
			// will have signalled the whole control group, so the children
			// are already unwinding; this just waits for them.
			wg.Wait()
			return
		case <-ticker.C:
		}
	}
}

// launchDue starts every entry that is due and admissible right now.
func (s *Scheduler) launchDue(ctx context.Context, wg *sync.WaitGroup) {
	// ONE configuration snapshot per tick, threaded through everything this
	// tick does and captured into each launch. A second get() further down
	// would give generation N's argv and generation N+1's binary -- and a
	// sync that started under one ssh_key must finish under it.
	cfg := s.lv.get()
	cached := s.state.get()
	now := time.Now()

	// Templates resolved HERE, in the agent, because the agent is the only
	// component present in every deployment -- a standalone agent reads a
	// schedule file with no control plane at all. See
	// docs/design/scheduling.md for why a UI-side resolver was the wrong
	// answer, and why the agent reports its effective schedule back instead.
	//
	// syncableVMs is consulted only when a default template exists, so an
	// estate not using templates pays no extra libvirt round trip.
	var syncable []string
	if _, hasDefault := cached.Config.Templates[DefaultTemplateName]; hasDefault {
		syncable = s.syncableVMs(cfg, now)
	}
	schedule := ResolveSchedule(cached.Config.Schedule, cached.Config.Templates, syncable)

	for _, entry := range schedule {
		if !entry.Enabled || entry.IntervalSeconds <= 0 || entry.VM == "" {
			continue
		}
		// Dueness first, then busy-ness. The order matters for the metric:
		// asking "is it running" every tick would count one long sync as
		// hundreds of missed schedules, when what is worth counting is a
		// slot its interval said it should have had.
		if !s.due(entry, now) {
			continue
		}
		if s.isRunning(entry.VM) {
			// Its previous run has not finished. Counted separately from a
			// concurrency refusal: this one means the interval is shorter
			// than the sync takes, which no amount of extra capacity fixes.
			s.metrics.skip(skipAlreadyRunning)
			continue
		}
		// ...and the same question asked of a run THIS agent did not start.
		//
		// inFlight is memory-only, so a new process after a restart, a crash
		// or a package upgrade knows nothing about a vmsync the previous one
		// launched and which is still going. Without this it launches a second
		// one every interval for as long as the first runs. That is
		// harmless rather than catastrophic -- the engine stands down with
		// ExitBusy instead of exiting 0 and being recorded as a success -- but
		// harmless is not free: it spawns a process, takes a concurrency slot
		// and writes a run-log pair, every interval, for hours.
		//
		// Consulted, never obeyed: a foreign run that cannot be confirmed
		// reads as "not held", the launch goes ahead, and the engine's own
		// lock makes the real decision. See util.RunLockHeld on why this fails
		// open.
		if held, reason := s.foreignRunHolds(cfg, entry.VM); held {
			trace.Info("skipping a scheduled sync: a vmsync started outside this agent is still working on this domain",
				"vm", entry.VM, "reason", reason)
			s.metrics.skip(skipForeignRun)
			continue
		}
		if err := entry.Validate(); err != nil {
			// Loud and skipped, not fatal: one bad entry must not stop the
			// rest of the schedule, and the message names the field so it
			// can be fixed in the UI.
			trace.Error("refusing to run a scheduled sync with an invalid profile", "vm", entry.VM, "error", err)
			s.metrics.skip(skipInvalidProfile)
			s.deferEntry(entry, now)
			continue
		}

		req, err := s.buildRequest(cfg, entry)
		if err != nil {
			// An exclusion is a decision, not a failure to prepare. Info
			// and its own skip reason, so neither the agent's ERROR lines
			// nor the no_target counter -- both of which people alert on
			// -- fire every interval because somebody deliberately set a
			// VM aside. Still deferred like any other skip, so it is
			// reconsidered on its normal cadence and resumes by itself
			// the moment the metadata is removed.
			if errors.Is(err, libvirtsync.ErrExcludeRefusesSync) {
				trace.Info("scheduled sync skipped: domain excluded by vmsync metadata", "vm", entry.VM, "reason", err)
				s.metrics.skip(skipExcluded)
				s.deferEntry(entry, now)
				continue
			}
			trace.Error("could not prepare a scheduled sync", "vm", entry.VM, "error", err)
			s.metrics.skip(skipNoTarget)
			s.deferEntry(entry, now)
			continue
		}
		if !s.admit(cfg, entry.VM, req.targetHost, cached.Config) {
			// Not deferred: leaving nextRun in the past means this entry is
			// retried on the next tick, as soon as a slot frees up.
			continue
		}

		// Whether THIS run also verifies, decided after admission so a run
		// that never starts does not consume a verify slot -- the point of a
		// verify cadence is that the read-back actually happened, and a
		// claimed-but-skipped slot would push the next one a full interval
		// away having verified nothing.
		//
		// Applied to req, NOT to entry. buildRequest above has already copied
		// entry.Profile into the plan (see buildSyncRequest), and the plan is
		// what becomes the command line -- so clearing it on entry here would
		// be a silent no-op and every run would verify regardless of cadence.
		// Both are local values, so neither mutation escapes this iteration.
		if !s.verifyDue(entry, now) {
			req.Profile.Verify = ""
			// VerifyFailureReinit goes with it, and must: CommandArgs emits
			// -verify-failure-reinit whenever the field is set, and vmsync
			// REFUSES that flag without -verify (it reacts to a verification
			// failure, so without a verification there is nothing to react
			// to) -- exiting 2 before it copies a byte.
			//
			// Leaving it set therefore did not merely mis-describe the run, it
			// broke it: a VM with verify+reinit and any cadence replicated
			// only during its verify window and failed every interval in
			// between, logged as an ordinary sync failure with no hint that
			// the argv was the cause.
			req.Profile.VerifyFailureReinit = false
			// Kept in step so anything downstream reading the entry sees the
			// same decision the command line got.
			entry.Profile.Verify = ""
			entry.Profile.VerifyFailureReinit = false
		} else if entry.VerifyIntervalSeconds > 0 {
			trace.Info("scheduled sync will also verify: its verify cadence has come due",
				"vm", entry.VM, "mode", entry.Profile.Verify,
				"verify_interval_seconds", entry.VerifyIntervalSeconds)
		}

		s.markRunning(entry, now)
		wg.Add(1)
		go func(entry ScheduleEntry, req syncPlan) {
			defer wg.Done()
			defer s.release(entry.VM, req.targetHost)
			s.runOne(ctx, cfg, entry, req)
		}(entry, req)
	}
}

// due reports whether an entry should run now.
//
// A first-ever entry is scheduled at now plus a per-VM offset rather than
// immediately: on agent start every entry would otherwise be due at once,
// and while the concurrency limit stops that from overwhelming the host, it
// would still bunch every VM's sync into the same minute forever after. The
// offset is derived from the VM name, so it is stable across restarts and a
// given VM keeps its slot.
// Deliberately says nothing about whether the VM is currently syncing:
// launchDue checks that separately, immediately after, so a busy VM can be
// counted as a missed slot rather than silently conflated with one that is
// simply not due yet.
func (s *Scheduler) due(entry ScheduleEntry, now time.Time) bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	next, known := s.nextRun[entry.VM]
	if !known {
		interval := time.Duration(entry.IntervalSeconds) * time.Second
		s.nextRun[entry.VM] = now.Add(stagger(entry.VM, interval))
		return false
	}
	return !now.Before(next)
}

// verifyDue reports whether the sync about to be launched should also verify,
// and claims the slot if so.
//
// A second due-time rather than a second schedule, because -verify is a phase
// of a sync and there is no verify-only run to schedule. So this does not
// decide whether to run -- due() already did -- only whether THIS run carries
// -verify.
//
// Zero means every run verifies. A profile that names a verify mode and no
// cadence is asking to be verified, and the least surprising reading of "how
// often: unspecified" is "every time" -- the safe direction, since the other
// one is a check somebody believes is running and is not.
//
// Staggered on first sight exactly as nextRun is, and for a sharper reason.
// Sync intervals are minutes, so a burst is survivable; verify intervals are
// hours or days, so without a stagger every VM in an estate would fall due
// within the same minute of the same night, queue against
// max_concurrent_syncs and the target's slots, and turn one verify pass into
// a multi-hour backlog. The offset is derived from the VM name, so it is
// stable across restarts and a given VM keeps its slot in the night.
//
// The first sighting deliberately does NOT verify. An agent restarting would
// otherwise verify everything it manages at once, which is the burst this
// exists to avoid, and skipping one cycle costs at most one verify interval.
func (s *Scheduler) verifyDue(entry ScheduleEntry, now time.Time) bool {
	if entry.Profile.Verify == "" {
		return false
	}
	if entry.VerifyDays != "" || entry.VerifyWindow != "" {
		return s.verifyDueByCalendar(entry, now)
	}
	interval := time.Duration(entry.VerifyIntervalSeconds) * time.Second
	if interval <= 0 {
		return true
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	next, known := s.nextVerify[entry.VM]
	if !known {
		s.nextVerify[entry.VM] = now.Add(stagger("verify-"+entry.VM, interval))
		return false
	}
	if now.Before(next) {
		return false
	}
	// now+interval, not next+interval, for the same reason markRunning does
	// it: an agent down for a week must not owe seven verifies.
	s.nextVerify[entry.VM] = now.Add(interval)
	return true
}

// verifyDueByCalendar is verifyDue for an entry whose cadence is a window
// rather than an interval: verify on the first sync that lands inside the
// window, then not again until the next one opens.
//
// now is the agent's own local time, deliberately. A verify window means the
// quiet hours where the disks are, so an estate spanning zones wants each
// host's night rather than the console's -- and the host is the only party
// that knows its own. The control plane displays the zone it is told; it does
// not pick it.
//
// A MISSED window is simply missed, and that is the point. Due only returns
// true while now is inside an occurrence, so an agent that was down for the
// whole of Sunday does not wake on Monday owing a verify and drag a
// full-image read across a working day. A window nobody was up for is a
// person's problem to notice, which is what the report is for -- it is not
// the scheduler's to repay at the worst possible moment.
//
// Neither staggered nor skipped on first sight, unlike the interval path.
// Both of those exist to break up a burst, and a window IS the burst control:
// an operator writing 02:00-12:00 has already said where the load may land,
// and the syncs inside it arrive spread across ten hours by their own
// cadences. Skipping the first sighting there would cost a whole month, not a
// cycle.
//
// The cost of keeping lastVerified only in memory is bounded and accepted: an
// agent restarting INSIDE a window re-verifies each of its VMs once more that
// window. Each such verify rides a sync that was already due and is still
// bounded by max_concurrent_syncs, so the worst case is some extra reads
// during hours chosen for exactly that.
func (s *Scheduler) verifyDueByCalendar(entry ScheduleEntry, now time.Time) bool {
	sched, err := schedcal.Parse(entry.VerifyDays, entry.VerifyWindow)
	if err != nil {
		// Refused rather than guessed, and loudly. Both remaining readings are
		// bad -- verifying every sync turns a typo into a full-image read on
		// both sides forever, and verifying none is the silent no-check this
		// codebase keeps refusing elsewhere -- so this takes the one that is
		// recoverable and makes sure it is never quiet, on every run of a VM
		// whose calendar does not parse.
		trace.Warning("verify calendar does not parse, so this run will not verify",
			"vm", entry.VM, "verify_days", entry.VerifyDays,
			"verify_window", entry.VerifyWindow, "error", err)
		return false
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.lastVerified == nil {
		// NewScheduler makes this map, so production never needs the guard --
		// but a write to a nil map panics, this runs on the scheduler
		// goroutine, and a panic there stops replicating the whole estate.
		// One line against that is cheap.
		s.lastVerified = map[string]time.Time{}
	}
	start, due := sched.Due(now, s.lastVerified[entry.VM])
	if !due {
		return false
	}
	// The occurrence's start, not now: that is what makes a ten-hour window
	// fire once rather than on every sync that lands in it.
	s.lastVerified[entry.VM] = start
	zone, _ := now.Zone()
	trace.Info("scheduled sync will also verify: it landed in the verify window",
		"vm", entry.VM, "mode", entry.Profile.Verify,
		"verify_days", entry.VerifyDays, "verify_window", entry.VerifyWindow,
		"window_opened", start.Format(time.RFC3339), "timezone", zone)
	return true
}

// releaseVerifyOccurrence gives back a calendar verify window that was claimed
// at launch by a run which then did not verify.
//
// verifyDueByCalendar has to claim the occurrence at the decision point --
// otherwise the 10s tick would set -verify on every sync across a ten-hour
// window. But that claim is a promise the run has not kept yet, and a sync
// that fails or stands down on lock contention keeps none of it.
//
// Without this, one failed sync consumed the whole window, and since a missed
// window is deliberately never made up, a single transient failure at 02:05
// cost the VM its entire MONTH's verification. The interval path has the same
// shape and it barely matters there -- it comes round again in an hour. Here
// the asymmetry is thirty-fold, which is what makes it worth undoing.
//
// Giving it back simply re-arms the window: any later sync inside it verifies,
// and once the window closes Due goes quiet on its own.
//
// verificationRan is what the run itself reported (runresult.Result), and it
// is the difference between re-arming and hammering. "Failed" and "did not
// verify" are not the same thing: a verification that RAN and found a
// difference, and one that ran and could not be completed, both fail the run
// -- and both spent the window. Re-arming after those turned a replica with
// a real finding, or a target whose helper had stopped answering, into a loop
// of verify-fail-rearm every few minutes for the length of a window measured
// in hours, each iteration re-copying the delta and leaving another
// unpublished staging set behind. The window is a promise that a read-back is
// ATTEMPTED in it, not that one succeeds; a run that attempted it has kept
// the promise, whatever it found.
//
// False when the result file was missing, stale or unreadable, which is the
// safe direction: the cost of re-arming when we should not is one extra
// verify, and the cost of not re-arming when we should is a window silently
// skipped -- and a missed window is never made up.
func (s *Scheduler) releaseVerifyOccurrence(entry ScheduleEntry, plan syncPlan, verificationRan bool) {
	if verificationRan {
		return
	}
	// plan.Profile, not entry's: the plan is what became the command line, so
	// it is the authoritative record of whether this run carried -verify.
	if plan.Profile.Verify == "" {
		return
	}
	if entry.VerifyDays == "" && entry.VerifyWindow == "" {
		return
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if _, claimed := s.lastVerified[entry.VM]; !claimed {
		return
	}
	delete(s.lastVerified, entry.VM)
	trace.Info("the verify window is re-armed: this run claimed it but did not verify",
		"vm", entry.VM, "verify_days", entry.VerifyDays, "verify_window", entry.VerifyWindow)
}

// foreignRunHolds reports whether a vmsync THIS agent did not start is still
// syncing vm.
//
// Reads the identity the engine stamps into its own run lock. It never opens
// that file for writing and never flocks it, because acquiring the lock is the
// only way to test a flock and acquiring it would produce exactly the
// contention it is looking for.
//
// Every uncertain answer is false. A missing lock file, an empty one (which is
// what a vmsync that stamps no identity leaves behind), an unparsable one, an
// unreadable /proc: all mean "launch, and let the engine decide". The reason
// string is for the log and is never a reason to refuse.
func (s *Scheduler) foreignRunHolds(cfg *agentConfig, vm string) (bool, string) {
	id, ok, err := util.ReadRunLockIdentity(s.lockDir, vm)
	if err != nil {
		// Worth saying out loud -- somebody has put something else in this
		// path -- but not worth deferring a sync over.
		trace.Debug("could not read the run lock identity; proceeding as if nothing holds it", "vm", vm, "error", err)
		return false, ""
	}
	if !ok {
		return false, ""
	}
	return util.RunLockHeld(id, cfg.VmsyncPath)
}

// isRunning reports whether this VM's previous run is still going.
func (s *Scheduler) isRunning(vm string) bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.inFlight[vm]
}

// metricsSnapshot returns what the metrics writer needs, taken under one
// lock so the running count and the due times cannot disagree.
func (s *Scheduler) metricsSnapshot() (running int, nextRun map[string]int64) {
	s.mu.Lock()
	defer s.mu.Unlock()
	nextRun = make(map[string]int64, len(s.nextRun))
	for vm, t := range s.nextRun {
		nextRun[vm] = t.Unix()
	}
	return len(s.inFlight), nextRun
}

// stagger spreads first runs across the interval, deterministically per VM.
//
// A 64-bit hash, not 32-bit, and that is the whole point rather than a detail.
// interval is a time.Duration -- NANOSECONDS -- so an hour is 3.6e12 and a day
// is 8.64e13, while a 32-bit hash cannot exceed 4294967295, which is 4.29
// SECONDS. Taking that modulo any interval longer than 4.29s returns the hash
// unchanged, so a 32-bit hash here returns the same handful of sub-5-second
// offsets whether the cadence is 30 seconds or 24 hours: every entry becomes
// due within seconds of agent start, together, which is exactly what the doc
// comment on due() says this exists to prevent.
//
// fnv.New64a spans 1.8e19, comfortably past any plausible interval, so the
// modulo distributes across the whole cadence and the bias is one part in
// millions. Still deterministic per VM, so a given VM keeps its slot across
// restarts -- and changing the hash function reshuffles every VM's slot once,
// which is a one-off redistribution rather than a behaviour change.
func stagger(vm string, interval time.Duration) time.Duration {
	h := fnv.New64a()
	_, _ = h.Write([]byte(vm))
	if interval <= 0 {
		return 0
	}
	return time.Duration(h.Sum64() % uint64(interval))
}

// markRunning claims an entry and sets its next slot.
//
// The next slot is now+interval, NOT previous+interval. That is what
// implements "skip missed slots, at most one catch-up": an agent that was
// down for three hours runs each entry once when it comes back, then
// resumes its normal cadence, instead of firing every interval it missed in
// a burst against a target host that serves many pairs.
func (s *Scheduler) markRunning(entry ScheduleEntry, now time.Time) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.inFlight[entry.VM] = true
	s.nextRun[entry.VM] = now.Add(time.Duration(entry.IntervalSeconds) * time.Second)
}

// deferEntry pushes a broken entry to its next slot without running it, so
// a misconfiguration produces one log line per interval rather than one per
// tick.
func (s *Scheduler) deferEntry(entry ScheduleEntry, now time.Time) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.nextRun[entry.VM] = now.Add(time.Duration(entry.IntervalSeconds) * time.Second)
}

// admit applies both concurrency limits, taking a slot if it succeeds.
// effectiveMaxConcurrent resolves how many syncs may run at once here.
//
// Three inputs, and the order between them is the point:
//
//   - fromConfig is what the schedule asks for (the UI's estate-wide
//     setting, or max_concurrent_syncs in a standalone file). Zero means it
//     expressed no opinion.
//   - hostLimit is -max-concurrent-syncs on this agent. It is a CEILING,
//     never a floor: it can only lower the number, never raise it. How much
//     concurrent I/O a hypervisor can absorb is a property of that machine
//     -- its disks, its NICs, what else it is running -- and the host is the
//     only party that knows it. A UI must be able to ask for less than the
//     host allows, and must never be able to ask for more.
//   - hardMaxConcurrent clamps everything, because the UI is a separately
//     versioned program whose answers are input to validate rather than
//     trusted state.
func effectiveMaxConcurrent(fromConfig, hostLimit int) int {
	max := fromConfig
	if max <= 0 {
		max = defaultMaxConcurrent
	}
	if max > hardMaxConcurrent {
		max = hardMaxConcurrent
	}
	if hostLimit > 0 && max > hostLimit {
		max = hostLimit
	}
	return max
}

func (s *Scheduler) admit(host *agentConfig, vm, targetHost string, cfg UIConfig) bool {
	max := effectiveMaxConcurrent(cfg.MaxConcurrentSyncs, host.MaxConcurrentSyncs)

	s.mu.Lock()
	defer s.mu.Unlock()
	if len(s.inFlight) >= max {
		s.metrics.skip(skipHostConcurrency)
		return false
	}
	// Replication slots are the limit only the UI can compute: this agent
	// cannot see that other hosts are also writing to targetHost. Counted
	// here per agent, so the UI's number is what EACH agent may use, not an
	// estate-wide total.
	if slots, ok := cfg.TargetReplicationSlots[targetHost]; ok && slots > 0 {
		if s.hostLoad[targetHost] >= slots {
			s.metrics.skip(skipTargetSlots)
			return false
		}
	}
	s.hostLoad[targetHost]++
	return true
}

func (s *Scheduler) release(vm, targetHost string) {
	s.mu.Lock()
	defer s.mu.Unlock()
	delete(s.inFlight, vm)
	if s.hostLoad[targetHost] > 0 {
		s.hostLoad[targetHost]--
	}
	if s.hostLoad[targetHost] == 0 {
		delete(s.hostLoad, targetHost)
	}
}

// syncPlan is a resolved entry: the request plus the target host it was
// resolved to, which the concurrency accounting needs separately.
type syncPlan struct {
	SyncRequest
	targetHost string
}

// buildRequest resolves an entry into a runnable request.
//
// The target comes from the VM's own replica_targets metadata, read from
// local libvirt -- not from the UI. A domain name supplied over the network
// would be a parameter needing validation; one read from local state is not
// attacker-controlled at all.
func (s *Scheduler) buildRequest(cfg *agentConfig, entry ScheduleEntry) (syncPlan, error) {
	return buildSyncRequest(*cfg, entry)
}

// buildSyncRequest is buildRequest's body, as a free function.
//
// Split out because the operations loop needs it too: a reinit operation is a
// full sync, so it needs this pair's entire transport configuration, and
// building that a second way would let a reinit drift from the scheduled sync
// it is supposed to be a one-off variant of. Nothing here ever needed the
// Scheduler -- only its agentConfig.
func buildSyncRequest(cfg agentConfig, entry ScheduleEntry) (syncPlan, error) {
	mgr, err := libvirtsync.Connect(cfg.LibvirtURI)
	if err != nil {
		return syncPlan{}, fmt.Errorf("connect to %s: %w", cfg.LibvirtURI, err)
	}
	defer mgr.Close()

	domains, err := inventory.Scan(mgr)
	if err != nil {
		return syncPlan{}, err
	}
	var dom inventory.Domain
	found := false
	for _, d := range domains {
		if d.Name == entry.VM {
			dom, found = d, true
			break
		}
	}
	if !found {
		return syncPlan{}, fmt.Errorf("no domain named %q on this host", entry.VM)
	}
	// Before anything else about the domain is judged: an excluded VM is
	// not a misconfigured one, and must not be reported as missing targets
	// or anything else that reads as a fault.
	//
	// exclude=full never reaches here -- inventory.Scan drops it, so the
	// lookup above fails with "no domain named ..." instead. This is the
	// report-only gate, and the per-launch read is what makes it take
	// effect within one interval of an operator setting the field, with no
	// agent restart and no extra libvirt traffic on the ticks where
	// nothing is due.
	// Wrapped in the sentinel, not a bare error, so launchDue can tell this
	// apart from a fault. Returned plain it was logged at ERROR and counted
	// as no_target once per interval -- which is exactly the fault-shaped
	// output the paragraph above says it must not produce.
	if ex := libvirtsync.Excluded(dom.Exclude); ex.ReportOnly {
		return syncPlan{}, fmt.Errorf("%w: %s", libvirtsync.ErrExcludeRefusesSync, libvirtsync.ExcludeRefusal(entry.VM, ex))
	}
	if len(dom.ReplicaTargets) == 0 {
		return syncPlan{}, fmt.Errorf("domain %q records no replica_targets, so there is nothing to sync it to -- run one sync by hand first, or check that this host is really its source", entry.VM)
	}

	ref, err := pickTarget(dom.ReplicaTargets, entry.TargetHost)
	if err != nil {
		return syncPlan{}, fmt.Errorf("domain %q: %w", entry.VM, err)
	}
	host, targetDomain := splitReplicaRef(ref)
	if host == "" || targetDomain == "" {
		return syncPlan{}, fmt.Errorf("domain %q: replica target %q is not in host:domain form", entry.VM, ref)
	}

	plan := syncPlan{targetHost: host}
	plan.SourceURI = cfg.LibvirtURI
	plan.LocalHostName = cfg.Hostname
	plan.SourceDomain = entry.VM
	plan.TargetURI = fmt.Sprintf(cfg.TargetURIPattern, host)
	plan.TargetDomain = targetDomain
	plan.Profile = entry.Profile
	plan.IgnoreDisks = entry.IgnoreDisks
	plan.DropDisks = entry.DropDisks
	plan.SSHUser = cfg.SSHUser
	plan.SSHKey = cfg.SSHKey
	plan.SSHPort = cfg.SSHPort
	plan.SSHKnownHosts = cfg.SSHKnownHosts
	plan.BridgeHelperPath = cfg.BridgeHelperPath
	plan.TargetRuntimeDir = cfg.TargetRuntimeDir
	if cfg.PrometheusDir != "" {
		plan.PrometheusTextfile = filepath.Join(cfg.PrometheusDir, "vmsync_"+entry.VM+".prom")
	}
	return plan, nil
}

// pickTarget chooses among a source's replica targets.
//
// Refuses to guess when a source fans out to several targets and the entry
// does not say which: silently picking one would mean an operator's
// schedule quietly syncs a different pair than they think.
func pickTarget(targets []string, want string) (string, error) {
	if want == "" {
		if len(targets) == 1 {
			return targets[0], nil
		}
		sorted := append([]string(nil), targets...)
		sort.Strings(sorted)
		return "", fmt.Errorf("replicates to %d targets (%s) but the schedule entry does not say which -- set a target host on it", len(targets), strings.Join(sorted, ", "))
	}
	for _, t := range targets {
		if h, _ := splitReplicaRef(t); strings.EqualFold(h, want) {
			return t, nil
		}
	}
	return "", fmt.Errorf("the schedule entry names target host %q, which is not among this domain's replica_targets", want)
}

func splitReplicaRef(ref string) (host, domain string) {
	i := strings.LastIndex(ref, ":")
	if i < 0 {
		return "", ""
	}
	return ref[:i], ref[i+1:]
}

// runOne executes a single sync and records its outcome.
func (s *Scheduler) runOne(ctx context.Context, cfg *agentConfig, entry ScheduleEntry, plan syncPlan) {
	// Minted BEFORE the argv is built, because it goes INTO the argv: vmsync
	// stamps it on the run lock, which is what lets a later agent match a
	// still-running process back to the launch record below rather than
	// knowing only that something holds that lock.
	runID := newRunID()
	plan.RunID = runID
	plan.ResultJSON = runResultPath(cfg.StateDir, runID)
	args := plan.CommandArgs()
	started := time.Now()

	trace.Info("starting scheduled sync", "vm", entry.VM, "target", plan.targetHost, "interval_s", entry.IntervalSeconds)
	trace.Debug("sync command", "vm", entry.VM, "binary", cfg.VmsyncPath, "args", strings.Join(args, " "))

	// exec.CommandContext, not a shell: args is an argv, so nothing here is
	// ever parsed for metacharacters. Cancelling ctx sends SIGKILL by
	// default, which would rob vmsync of its cleanup -- so Cancel is
	// overridden to send SIGTERM and WaitDelay gives it time to unwind
	// before the kill lands.
	cmd := exec.CommandContext(ctx, cfg.VmsyncPath, args...)
	cmd.Cancel = func() error { return cmd.Process.Signal(syscall.SIGTERM) }
	cmd.WaitDelay = 60 * time.Second

	// Recorded BEFORE the process exists, and the launch does not happen if it
	// cannot be. Everything except the pid is already known, and the pid
	// belongs on the exit record.
	//
	// Appending afterwards would be worse than useless: it would put a
	// durable write with an fsync between fork and Wait, and if that fsync
	// blocked (NFS, a wedged device) cmd.Wait() would never be reached --
	// cmd.Cancel and WaitDelay are enforced INSIDE Wait, so neither would
	// engage, the deferred release would never run, and the agent would wedge
	// with an orphaned child.
	//
	// runID was minted at the top of this function and is already in the argv
	// above, so the lock vmsync takes and this record carry the same id.
	if err := cfg.runLog.Append(runLogRecord{
		Event: runEventLaunch, RunID: runID, Origin: runOriginScheduled,
		VM: entry.VM, TargetHost: plan.targetHost,
		Binary: cfg.VmsyncPath, Args: redactArgs(args),
	}); err != nil {
		// Not deferred: nextRun is left in the past so this retries on the
		// next tick, the moment the disk frees. Deferring would add an
		// interval of outage to a condition that may clear in seconds.
		trace.Error("not starting a scheduled sync: its launch could not be recorded, and an unrecorded vmsync is a process nothing can account for",
			"vm", entry.VM, "target", plan.targetHost, "error", err)
		s.metrics.skip(skipRunLogUnwritable)
		return
	}

	s.metrics.runStarted(entry.VM, started)

	var out bytes.Buffer
	cmd.Stdout = &out
	cmd.Stderr = &out

	err := cmd.Run()
	finished := time.Now()

	res := SyncResult{
		VM:             entry.VM,
		TargetHost:     plan.targetHost,
		StartedAtUnix:  started.Unix(),
		FinishedAtUnix: finished.Unix(),
		DurationSecs:   int64(finished.Sub(started).Seconds()),
		LogTail:        tail(out.String(), logTailBytes),
		RunID:          runID,
	}
	// This process started the child and waited for it, so the status IS
	// observed here -- the pointer exists for the adopted case, where it is
	// not, and for older results decoded from a report.
	code := cmd.ProcessState.ExitCode()
	res.ExitCode = &code

	// What the exit code could not carry. Read after Wait so the file is
	// complete: vmsync writes it on its way out, including from its signal
	// handler, and reading earlier could catch a run that had not degraded
	// yet.
	//
	// Removed either way. These accumulate one per run, and a directory
	// filling with them on a busy host is a second failure caused by the
	// mechanism for reporting the first.
	// Hoisted out of the block below because the verify-window
	// accounting at the end of this function needs it. False unless the
	// run said otherwise in a file this run actually wrote.
	verificationRan := false
	if plan.ResultJSON != "" {
		rr, rerr := runresult.Read(plan.ResultJSON)
		_ = os.Remove(plan.ResultJSON)
		switch v := classifyRunResult(rr, rerr, runID); v.kind {
		case resultUnreadable:
			// Something wrote a file that will not parse. Not fatal to the
			// run -- it has already happened -- but say so, because the
			// silent alternative is believing a degraded run was clean.
			trace.Error("a sync left a result file that could not be read, so any degradation it reported is lost",
				"vm", entry.VM, "run_id", runID, "error", rerr)
		case resultStale:
			// A leftover from some earlier run under a reused name. Ignoring
			// it is right: attributing another run's frozen guest to this one
			// sends an operator to the wrong VM.
			trace.Warning("ignoring a stale sync result file left by a different run",
				"vm", entry.VM, "run_id", runID, "found_run_id", rr.RunID)
		case resultDegraded:
			res.Degraded = true
			res.DegradedReason = v.reason
			// Logged at ERROR on this host too, not only shipped to the UI.
			// A standalone agent has no UI to ship to, and a frozen guest is
			// not something to find out about on somebody's next dashboard
			// visit.
			trace.Error("a scheduled sync succeeded but left something that needs a person",
				"vm", entry.VM, "target", plan.targetHost, "run_id", runID,
				"fsfreeze_failed", rr.FSFreezeFailed, "fsthaw_failed", rr.FSThawFailed, "fsthaw_timed_out", rr.FSThawTimedOut,
				"action", v.reason)
			verificationRan = rr.VerificationRan
		default:
			// resultClean. The file is this run's and parsed, so what it
			// says about the verification is usable -- which is the only
			// reason this case exists rather than being absorbed into the
			// switch's absence.
			verificationRan = rr.VerificationRan
		}
	}

	// Exit 75 is vmsync saying it stood down without touching anything,
	// because another vmsync already holds this domain's lock or another tool
	// runs a job on the source (util.ExitBusy, and see its comment for why a
	// sync reports it at all).
	//
	// Neither a success nor a failure, and recording it as either is wrong in
	// a way that matters. As a success -- which it was, while the engine
	// exited 0 -- an agent restarted during a long sync reported a phantom
	// healthy run every interval for as long as the real one lasted. As a
	// failure it would drive -reinit-after-failures toward discarding a
	// replica because its own previous run was still going.
	//
	// It is also not a result worth shipping: it says nothing about the pair,
	// and 50 of them would push real outcomes off the report's ring
	// (resultsKept). Counted and journalled, not recorded.
	// The exit record closes the pair opened above. Best-effort, unlike the
	// launch: the process has already run, so refusing anything now would
	// change nothing that has not already happened, and losing this record
	// leaves an open run the log itself reports rather than a silent gap.
	outcome := outcomeSuccess
	switch {
	case code == util.ExitBusy:
		outcome = outcomeBusy
	case err != nil:
		outcome = outcomeFailure
	}
	res.Outcome = outcome
	exitRec := runLogRecord{
		Event: runEventExit, RunID: runID, VM: entry.VM,
		ExitCode: &code, DurationS: res.DurationSecs, Outcome: outcome,
	}
	if cmd.Process != nil {
		exitRec.PID = cmd.Process.Pid
	}
	if outcome != "success" {
		exitRec.LogTail = res.LogTail
	}
	if lerr := cfg.runLog.Append(exitRec); lerr != nil {
		trace.Error("could not record how a sync ended; it will show as an open run until this is cleaned up",
			"vm", entry.VM, "run_id", runID, "error", lerr)
	}

	if code == util.ExitBusy {
		trace.Info("a scheduled sync stood down: another vmsync is working on this domain, or another tool runs a job on it, and nothing was changed",
			"vm", entry.VM, "target", plan.targetHost)
		s.metrics.runBusy()
		s.releaseVerifyOccurrence(entry, plan, verificationRan)
		return
	}

	if err != nil {
		res.Error = err.Error()
		s.releaseVerifyOccurrence(entry, plan, verificationRan)
		trace.Error("scheduled sync failed", "vm", entry.VM, "target", plan.targetHost,
			"exit_code", code, "duration_s", res.DurationSecs, "error", err)
		// vmsync's own output goes to the host's log too, not only into the
		// report. "exit status 1" on its own says nothing about what went
		// wrong, and the journal on this host is where anyone looks first --
		// before the UI, and in standalone mode instead of it, since there
		// is no report for the tail to travel in and it would otherwise be
		// captured into a buffer and dropped on the floor.
		if out := strings.TrimSpace(res.LogTail); out != "" {
			trace.Error("scheduled sync output", "vm", entry.VM, "output", out)
		}
	} else {
		trace.Info("scheduled sync finished", "vm", entry.VM, "target", plan.targetHost, "duration_s", res.DurationSecs)
	}
	s.metrics.runFinished(err == nil)
	s.record(res)
}

// tail returns the last n bytes, cut at a line boundary so the result is
// readable rather than starting mid-word.
func tail(s string, n int) string {
	if len(s) <= n {
		return s
	}
	s = s[len(s)-n:]
	if i := strings.IndexByte(s, '\n'); i >= 0 && i+1 < len(s) {
		s = s[i+1:]
	}
	return s
}

// What a run's result file turned out to mean.
const (
	resultClean      = "clean"
	resultDegraded   = "degraded"
	resultStale      = "stale"
	resultUnreadable = "unreadable"
)

type resultVerdict struct {
	kind   string
	reason string
}

// classifyRunResult decides what a result file says about the run that just
// finished, separately from what to log about it.
//
// The ordering is the substance, and it is deliberately NOT "degraded first":
//
//   - An unreadable file outranks everything. It might have said the guest is
//     frozen; nobody can know. Treating it as clean is the one answer that is
//     certainly wrong.
//   - A file whose RunID is somebody else's outranks its contents. A crash can
//     leave one behind, and blaming this run for another's frozen guest sends
//     an operator to the wrong VM -- worse than saying nothing, because it is
//     confidently wrong.
//   - An EMPTY RunID is accepted, not treated as stale. vmsync writes whatever
//     -run-id it was given, and a hand-run vmsync is given none; refusing
//     those would silently drop the degradation report from every run an
//     operator started themselves.
func classifyRunResult(rr runresult.Result, err error, runID string) resultVerdict {
	switch {
	case err != nil:
		return resultVerdict{kind: resultUnreadable}
	case rr.RunID != "" && rr.RunID != runID:
		return resultVerdict{kind: resultStale}
	case rr.Degraded():
		return resultVerdict{kind: resultDegraded, reason: rr.Reason()}
	}
	return resultVerdict{kind: resultClean}
}

// runResultPath is where one run leaves its degradations for this agent.
//
// Named after the RUN, not the VM, for two reasons. Two runs of the same
// domain -- this one and an overlapping leftover -- can never read each
// other's file; and an ADOPTED run's path is recoverable, because the run
// lock carries the run id even though the process was started by a previous
// instance of this agent. Without that, a restart during a sync would lose
// the report from precisely the runs most likely to have one.
func runResultPath(stateDir, runID string) string {
	if stateDir == "" || runID == "" {
		return ""
	}
	return filepath.Join(stateDir, runResultDir, "run-"+runID+".json")
}

// runResultDir holds them. Its own subdirectory so a sweep of leftovers
// cannot touch anything else in the state dir.
const runResultDir = "results"

// EffectiveScheduleEntry is one VM's schedule AS THE AGENT RESOLVED IT, for
// the console to display.
//
// The console must not work this out for itself, and that is the whole point.
// Templates resolve in the agent -- a standalone agent has no control plane at
// all, so a UI-side resolver would make them unavailable in exactly the
// deployment that benefits most (see resolveEntry). The consequence is that
// the console cannot predict what an agent will do; it has to be told. This is
// the telling.
//
// It is a report of OBSERVED state, not a second copy of the configuration:
// what is in here is what the scheduler will actually act on, including
// entries no operator ever wrote.
type EffectiveScheduleEntry struct {
	VM string `json:"vm"`
	// Template is the template this entry inherited from, resolved -- so an
	// entry naming none reads "default" here rather than empty.
	Template string `json:"template,omitempty"`
	// Synthesised is an entry the agent invented from the default template
	// because the VM had none of its own. Distinguished because "somebody
	// configured this" and "the default swept it up" are different facts, and
	// an operator looking for why a VM is being synced needs to tell them
	// apart.
	Synthesised     bool `json:"synthesised,omitempty"`
	Enabled         bool `json:"enabled"`
	IntervalSeconds int  `json:"interval_seconds,omitempty"`

	VerifyMode            string `json:"verify_mode,omitempty"`
	VerifyIntervalSeconds int    `json:"verify_interval_seconds,omitempty"`
	VerifyDays            string `json:"verify_days,omitempty"`
	VerifyWindow          string `json:"verify_window,omitempty"`
	// NextVerifyUnix is when the verify window next opens, in the AGENT's own
	// clock, or 0 when there is no calendar or none falls within the horizon.
	//
	// Computed here rather than in the console for the same reason the rest of
	// this struct exists: the answer depends on the host's timezone, which the
	// console does not know.
	NextVerifyUnix int64 `json:"next_verify_unix,omitempty"`
	// VerifyWindowOpen says the window is open right now. Not derivable from
	// NextVerifyUnix alone, which reports an already-open occurrence's start.
	VerifyWindowOpen bool `json:"verify_window_open,omitempty"`
	// CalendarError is why a calendar could not be parsed, when it could not.
	// Reported rather than silently omitted: an entry whose calendar does not
	// parse never verifies, and that has to be visible somewhere an operator
	// looks.
	CalendarError string `json:"calendar_error,omitempty"`
}

// EffectiveSchedule resolves what this agent will actually act on.
//
// Built from the same inputs and the same function the scheduler uses, so the
// report cannot drift from behaviour: if this said something the scheduler
// disagreed with, the report would be worse than none.
func (s *Scheduler) EffectiveSchedule(cfg *agentConfig, cached UIConfig, now time.Time) []EffectiveScheduleEntry {
	explicit := make(map[string]bool, len(cached.Schedule))
	for _, e := range cached.Schedule {
		explicit[e.VM] = true
	}

	resolved := ResolveSchedule(cached.Schedule, cached.Templates, s.syncableVMs(cfg, now))
	// EXPLICIT ENTRIES TOO, which syncableVMs cannot cover: it filters only
	// the half a default template synthesises, so a VM the control plane
	// names outright went into this list however excluded it was. This is
	// the field the console renders as "what will run", and an excluded VM
	// in it is a promise refused every interval -- which reads as a fault
	// rather than as somebody's decision.
	//
	// Dropped rather than shown disabled: the same report already carries
	// the domain with status=excluded and the field itself, so the VM is
	// visible and explained. What it must not be is scheduled.
	excluded := s.excludedVMs(cfg, now)
	out := make([]EffectiveScheduleEntry, 0, len(resolved))
	for _, e := range resolved {
		if excluded[e.VM] {
			continue
		}
		row := EffectiveScheduleEntry{
			VM:                    e.VM,
			Template:              templateNameOf(e),
			Synthesised:           !explicit[e.VM],
			Enabled:               e.Enabled,
			IntervalSeconds:       e.IntervalSeconds,
			VerifyMode:            e.Profile.Verify,
			VerifyIntervalSeconds: e.VerifyIntervalSeconds,
			VerifyDays:            e.VerifyDays,
			VerifyWindow:          e.VerifyWindow,
		}
		if e.VerifyDays != "" || e.VerifyWindow != "" {
			sched, err := schedcal.Parse(e.VerifyDays, e.VerifyWindow)
			if err != nil {
				row.CalendarError = err.Error()
			} else {
				if _, open := sched.OccurrenceStart(now); open {
					row.VerifyWindowOpen = true
				}
				if next, ok := sched.NextOccurrence(now); ok {
					row.NextVerifyUnix = next.Unix()
				}
			}
		}
		out = append(out, row)
	}
	return out
}
