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
	"go/ast"
	"strings"
	"sync"
	"testing"
	"time"
)

// Whoever asks first decides, and the other is told no. Asking again gets the
// same answer.
func TestWhoeverAsksFirstDecidesTheCheckpointsFate(t *testing.T) {
	t.Run("run() keeps it first", func(t *testing.T) {
		f := newCheckpointFate()
		if !f.keep() {
			t.Fatal("keep() = false on a checkpoint nobody has decided: a run whose copy finished would never record it")
		}
		if f.discard(0) {
			t.Error("discard() = true after keep(): the cleanup would remove a checkpoint run() is recording on the target")
		}
		if !f.keep() {
			t.Error("a second keep() = false: a checkpoint that is kept stays kept")
		}
	})
	t.Run("the cleanup discards it first", func(t *testing.T) {
		f := newCheckpointFate()
		if !f.discard(0) {
			t.Fatal("discard() = false on a checkpoint nobody has kept: a failed run would leave its checkpoint on the source")
		}
		if f.keep() {
			t.Error("keep() = true after discard(): run() would record on the target a checkpoint the cleanup is removing from the source")
		}
		if !f.discard(0) {
			t.Error("a second discard() = false: a checkpoint that is discarded stays discarded")
		}
	})
}

// The two do not wait for each other and can ask at the same moment. Exactly
// one of them is told yes, however they interleave.
func TestKeepAndDiscardNeverBothSayYes(t *testing.T) {
	for i := 0; i < 2000; i++ {
		f := newCheckpointFate()
		var kept, discarded bool
		start := make(chan struct{})
		var wg sync.WaitGroup
		wg.Add(2)
		go func() { defer wg.Done(); <-start; kept = f.keep() }()
		go func() { defer wg.Done(); <-start; discarded = f.discard(0) }()
		close(start)
		wg.Wait()
		if kept == discarded {
			t.Fatalf("round %d: keep() = %v and discard() = %v, want exactly one of them true", i, kept, discarded)
		}
	}
}

// The cleanup gives run() a moment to keep the checkpoint, and no more than
// that moment.
func TestDiscardWaitsOnlyItsGraceForTheCopyToFinish(t *testing.T) {
	t.Run("the copy finishes within the grace", func(t *testing.T) {
		f := newCheckpointFate()
		const grace = 5 * time.Second
		answer := make(chan bool, 1)
		began := time.Now()
		go func() { answer <- f.discard(grace) }()
		time.Sleep(20 * time.Millisecond)
		if !f.keep() {
			t.Fatal("keep() = false while the cleanup was only waiting: the wait must decide nothing")
		}
		select {
		case discarded := <-answer:
			if discarded {
				t.Error("discard() = true although run() kept the checkpoint while it waited")
			}
			if took := time.Since(began); took > grace/2 {
				t.Errorf("discard() answered after %s: it has to answer as soon as the checkpoint is kept, not when its grace of %s is over", took, grace)
			}
		case <-time.After(grace):
			t.Fatal("discard() did not answer once the checkpoint was kept")
		}
	})
	t.Run("the copy does not finish", func(t *testing.T) {
		f := newCheckpointFate()
		const grace = 100 * time.Millisecond
		began := time.Now()
		if !f.discard(grace) {
			t.Error("discard() = false although nobody kept the checkpoint")
		}
		if took := time.Since(began); took < grace {
			t.Errorf("discard() answered after %s, before its grace of %s was over: a copy about to finish would lose its checkpoint", took, grace)
		} else if took > 20*grace {
			t.Errorf("discard() answered after %s for a grace of %s", took, grace)
		}
	})
	if checkpointKeepGrace != 200*time.Millisecond {
		t.Errorf("checkpointKeepGrace = %s, want 200ms: every run that fails after its backup started waits that long before it ends, and so does the cleanup of a stop signal", checkpointKeepGrace)
	}
}

// The cleanup removes the checkpoint from the source only once it has been
// told that the checkpoint is its to remove.
func TestTheCleanupRemovesACheckpointOnlyOnceItMayDiscardIt(t *testing.T) {
	cleanup := closureNamed(t, "cleanupOrphanedCheckpoint")
	var guard *ast.IfStmt
	ast.Inspect(cleanup.Body, func(n ast.Node) bool {
		if s, ok := n.(*ast.IfStmt); ok && exprText(s.Cond) == "!cptFate.discard(...)" {
			guard = s
		}
		return true
	})
	if guard == nil {
		t.Fatal("cleanupOrphanedCheckpoint does not ask `if !cptFate.discard(checkpointKeepGrace) { return }`: it would remove a checkpoint run() has kept and is recording on the target")
	}
	if ret, ok := guard.Body.List[0].(*ast.ReturnStmt); !ok || len(guard.Body.List) != 1 || len(ret.Results) != 0 || guard.Else != nil {
		t.Error("a checkpoint the cleanup may not discard is not left alone (`{ return }`)")
	}
	if asked := guard.Cond.(*ast.UnaryExpr).X.(*ast.CallExpr); len(asked.Args) != 1 || exprText(asked.Args[0]) != "checkpointKeepGrace" {
		t.Error("the cleanup does not give run() checkpointKeepGrace to keep its checkpoint")
	}

	// A run that made no checkpoint has nothing to remove and nobody to wait
	// for. The cleanup leaves before it asks: asked first, every run that is
	// refused before its backup starts would end a grace later.
	var none *ast.IfStmt
	ast.Inspect(cleanup.Body, func(n ast.Node) bool {
		if s, ok := n.(*ast.IfStmt); ok && exprText(s.Cond) == `name == "" || !advanced` {
			none = s
		}
		return true
	})
	if none == nil || none.End() > guard.Pos() {
		t.Error("cleanupOrphanedCheckpoint does not leave (`if name == \"\" || !advanced { return }`) before it asks whether the checkpoint is its to discard: a run that made no checkpoint would wait checkpointKeepGrace for one to be kept")
	} else if ret, ok := none.Body.List[0].(*ast.ReturnStmt); !ok || len(none.Body.List) != 1 || len(ret.Results) != 0 || none.Else != nil {
		t.Error("a run that made no checkpoint is not left alone by the cleanup (`{ return }`)")
	}

	removals := 0
	ast.Inspect(cleanup.Body, func(n ast.Node) bool {
		call, ok := n.(*ast.CallExpr)
		if !ok || !strings.HasPrefix(exprText(call.Fun), "libvirtsync.DeleteCheckpoint") {
			return true
		}
		removals++
		if call.Pos() < guard.End() {
			t.Errorf("cleanupOrphanedCheckpoint calls %s before it has asked whether the checkpoint is its to discard", exprText(call.Fun))
		}
		return true
	})
	if removals == 0 {
		t.Error("cleanupOrphanedCheckpoint no longer removes the checkpoint (libvirtsync.DeleteCheckpoint...); if that was renamed, rename it here too")
	}
}

