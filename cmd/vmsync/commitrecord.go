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
	"context"
	"errors"
	"fmt"
	"sort"
	"strings"

	"vmsync/pkg/libvirtsync"
	"vmsync/pkg/trace"
	"vmsync/pkg/util"
)

// The record a run leaves on the target before it commits, and what the next
// run makes of one it finds. libvirtsync.MetadataFieldReplicaCommitting says
// why the record exists; this file holds its whole life, in the order it is
// lived:
//
//   - commitStaged in run() writes the record (writeCommitRecord) before its
//     first `qemu-img commit`, and takes it away (closeCommitRecord) once
//     every commit has ended well. Only then does it remove the delta files:
//     for as long as the record is there, they are what finishes the commit.
//   - the next sync, before it reads anything else about the replica,
//     finishes a commit whose record is still there
//     (finishInterruptedCommit). It stands down while that commit is still
//     at work. Otherwise it commits the same delta files again and takes the
//     record away itself.
//   - a rebuild replaces the disks and finishes nothing. The delta files
//     beside a disk go the way that disk goes: set aside with it, or removed
//     (displaceDeltaFiles).
//
// THE RULE ALL OF IT RESTS ON: while the record is set, nothing writes a
// delta file of a disk it names. A run that copied into such a replica would
// leave its own, partly written file under the same name, and committing that
// one ends well and completes nothing (measured, 2026-12-29).

// errReplicaCommitRunning ends a run that found the commit of a previous run
// still writing the replica.
//
// Nothing is wrong with the replica and nothing was done to it: the run
// stands down, exactly as it does for a run lock somebody else holds, and
// the next one finds the commit ended. main() exits with util.ExitBusy and
// does not count it toward -reinit-after-failures.
var errReplicaCommitRunning = errors.New("a commit that a previous run started is still writing this replica")

// commitNotFinishable ends every refusal of a commit that cannot be finished
// from what is on the target.
const commitNotFinishable = "The disks that record names may hold a mix of two points in time, and nothing on the target can complete them: rebuild this replica with -reinit (-reinit-after-failures does that on its own if it is set)"

// commitRecordValue renders the disks a run is about to commit into as the
// value of libvirtsync.MetadataFieldReplicaCommitting: their target devs,
// sorted, separated by commas.
//
// Sorted so that the same set of disks always reads the same in
// `virsh dumpxml`, whatever order the disks finished copying in.
func commitRecordValue(devs []string) string {
	sorted := append([]string(nil), devs...)
	sort.Strings(sorted)
	return strings.Join(sorted, ",")
}

// commitRecordDisks reads the record back: the target devs it names. Empty
// when there is no record, which is every replica whose last commit ended.
func commitRecordDisks(raw string) map[string]bool {
	named := map[string]bool{}
	for _, dev := range strings.Split(raw, ",") {
		if dev = strings.TrimSpace(dev); dev != "" {
			named[dev] = true
		}
	}
	return named
}

// namedDevs lists the disks a record names in the order of their names, so
// that the same record is always acted on, and spoken of, in the same order.
func namedDevs(named map[string]bool) []string {
	devs := make([]string, 0, len(named))
	for dev := range named {
		devs = append(devs, dev)
	}
	sort.Strings(devs)
	return devs
}

// deltaFile names the file an incremental copies one disk's changes into
// before they are committed: the replica disk's own name, then the checkpoint
// the copy is taken against.
//
// The name is the one link between the run that copies and the run that
// finishes its commit. The first builds it from the parent checkpoint it
// copies against (copyAndStage). The second builds it from the target's
// last_checkpoint, which is that same checkpoint: an incremental is refused
// when the two differ, and only a run that ends well moves it on.
func deltaFile(base, checkpoint string) string {
	return base + "_" + checkpoint
}

// commitCommand is the command that puts one delta file into its base. The
// commit of a run and the finish of an interrupted one run exactly this.
//
// With -b, qemu-img leaves the delta file as it was. That is what makes the
// command safe to run again: it writes the same blocks into the base a second
// time, wherever the first attempt stopped, and also if it had ended.
func commitCommand(base, delta string) string {
	return "qemu-img commit -b " + util.ShQuote(base) + " " + util.ShQuote(delta)
}

