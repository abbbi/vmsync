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
	"go/token"
	"strconv"
	"strings"
	"testing"
)

// WHAT IS READ HERE, AND WHY IT IS READ. A rebuild that ends between the record
// it writes on the replica and the first disk it sets aside leaves a whole
// replica marked half-written. Three things in run() keep a stop signal, and a
// failure on the source, from ending it there, and none of them can be run in
// a test (see runorder_test.go for why run() cannot): the order of the rebuild
// block, the question it asks before the record, and the wait of the signal
// handler. replicadisplacement_test.go tests what the two agree through; this
// file tests that run() and the handler use it where they have to. Bench stage
// 33 (phases 33j and 33k) runs both on a real pair.
//
// The blind spots are those runorder_test.go states: positions are read, not
// the conditions above them, except where a test below reads a condition out.

// callsOf returns every call under n whose function reads name, in source
// order.
func callsOf(n ast.Node, name string) []*ast.CallExpr {
	var found []*ast.CallExpr
	ast.Inspect(n, func(n ast.Node) bool {
		if call, ok := n.(*ast.CallExpr); ok && exprText(call.Fun) == name {
			found = append(found, call)
		}
		return true
	})
	return found
}

// oneCallIn returns the one call of name under n, and fails the test when
// there is none or more than one: every order below is between single calls,
// so that a second one placed elsewhere cannot stand in for the first.
func oneCallIn(t *testing.T, n ast.Node, name, where string) *ast.CallExpr {
	t.Helper()
	calls := callsOf(n, name)
	if len(calls) != 1 {
		t.Fatalf("%s calls %s %d time(s), want once", where, name, len(calls))
	}
	return calls[0]
}

// literalStartingWith returns the position of the first string literal under n
// that starts with prefix, or token.NoPos.
func literalStartingWith(n ast.Node, prefix string) token.Pos {
	pos := token.NoPos
	ast.Inspect(n, func(n ast.Node) bool {
		lit, ok := n.(*ast.BasicLit)
		if !ok || lit.Kind != token.STRING || pos != token.NoPos {
			return true
		}
		if text, err := strconv.Unquote(lit.Value); err == nil && strings.HasPrefix(text, prefix) {
			pos = lit.Pos()
		}
		return true
	})
	return pos
}

// handlerCase returns the statements the signal handler runs once it has taken
// a signal: the body of the `case sig := <-sigCh:` of its select. handler is
// the handler as the caller holds it, so that what is found here is the same
// syntax tree as what the caller found.
func handlerCase(t *testing.T, handler ast.Node) []ast.Stmt {
	t.Helper()
	var body []ast.Stmt
	ast.Inspect(handler, func(n ast.Node) bool {
		if c, ok := n.(*ast.CommClause); ok && body == nil && c.Comm != nil && receivesFrom(c.Comm, "sigCh") > 0 {
			body = c.Body
		}
		return true
	})
	if body == nil {
		t.Fatal("the signal handler has no `case sig := <-sigCh:`; if its select was rewritten, find the statements it runs for a signal here anew")
	}
	return body
}

// rebuildBlock returns the `if cfg.Reinit { ... }` of run() that replaces the
// replica, found in body, which is run()'s: the one that asks displacing.begin.
// run() asks cfg.Reinit in other places too.
func rebuildBlock(t *testing.T, body *ast.BlockStmt) *ast.IfStmt {
	t.Helper()
	var block *ast.IfStmt
	ast.Inspect(body, func(n ast.Node) bool {
		if s, ok := n.(*ast.IfStmt); ok && block == nil && exprText(s.Cond) == "cfg.Reinit" && len(callsOf(s.Body, "displacing.begin")) > 0 {
			block = s
		}
		return true
	})
	if block == nil {
		t.Fatalf("%s() has no `if cfg.Reinit { ... }` that asks displacing.begin: a rebuild marks the replica with nothing that keeps a stop signal from ending it before its disks are set aside", runFuncName)
	}
	return block
}