// run() tells the target about its checkpoint only after it has kept it, and
// ends without telling it when the cleanup took the checkpoint first.
func TestRunRecordsItsCheckpointOnlyAfterKeepingIt(t *testing.T) {
	body := runBody(t)

	// A statement of run() itself: under a condition, a run that skipped it
	// would go on to record a checkpoint it never asked about.
	var guard *ast.IfStmt
	for _, stmt := range body.List {
		if s, ok := stmt.(*ast.IfStmt); ok && exprText(s.Cond) == "!cptFate.keep(...)" {
			guard = s
		}
	}
	if guard == nil {
		t.Fatalf("%s() has no `if !cptFate.keep() { return ... }` among its own statements: a checkpoint the cleanup of a stop signal removed from the source would still be recorded on the target, and every later sync refused", runFuncName)
	}
	if n := countMethodCalls(body, "cptFate.keep"); n != 1 {
		t.Errorf("%s() asks cptFate.keep() %d time(s), want once: the first answer is the one that holds", runFuncName, n)
	}

	stopped := false
	if len(guard.Body.List) == 1 {
		if ret, ok := guard.Body.List[0].(*ast.ReturnStmt); ok && len(ret.Results) == 1 {
			if call, ok := ret.Results[0].(*ast.CallExpr); ok && exprText(call.Fun) == "fmt.Errorf" && len(call.Args) >= 2 &&
				strings.HasPrefix(exprText(call.Args[0]), `"%w`) && exprText(call.Args[1]) == "errStoppedBeforeRecording" {
				stopped = true
			}
		}
	}
	if !stopped {
		t.Error("a run whose checkpoint was taken does not end with an error wrapping errStoppedBeforeRecording (`return fmt.Errorf(\"%w: ...\", errStoppedBeforeRecording, ...)`): main() tells it from a failed sync by that")
	}

	for _, recorder := range []string{"rp.commit", "libvirtsync.UpdateSyncMetadata", "libvirtsync.DefineDomain"} {
		found := 0
		ast.Inspect(body, func(n ast.Node) bool {
			call, ok := n.(*ast.CallExpr)
			if !ok || exprText(call.Fun) != recorder {
				return true
			}
			found++
			if call.Pos() < guard.End() {
				t.Errorf("%s() calls %s before it has kept its checkpoint", runFuncName, recorder)
			}
			return true
		})
		if found == 0 {
			t.Errorf("%s() no longer calls %s; if it was renamed, rename it here too, or this test checks nothing", runFuncName, recorder)
		}
	}
}

// countMethodCalls counts the calls under n whose function renders as name.
func countMethodCalls(n ast.Node, name string) int {
	count := 0
	ast.Inspect(n, func(n ast.Node) bool {
		if call, ok := n.(*ast.CallExpr); ok && exprText(call.Fun) == name {
			count++
		}
		return true
	})
	return count
}

// A run a stop signal ended before its copy could be recorded says nothing
// about the replica, and is not counted toward a rebuild of it.
func TestARunStoppedBeforeRecordingIsNotCountedTowardARebuild(t *testing.T) {
	body := funcBodyNamed(reclaimWiringFile(t, runSourceFile), "main")
	if body == nil {
		t.Fatalf("no func main in %s", runSourceFile)
	}
	exempt := false
	ast.Inspect(body, func(n ast.Node) bool {
		stmt, ok := n.(*ast.IfStmt)
		if !ok || !callsNamed(stmt.Body, "libvirtsync.RecordTargetSyncFailure") {
			return true
		}
		ast.Inspect(stmt.Cond, func(n ast.Node) bool {
			not, ok := n.(*ast.UnaryExpr)
			if !ok || exprText(not) != "!errors.Is(...)" {
				return true
			}
			if is := not.X.(*ast.CallExpr); len(is.Args) == 2 && exprText(is.Args[0]) == "err" && exprText(is.Args[1]) == "errStoppedBeforeRecording" {
				exempt = true
			}
			return true
		})
		return true
	})
	if !exempt {
		t.Error("main() counts a run that a stop signal ended before its copy could be recorded toward -reinit-after-failures: `!errors.Is(err, errStoppedBeforeRecording)` is not among the conditions of RecordTargetSyncFailure. Every restart of whatever launches the syncs would bring a healthy replica closer to a full copy")
	}
}