// removeDeltaFilesCommand removes every delta file beside one replica disk,
// whichever checkpoint it was copied against, and prints the path of each
// file it removed, one to a line.
//
// For a rebuild that deletes the disk it replaces: see displaceDeltaFiles.
//
// The disk's name is quoted and the pattern after it is not, so the shell
// expands the pattern and nothing else. Where nothing matches, the pattern
// stays as it is and names no file, which the test before the removal passes
// over. A removal that fails ends the command with a status of its own: the
// loop would otherwise answer with the status of its last file only.
//
// It prints paths and no prose, so that what it says reads the same on a
// target in any language.
func removeDeltaFilesCommand(base string) string {
	return "for f in " + deltaFile(util.ShQuote(base), libvirtsync.CheckpointPrefix+"-*") +
		"; do [ -e \"$f\" ] || continue; rm -f -- \"$f\" || exit 1; echo \"$f\"; done"
}

// setAsideDeltaFilesCommand renames every delta file beside one replica disk
// to the name it has beside that disk once the disk is set aside (aside), and
// prints each new path, one to a line.
//
// For a rebuild that sets the disk aside: see displaceDeltaFiles.
//
// A delta file is named after its disk (deltaFile), and it keeps that tie.
// What follows the disk's name in its own is carried over to the disk's new
// name, so "<disk>_<checkpoint>" becomes "<aside>_<checkpoint>": the delta
// file of the disk it lies beside, as before. The new name does not start
// with "<disk>_", which is what a promotion looks for beside the disk that
// follows, and it starts with the name every tool knows a displaced disk by.
//
// Both names reach the shell in variables and are quoted wherever they are
// used. The one pattern is the constant part after the disk's name, as in
// removeDeltaFilesCommand, and ${f#"$b"} is $f without the disk's name at its
// start, whatever that name holds: a quoted pattern is taken as it is written.
//
// -n for the reason the disk's own rename has it: a file that is already
// there is never overwritten. mv answers that with success on some systems
// and with an error on others, so the command asks itself whether the file
// has gone, and ends on one that has not: a delta file that stayed beside the
// disk is what a promotion refuses over.
func setAsideDeltaFilesCommand(base, aside string) string {
	return "b=" + util.ShQuote(base) + "; a=" + util.ShQuote(aside) +
		"; for f in " + deltaFile(`"$b"`, libvirtsync.CheckpointPrefix+"-*") +
		`; do [ -e "$f" ] || continue; t=${f#"$b"}; mv -n -- "$f" "$a$t" && [ ! -e "$f" ] || exit 1; echo "$a$t"; done`
}

// displaceDeltaFiles sends the delta files beside one replica disk (base) the
// way a rebuild sends that disk: set aside with it under
// -replaced-disk-action=rename, where aside is the name the disk is given,
// and removed under delete.
//
// A REBUILD FINISHES NOTHING. It replaces the disks, and what it does with the
// old ones is the operator's choice; the delta files are part of the old ones.
// A delta file holds changes to the disk that was there, and its name carries
// a checkpoint of the chain the rebuild drops, so no later run would reuse or
// remove it. Left beside the new disk, it is what a promotion refuses over.
//
// Set aside, it is still what completes its disk where the commit into that
// disk had not ended: with both put back under their own names, that commit
// is finished by hand (docs/RUNBOOK.md, "A commit that was interrupted").
// Removing it there would leave a disk set aside that nothing can complete,
// which is what -replaced-disk-action=delete asks for and rename does not.
//
// Called before the disk itself is looked at, because a delta file can
// outlive the disk it was made for.
func displaceDeltaFiles(ctx context.Context, runner commandRunner, action, base, aside string) error {
	if action == replacedDiskRename {
		out, err := runner.Run(ctx, setAsideDeltaFilesCommand(base, aside))
		if err != nil {
			return fmt.Errorf("reinit: set aside the delta files beside target disk %s: %w: %s", base, err, out)
		}
		if out = strings.TrimSpace(out); out != "" {
			trace.Warning("reinit: set aside the delta files an earlier run left beside this target disk, under the name that disk is set aside with",
				"path", base, "renamed_to", strings.ReplaceAll(out, "\n", ", "))
		}
		return nil
	}
	out, err := runner.Run(ctx, removeDeltaFilesCommand(base))
	if err != nil {
		return fmt.Errorf("reinit: remove the delta files beside target disk %s: %w: %s", base, err, out)
	}
	if out = strings.TrimSpace(out); out != "" {
		trace.Info("reinit: removed the delta files an earlier run left beside this target disk",
			"path", base, "removed", strings.ReplaceAll(out, "\n", ", "))
	}
	return nil
}

