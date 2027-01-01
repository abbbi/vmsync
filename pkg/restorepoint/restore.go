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

package restorepoint

import (
	"fmt"
	"path"
	"strconv"
	"strings"
)

// Phase 2: putting a restore point back over the replica it came from.
//
// Everything here is a string builder, like the rest of remote.go, so the
// commands that run against a production replica are ordinary values a test can
// assert on.
//
// The shape of a restore is three steps per disk, and the order is the whole
// safety argument:
//
//  1. STAGE   -- reflink the restore point's copy to a sibling of the replica.
//     Costs nothing, commits nothing, and can be thrown away.
//  2. ASIDE   -- reflink the CURRENT replica to a sibling of its own, so the
//     contents about to be displaced still exist under a name.
//  3. PROMOTE -- rename the staged copy onto the replica's path.
//
// Step 3 is a single rename within one directory, so the replica path never
// stops existing and never holds a half-written file: at every instant it is
// either entirely the old contents or entirely the new ones. That is what makes
// a multi-disk restore recoverable -- a failure between disk 2 and disk 3
// leaves three intact files, two new and one old, and the asides from step 2
// are what put the first two back.
//
// See docs/design/restore-points.md.

// RestoreTempSuffix precedes the stamp on a staged restore copy.
//
// Deliberately NOT of the form <disk>_<something>: pkg/failover treats any
// sibling matching "<disk>_*" as an uncommitted incremental overlay and blocks
// promotion on it (cmd/vmsync/failover.go). A staged restore that looked like
// an overlay would make the replica unpromotable for as long as it existed --
// during exactly the incident the restore was for.
const RestoreTempSuffix = ".vmsync-restoring-"

// RestoreTempPath is where a restore stages one disk before swapping it in.
//
// A sibling of the replica, never inside DirName: ParseListing classifies
// anything it does not recognise under the restore point root as Unknown, and
// prune never deletes an Unknown entry -- so a temp file left there by an
// interrupted restore would be warned about on every sync, forever.
func RestoreTempPath(replicaPath string, stamp int64) string {
	return replicaPath + RestoreTempSuffix + strconv.FormatInt(stamp, 10)
}

// RestoreStageCommand reflinks one of a restore point's disks to tempPath,
// which the caller has already chosen with RestoreTempPath.
//
// The destination is passed in rather than derived so that the plan an operator
// reads in the assessment names the exact paths the restore then writes -- a
// second derivation here could disagree with the first, and the file it named
// would be one nobody was shown.
//
// --reflink=always, not =auto: the destination is the replica's own directory,
// which is the same filesystem the restore point lives on, so sharing extents
// is always possible here. =auto would silently fall back to a full byte copy
// of the whole image and take as long as a restore from tape.
//
// It refuses rather than overwrites an existing destination. cp -n would be the
// obvious way to say that and is the wrong one: GNU cp -n SKIPS silently and
// exits 0, so a collision would look like a successful stage and the promote
// would then rename a stranger's file onto the replica.
// It takes a pointRef, so a restore can be staged from this domain's own store
// or from a point still flat in the shared root. The legacy case is the one an
// operator reaches for after upgrading a host whose history predates the
// per-domain layout, and refusing it would destroy the recovery capability the
// history was kept for -- so it is supported, behind an explicit flag, and
// never selected by a search order. Whose point it is remains checked by the
// caller against the sidecar's Source (see checkRestoreIdentity in cmd/vmsync).
func RestoreStageCommand(p Point, disk, tempPath string) (string, error) {
	// "." and ".." survive a path.Base round trip unchanged, so the obvious
	// check alone would accept them and build a cp whose source is a directory.
	if disk == "" || disk == "." || disk == ".." || disk != path.Base(disk) {
		return "", fmt.Errorf("restore: %q is not a bare disk name", disk)
	}
	dir, err := p.dir()
	if err != nil {
		return "", err
	}
	src := path.Join(dir, disk)
	return fmt.Sprintf("if [ -e %s ]; then echo 'restore staging path already exists' >&2; exit 1; fi; cp --reflink=always -- %s %s",
		shQuote(tempPath), shQuote(src), shQuote(tempPath)), nil
}

