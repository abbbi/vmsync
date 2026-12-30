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
	"sync"
	"time"
)

// errStoppedBeforeRecording ends a run at the three moments where it and the
// cleanup of a stop signal have to agree, when the cleanup was first:
//
//   - before a rebuild marks the replica: marked and then cut off before its
//     disks are set aside, the replica would stay whole under a record that
//     calls it half-written, so it is not marked (see replicaDisplacement);
//   - before the start of its backup job: the cleanup has been and gone, so a
//     job started now would be stopped by nobody, and none is started (see
//     backupStart);
//   - at the end of its copy: the cleanup took the run's checkpoint, to remove
//     it from the source, before run() could keep it (see checkpointFate).
//
// Each time nothing is recorded on the target. After the last two it goes on
// naming the checkpoint before this run's, so the next sync copies from there
// again. A rebuild stopped at the first has dropped the source's chain by
// then, so the pair still needs its rebuild: an ordinary sync finds no chain
// on the source and the replica's disks in place, and fails.
//
// main() does not count it toward -reinit-after-failures: it says that the run
// was stopped, and nothing about the replica.
var errStoppedBeforeRecording = errors.New("stopped by a signal before the copy could be recorded")

// checkpointKeepGrace is how long the cleanup gives run() to keep its
// checkpoint before removing it: see checkpointFate.discard.
const checkpointKeepGrace = 200 * time.Millisecond

// checkpointFate settles what becomes of the checkpoint a run has made on the
// source, between the two that decide it and do not wait for each other:
//
//   - run() keeps the checkpoint once every disk is copied, and goes on to
//     record it on the target as the one the next sync starts from;
//   - cleanupOrphanedCheckpoint removes it from the source when the copy did
//     not finish. It runs once run() has failed, and also in the signal
//     handler's goroutine, while run() is still going.
//
// The first to ask is told yes and the other no. That is what keeps a
// checkpoint the cleanup removes from being recorded on the target a moment
// later: a target that names a checkpoint its source no longer has is refused
// by every sync that follows, until the replica is copied in full again.
type checkpointFate struct {
	mu sync.Mutex
	// kept is closed by keep, for discard to wait on.
	kept chan struct{}
	// isKept and isDiscarded are the decision. At most one of them is true.
	isKept, isDiscarded bool
}

// newCheckpointFate returns the fate of a checkpoint nobody has decided yet.
func newCheckpointFate() *checkpointFate {
	return &checkpointFate{kept: make(chan struct{})}
}

// keep is run()'s side, asked once every disk has finished copying. It reports
// false when the cleanup has already taken the checkpoint: the run must then
// end without recording it (errStoppedBeforeRecording).
func (f *checkpointFate) keep() bool {
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.isDiscarded {
		return false
	}
	if !f.isKept {
		f.isKept = true
		close(f.kept)
	}
	return true
}

// discard is the cleanup's side, asked before it removes the checkpoint. It
// reports true when the checkpoint is the cleanup's to remove, and false when
// run() has kept it.
//
// It first gives run() up to grace to keep it. Asked from the signal handler,
// run() is still going and may be a few statements from the end of its copy: a
// checkpoint kept then is an incremental baseline saved. The wait is a courtesy
// and decides nothing: the answer is taken after it, under the lock keep takes
// too, so the two cannot both answer yes whatever run() does meanwhile.
func (f *checkpointFate) discard(grace time.Duration) bool {
	select {
	case <-f.kept:
	case <-time.After(grace):
	}
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.isKept {
		return false
	}
	f.isDiscarded = true
	return true
}