// writeCommitRecord tells the target which disks this run is about to commit
// into. It must have succeeded before the first commit starts: a commit
// without it is one the next run cannot account for.
//
// Retried once through a fresh connection, because the copy that precedes the
// commit can last hours and the libvirt link to the target sits idle for all
// of it.
//
// mgr belongs to run()'s own goroutine, which is the only caller.
func writeCommitRecord(mgr *libvirtsync.Manager, domain string, devs []string) error {
	record := map[string]string{libvirtsync.MetadataFieldReplicaCommitting: commitRecordValue(devs)}
	err := libvirtsync.SetDomainMetadataFields(mgr, domain, record)
	if err == nil {
		return nil
	}
	trace.Warning("could not record on the target that this run is about to commit; reconnecting and retrying once",
		"vm", domain, "error", err)
	if reconnErr := mgr.Reconnect(); reconnErr != nil {
		return fmt.Errorf("%w, and reconnecting to the target failed too: %v", err, reconnErr)
	}
	return libvirtsync.SetDomainMetadataFields(mgr, domain, record)
}

// closeCommitRecord takes the record away, in the write that records when the
// disks were written (stamp, a replica_written_at value). It is called where
// every commit has been seen to end well, and nowhere else: by the run that
// committed, and by the run that finished the commit of another.
//
// One write for both. From here on the stamp is what accounts for the disks'
// file times, so a record that went without it would leave disks newer than
// anything on record: the next run would refuse them as written by somebody
// else, and so would every run after it. An empty stamp is therefore an
// error, and the record stays.
//
// Retried once through a fresh connection, like writeCommitRecord.
func closeCommitRecord(mgr *libvirtsync.Manager, domain, stamp string) error {
	if stamp == "" {
		return errors.New("the times the replica disks were written at could not be read, and the record of the commit is only taken away together with them")
	}
	written := map[string]string{libvirtsync.MetadataFieldReplicaWrittenAt: stamp}
	err := libvirtsync.SetDomainMetadataFields(mgr, domain, written, libvirtsync.MetadataFieldReplicaCommitting)
	if err == nil {
		return nil
	}
	trace.Warning("could not record on the target that the commit ended; reconnecting and retrying once",
		"vm", domain, "error", err)
	if reconnErr := mgr.Reconnect(); reconnErr != nil {
		return fmt.Errorf("%w, and reconnecting to the target failed too: %v", err, reconnErr)
	}
	return libvirtsync.SetDomainMetadataFields(mgr, domain, written, libvirtsync.MetadataFieldReplicaCommitting)
}

// commitStillRunning looks at the bases a commit record names and reports the
// first one that is still open for writing on the target, wrapped in
// errReplicaCommitRunning. nil means none is, so whatever commit the record
// describes has ended.
//
// disks maps a target dev to its base image. A dev the record names and disks
// does not hold is passed over here: planCommitFinish is what refuses it.
//
// An answer that could not be had is an error of its own and not "no commit
// is running": going on would start a second commit beside one that may still
// be writing.
func commitStillRunning(ctx context.Context, runner commandRunner, named map[string]bool, disks map[string]string) error {
	for _, dev := range namedDevs(named) {
		base, known := disks[dev]
		if !known {
			continue
		}
		held, err := util.RemoteImageHeldForWriting(ctx, runner, base)
		if err != nil {
			return fmt.Errorf("a previous run started committing into %s (%s) and did not record that the commit ended, and this run could not find out whether it still runs: %w", dev, base, err)
		}
		if held {
			return fmt.Errorf("%w: %s (%s) is still open for writing on the target. Nothing was done to the replica; the next run goes on once that commit has ended",
				errReplicaCommitRunning, dev, base)
		}
	}
	return nil
}