// RestoreAsideCommand preserves the replica's CURRENT contents under aside,
// before anything displaces them.
//
// A reflink copy rather than a hard link, though a link would also be free and
// also instant. An incremental sync writes into a sibling overlay and then
// qemu-img commits it back into the base file IN PLACE, so a hard-linked aside
// would silently follow the replica forward and stop being the snapshot of
// pre-restore state it was taken to be. A reflink copy is an independent file
// that shares extents until one of them is written to, which is the property
// actually wanted.
func RestoreAsideCommand(replicaPath, asidePath string) string {
	return fmt.Sprintf("if [ -e %s ]; then echo 'restore aside path already exists' >&2; exit 1; fi; cp --reflink=always -- %s %s",
		shQuote(asidePath), shQuote(replicaPath), shQuote(asidePath))
}

// RestorePromoteCommand renames the staged copy onto the replica's path.
//
// rename(2) over an existing destination, which is atomic: a reader either sees
// the whole old file or the whole new one, and the path is never absent. The
// displaced inode is already preserved by RestoreAsideCommand, so nothing is
// lost by letting the rename replace it.
func RestorePromoteCommand(tempPath, replicaPath string) string {
	return "mv -- " + shQuote(tempPath) + " " + shQuote(replicaPath)
}

// RestoreUndoCommand puts a displaced replica back, for a multi-disk restore
// that failed part-way.
//
// A copy, not a rename: the aside is what the operator keeps afterwards under
// -replaced-disk-action=rename, and undoing a partial restore must not consume
// it. cp -f because the destination exists by definition -- this only runs on a
// path a promote already replaced.
func RestoreUndoCommand(asidePath, replicaPath string) string {
	return "cp -f --reflink=auto -- " + shQuote(asidePath) + " " + shQuote(replicaPath)
}

// RestoreDiscardCommand removes staged copies or asides that will not be used.
//
// rm -f, so discarding something already gone is not an error: this runs on
// cleanup paths where the caller cannot know how far a previous step got.
func RestoreDiscardCommand(paths ...string) string {
	cmd := "rm -f --"
	for _, p := range paths {
		cmd += " " + shQuote(p)
	}
	return cmd
}

// ReplicaPresentCommand asks whether every disk a restore point holds still
// exists at the replica's path.
//
// Answers with a marker per name rather than exiting non-zero, per this file's
// asking-vs-doing convention: a wedged connection must never be readable as
// "the disk is missing", which would otherwise turn a network hiccup into a
// refusal that names the wrong cause.
func ReplicaPresentCommand(replicaDir string, disks []string) string {
	cmd := ""
	for _, d := range disks {
		p := path.Join(replicaDir, d)
		cmd += fmt.Sprintf("if [ -f %s ]; then echo %s; else echo %s; fi; ",
			shQuote(p), shQuote(markerDiskHave+d), shQuote(markerDiskMiss+d))
	}
	return cmd + "exit 0"
}

// The vmsync metadata field names a restore rewrites, duplicated from
// pkg/libvirtsync rather than imported.
//
// Same reason pkg/failover duplicates its own fourteen: libvirtsync needs cgo
// libvirt, and importing it would make this package -- and MetadataPlan below,
// which is the single most consequential decision in a restore -- buildable and
// testable only on a machine with libvirt development headers. The names are
// pinned against libvirtsync's own constants by
// pkg/libvirtsync/duplicated_names_test.go, which lives on that side precisely
// so the check costs no build-time dependency here.
const (
	FieldLastCheckpoint = "last_checkpoint"
	FieldLastSync       = "last_sync_timestamp"
	// Mirrors libvirtsync.MetadataFieldReplicaWrittenAt; kept in step by
	// pkg/libvirtsync/duplicated_names_test.go.
	FieldReplicaWrittenAt = "replica_written_at"
	// Mirrors libvirtsync.MetadataFieldPendingCheckpoint; same pinning.
	FieldPendingCheckpoint = "pending_checkpoint"
	// Mirrors libvirtsync.MetadataFieldReplicaCommitting; same pinning.
	FieldReplicaCommitting = "replica_committing"
	// Mirrors libvirtsync.MetadataFieldReplicaIncomplete; same pinning. A
	// restore is one of the operations that arms it: between staging and
	// swapping, this replica's disks are being replaced wholesale.
	FieldReplicaIncomplete = "replica_incomplete"
	// Mirrors libvirtsync.MetadataFieldVerifyState/VerifyFailedAt; same pinning.
	FieldVerifyState         = "verify_state"
	FieldVerifyFailedAt      = "verify_failed_at"
	FieldFailureCount        = "failure_count"
	FieldCheckpointAt        = "checkpoint_at"
	FieldSourceStoppedAtSync = "source_stopped_at_sync"
	FieldReplicationRole     = "replication_role"
	FieldRestoredFrom        = "restored_from"
	FieldRestoredAt          = "restored_at"
	FieldRestoredBy          = "restored_by"
)

