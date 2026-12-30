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
	"sync"
	"time"

	"vmsync/pkg/libvirtsync"
)

// displacementWait is how long the cleanup of a stop signal waits for a rebuild
// that has begun to replace the replica to set its disks aside, before it
// cancels the commands of run() and the process leaves.
//
// Where a rebuild sets aside what it replaces (-replaced-disk-action=rename,
// the default), what is waited for is short: one write to the target's
// definition, with -force-clean the removal of that definition, a rename of
// the restore points, and four commands for each disk, the last of them a
// rename. Fifteen seconds is what a cleanup gives a call that is still out
// (backupStartAnswerWait, thawCallTimeout), and it leaves room for a target
// that answers slowly.
//
// Where a rebuild deletes what it replaces (-replaced-disk-action=delete), the
// restore points and the disks are removed in that stretch, and removing large
// files can take longer than this. The wait then runs out and the cleanup says
// so: the record is on a replica of which the disks not yet removed are still
// in place.
//
// It comes after the six cleanups, which have given the source back by then,
// and nothing else is waited for at that moment: a rebuild sets its disks
// aside before it freezes the guest or starts a backup job. The longest of
// those cleanups is then a call on the source and the same call once more on
// a new connection, so the whole is still over inside the thirty seconds
// vmsync-agent's unit allows a stop (TimeoutStopSec in
// contrib/systemd/vmsync-agent.service).
const displacementWait = 15 * time.Second

// testStallAfterChainDrop is how long -test=stall-after-chain-drop holds a
// rebuild that is sent no stop signal: long enough for a harness to read the
// hold in the log and send one, and short enough that a run nobody signals
// goes on by itself.
const testStallAfterChainDrop = 30 * time.Second

// testStallAfterRecord is how long -test=stall-after-record holds a rebuild
// that has written its record. Longer than the cleanup of a stop signal takes
// when nothing is in its way, so that a signal sent at the start of the hold
// finds the rebuild still held when that cleanup comes to its wait, and well
// inside displacementWait, so that the wait outlasts the hold.
const testStallAfterRecord = 3 * time.Second

// testStallSlice is how often a hold looks whether it is over.
const testStallSlice = 5 * time.Millisecond

// holdsARebuild reports whether fault is one of the two -test faults that hold
// a rebuild still. Both are refused for a run that is no rebuild, which would
// never come to the place where they take effect.
func holdsARebuild(fault string) bool {
	return fault == libvirtsync.TestFaultStallAfterChainDrop || fault == libvirtsync.TestFaultStallAfterRecord
}

// holdUntil is what those two faults hold a rebuild with. It returns as soon
// as over reports true, and after limit at the latest, and asks every slice.
func holdUntil(limit, slice time.Duration, over func() bool) {
	deadline := time.Now().Add(limit)
	for !over() && time.Now().Before(deadline) {
		time.Sleep(slice)
	}
}

// replicaDisplacement follows the stretch of a rebuild that begins right before
// it marks the replica as being replaced (armReplicaIncomplete) and ends when
// the replica's disks are set aside or removed, so that a stop signal does not
// end the run inside it.
//
// A run that ends inside it leaves the disks of the last sync under their own
// names, whole, and a record on the replica that calls them a half-written
// image and names files set aside that do not exist. A promotion is refused
// in those words, possibly with the source gone, over a replica that is
// intact. And a rebuild that follows keeps that record, so the stamp it names
// is never the one the whole replica ends up set aside under.
//
// Nothing else keeps a stop signal from ending a run there, because run() and
// the cleanup of a stop signal do not wait for each other. run() goes on while
// the cleanup runs. The cleanup then cancels every command run() still has to
// send to the target, and ends the process. A question asked in run() right
// before the record cannot close that by itself: the record is three calls to
// libvirt, and the signal can arrive during any of them.
//
// So the two agree here, as they do on the start of the backup job
// (backupStart) and on the run's checkpoint (checkpointFate):
//
//   - a rebuild that has been told to stop does not begin the stretch (begin).
//     It ends with errStoppedBeforeRecording, and has touched nothing of the
//     replica;
//   - a rebuild that has begun it gets to end it (end). The cleanup waits for
//     that, displacementWait at the most, BEFORE it cancels (settle). What the
//     run leaves then is a replica that is marked and whose disks are out of
//     the way, which is what the record says.
//
// What this does not reach: a process that is killed, a host that loses power,
// a command on the target that fails inside the stretch, a stretch that takes
// longer than the wait, and a fifth stop signal, which ends the process where
// it stands. Each can leave the record on disks that were never moved.
//
// One run begins the stretch once. The zero value is a run that has not begun
// it and has not been told to stop.
type replicaDisplacement struct {
	mu sync.Mutex
	// stopped is set by stop and by settle. No stretch begins after it.
	stopped bool
	// over is nil until the stretch begins, and closed once it has ended.
	over chan struct{}
	// ended says that over is closed, so that end closes it once.
	ended bool
}

// begin is called by a rebuild right before it marks the replica. It reports
// false when the run has been told to stop: the rebuild must then end without
// marking, having touched nothing of the replica.
func (d *replicaDisplacement) begin() bool {
	d.mu.Lock()
	defer d.mu.Unlock()
	if d.stopped {
		return false
	}
	d.over = make(chan struct{})
	return true
}

// end is called by the rebuild once the replica's disks are set aside, and
// when it fails before that: either way nothing is left for a cleanup to wait
// for. A second call does nothing, and neither does one for a stretch that
// never began, so run() can defer it right after begin and still call it where
// the stretch ends.
func (d *replicaDisplacement) end() {
	d.mu.Lock()
	defer d.mu.Unlock()
	if d.over == nil || d.ended {
		return
	}
	d.ended = true
	close(d.over)
}

// stop is the first thing the cleanup of a stop signal says: from here on no
// stretch begins. It waits for nothing, so the cleanups that give the source
// back are not held up by it.
func (d *replicaDisplacement) stop() {
	d.mu.Lock()
	defer d.mu.Unlock()
	d.stopped = true
}

// settle is called by the cleanup of a stop signal before it cancels the
// commands of run(). No stretch begins after it either. began reports whether
// one had begun: a rebuild that never came to its record has left nothing to
// wait for. A stretch that is still going on is waited for, up to wait, and
// ended reports whether it is over by then.
func (d *replicaDisplacement) settle(wait time.Duration) (began, ended bool) {
	d.mu.Lock()
	d.stopped = true
	over := d.over
	d.mu.Unlock()
	if over == nil {
		return false, false
	}

	timer := time.NewTimer(wait)
	defer timer.Stop()
	select {
	case <-over:
	case <-timer.C:
	}
	select {
	case <-over:
		return true, true
	default:
		return true, false
	}
}