// unfinishedCommit is one disk a commit record names: the base that commit
// was writing, and the delta file it was reading.
type unfinishedCommit struct {
	dev   string
	base  string
	delta string
}

// planCommitFinish works out what finishing the commit a record describes
// takes: for every disk it names, in the order of their names, the base and
// the delta file to commit into it again.
//
// disks maps a target dev to its file, as the replica's own definition has
// it. Every disk the record names was a disk of this replica when the record
// was written, and only a run that ends well rewrites that definition, which
// takes the record away with it. A named disk the definition does not have
// therefore means that one of the two was changed by hand, and so does a
// replica with no last_checkpoint. Neither can be finished.
//
// lastCheckpoint is the target's last_checkpoint, which names the delta
// files: see deltaFile.
func planCommitFinish(named map[string]bool, disks map[string]string, lastCheckpoint string) ([]unfinishedCommit, error) {
	devs := namedDevs(named)
	if lastCheckpoint == "" {
		return nil, fmt.Errorf("a previous run started committing into this replica (%s) and did not record that the commit ended, and the replica records no last_checkpoint, so the delta files that would finish it cannot be named. %s",
			strings.Join(devs, ","), commitNotFinishable)
	}
	plan := make([]unfinishedCommit, 0, len(devs))
	for _, dev := range devs {
		base, known := disks[dev]
		if !known {
			return nil, fmt.Errorf("a previous run started committing into %s and did not record that the commit ended, and this replica's definition has no disk of that name, so its commit cannot be finished. %s",
				dev, commitNotFinishable)
		}
		plan = append(plan, unfinishedCommit{dev: dev, base: base, delta: deltaFile(base, lastCheckpoint)})
	}
	return plan, nil
}

// stampAfterFinish is the replica_written_at value to record once a commit
// has been finished: what the target carried (writtenAt), with the time of
// every finished disk replaced by the one its file has now.
//
// Only the finished disks. Every other disk of the replica keeps the time on
// record for it, so that the check which follows still notices a write
// somebody else made to it.
//
// mtimes is what the target answered to util.StatMTimesCommand for the bases
// of plan. A finished disk it does not hold is an error: recording the old
// time for a disk that was just written is what makes the next run refuse it.
func stampAfterFinish(writtenAt string, plan []unfinishedCommit, mtimes map[string]int64) (string, error) {
	stamps := util.ParseReplicaWrittenAt(writtenAt)
	for _, c := range plan {
		mtime, read := mtimes[c.base]
		if !read {
			return "", fmt.Errorf("the commit into %s (%s) is finished, and the time that file was written at could not be read, so the commit cannot be recorded as ended. Every delta file is left where it is, and the next sync commits them again and records it", c.dev, c.base)
		}
		stamps[c.dev] = mtime
	}
	return util.FormatReplicaWrittenAt(stamps), nil
}

// commitFinisher is what finishInterruptedCommit needs from the run it is
// part of. Passed in, so that the order of its steps can be tested against a
// played target, with no hypervisor.
type commitFinisher struct {
	// runner runs the short commands on the target: the look at each base
	// and each delta file, the file times, the removals.
	runner commandRunner
	// commit runs commitCommand for one disk, watched and never signalled,
	// exactly as the commit of a run's own delta is.
	commit func(c unfinishedCommit) error
	// close is closeCommitRecord on the target domain.
	close func(stamp string) error
}