// RolePausedValue is libvirtsync.RolePaused, duplicated for the same reason.
const RolePausedValue = "paused"

// Provenance is what a restore records about ITSELF, as opposed to what it
// records about the contents it put back.
//
// Separate from Status because the two answer different questions and come
// from different places: Status is read off the restore point's own sidecar
// and describes the copy, while this describes the act -- which point, when,
// and at whose instruction. An operator reading a promoted domain later needs
// both, and neither can be derived from the other.
type Provenance struct {
	// Tag identifies the restore point the contents came from.
	Tag string
	// AtUnix is when the rollback was performed, NOT when the copy was
	// taken. The gap between the two is exactly the thing an incident
	// timeline is trying to establish.
	AtUnix int64
	// By is whoever asked for it, empty when nobody said. Carried for the
	// same reason promoted_by is: a control plane's audit log does not
	// survive losing the control plane, and this does.
	By string
	// ReplicaIncomplete is the ready-built value for FieldReplicaIncomplete,
	// arming the replica against a promotion while its disks are being
	// swapped. Empty means "clear it", which is what every OTHER caller of
	// this plan wants and what the restore's own second write does once the
	// swap and the ownership pass have both succeeded.
	//
	// It is this restore's own record, or the record the replica already
	// carried: a record that is there is kept (restoreIncompleteRecord in
	// cmd/vmsync), and writing it again changes nothing.
	//
	// Passed in already formatted rather than built here, because the value's
	// grammar belongs to libvirtsync.ReplicaIncompleteValue and this package
	// must not import libvirtsync: that would drag in cgo libvirt and make
	// MetadataPlan -- the single most consequential decision in a restore --
	// buildable only where libvirt's headers are.
	//
	// It lives on Provenance rather than on Status because it describes the
	// ACT, not the copy: this restore, on this host, right now.
	ReplicaIncomplete string
}

