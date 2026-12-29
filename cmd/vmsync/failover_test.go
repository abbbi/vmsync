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
	"reflect"
	"strings"
	"testing"

	"vmsync/pkg/failover"
	"vmsync/pkg/libvirtsync"
	"vmsync/pkg/restorepoint"
)

// promoteTestNowUnix is the promoting host's clock for these tests, fixed so
// the data-loss arithmetic is repeatable.
const promoteTestNowUnix int64 = 1700000000

// promotableState is a replica with nothing wrong with it: a sync has
// completed, the source is recorded, the disks are where they should be.
// Each test spoils exactly one thing about it, so that whatever refusal
// follows can only have come from the thing that was spoiled.
func promotableState() libvirtsync.FailoverState {
	return libvirtsync.FailoverState{
		Exists:           true,
		Role:             libvirtsync.RoleTarget,
		LastCheckpoint:   "vmsync-cpt-000012",
		LastSyncUnix:     promoteTestNowUnix - 300,
		CheckpointAtUnix: promoteTestNowUnix - 360,
		ReplicaSource:    "prod01:web01",
	}
}

// The wiring, and only the wiring: a verify failure recorded on the domain
// has to reach the decision that refuses it.
//
// This test exists because that link was missing and nothing noticed. The
// rule lives in pkg/failover and was tested there against a TargetState
// built by hand, so the gate passed its own tests while no promotion ever
// carried the field to it: a replica a -verify run had proven did not match
// its source was promoted silently, without -force-promote being asked for.
// Which is why the real AssessPromote is called here rather than the rule
// being restated -- restating it would pass just as happily with the field
// dropped again, which is the one thing this must not do.
func TestPromoteCarriesAVerifyFailureIntoTheDecision(t *testing.T) {
	opts := func(force bool) failover.PromoteOptions {
		return failover.PromoteOptions{
			Mode:    failover.ModePlanned,
			Start:   true,
			Force:   force,
			NowUnix: promoteTestNowUnix,
		}
	}

	// The control, and it is not a formality: without it, a fixture broken
	// in some unrelated way would refuse every promotion and the refusal
	// below would prove nothing at all.
	t.Run("a replica with no finding against it promotes", func(t *testing.T) {
		plan, err := failover.AssessPromote(promoteTargetState(promotableState(), true, false), opts(false))
		if err != nil {
			t.Fatalf("a healthy replica was refused: %v", err)
		}
		if !plan.WriteMetadata {
			t.Error("a healthy replica produced no promotion record")
		}
	})

	t.Run("the field reaches the decision input", func(t *testing.T) {
		st := promotableState()
		st.VerifyState = libvirtsync.VerifyStateFailed
		st.VerifyFailedAt = promoteTestNowUnix - 3600

		tgt := promoteTargetState(st, true, false)
		if tgt.VerifyState != libvirtsync.VerifyStateFailed {
			t.Errorf("verify_state = %q, want %q -- the promotion path is not passing the finding to the gate that refuses it",
				tgt.VerifyState, libvirtsync.VerifyStateFailed)
		}
		if tgt.VerifyFailedAt != promoteTestNowUnix-3600 {
			t.Errorf("verify_failed_at = %d, want %d -- an operator cannot tell a finding from this morning from one from March without it",
				tgt.VerifyFailedAt, promoteTestNowUnix-3600)
		}
	})

	t.Run("it is refused without the override", func(t *testing.T) {
		st := promotableState()
		st.VerifyState = libvirtsync.VerifyStateFailed
		st.VerifyFailedAt = promoteTestNowUnix - 3600

		_, err := failover.AssessPromote(promoteTargetState(st, true, false), opts(false))
		if err == nil {
			t.Fatal("a replica carrying a recorded verification failure was promoted without the override")
		}
		// The message has to say the replica is WRONG rather than merely
		// behind, or the operator reads it as another way of saying the
		// sync is lagging and forces past it without thinking.
		if !strings.Contains(err.Error(), "differing from its source") {
			t.Errorf("refusal = %q, want it to say the contents differ from the source", err)
		}
	})

	t.Run("the override still gets through, and says what it overrode", func(t *testing.T) {
		st := promotableState()
		st.VerifyState = libvirtsync.VerifyStateFailed
		st.VerifyFailedAt = promoteTestNowUnix - 3600

		plan, err := failover.AssessPromote(promoteTargetState(st, true, false), opts(true))
		if err != nil {
			t.Fatalf("the override was refused: %v -- during a real outage an operator may knowingly choose a questionable copy over nothing", err)
		}
		if !plan.WriteMetadata {
			t.Error("a forced promotion produced no promotion record")
		}
		if plan.DataLoss.Known {
			t.Error("a forced promotion reported a known data-loss window; a replica that does not match its source cannot have one measured from its metadata")
		}
		if len(plan.Notes) == 0 {
			t.Fatal("a forced promotion past a verification failure said nothing about what it overrode")
		}
		if !strings.Contains(strings.Join(plan.Notes, "; "), "differing from its source") {
			t.Errorf("notes = %v, want the verification failure named among what was overridden", plan.Notes)
		}
	})

	t.Run("a finding with no date still refuses", func(t *testing.T) {
		// The two fields are written by one metadata call, but a record
		// from an older vmsync -- or one whose date will not parse -- has
		// only the verdict. Presence is the state, so this must refuse
		// exactly as above; the missing date changes only the wording.
		st := promotableState()
		st.VerifyState = libvirtsync.VerifyStateFailed

		_, err := failover.AssessPromote(promoteTargetState(st, true, false), opts(false))
		if err == nil {
			t.Fatal("a verification failure with no recorded date was waved through")
		}
		if !strings.Contains(err.Error(), "unrecorded time") {
			t.Errorf("refusal = %q, want it to admit the time is unknown rather than inventing one", err)
		}
	})
}