// THE SOURCE FIRST. Dropping the source's chain and clearing its bitmaps can
// refuse, fail and be stopped, and a rebuild that ends there must have left
// the replica as it was: no record, no definition removed, no file moved.
func TestARebuildFinishesWithTheSourceBeforeItTouchesTheTarget(t *testing.T) {
	block := rebuildBlock(t, runBody(t)).Body
	const where = "the rebuild block of run()"

	drop := oneCallIn(t, block, "dropCheckpointChain", where)
	cleared := oneCallIn(t, block, "clearOrphanBitmapsOnline", where)
	const cannotClear = "refusing to rebuild %s"
	refused := literalStartingWith(block, cannotClear)
	if refused == token.NoPos {
		t.Fatalf("the rebuild block no longer refuses with %q where a bitmap cannot be cleared; if it was reworded, name the new words here: that refusal has to come before the record", cannotClear)
	}
	if drop.Pos() > cleared.Pos() {
		t.Error("the source's orphaned bitmaps are cleared before its chain is dropped: what the drop leaves behind is what there is to clear")
	}

	var arm *ast.CallExpr
	for _, call := range callsOf(block, "armReplicaIncomplete") {
		if hasCallArgNamed(call, "reinitVerb") {
			if arm != nil {
				t.Fatal("the rebuild block marks the replica twice")
			}
			arm = call
		}
	}
	if arm == nil {
		t.Fatal("the rebuild block does not mark the replica (armReplicaIncomplete with reinitVerb)")
	}
	target := []struct {
		what string
		pos  token.Pos
	}{
		{"asks whether it has been told to stop (displacing.begin)", oneCallIn(t, block, "displacing.begin", where).Pos()},
		{"marks the replica (armReplicaIncomplete)", arm.Pos()},
		{"removes the target's definition (forceCleanTargetDomain)", oneCallIn(t, block, "forceCleanTargetDomain", where).Pos()},
		{"sweeps the restore points (sweepRestorePointsForReinit)", oneCallIn(t, block, "sweepRestorePointsForReinit", where).Pos()},
		{"displaces the delta files (displaceDeltaFiles)", oneCallIn(t, block, "displaceDeltaFiles", where).Pos()},
	}
	for _, step := range target {
		for _, before := range []struct {
			what string
			pos  token.Pos
		}{
			{"dropped the source's checkpoint chain", drop.Pos()},
			{"cleared the source's orphaned bitmaps", cleared.Pos()},
			{"refused over a bitmap it cannot clear", refused},
		} {
			if step.pos < before.pos {
				t.Errorf("a rebuild %s before it has %s: when that step fails, refuses or is stopped, the target has been touched for a rebuild that never came to replace anything", step.what, before.what)
			}
		}
	}
	// And what it does to the target keeps its own order, the record first.
	for i := 1; i < len(target); i++ {
		if target[i].pos < target[i-1].pos {
			t.Errorf("a rebuild %s before it %s", target[i].what, target[i-1].what)
		}
	}
}

// A REBUILD THAT HAS BEEN TOLD TO STOP DOES NOT MARK THE REPLICA, and one that
// goes on says for how long a stop signal has to wait for it: the question,
// the deferred end and the record are three statements that follow each other.
func TestARebuildToldToStopEndsBeforeItMarksTheReplica(t *testing.T) {
	stmts := rebuildBlock(t, runBody(t)).Body.List
	at := -1
	for i, stmt := range stmts {
		if s, ok := stmt.(*ast.IfStmt); ok && exprText(s.Cond) == "!displacing.begin(...)" {
			if at >= 0 {
				t.Fatal("the rebuild block asks displacing.begin in two if-statements")
			}
			at = i
		}
	}
	if at < 0 || at+2 >= len(stmts) {
		t.Fatal("the rebuild block has no `if !displacing.begin() { return ... }` among its own statements, followed by two more: asked inside another condition, or last, it does not stand before the record")
	}

	asked := stmts[at].(*ast.IfStmt)
	if asked.Init != nil || asked.Else != nil || len(asked.Body.List) != 1 {
		t.Fatal("`if !displacing.begin()` must hold one statement, the return, with no else: a rebuild that was told to stop and goes on marks the replica")
	}
	ret, ok := asked.Body.List[0].(*ast.ReturnStmt)
	if !ok || len(ret.Results) != 1 {
		t.Fatal("`if !displacing.begin()` does not return the run's error")
	}
	wrapped, ok := ret.Results[0].(*ast.CallExpr)
	if !ok || exprText(wrapped.Fun) != "fmt.Errorf" || len(wrapped.Args) != 2 {
		t.Fatalf("a rebuild that was told to stop does not return fmt.Errorf(format, errStoppedBeforeRecording): %s", source(ret))
	}
	if exprText(wrapped.Args[1]) != "errStoppedBeforeRecording" {
		t.Errorf("a rebuild that was told to stop returns %s, not errStoppedBeforeRecording: main() would count a stopped run toward -reinit-after-failures", exprText(wrapped.Args[1]))
	}
	if format, err := strconv.Unquote(exprText(wrapped.Args[0])); err != nil || !strings.HasPrefix(format, "%w: ") {
		t.Errorf("the error of a rebuild that was told to stop does not begin with \"%%w: \", so it does not wrap errStoppedBeforeRecording: %s", exprText(wrapped.Args[0]))
	}

	if deferred, ok := stmts[at+1].(*ast.DeferStmt); !ok || exprText(deferred.Call.Fun) != "displacing.end" || len(deferred.Call.Args) != 0 {
		t.Errorf("the statement after the question is not `defer displacing.end()`: a rebuild that fails once it has begun would keep the cleanup of a stop signal waiting for disks it will never set aside. It is: %s", source(stmts[at+1]))
	}
	marked, ok := stmts[at+2].(*ast.IfStmt)
	if !ok || marked.Init == nil {
		t.Fatalf("the statement after `defer displacing.end()` is not the record: %s", source(stmts[at+2]))
	}
	if call := initCall(marked); call == nil || exprText(call.Fun) != "armReplicaIncomplete" || !hasCallArgNamed(call, "reinitVerb") {
		t.Errorf("the statement after `defer displacing.end()` is not `if err := armReplicaIncomplete(..., reinitVerb(cfg), ...); err != nil`: whatever stands between the question and the record can fail or take time with the answer already given. It is: %s", source(marked))
	}
}

