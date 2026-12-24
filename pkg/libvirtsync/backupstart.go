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

package libvirtsync

import (
	"fmt"
	"strings"
	"time"

	"vmsync/pkg/disk"
	"vmsync/pkg/trace"

	"libvirt.org/go/libvirt"
)

// backupStarter is the part of *libvirt.Domain that starts a backup job. An
// interface so that what is handed to libvirt can be tested without libvirt.
type backupStarter interface {
	BackupBegin(backupXML string, checkpointXML string, flags libvirt.DomainBackupBeginFlags) error
}

// StartBackup starts the backup job the copy reads the source through and, in
// the same libvirt call, creates the checkpoint mark names. It reports whether
// that checkpoint was created.
//
// ONE CALL, because of what each half is. A checkpoint holds no data: it only
// starts recording which blocks change from then on. The disk content the copy
// reads is fixed by the backup job, at the moment the job starts. Made by two
// calls those are two instants, and whatever the guest writes in between is in
// this run's replica although it is later than the checkpoint, and is copied
// again by the next run. Made by one call, libvirt puts both in a single qemu
// transaction: the replica is the disk as it was when the checkpoint began.
//
// That instant is the one the caller froze the guest for, and the guest stays
// frozen until this returns (see freezeStartThaw in cmd/vmsync). So two refusals
// are answered here, on the spot, because answering them after the thaw would
// cost this run its frozen copy. Every other error goes straight back.
//
//   - "Bitmap already exists", for the very name this run chose. The images
//     carry a bitmap left by a run whose checkpoint metadata was dropped
//     without it. The bitmap is vmsync's own and the name is one vmsync chose,
//     so it is cleared and the start is tried once more. Once, never in a
//     loop: a second identical refusal means the clearing did not do what it
//     reported. It has to happen here as well as in -reinit, because -reinit
//     cannot always see such a bitmap: its audit reads the qcow2 bitmap
//     directory, which does not list a bitmap created during the current
//     qemu's life. qemu refusing the start is the one moment the collision is
//     certain.
//   - a libvirt that will not create a checkpoint while an external snapshot
//     exists (see IsCheckpointBlockedBySnapshot). An incremental then starts
//     its backup without a new checkpoint and copies against the parent, and
//     advanced is false.
//
// A REFUSED START CAN STILL LEAVE THE CHECKPOINT BEHIND. libvirt creates it
// before it exports the disks and does not remove it when the export fails.
// The caller deletes it after the thaw (cleanupOrphanedCheckpoint in
// cmd/vmsync), and must be ready to before it calls this.
func StartBackup(dom *libvirt.Domain, mark BackupMark, parent, bindAddr string, port int, disks []disk.QcowDisk) (advanced bool, err error) {
	return startBackupAnswering(dom, mark, parent, bindAddr, port, disks, func(bitmap string, devs []string) error {
		return ClearOrphanBitmap(dom, bitmap, time.Now().Unix(), disks, devs)
	})
}