// finishInterruptedCommit deals with a commit record the target carries: the
// commit of a previous run that nothing recorded as ended. named is what the
// record names, disks and lastCheckpoint are those of planCommitFinish, and
// writtenAt is the target's replica_written_at.
//
// The delta files of that commit are whole. They were complete before the
// record was written, the commit only reads them, and nothing writes one
// while the record is set (see the head of this file). So committing them
// again completes every disk, however far the first attempt got, and the
// replica is then whole at that run's point in time: without the source, and
// before this run has copied anything.
//
// In this order, and each step is there for the one after it:
//
//  1. While a named base is still open for writing, that commit is still at
//     work. The run stands down (errReplicaCommitRunning) and has done
//     nothing.
//  2. EVERY named disk must still have its delta file, checked before the
//     first commit. Finishing some of them would move those disks to the new
//     point in time and leave the others at the old one. A file that is gone
//     ends the run: only a rebuild repairs that replica.
//  3. Each delta file is committed again. A commit that fails ends the run
//     with the record and every file still there, for the next run to try
//     again.
//  4. The record is taken away, with the times the finished disks were
//     written at, in one write (closeCommitRecord).
//  5. Only then are the delta files removed. Removed before, a run that died
//     here would leave a record with nothing to finish it from.
//
// A nil return means the record is gone and the replica is whole. The caller
// reads the target's definition again, since steps 4 and 5 changed what it
// says.
func finishInterruptedCommit(ctx context.Context, f commitFinisher, named map[string]bool, disks map[string]string, lastCheckpoint, writtenAt string) error {
	if err := commitStillRunning(ctx, f.runner, named, disks); err != nil {
		return err
	}

	plan, err := planCommitFinish(named, disks, lastCheckpoint)
	if err != nil {
		return err
	}
	bases := make([]string, 0, len(plan))
	for _, c := range plan {
		bases = append(bases, c.base)
		there, err := util.RemotePathExists(ctx, f.runner, c.delta)
		if err != nil {
			return fmt.Errorf("a previous run started committing into %s (%s) and did not record that the commit ended, and this run could not find out whether the delta file that finishes it is still there: %w", c.dev, c.base, err)
		}
		if !there {
			return fmt.Errorf("a previous run started committing into %s (%s) and did not record that the commit ended, and the delta file that would finish it is gone (%s). %s",
				c.dev, c.base, c.delta, commitNotFinishable)
		}
	}

	record := strings.Join(namedDevs(named), ",")
	trace.Warning("a previous run started committing into this replica and did not record that the commit ended. That commit is not running any more and its delta files are all there: committing them again, which completes every disk it was writing",
		"disks", record, "last_checkpoint", lastCheckpoint)
	for _, c := range plan {
		trace.Info("Committing again to finish an interrupted commit", "image", c.base, "delta", c.delta, "disk", c.dev)
		if err := f.commit(c); err != nil {
			return fmt.Errorf("%w -- finishing the commit that a previous run started into %s (%s) failed. Every delta file is left where it is, and the next sync tries again", err, c.dev, c.base)
		}
	}

	out, err := f.runner.Run(ctx, util.StatMTimesCommand(bases))
	if err != nil {
		return fmt.Errorf("the commit that a previous run started is finished, and the times its disks were written at could not be read, so it cannot be recorded as ended: %w: %s -- every delta file is left where it is, and the next sync commits them again and records it", err, out)
	}
	stamp, err := stampAfterFinish(writtenAt, plan, util.ParseStatMTimes(out))
	if err != nil {
		return err
	}
	if err := f.close(stamp); err != nil {
		return fmt.Errorf("the commit that a previous run started is finished, and that could not be recorded on the target: %w -- every delta file is left where it is, and the next sync commits them again and records it", err)
	}

	for _, c := range plan {
		trace.Info("Removing temporary", "image", c.delta)
		if out, err := f.runner.Run(ctx, "rm -f "+util.ShQuote(c.delta)); err != nil {
			return fmt.Errorf("removing target image %s: %w: %s", c.delta, err, out)
		}
	}
	trace.Info("the commit that a previous run left unfinished is finished: these disks are whole again, at that run's point in time",
		"disks", record)
	return nil
}