// THE STRETCH ENDS WHERE THE DISKS ARE SET ASIDE, and not when run() returns
// hours later: the loop over the disks, the end, and the line that says the
// rebuild block is over are its last three statements.
func TestTheStretchEndsWhereTheDisksAreSetAside(t *testing.T) {
	body := runBody(t)
	stmts := rebuildBlock(t, body).Body.List
	if len(stmts) < 3 {
		t.Fatal("the rebuild block has fewer than three statements")
	}
	loop, ok := stmts[len(stmts)-3].(*ast.RangeStmt)
	if !ok || exprText(loop.X) != "qcowDisks" || literalStartingWith(loop.Body, "mv -n") == token.NoPos || literalStartingWith(loop.Body, "rm -f") == token.NoPos {
		t.Fatalf("the third statement from the end of the rebuild block is not the loop that renames or removes each disk (`for ... range qcowDisks` with `mv -n` and `rm -f`): %s", source(stmts[len(stmts)-3]))
	}
	if len(callsOf(loop.Body, "displacing.end")) != 0 {
		t.Error("displacing.end is called inside the loop over the disks: the stretch would end with the first disk, and a stop signal would cut the rebuild off between two disks of one set")
	}
	ended, ok := stmts[len(stmts)-2].(*ast.ExprStmt)
	if !ok || exprText(ended.X) != "displacing.end(...)" {
		t.Errorf("the statement after the loop over the disks is not `displacing.end()`: the cleanup of a stop signal would wait its whole time for a rebuild that has long set its disks aside. It is: %s", source(stmts[len(stmts)-2]))
	}
	said, ok := stmts[len(stmts)-1].(*ast.ExprStmt)
	if !ok || literalStartingWith(said, "reinit complete, proceeding with full sync") == token.NoPos {
		t.Errorf("the last statement of the rebuild block is not the line \"reinit complete, proceeding with full sync\": %s", source(stmts[len(stmts)-1]))
	}
	// Twice in all: deferred, for a rebuild that fails, and here.
	if n := len(callsOf(body, "displacing.end")); n != 2 {
		t.Errorf("%s() calls displacing.end %d time(s), want 2: deferred right after the question, and after the loop over the disks", runFuncName, n)
	}
}