// Every other field the promotion decision reads must arrive too.
//
// The verify fields are the ones that were missing, but the failure was of
// the mapping as a whole -- an unchecked struct literal between two packages
// -- so the whole mapping is pinned rather than the field of the day.
func TestPromoteTargetStateMapsEveryField(t *testing.T) {
	st := libvirtsync.FailoverState{
		Exists:              true,
		Role:                libvirtsync.RoleTarget,
		Active:              true,
		LastCheckpoint:      "vmsync-cpt-000012",
		LastSyncUnix:        promoteTestNowUnix - 300,
		CheckpointAtUnix:    promoteTestNowUnix - 360,
		ReplicaSource:       "prod01:web01",
		FailureCount:        2,
		SourceStoppedAtSync: true,
		RestoredFrom:        "1756041600-vmsync-cpt-000042",
		VerifyState:         libvirtsync.VerifyStateFailed,
		VerifyFailedAt:      promoteTestNowUnix - 3600,
		ReplicaIncomplete:   "verb=reinit,at=1700000100,action=9f3c1a2b4d5e6f70,host=prod01,aside=1700000100",
		ReplicaCommitting:   "vda,vdb",
	}

	got := promoteTargetState(st, true, true)
	want := failover.TargetState{
		Role:                libvirtsync.RoleTarget,
		LastCheckpoint:      "vmsync-cpt-000012",
		LastSyncUnix:        promoteTestNowUnix - 300,
		CheckpointAtUnix:    promoteTestNowUnix - 360,
		ReplicaSource:       "prod01:web01",
		FailureCount:        2,
		DisksPresent:        true,
		OverlayPresent:      true,
		Active:              true,
		SourceStoppedAtSync: true,
		RestoredFrom:        "1756041600-vmsync-cpt-000042",
		VerifyState:         libvirtsync.VerifyStateFailed,
		VerifyFailedAt:      promoteTestNowUnix - 3600,
		ReplicaIncomplete:   "verb=reinit,at=1700000100,action=9f3c1a2b4d5e6f70,host=prod01,aside=1700000100",
		ReplicaCommitting:   "vda,vdb",
		// SyncInFlight stays false whatever was observed: the promotion
		// path holds this target's run lock, which a sync could not have
		// let it take.
		SyncInFlight: false,
	}
	if got != want {
		t.Errorf("promoteTargetState() =\n%+v\nwant\n%+v", got, want)
	}

	// The comparison above catches a field being taken OUT of the mapping.
	// It cannot catch one being put into failover.TargetState and never
	// added here, because an unmapped field is the zero value on both sides
	// and compares equal -- and that is not a hypothetical oversight, it is
	// precisely how the verify verdict came to be consumed by the promotion
	// gate and never carried to it.
	//
	// So the fixture above deliberately gives every field a non-zero value,
	// and this walk insists on finding one. A field added to
	// failover.TargetState without a line in promoteTargetState arrives here
	// as its zero value and fails, naming itself.
	//
	// SyncInFlight is the one exemption, and it is exempt because false IS
	// its mapped value rather than an omission: the promotion path holds
	// this target's run lock, so no sync can be writing it.
	v := reflect.ValueOf(got)
	for i := 0; i < v.NumField(); i++ {
		name := v.Type().Field(i).Name
		if name == "SyncInFlight" {
			continue
		}
		if v.Field(i).IsZero() {
			t.Errorf("failover.TargetState.%s came back zero: promoteTargetState does not map it, so the promotion gate never sees it", name)
		}
	}
}