// startBackupAnswering starts the backup with the checkpoint mark names and
// answers the two refusals StartBackup describes.
//
// Separate from StartBackup so that which refusal gets which answer, and what
// libvirt is asked each time, can be tested without libvirt. clearOrphan
// removes a leftover bitmap from the disks named.
func startBackupAnswering(dom backupStarter, mark BackupMark, parent, bindAddr string, port int, disks []disk.QcowDisk,
	clearOrphan func(bitmap string, devs []string) error) (advanced bool, err error) {
	// start("") starts the job without creating a checkpoint.
	start := func(checkpoint string) error {
		return beginPullBackup(dom, mark, checkpoint, parent, bindAddr, port, disks)
	}
	checkpoint := mark.Checkpoint
	err = start(checkpoint)
	if err == nil {
		return true, nil
	}

	// A colliding bitmap of another name, or of a name vmsync did not choose,
	// is not this run's to delete, whatever qemu thinks of it.
	if stale, ok := collidingBitmap(err); ok && stale == checkpoint && IsManagedCheckpointName(stale) {
		// Every disk the checkpoint covers, because the refusal names the
		// bitmap and not the disks it is on, and the orphan was made by a run
		// checkpointing this same set. A disk that turns out not to carry it
		// makes the delete fail, which ClearOrphanBitmap rolls back.
		devs := make([]string, 0, len(disks))
		for _, d := range disks {
			devs = append(devs, d.TargetDev)
		}
		trace.Warning("qemu refused this checkpoint because the images already carry a bitmap of the same name, left by a run whose checkpoint metadata was dropped without it; adopting that bitmap so it can be deleted, then trying once more",
			"checkpoint", checkpoint, "bitmap", stale, "disks", strings.Join(devs, ","))
		if cerr := clearOrphan(stale, devs); cerr != nil {
			return false, fmt.Errorf("%w -- and the orphaned bitmap of that name could not be cleared either: %v", err, cerr)
		}
		if again := start(checkpoint); again != nil {
			return false, fmt.Errorf("%w -- the orphaned bitmap of that name was cleared and the backup was refused again: %v", err, again)
		}
		trace.Info("cleared an orphaned bitmap of the same name and started the backup with its checkpoint",
			"checkpoint", checkpoint, "bitmap", stale)
		return true, nil
	}

	// Only an incremental has an earlier checkpoint to copy against. A full
	// copy without a checkpoint would leave nothing for the next run to be
	// incremental from, so it fails like any other refusal.
	if parent != "" && IsCheckpointBlockedBySnapshot(err) {
		trace.Warning("checkpoint creation blocked by an existing external snapshot on the source domain; syncing incrementally against the existing checkpoint without advancing the checkpoint chain",
			"attempted_checkpoint", checkpoint, "parent", parent, "error", err)
		if again := start(""); again != nil {
			return false, again
		}
		return false, nil
	}

	return false, err
}

// beginPullBackup makes the one libvirt call: the pull-mode backup job, and with
// it the checkpoint when one is named. checkpoint "" starts the job alone.
//
// mark names the job's exports, which is what identifies the job as this
// run's. parent is the checkpoint the copy is incremental from, "" for a full
// copy.
func beginPullBackup(dom backupStarter, mark BackupMark, checkpoint, parent, bindAddr string, port int, disks []disk.QcowDisk) error {
	backupXML := buildPullBackupXML(mark, parent, parent, bindAddr, port, disks)
	checkpointXML := ""
	if checkpoint != "" {
		checkpointXML = buildCheckpointXML(checkpoint, parent, disks)
	}
	err := dom.BackupBegin(backupXML, checkpointXML, 0)
	if err == nil {
		return nil
	}
	// Named rather than passed through raw, because the raw form is a bitmap
	// name and a disk name with no statement of what to do, and the answer is
	// always the same: the incremental history is gone, so the next run has
	// to start a new one.
	//
	// libvirt's own message is kept verbatim in both the log line and the
	// returned error. It carries which bitmap and which disk, which is the
	// part that identifies the damage, and this wrapper has no business
	// paraphrasing a string libvirt wrote in its own locale.
	if parent != "" && IsCheckpointInconsistent(err) {
		trace.Error("libvirt refused the incremental backup: the checkpoint's dirty bitmap is missing or broken",
			"checkpoint", parent,
			"libvirt_error", err.Error(),
			"remedy", "re-run with -reinit to take a fresh full copy and start a new checkpoint chain")
		return fmt.Errorf("start pull backup (tcp %s:%d): %w -- the incremental checkpoint %q no longer has a usable dirty bitmap on the source, so there is no record of what changed and this sync cannot continue incrementally. Re-run with -reinit to take a fresh full copy and begin a new checkpoint chain (xml=%s)",
			bindAddr, port, err, parent, backupXML)
	}
	return fmt.Errorf("start pull backup (tcp %s:%d): %w (xml=%s)", bindAddr, port, err, backupXML)
}