// THE SIGNAL HANDLER SAYS STOP FIRST AND WAITS BEFORE IT CANCELS. Said after
// the cleanups, a rebuild still at work on the source would mark the replica
// meanwhile. Waited for after cancel(), there is nothing left to wait for: the
// rename has failed already.
func TestTheSignalHandlerTellsARebuildToStopAndWaitsForItBeforeItCancels(t *testing.T) {
	handler := signalHandler(t).Body
	const where = "the signal handler"

	stop := oneCallIn(t, handler, "displacing.stop", where)
	settle := oneCallIn(t, handler, "displacing.settle", where)
	adds := callsOf(handler, "cleanupWg.Add")
	waits := callsOf(handler, "cleanupWg.Wait")
	cancels := callsOf(handler, "cancel")
	if len(adds) == 0 || len(waits) == 0 || len(cancels) == 0 {
		t.Fatal("the signal handler no longer runs its cleanups under cleanupWg (Add, then Wait) and then calls cancel(); if those were renamed, rename them here too")
	}

	if stop.Pos() > adds[0].Pos() {
		t.Error("the signal handler tells a rebuild to stop after it has started its cleanups: a rebuild that is still at work on the source marks the replica while they run")
	}
	if len(stop.Args) != 0 {
		t.Error("displacing.stop takes no argument: it waits for nothing")
	}
	if settle.Pos() < waits[0].Pos() {
		t.Error("the signal handler waits for a rebuild before its cleanups have ended: the guest stays suspended, and the source is given back later, for a wait that has nothing to do with it")
	}
	if settle.Pos() > cancels[0].Pos() {
		t.Error("the signal handler cancels the run's commands before it waits for a rebuild that has marked the replica: the rename fails, and the replica stays whole under a record that calls it half-written")
	}
	if len(settle.Args) != 1 || exprText(settle.Args[0]) != "displacementWait" {
		t.Error("the signal handler does not give a rebuild displacementWait to set its disks aside")
	}

	// And it says so when the wait was not enough.
	var asked *ast.IfStmt
	ast.Inspect(handler, func(n ast.Node) bool {
		if s, ok := n.(*ast.IfStmt); ok && initCall(s) == settle {
			asked = s
		}
		return true
	})
	if asked == nil {
		t.Fatal("displacing.settle is not asked as `if began, ended := displacing.settle(displacementWait); began && !ended { ... }`")
	}
	if init, ok := asked.Init.(*ast.AssignStmt); !ok || len(init.Lhs) != 2 || exprText(init.Lhs[0]) != "began" || exprText(init.Lhs[1]) != "ended" {
		t.Error("the signal handler does not keep both answers of displacing.settle (`began, ended := ...`)")
	}
	if exprText(asked.Cond) != "began && !ended" || asked.Else != nil {
		t.Errorf("what the signal handler says after displacing.settle stands under `%s`, want `began && !ended`: a rebuild cut off before its disks are set aside is the one outcome somebody has to be told of", exprText(asked.Cond))
	}
	if len(callsOf(asked.Body, "trace.Error")) != 1 {
		t.Error("a rebuild that the signal handler stopped waiting for is not said at ERROR")
	}

	// Each is a statement of the handler's own, in this order with the end of
	// its cleanups and the cancel. Under a condition, or in a goroutine of
	// its own, a call stands at the same place in the file and does nothing
	// there: a stop that is never said, a wait nobody waits for.
	stopAt, waitAt, settleAt, cancelAt := -1, -1, -1, -1
	for i, stmt := range handlerCase(t, handler) {
		switch s := stmt.(type) {
		case *ast.ExprStmt:
			if call, ok := s.X.(*ast.CallExpr); ok {
				switch call {
				case stop:
					stopAt = i
				case waits[0]:
					waitAt = i
				case cancels[0]:
					cancelAt = i
				}
			}
		case *ast.IfStmt:
			if s == asked {
				settleAt = i
			}
		}
	}
	if stopAt < 0 {
		t.Error("`displacing.stop()` is not a statement of the handler's own: under a condition or in a goroutine it may never be said, or be said too late")
	}
	if settleAt < 0 {
		t.Error("`if began, ended := displacing.settle(displacementWait); ...` is not a statement of the handler's own: in a goroutine the handler goes on to cancel() without waiting for it")
	}
	if waitAt < 0 || cancelAt < 0 {
		t.Fatal("cleanupWg.Wait() and cancel() are no longer statements of the handler's own; if the handler was restructured, read its order here anew")
	}
	if stopAt >= 0 && settleAt >= 0 && !(stopAt < waitAt && waitAt < settleAt && settleAt < cancelAt) {
		t.Errorf("the handler's own statements stand as stop %d, cleanupWg.Wait %d, settle %d, cancel %d; want them in that order", stopAt, waitAt, settleAt, cancelAt)
	}

	// Nobody else tells or waits: run() only begins and ends the stretch.
	for _, name := range []string{"displacing.stop", "displacing.settle"} {
		if n := len(callsOf(runBody(t), name)); n != 1 {
			t.Errorf("%s() calls %s %d time(s), want once, in the signal handler", runFuncName, name, n)
		}
	}
}