// The wiring for the record an interrupted full copy leaves behind, tested
// the same way the verify verdict is and for the same reason: the rule lives
// in pkg/failover and passes its own tests against a TargetState built by
// hand, so a mapping that drops the field leaves the gate intact and dead.
//
// That is CI-02 exactly. -reinit renames the good replica disks aside and
// writes new bases directly while the target domain keeps its OLD metadata,
// so a run that dies in between leaves last_checkpoint, last_sync_timestamp,
// replica_source and failure_count all describing the replica that copy
// replaced. Every evidence check reads clean, and -promote accepts a
// half-written disk while reporting a normal data-loss window.
func TestPromoteCarriesAnInterruptedFullCopyIntoTheDecision(t *testing.T) {
	const armed = "verb=reinit,at=1700000100,action=9f3c1a2b4d5e6f70,host=prod01,aside=1700000100"

	opts := func(force bool) failover.PromoteOptions {
		return failover.PromoteOptions{
			Mode:    failover.ModePlanned,
			Start:   true,
			Force:   force,
			NowUnix: promoteTestNowUnix,
		}
	}

	t.Run("the field reaches the decision input", func(t *testing.T) {
		st := promotableState()
		st.ReplicaIncomplete = armed
		if got := promoteTargetState(st, true, false).ReplicaIncomplete; got != armed {
			t.Errorf("replica_incomplete = %q, want %q -- the promotion path is not passing the record to the gate that refuses it", got, armed)
		}
	})

	t.Run("it is refused without the override", func(t *testing.T) {
		st := promotableState()
		st.ReplicaIncomplete = armed

		_, err := failover.AssessPromote(promoteTargetState(st, true, false), opts(false))
		if err == nil {
			t.Fatal("a replica a full copy was part-way through rewriting was promoted with no override: this is CI-02")
		}
		// The suffix is the whole recovery: the complete replica is in those
		// files and nothing else on this host records their names.
		if !strings.Contains(err.Error(), replacedDiskSuffix+"1700000100") {
			t.Errorf("refusal = %q, want it to name the aside files the complete copy is in", err)
		}
	})

	t.Run("the override still gets through, with no window", func(t *testing.T) {
		st := promotableState()
		st.ReplicaIncomplete = armed

		plan, err := failover.AssessPromote(promoteTargetState(st, true, false), opts(true))
		if err != nil {
			t.Fatalf("the override was refused: %v -- during a real outage an operator may knowingly boot a half-written copy rather than nothing", err)
		}
		if !plan.WriteMetadata {
			t.Error("a forced promotion produced no promotion record")
		}
		if plan.DataLoss.Known {
			t.Errorf("a forced promotion reported a data-loss window of %s; the metadata that figure is measured from describes the replica the interrupted copy replaced", plan.DataLoss)
		}
	})
}

// The same wiring for the record a commit leaves before it starts.
//
// The state under test has no delta file beside the disks: it is what remains
// after a commit stopped part-way and a later sync failed, since that sync
// replaces the file with its own and then removes it. Every other piece of
// evidence reads clean, and the record is the only thing that still says a
// base holds a mix of two points in time.
func TestPromoteCarriesAnInterruptedCommitIntoTheDecision(t *testing.T) {
	const named = "vda,vdb"

	opts := func(force bool) failover.PromoteOptions {
		return failover.PromoteOptions{
			Mode:    failover.ModePlanned,
			Start:   true,
			Force:   force,
			NowUnix: promoteTestNowUnix,
		}
	}

	st := promotableState()
	if _, err := failover.AssessPromote(promoteTargetState(st, true, false), opts(false)); err != nil {
		t.Fatalf("the control was refused: %v", err)
	}
	st.ReplicaCommitting = named

	if got := promoteTargetState(st, true, false).ReplicaCommitting; got != named {
		t.Fatalf("replica_committing = %q, want %q -- the promotion path is not passing the record to the gate that refuses it", got, named)
	}
	_, err := failover.AssessPromote(promoteTargetState(st, true, false), opts(false))
	if err == nil {
		t.Fatal("a replica whose commit was never recorded as ended was promoted with no override, and with no delta file left to give it away")
	}
	if !strings.Contains(err.Error(), libvirtsync.MetadataFieldReplicaCommitting) || !strings.Contains(err.Error(), named) {
		t.Errorf("refusal = %q, want it to name the record and the disks", err)
	}
	if _, err := failover.AssessPromote(promoteTargetState(st, true, false), opts(true)); err != nil {
		t.Errorf("the override was refused: %v", err)
	}
}