// MetadataPlan is what a restore writes onto the replica's domain metadata,
// derived from the restore point's own sidecar.
//
// This is the crux of the whole feature, and the reasoning is worth stating in
// full because every field here is a choice with a way to be wrong.
//
// The disks are about to say they are from an earlier instant. Metadata that
// still describes the newer one is not merely stale, it is actively dangerous:
// the next incremental sync compares the target's last_checkpoint against the
// parent it computed from the SOURCE's checkpoint chain, and nothing in that
// comparison looks at disk content. Leave last_checkpoint forward-dated and
// vmsync applies the source's N->N+1 delta onto data that is at M, exits 0, and
// reports green.
//
// So each field is set to describe the RESTORED state:
//
//   - last_checkpoint <- the sidecar's checkpoint. Not cleared: an empty one
//     blocks promotion outright (pkg/failover's evidence check reads it as "no
//     sync has ever completed"), and promoting the restored replica is the
//     entire reason anyone restores. Setting it to the older name is both
//     honest and self-enforcing -- the source deletes each parent checkpoint
//     after the sync that supersedes it, so the named checkpoint no longer
//     exists up there and the next incremental fails its chain-consistency
//     check instead of running. That refusal is the intended end state, not an
//     accident: see the role below.
//
//   - last_sync_timestamp <- when the restore point was taken. Same argument:
//     an empty one is a second promotion blocker, and the true answer to "when
//     was this replica's content last written by a sync" is that instant.
//
//   - checkpoint_at <- the sidecar's checkpoint_at. This is what a later
//     -promote measures data loss FROM, so it is what makes the promotion
//     report say "you are giving up eleven hours" instead of "four minutes".
//     Removed rather than guessed when the sidecar predates the field.
//
//   - source_stopped_at_sync REMOVED, always. It short-circuits the data-loss
//     calculation to a verified zero before any clock is read, and the sidecar
//     does not record whether the source was stopped for the point being
//     restored -- so it cannot be set accurately, and leaving a stale one would
//     make a rolled-back replica report a verified zero-loss promotion.
//
//   - failure_count <- 0. The failures it counted were against the contents
//     just discarded. Leaving it would block promotion on evidence that no
//     longer describes this replica.
//
//   - replication_role <- paused. The one field here that is not a fact about
//     the disks, and the one that makes the rest safe. A restore is done to
//     promote, not to resume replication -- the next sync from the same source
//     would overwrite the restored data with exactly what the operator rolled
//     away from, and under -reinit-after-failures it would do so unattended.
//     Paused is refused by the sync's very first guard with a message naming
//     the cure, so replication stops deliberately rather than silently, and
//     -update-role=target is the operator's explicit decision to resume.
//
//   - replica_incomplete <- the caller's value, or REMOVED when it has none.
//     The one field here that describes the act in flight rather than either
//     the disks or the policy. Paused stops a SYNC; this stops a PROMOTION,
//     which is what the restore exists to enable and therefore the thing
//     somebody will attempt the moment the swap dies half-way. Written in
//     this call rather than a separate one so no disk is ever swapped with
//     the refusal not yet in place, and cleared by a second narrow write once
//     the swap and the ownership pass have both succeeded.
//
// Never touched: replica_source (identifies whose replica this is, and an empty
// one blocks promotion), replica_targets, last_replicated_at/to (they describe
// a life as a SOURCE), and the promotion and fence records (an audit trail of a
// failover that rolling a disk back does not undo).
//
// last_promoted_at is in that last group and is the one worth naming, because
// it is the field a future tidy-up is most likely to think belongs in the list
// above. It must not be cleared here: a restore never reaches a domain still
// carrying it (the restore gate refuses one), so the only way this code could
// clear a trace is if that gate were bypassed -- in which case clearing it
// would destroy the evidence that a copy which served live has just been
// overwritten, on the one path where somebody will need it.
func MetadataPlan(s Status, r Provenance) (updates map[string]string, removals []string) {
	updates = map[string]string{
		FieldFailureCount:    "0",
		FieldReplicationRole: RolePausedValue,
	}
	// The restore record. Written here rather than by the caller so that
	// rolling the disks back and saying so are one metadata write: a restore
	// that landed without its provenance would be exactly the state nothing
	// downstream can recognise afterwards.
	if r.Tag != "" {
		updates[FieldRestoredFrom] = r.Tag
	}
	if r.AtUnix > 0 {
		updates[FieldRestoredAt] = strconv.FormatInt(r.AtUnix, 10)
	}
	if r.By != "" {
		updates[FieldRestoredBy] = r.By
	} else {
		// Removed rather than left: a restore with no attribution must not
		// inherit whoever performed the LAST one, which is what a stale
		// value on a domain restored twice would mean.
		removals = append(removals, FieldRestoredBy)
	}
	// Armed when the caller supplied a value, cleared when it did not, and
	// never merely omitted -- the same set-or-remove shape the fields below
	// use, for a sharper reason.
	//
	// A restore is a full replacement of the replica's contents. Between the
	// metadata write and the end of the swap, the disks are a mixture of the
	// restore point and the replica that was there, while the metadata this
	// same call writes says failure_count=0 and names one coherent
	// checkpoint -- so pkg/failover's evidence check would find nothing wrong
	// and -promote would accept a half-swapped machine. This is what refuses
	// it, and it is written in the SAME call as everything else so that a
	// restore cannot begin swapping disks with the refusal not yet in place.
	//
	// Cleared on the empty value because a domain restored a second time, or
	// restored after an interrupted sync armed the field, must not inherit
	// the previous act's record and stay force-only forever.
	if r.ReplicaIncomplete != "" {
		updates[FieldReplicaIncomplete] = r.ReplicaIncomplete
	} else {
		removals = append(removals, FieldReplicaIncomplete)
	}
	// Always: the sidecar cannot attest it, and a stale one is a verified
	// zero-data-loss promotion of rolled-back data.
	removals = append(removals, FieldSourceStoppedAtSync)

	if s.Checkpoint != "" {
		updates[FieldLastCheckpoint] = s.Checkpoint
	} else {
		removals = append(removals, FieldLastCheckpoint)
	}
	// last_sync_timestamp, and REMOVING IT IS NOT A SAFE DEFAULT.
	//
	// The next sync reads this field to decide whether the replica was
	// modified out of band, and when it is ABSENT that check is skipped
	// entirely with a warning rather than refused (cmd/vmsync/main.go, the
	// `metadataEntryTimestamp == ""` branch). So a restore that removed it
	// would silently disable the one guard that exists for a replica whose
	// disks have just been replaced wholesale -- which is the opposite of
	// what the note below about replica_written_at relies on.
	//
	// TakenAt is the first choice: it is when the target published this
	// point, which is the same fact a sync records here, and it is older
	// than the mtimes the restore has just given these files, so the next
	// sync still refuses exactly as the note below says.
	//
	// CheckpointAt is the fallback, and it IS a different fact -- when the
	// data is from rather than when it was written. Substituted knowingly:
	// it is an instant the sidecar actually attests, it is necessarily at or
	// before the publish time, so it preserves the refusal, and the only
	// alternatives are a value nothing attests or removing the field and
	// losing the check. TakenAt is zero when the target's clock could not be
	// read at publish (see cmd/vmsync's targetPublishInstant), which is a
	// deliberate "unknown" rather than a malformed sidecar.
	//
	// With neither recorded there is nothing to put here and the field goes,
	// taking the check with it -- unknowable rather than unsafe-by-choice.
	switch {
	case s.TakenAt > 0:
		updates[FieldLastSync] = strconv.FormatInt(s.TakenAt, 10)
	case s.CheckpointAt > 0:
		updates[FieldLastSync] = strconv.FormatInt(s.CheckpointAt, 10)
	default:
		removals = append(removals, FieldLastSync)
	}
	if s.CheckpointAt > 0 {
		updates[FieldCheckpointAt] = strconv.FormatInt(s.CheckpointAt, 10)
	} else {
		removals = append(removals, FieldCheckpointAt)
	}
	// Unconditional, unlike the fields above: a restore replaces the
	// replica's contents wholesale, so any recorded per-disk write time
	// describes data that no longer exists. The sidecar cannot attest a
	// replacement for it either -- it records when the restore point was
	// TAKEN, not when these files were written back.
	//
	// Removing it is a no-regression change, not a fix: the preflight then
	// falls back to last_sync_timestamp, which this same function has just
	// set to the restore point's TakenAt -- an old value, older than the
	// mtime the restore itself just gave these files. So the first sync
	// after an operator resumes a restored replica still refuses, exactly
	// as it does today. Stamping the post-restore mtimes would fix that,
	// but it needs a dev-to-file map this package does not have (it works
	// from sidecar basenames) and belongs in its own change.
	removals = append(removals, FieldReplicaWrittenAt)
	// Same reasoning: a restore rewinds last_checkpoint, so a pending
	// record from before it describes an advance that no longer relates to
	// this replica. Left in place, the next sync would read it as an
	// orphaned checkpoint to delete -- and the checkpoint it names may be
	// perfectly valid.
	removals = append(removals, FieldPendingCheckpoint)
	// A restore replaces every disk with the restore point's own copy, so a
	// commit that was started into the disks it replaced has nothing left to
	// describe. Left in place it would refuse the promotion of the replica
	// that was just restored.
	removals = append(removals, FieldReplicaCommitting)
	// A restore replaces the replica's contents wholesale, so a verify
	// failure recorded against the contents it just discarded no longer
	// describes this replica. Left in place it would refuse every later sync
	// over a finding about data that is gone.
	removals = append(removals, FieldVerifyState, FieldVerifyFailedAt)
	return updates, removals
}