// holdOf returns the one `if cfg.TestFault == libvirtsync.<fault> { ... }` of
// the rebuild block, the call of holdUntil in it, and the function that call
// is given to say when the hold is over.
func holdOf(t *testing.T, block *ast.IfStmt, fault, limit, said string) (*ast.IfStmt, *ast.FuncLit) {
	t.Helper()
	cond := "cfg.TestFault == libvirtsync." + fault
	holds := ifWithCondition(block.Body, cond)
	if len(holds) != 1 {
		t.Fatalf("the rebuild block has %d `if %s`, want one", len(holds), cond)
	}
	hold := holds[0]
	if hold.Init != nil || hold.Else != nil {
		t.Fatalf("`if %s` has an init statement or an else", cond)
	}
	held := oneCallIn(t, hold.Body, "holdUntil", "the hold of "+fault)
	if len(held.Args) != 3 || exprText(held.Args[0]) != limit || exprText(held.Args[1]) != "testStallSlice" {
		t.Fatalf("the hold of %s is not holdUntil(%s, testStallSlice, func() bool { ... })", fault, limit)
	}
	over, ok := held.Args[2].(*ast.FuncLit)
	if !ok {
		t.Fatalf("the hold of %s is not given a function of its own to say when it is over", fault)
	}
	if literalStartingWith(hold.Body, said) == token.NoPos {
		t.Errorf("the hold of %s does not say %q, which is what the bench waits for before it sends its signal", fault, said)
	}
	return hold, over
}

// returned gives the text of what fn returns, when it is one function of one
// return statement at its end, and "" otherwise.
func returned(fn *ast.FuncLit) string {
	if len(fn.Body.List) == 0 {
		return ""
	}
	ret, ok := fn.Body.List[len(fn.Body.List)-1].(*ast.ReturnStmt)
	if !ok || len(ret.Results) != 1 {
		return ""
	}
	return exprText(ret.Results[0])
}

// -test=stall-after-chain-drop holds the rebuild between its work on the
// source and the question, which is the one place that tells a stop signal
// whether the source came first and whether the question is asked. It lets the
// rebuild go when the signal has ARRIVED, so that the rebuild comes to the
// question while the cleanup of that signal runs. Held until the run's
// commands are cancelled, it would come there with the process about to
// leave, and a rebuild that does not ask at all would leave the same replica.
func TestTheHoldAfterTheChainDropStandsBetweenTheSourceAndTheQuestion(t *testing.T) {
	body := runBody(t)
	block := rebuildBlock(t, body)
	hold, over := holdOf(t, block, "TestFaultStallAfterChainDrop", "testStallAfterChainDrop", "TEST FAULT stall-after-chain-drop")

	if returned(over) != "interrupted" {
		t.Errorf("the hold is over when `%s`, want when `interrupted`: that is what the signal handler sets first, before it says stop and long before it cancels", returned(over))
	}
	if len(callsOf(over.Body, "interruptedMu.Lock")) != 1 || len(callsOf(over.Body, "interruptedMu.Unlock")) != 1 {
		t.Error("the hold reads `interrupted` without interruptedMu, which the signal handler writes it under")
	}
	for _, cancelled := range []string{"ctx.Done", "ctx.Err"} {
		if len(callsOf(hold.Body, cancelled)) != 0 {
			t.Errorf("the hold asks %s: it would end when the run's commands are cancelled, which the cleanup of a stop signal does last. The rebuild would come to the question with the process about to leave", cancelled)
		}
	}

	const where = "the rebuild block of run()"
	if hold.Pos() < oneCallIn(t, block.Body, "clearOrphanBitmapsOnline", where).Pos() {
		t.Error("the hold comes before the rebuild has finished with the source: a rebuild stopped in it would not show whether the source's part comes first")
	}
	if hold.Pos() > oneCallIn(t, block.Body, "displacing.begin", where).Pos() {
		t.Error("the hold comes after the question: a stop signal sent during it finds a rebuild that has already been allowed to mark the replica")
	}
}