// The aside suffix is spelled in three packages that cannot import each other
// -- a library cannot import a main package at all -- and each copy is only
// useful if the name it uses is the name the files really have.
//
// The third copy is the sharpest of the three, and it is why this test is worth
// more than it looks. cmd/vmsync CREATES the files, pkg/failover NAMES them in a
// refusal, and pkg/restorepoint builds the command that DELETES them. A drift
// between the first and the second sends an operator hunting for files that do
// not exist; a drift between the first and the third means the sweep silently
// matches nothing and the asides accumulate for ever, which is the exact defect
// the sweep was added to end -- and it would do so without one error anywhere.
func TestAsideSuffixMatchesTheOneTheRefusalNames(t *testing.T) {
	if replacedDiskSuffix != failover.ReplicaReplacedSuffix {
		t.Errorf("cmd/vmsync renames disks aside with %q but the promotion refusal tells operators to look for %q -- one of them sends people to files that do not exist",
			replacedDiskSuffix, failover.ReplicaReplacedSuffix)
	}
	if replacedDiskSuffix != restorepoint.ReplicaReplacedSuffix {
		t.Errorf("cmd/vmsync renames disks aside with %q but the reclaim sweep looks for %q -- the sweep would match nothing and the asides would accumulate for ever, with no error to show for it",
			replacedDiskSuffix, restorepoint.ReplicaReplacedSuffix)
	}
}

// Which reinit flavour ran is recorded rather than flattened to "reinit",
// because the two leave different wreckage: a plain -reinit leaves the target
// DOMAIN standing over half-written disks, while -force-clean removes the
// domain outright.
func TestReinitVerbNamesTheFlavourThatRan(t *testing.T) {
	if got := reinitVerb(syncConfig{Reinit: true}); got != libvirtsync.ReplicaIncompleteVerbReinit {
		t.Errorf("reinitVerb(plain reinit) = %q, want %q", got, libvirtsync.ReplicaIncompleteVerbReinit)
	}
	if got := reinitVerb(syncConfig{Reinit: true, ForceClean: true}); got != libvirtsync.ReplicaIncompleteVerbForceClean {
		t.Errorf("reinitVerb(-force-clean) = %q, want %q", got, libvirtsync.ReplicaIncompleteVerbForceClean)
	}
}

// A pause must never overwrite a fence, and this is the decision that stops it.
//
// The two roles look interchangeable — both mean "not replicating" — and they are
// not: only `fenced` says a PEER TOOK OVER and is serving this VM. Everything
// that recognises a fence which failed to stop its guest keys on that word: the
// agent's sweep, vmsync_agent_fenced_running, the console's alarm and
// inventory.Assess. `paused` cannot stand in for it, because a running domain
// whose replication was paused by hand is an ordinary state with one live copy.
//
// The path that made it reachable is the remedy itself. When a fence does not stop
// the guest, the advice is to shut the domain down; the console offers that button
// on exactly those rows; and shutdownAndMark records the role whether or not the
// shutdown succeeds. Against the guest that was ignoring ACPI in the first place,
// following the advice rewrote `fenced` as `paused` — and the split-brain gauge,
// the fenced-running gauge and the critical status all went quiet while both
// copies kept taking writes. The same fault, one click later, under a role nothing
// watches.
func TestAPauseNeverOverwritesAFence(t *testing.T) {
	if got := roleToRecord(libvirtsync.RolePaused, libvirtsync.RoleFenced); got != libvirtsync.RoleFenced {
		t.Errorf("roleToRecord(paused, fenced) = %q, want %q -- a failed shutdown must not erase the record that a peer took over, or the remedy for a failed fence destroys the evidence of it", got, libvirtsync.RoleFenced)
	}

	// Every other combination is untouched. Only the one downgrade is blocked;
	// an explicit -update-role does not come through here, and it is how an
	// operator says the fence is resolved.
	for _, tc := range []struct{ requested, current, want string }{
		{libvirtsync.RolePaused, "", libvirtsync.RolePaused},
		{libvirtsync.RolePaused, libvirtsync.RoleSource, libvirtsync.RolePaused},
		{libvirtsync.RolePaused, libvirtsync.RoleTarget, libvirtsync.RolePaused},
		{libvirtsync.RolePaused, libvirtsync.RolePaused, libvirtsync.RolePaused},
		{libvirtsync.RolePaused, libvirtsync.RolePromoted, libvirtsync.RolePaused},
		// A fence over a fence is still a fence, and a fence over anything else
		// is what -fence-domain is for.
		{libvirtsync.RoleFenced, libvirtsync.RoleFenced, libvirtsync.RoleFenced},
		{libvirtsync.RoleFenced, libvirtsync.RoleSource, libvirtsync.RoleFenced},
		{libvirtsync.RoleFenced, "", libvirtsync.RoleFenced},
	} {
		if got := roleToRecord(tc.requested, tc.current); got != tc.want {
			t.Errorf("roleToRecord(%q, %q) = %q, want %q", tc.requested, tc.current, got, tc.want)
		}
	}
}