// containsLine reports whether out has want as a whole line, ignoring
// surrounding whitespace.
//
// Whole-line, not strings.Contains: one marker plus a disk name can be a
// prefix of another ("disk.qcow2" inside "disk.qcow2.old"), and a substring
// match would then read the answer for one disk as the answer for another.
func containsLine(out, want string) bool {
	for _, line := range strings.Split(out, "\n") {
		if strings.TrimSpace(line) == want {
			return true
		}
	}
	return false
}

const (
	markerDiskHave = "__VMSYNC_RP_HAVE__"
	markerDiskMiss = "__VMSYNC_RP_MISS__"
)

// ParseReplicaPresent reads ReplicaPresentCommand's answer and returns the
// names that are NOT present.
//
// A name the output mentions neither way is reported as an error rather than
// assumed present: the command emits exactly one line per name, so a missing
// answer means it did not run as written.
func ParseReplicaPresent(out string, disks []string) ([]string, error) {
	var missing []string
	for _, d := range disks {
		switch {
		case containsLine(out, markerDiskHave+d):
			// present
		case containsLine(out, markerDiskMiss+d):
			missing = append(missing, d)
		default:
			return nil, fmt.Errorf("could not tell whether the replica still has %q; the check answered neither way", d)
		}
	}
	return missing, nil
}