// -test=stall-after-record holds the rebuild right after its record, inside
// the stretch the signal handler waits for, and for a fixed time: a handler
// that does not wait cancels while the rebuild is held. The hold is the
// statement after the record, so that nothing has been done to a disk yet.
func TestTheHoldAfterTheRecordStandsInsideTheStretch(t *testing.T) {
	block := rebuildBlock(t, runBody(t))
	hold, over := holdOf(t, block, "TestFaultStallAfterRecord", "testStallAfterRecord", "TEST FAULT stall-after-record")

	if returned(over) != "ctx.Err(...) != nil" {
		t.Errorf("the hold after the record is over when `%s`, want when `ctx.Err() != nil`: it ends early only for a run whose commands are cancelled, and a signal alone does not end it", returned(over))
	}

	stmts := block.Body.List
	at := -1
	for i, stmt := range stmts {
		if s, ok := stmt.(*ast.IfStmt); ok && exprText(s.Cond) == "!displacing.begin(...)" {
			at = i
		}
	}
	if at < 0 || at+3 >= len(stmts) {
		t.Fatal("the rebuild block has no question followed by three statements")
	}
	if stmts[at+3] != ast.Stmt(hold) {
		t.Errorf("the statement after the record is not the hold of -test=stall-after-record. Before the record, the rebuild is held outside the stretch and nobody waits for it; later, a disk has been moved by the time it is held. It is: %s", source(stmts[at+3]))
	}
}

// Both faults hold a rebuild, and a run that is none never comes to either
// hold: it is refused before the rebuild block.
func TestAFaultThatHoldsARebuildIsRefusedForARunThatIsNone(t *testing.T) {
	body := runBody(t)
	block := rebuildBlock(t, body)
	const cond = "holdsARebuild(...) && !cfg.Reinit"
	refusals := ifWithCondition(body, cond)
	if len(refusals) != 1 {
		t.Fatalf("%s() has %d `if holdsARebuild(cfg.TestFault) && !cfg.Reinit`, want one: a sync that is no rebuild would run to its end with the fault never taking effect", runFuncName, len(refusals))
	}
	refusal := refusals[0]
	asked := oneCallIn(t, refusal.Cond, "holdsARebuild", "that condition")
	if len(asked.Args) != 1 || exprText(asked.Args[0]) != "cfg.TestFault" {
		t.Error("holdsARebuild is not asked about cfg.TestFault")
	}
	if refusal.Pos() > block.Pos() {
		t.Error("the fault is refused for a run that is no rebuild after the rebuild block, which that run never enters")
	}
	if len(refusal.Body.List) != 1 {
		t.Fatal("the refusal of the fault for a run that is no rebuild must hold one statement, the return")
	}
	if ret, ok := refusal.Body.List[0].(*ast.ReturnStmt); !ok || len(ret.Results) != 1 || !strings.HasPrefix(exprText(ret.Results[0]), "fmt.Errorf") {
		t.Errorf("the refusal of the fault for a run that is no rebuild does not return an error: %s", source(refusal.Body.List[0]))
	}
}

// What an ordinary sync says of a pair whose source has no chain and whose
// replica is in place. A rebuild that ended once it had dropped the source's
// chain leaves that pair, with a replica that is whole, so the message must
// not read as an invitation to remove the disk it names.
func TestTheFullSyncPreflightSaysWhatToDoWithADiskThatIsThere(t *testing.T) {
	const opening = "full sync requested but target disk already exists on target host: %s"
	said := ""
	ast.Inspect(runBody(t), func(n ast.Node) bool {
		if lit, ok := n.(*ast.BasicLit); ok && lit.Kind == token.STRING && said == "" {
			if text, err := strconv.Unquote(lit.Value); err == nil && strings.HasPrefix(text, opening) {
				said = text
			}
		}
		return true
	})
	if said == "" {
		t.Fatalf("%s() has no message that begins %q", runFuncName, opening)
	}
	for _, want := range []string{
		"That disk can be a whole replica",
		"Do not remove it by hand",
		"run -reinit, which sets that disk aside",
		"-reinit-after-failures",
	} {
		if !strings.Contains(said, want) {
			t.Errorf("the full-sync preflight does not say %q. It is what every ordinary sync says after a rebuild that ended once it had dropped the source's chain, and the disk it names is then the whole replica: %s", want, said)
		}
	}
}
