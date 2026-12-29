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
	"go/ast"
	"go/printer"
	"go/token"
	"strconv"
	"strings"
	"testing"
)

// What the commit record is, and what the next run makes of one, is decided
// and tested in commitrecord.go. These tests pin how run() and main() use it:
// the order of the steps is the mechanism, and run() needs two hypervisors to
// execute. See libvirtsync.MetadataFieldReplicaCommitting.

// hasStringLit reports whether a string literal under n contains text.
func hasStringLit(n ast.Node, text string) bool {
	found := false
	ast.Inspect(n, func(n ast.Node) bool {
		if lit, ok := n.(*ast.BasicLit); ok && lit.Kind == token.STRING {
			if s, err := strconv.Unquote(lit.Value); err == nil && strings.Contains(s, text) {
				found = true
			}
		}
		return !found
	})
	return found
}

// callsFunc reports whether a call to the function name is made under n.
func callsFunc(n ast.Node, name string) bool {
	found := false
	ast.Inspect(n, func(n ast.Node) bool {
		if call, ok := n.(*ast.CallExpr); ok && isFuncCallNamed(call, name) {
			found = true
		}
		return !found
	})
	return found
}

// source renders a node back to source on one line, for the places where a
// whole expression has to be what it is, arguments included. exprText
// abbreviates those.
func source(n ast.Node) string {
	var buf bytes.Buffer
	if err := printer.Fprint(&buf, token.NewFileSet(), n); err != nil {
		return "unprintable: " + err.Error()
	}
	return strings.Join(strings.Fields(buf.String()), " ")
}

// ifWithCondition returns the if statements under n whose condition reads
// cond, in order.
func ifWithCondition(n ast.Node, cond string) []*ast.IfStmt {
	var found []*ast.IfStmt
	ast.Inspect(n, func(n ast.Node) bool {
		if s, ok := n.(*ast.IfStmt); ok && exprText(s.Cond) == cond {
			found = append(found, s)
		}
		return true
	})
	return found
}

// initCall returns the call an `if x := f(...); cond` statement starts with,
// or nil.
func initCall(s *ast.IfStmt) *ast.CallExpr {
	a, ok := s.Init.(*ast.AssignStmt)
	if !ok || len(a.Rhs) != 1 {
		return nil
	}
	call, _ := a.Rhs[0].(*ast.CallExpr)
	return call
}

// argsText renders the arguments of a call.
func argsText(call *ast.CallExpr) string {
	args := make([]string, 0, len(call.Args))
	for _, a := range call.Args {
		args = append(args, exprText(a))
	}
	return strings.Join(args, ", ")
}

// returnsWrapped reports whether stmt is `return fmt.Errorf(...)` with a %w
// verb and err among its arguments.
func returnsWrapped(stmt ast.Stmt) bool {
	ret, ok := stmt.(*ast.ReturnStmt)
	if !ok || len(ret.Results) != 1 {
		return false
	}
	wrap, ok := ret.Results[0].(*ast.CallExpr)
	return ok && exprText(wrap.Fun) == "fmt.Errorf" && hasStringLit(wrap, "%w") && hasIdentArg(wrap, "err")
}

// commitSteps are the top-level statements of commitStaged that make up the
// life of the record there, in the order they must come.
type commitSteps struct {
	body *ast.BlockStmt
	// record is `if err := writeCommitRecord(...); err != nil`.
	record *ast.IfStmt
	// commits is the loop that runs commitCommand for every staged delta.
	commits *ast.RangeStmt
	// closed is `if err := closeCommitRecord(...); err != nil`.
	closed *ast.IfStmt
	// removal is the loop that removes the delta files.
	removal *ast.RangeStmt
}

func commitStagedSteps(t *testing.T) commitSteps {
	t.Helper()
	s := commitSteps{body: closureNamed(t, "commitStaged").Body}
	for _, stmt := range s.body.List {
		switch n := stmt.(type) {
		case *ast.IfStmt:
			call := initCall(n)
			switch {
			case call != nil && isFuncCallNamed(call, "writeCommitRecord"):
				s.record = n
			case call != nil && isFuncCallNamed(call, "closeCommitRecord"):
				s.closed = n
			}
		case *ast.RangeStmt:
			switch {
			case callsFunc(n, "commitCommand"):
				s.commits = n
			case hasStringLit(n, "rm -f "):
				s.removal = n
			}
		}
	}
	for what, missing := range map[string]bool{
		"`if err := writeCommitRecord(...); err != nil`: either the record is not written, or something decides whether it is": s.record == nil,
		"loop that runs commitCommand": s.commits == nil,
		"`if err := closeCommitRecord(...); err != nil`: either the record is never taken away there, or something decides whether it is": s.closed == nil,
		"loop of its own that removes the delta files (`rm -f`)":                                                                          s.removal == nil,
	} {
		if missing {
			t.Fatalf("commitStaged has no top-level %s. This test can only vouch for the shape it recognises", what)
		}
	}
	return s
}

// The record is on the target before the first commit starts. Written after,
// or not at all, a run that dies in its commit leaves a base the next run
// refuses for being newer than anything on record.
func TestTheCommitRecordIsWrittenBeforeTheFirstCommit(t *testing.T) {
	s := commitStagedSteps(t)

	if s.record.Pos() > s.commits.Pos() {
		t.Error("commitStaged writes the commit record after the loop that commits")
	}
	for _, stmt := range s.body.List {
		if stmt.End() <= s.record.Pos() && (callsFunc(stmt, "commitCommand") || hasStringLit(stmt, "qemu-img commit")) {
			t.Error("commitStaged commits before it writes the commit record")
		}
	}
	if got := argsText(initCall(s.record)); got != "tgtMgr, cfg.TargetDomain, devs" {
		t.Errorf("writeCommitRecord(%s), want (tgtMgr, cfg.TargetDomain, devs): the record goes onto the target domain and names the disks about to be committed", got)
	}

	// devs is every staged disk: a disk left out is one the next run does not
	// finish.
	filled := false
	for _, stmt := range s.body.List {
		loop, ok := stmt.(*ast.RangeStmt)
		if !ok || loop.Pos() > s.record.Pos() || exprText(loop.X) != "staged" || len(loop.Body.List) != 1 {
			continue
		}
		if a, ok := loop.Body.List[0].(*ast.AssignStmt); ok && len(a.Rhs) == 1 && exprText(a.Lhs[0]) == "devs" {
			if call, ok := a.Rhs[0].(*ast.CallExpr); ok && isFuncCallNamed(call, "append") && argsText(call) == "devs, s.dev" {
				filled = true
			}
		}
	}
	if !filled {
		t.Error("commitStaged does not fill devs with the dev of every staged disk before it writes the record (`for _, s := range staged { devs = append(devs, s.dev) }`)")
	}

	// A run with nothing to commit leaves commitStaged before the record: it
	// would otherwise write one that names no disk.
	nothing := false
	for _, stmt := range s.body.List {
		guard, ok := stmt.(*ast.IfStmt)
		if !ok || guard.Pos() > s.record.Pos() || exprText(guard.Cond) != "len(...) == 0" || argsText(guard.Cond.(*ast.BinaryExpr).X.(*ast.CallExpr)) != "staged" {
			continue
		}
		if ret, ok := guard.Body.List[len(guard.Body.List)-1].(*ast.ReturnStmt); ok && len(guard.Body.List) == 1 && len(ret.Results) == 1 && exprText(ret.Results[0]) == "nil" {
			nothing = true
		}
	}
	if !nothing {
		t.Error("commitStaged has no top-level `if len(staged) == 0 { return nil }` before it writes the record: a run with nothing to commit would leave a record that names no disk")
	}
}

// When the record cannot be written, nothing is committed: the deltas are
// thrown away while every base is still untouched, and the run fails. A run
// that committed anyway would do so with nothing to account for its commit.
func TestNothingIsCommittedWithoutTheCommitRecord(t *testing.T) {
	record := commitStagedSteps(t).record

	if exprText(record.Cond) != "err != nil" || record.Else != nil {
		t.Fatalf("the commit record is checked with `%s`, want `err != nil` and no else", exprText(record.Cond))
	}
	stmts := record.Body.List
	if len(stmts) != 3 {
		t.Fatalf("a record that could not be written is answered with %d statements, want 3: discard the deltas, forget them, return the error", len(stmts))
	}
	if call, ok := stmts[0].(*ast.ExprStmt); !ok || exprText(call.X) != "discardOverlays(...)" || argsText(call.X.(*ast.CallExpr)) != "staged" {
		t.Error("a record that could not be written does not start by discarding every staged delta (`discardOverlays(staged)`): the files would be left beside bases nothing was committed into")
	}
	if a, ok := stmts[1].(*ast.AssignStmt); !ok || exprText(a.Lhs[0]) != "staged" || exprText(a.Rhs[0]) != "nil" {
		t.Error("a record that could not be written does not forget the staged deltas (`staged = nil`)")
	}
	if !returnsWrapped(stmts[2]) {
		t.Error("a record that could not be written does not end commitStaged with fmt.Errorf wrapping the error: returning nil here lets the run go on to record a copy it never committed")
	}
}

// While the record is set, the delta files are what a later run finishes the
// commit from. So the commits come first, all of them; then the record is
// taken away; and only then is a delta file removed. A run that died between
// a removal and the write that takes the record away would leave a record
// with nothing to finish it from, and only a rebuild repairs that.
func TestNoDeltaIsRemovedBeforeTheRecordIsClosed(t *testing.T) {
	s := commitStagedSteps(t)

	if !(s.record.End() <= s.commits.Pos() && s.commits.End() <= s.closed.Pos() && s.closed.End() <= s.removal.Pos()) {
		t.Fatal("commitStaged does not go: write the record, commit every delta, take the record away, remove the delta files")
	}

	// Every staged delta is committed, and the loop that commits removes
	// nothing.
	if exprText(s.commits.X) != "staged" || exprText(s.commits.Key) != "_" {
		t.Errorf("the loop that commits ranges over `%s` with key `%s`, want `for _, s := range staged`", exprText(s.commits.X), exprText(s.commits.Key))
	}
	for what, found := range map[string]bool{
		"removes a file (`rm -f`)":           hasStringLit(s.commits, "rm -f"),
		"discards deltas (discardOverlays)":  callsFunc(s.commits, "discardOverlays"),
		"takes the record away":              callsFunc(s.commits, "closeCommitRecord"),
		"runs a command that is not watched": callsFunc(s.commits, "runTargetCommand"),
	} {
		if found {
			t.Errorf("the loop that commits %s: until the record is gone, every delta of this run is needed to finish its commit", what)
		}
	}

	// The record goes as the very next thing, with the times of the disks as
	// they are right after the last commit.
	for i, stmt := range s.body.List {
		if stmt == ast.Stmt(s.commits) && (i+1 >= len(s.body.List) || s.body.List[i+1] != ast.Stmt(s.closed)) {
			t.Error("something stands between the loop that commits and the write that takes the record away")
		}
	}
	if got, want := source(initCall(s.closed)), `closeCommitRecord(tgtMgr, cfg.TargetDomain, measureReplicaWrittenAt("post-commit"))`; got != want {
		t.Errorf("the record is taken away with %s, want %s", got, want)
	}
	if exprText(s.closed.Cond) != "err != nil" || s.closed.Else != nil || len(s.closed.Body.List) != 1 || !returnsWrapped(s.closed.Body.List[0]) {
		t.Error("a record that could not be taken away does not end commitStaged with fmt.Errorf wrapping the error, and nothing else: going on would remove the delta files of a record that is still there")
	}

	// Then every delta file is removed, and a removal that fails fails the run.
	if exprText(s.removal.X) != "staged" || exprText(s.removal.Key) != "_" {
		t.Errorf("the loop that removes the delta files ranges over `%s` with key `%s`, want `for _, s := range staged`", exprText(s.removal.X), exprText(s.removal.Key))
	}
	failed := ifWithCondition(s.removal, "err != nil")
	if len(failed) != 1 || len(failed[0].Body.List) != 1 {
		t.Fatal("the loop that removes the delta files does not check its one command with `err != nil`")
	}
	if ret, ok := failed[0].Body.List[0].(*ast.ReturnStmt); !ok || len(ret.Results) != 1 || exprText(ret.Results[0]) != "err" {
		t.Error("a delta file that could not be removed does not end commitStaged with that error: the run would record its checkpoint, and no later run would ever name that file again")
	}

	// And commitStaged ends there.
	last := len(s.body.List) - 1
	if s.body.List[last-2] != ast.Stmt(s.removal) {
		t.Error("something stands between the removal of the delta files and the end of commitStaged")
	}
	if a, ok := s.body.List[last-1].(*ast.AssignStmt); !ok || exprText(a.Lhs[0]) != "staged" || exprText(a.Rhs[0]) != "nil" {
		t.Error("commitStaged does not forget the staged deltas once they are committed and removed (`staged = nil`)")
	}
	if ret, ok := s.body.List[last].(*ast.ReturnStmt); !ok || len(ret.Results) != 1 || exprText(ret.Results[0]) != "nil" {
		t.Error("commitStaged does not end with `return nil`")
	}

	// Deltas are only ever discarded where no base has been touched: before
	// the record is written, or because it could not be.
	ast.Inspect(s.body, func(n ast.Node) bool {
		if call, ok := n.(*ast.CallExpr); ok && isFuncCallNamed(call, "discardOverlays") && call.Pos() > s.record.End() {
			t.Error("commitStaged discards deltas after the record is written: from there on they are what finishes the commit")
		}
		return true
	})
}

// A commit that fails, or that the run stops waiting for, ends commitStaged
// at once, with every delta of the run where it is: the one that failed, the
// ones committed before it and the ones not started. The next sync commits
// all of them again, which is what brings every disk to one point in time.
func TestACommitThatDoesNotEndWellLeavesEveryDelta(t *testing.T) {
	s := commitStagedSteps(t)

	var commit *ast.IfStmt
	for _, stmt := range s.commits.Body.List {
		if guard, ok := stmt.(*ast.IfStmt); ok {
			if call := initCall(guard); call != nil && isFuncCallNamed(call, "runTargetCommandWarnOnStall") {
				commit = guard
			}
		}
	}
	if commit == nil {
		t.Fatal("the loop that commits has no top-level `if err := runTargetCommandWarnOnStall(...); err != nil`: the commit is not watched, or its failure is not looked at")
	}
	if got, want := source(initCall(commit).Args[0]), "commitCommand(s.base, s.overlay)"; got != want {
		t.Errorf("the commit runs %s, want %s", got, want)
	}
	if exprText(commit.Cond) != "err != nil" || commit.Else != nil {
		t.Errorf("the commit is checked with `%s`, want `err != nil` and no else", exprText(commit.Cond))
	}
	if len(commit.Body.List) != 1 || !returnsWrapped(commit.Body.List[0]) {
		t.Fatal("a commit that did not end well is answered with something other than one `return fmt.Errorf(...)` wrapping the error: nothing may be removed or discarded there, and the loop may not go on to the next disk")
	}
	if !hasStringLit(commit.Body.List[0], "LEFT IN PLACE") {
		t.Error("the error of a commit that did not end well does not say that the delta files were LEFT IN PLACE")
	}
}

// The record is taken away in two places and no third: by the run that
// committed, once every commit ended, and by the finish of an interrupted
// commit, once it has committed again. Everything else that writes the
// replica's metadata leaves it.
func TestTheRecordIsClosedOnlyWhereEveryCommitEnded(t *testing.T) {
	s := commitStagedSteps(t)

	var calls []*ast.CallExpr
	ast.Inspect(runBody(t), func(n ast.Node) bool {
		if call, ok := n.(*ast.CallExpr); ok && isFuncCallNamed(call, "closeCommitRecord") {
			calls = append(calls, call)
		}
		return true
	})
	if len(calls) != 2 {
		t.Fatalf("%s() calls closeCommitRecord %d time(s), want 2: after the commits of commitStaged, and as what finishInterruptedCommit is given to close the record with", runFuncName, len(calls))
	}
	// By position: each helper parses the file anew, so the same statement is
	// two different nodes.
	inCommitStaged, handedOver := 0, 0
	for _, call := range calls {
		if call.Pos() > s.closed.Pos() && call.End() < s.closed.End() {
			inCommitStaged++
		}
	}
	ast.Inspect(runBody(t), func(n ast.Node) bool {
		kv, ok := n.(*ast.KeyValueExpr)
		if !ok || exprText(kv.Key) != "close" {
			return true
		}
		fn, ok := kv.Value.(*ast.FuncLit)
		if ok && len(fn.Body.List) == 1 && source(fn.Body.List[0]) == "return closeCommitRecord(tgtMgr, cfg.TargetDomain, stamp)" {
			handedOver++
		}
		return true
	})
	if inCommitStaged != 1 || handedOver != 1 {
		t.Errorf("closeCommitRecord is called %d time(s) by commitStaged after its commits and handed to the finish %d time(s) as `close: func(stamp string) error { return closeCommitRecord(tgtMgr, cfg.TargetDomain, stamp) }`, want 1 and 1", inCommitStaged, handedOver)
	}
}

// The stamp a run takes of its disks' file times is written on every way out
// of a run, by the signal handler too, which does not wait for run(): a
// commit may still be writing then. So it never takes the record away.
func TestTheStampNeverTakesTheRecordAway(t *testing.T) {
	closure := closureNamed(t, "recordReplicaWrittenAt")

	if got := len(closure.Type.Params.List); got != 3 {
		t.Errorf("recordReplicaWrittenAt has %d parameters, want 3 (trigger, mgr, value): a fourth is how it used to be told to take the record away", got)
	}
	if hasStringLitOrSelector(closure.Body, "MetadataFieldReplicaCommitting") {
		t.Error("recordReplicaWrittenAt names the commit record")
	}
	writes := 0
	ast.Inspect(closure.Body, func(n ast.Node) bool {
		call, ok := n.(*ast.CallExpr)
		if !ok || !isMethodCallNamed(call, "SetDomainMetadataFields") {
			return true
		}
		writes++
		if len(call.Args) != 3 || call.Ellipsis != token.NoPos {
			t.Errorf("SetDomainMetadataFields(%s) in recordReplicaWrittenAt removes fields: it must only ever set the stamp", argsText(call))
		}
		return true
	})
	if writes != 2 {
		t.Errorf("recordReplicaWrittenAt writes metadata %d time(s), want 2: the first try and the retry after a reconnect", writes)
	}

	calls := 0
	ast.Inspect(runBody(t), func(n ast.Node) bool {
		if call, ok := n.(*ast.CallExpr); ok && isFuncCallNamed(call, "recordReplicaWrittenAt") {
			calls++
			if len(call.Args) != 3 {
				t.Errorf("recordReplicaWrittenAt(%s) has %d arguments, want 3", argsText(call), len(call.Args))
			}
		}
		return true
	})
	if calls != 3 {
		t.Errorf("recordReplicaWrittenAt is called %d time(s) in %s(), want 3: after the commits, after the copy, and by the signal handler", calls, runFuncName)
	}
}

// hasStringLitOrSelector reports whether pkg.name appears under n.
func hasStringLitOrSelector(n ast.Node, name string) bool {
	found := false
	ast.Inspect(n, func(n ast.Node) bool {
		if sel, ok := n.(*ast.SelectorExpr); ok && sel.Sel.Name == name {
			found = true
		}
		return !found
	})
	return found
}

// retriedWrite checks a function of commitrecord.go that writes metadata
// once, reconnects when that failed, and writes again: both writes are the
// same, the reconnect sits between them, and the answer of the second write
// is the answer of the function. It returns the body.
//
// A version that gave up on the first failure would fail every run whose
// copy outlasted the idle libvirt link; one that swallowed the second would
// go on as if the target had been told.
func retriedWrite(t *testing.T, name, wantArgs string) *ast.BlockStmt {
	t.Helper()
	body := funcBodyNamed(reclaimWiringFile(t, "commitrecord.go"), name)
	if body == nil {
		t.Fatalf("no func %s() with a body in commitrecord.go", name)
	}

	var writes []*ast.CallExpr
	var reconnect token.Pos
	ast.Inspect(body, func(n ast.Node) bool {
		call, ok := n.(*ast.CallExpr)
		if !ok {
			return true
		}
		if isMethodCallNamed(call, "SetDomainMetadataFields") {
			writes = append(writes, call)
		}
		if exprText(call.Fun) == "mgr.Reconnect" {
			reconnect = call.Pos()
		}
		return true
	})
	if len(writes) != 2 {
		t.Fatalf("%s writes metadata %d time(s), want 2: once, and once more after a reconnect", name, len(writes))
	}
	for _, call := range writes {
		if argsText(call) != wantArgs {
			t.Errorf("%s: SetDomainMetadataFields(%s), want (%s)", name, argsText(call), wantArgs)
		}
	}
	if reconnect < writes[0].End() || reconnect > writes[1].Pos() {
		t.Errorf("%s does not reconnect between its two writes", name)
	}

	last, ok := body.List[len(body.List)-1].(*ast.ReturnStmt)
	if !ok || len(last.Results) != 1 || last.Results[0] != ast.Expr(writes[1]) {
		t.Errorf("%s does not end by returning what the second write answered: its failure would not reach the caller", name)
	}
	if early := ifWithCondition(body, "err == nil"); len(early) != 1 || len(early[0].Body.List) != 1 || exprText(early[0].Body.List[0].(*ast.ReturnStmt).Results[0]) != "nil" {
		t.Errorf("%s does not return nil as soon as its first write succeeded", name)
	}
	failed := ifWithCondition(body, "reconnErr != nil")
	if len(failed) != 1 {
		t.Fatalf("%s does not check whether the reconnect failed", name)
	}
	if ret, ok := failed[0].Body.List[len(failed[0].Body.List)-1].(*ast.ReturnStmt); !ok || len(ret.Results) != 1 || exprText(ret.Results[0]) != "fmt.Errorf(...)" || !hasStringLit(ret, "%w") {
		t.Errorf("%s: a reconnect that failed does not end it with the error of the write", name)
	}
	return body
}

// mapOfOne returns the one key and value of the map literal that the
// statement `name := map[...]...{k: v}` builds, as source.
func mapOfOne(t *testing.T, stmt ast.Stmt, name string) (key, value string) {
	t.Helper()
	decl, ok := stmt.(*ast.AssignStmt)
	if !ok || exprText(decl.Lhs[0]) != name {
		t.Fatalf("the statement does not build %s", name)
	}
	lit, ok := decl.Rhs[0].(*ast.CompositeLit)
	if !ok || len(lit.Elts) != 1 {
		t.Fatalf("%s is not a map of exactly one field", name)
	}
	kv := lit.Elts[0].(*ast.KeyValueExpr)
	return source(kv.Key), source(kv.Value)
}

// writeCommitRecord needs a libvirt connection to run, so what it does with
// one is read here.
func TestWriteCommitRecordRetriesOnceAndReportsTheRetry(t *testing.T) {
	body := retriedWrite(t, "writeCommitRecord", "mgr, domain, record")

	key, value := mapOfOne(t, body.List[0], "record")
	if key != "libvirtsync.MetadataFieldReplicaCommitting" || value != "commitRecordValue(devs)" {
		t.Errorf("the record is {%s: %s}, want {libvirtsync.MetadataFieldReplicaCommitting: commitRecordValue(devs)}", key, value)
	}
}

// closeCommitRecord takes the record away in the very write that records
// when the disks were written, the first try and the retry alike. Two writes
// could leave the record gone and the times not written: disks newer than
// anything on record, which every later run refuses.
func TestCloseCommitRecordTakesTheRecordAwayInTheWriteOfTheTimes(t *testing.T) {
	body := retriedWrite(t, "closeCommitRecord", "mgr, domain, written, libvirtsync.MetadataFieldReplicaCommitting")

	// No times, no write: TestCloseCommitRecordNeedsTheTimes asks for the
	// answer, this for where it is given.
	guard, ok := body.List[0].(*ast.IfStmt)
	if !ok || source(guard.Cond) != `stamp == ""` || len(guard.Body.List) != 1 {
		t.Fatal("closeCommitRecord does not start with `if stamp == \"\" { return ... }`")
	}
	if ret, ok := guard.Body.List[0].(*ast.ReturnStmt); !ok || len(ret.Results) != 1 || exprText(ret.Results[0]) != "errors.New(...)" {
		t.Error("closeCommitRecord with no times does not return an error before it writes anything")
	}

	key, value := mapOfOne(t, body.List[1], "written")
	if key != "libvirtsync.MetadataFieldReplicaWrittenAt" || value != "stamp" {
		t.Errorf("what is written is {%s: %s}, want {libvirtsync.MetadataFieldReplicaWrittenAt: stamp}", key, value)
	}
}

// Nothing is said about a finish before it is known that it will be made: a
// run that stands down, or that finds a delta file gone, would otherwise
// announce commits it does not run.
func TestAFinishIsOnlyAnnouncedOnceItCanBeMade(t *testing.T) {
	body := funcBodyNamed(reclaimWiringFile(t, "commitrecord.go"), "finishInterruptedCommit")
	if body == nil {
		t.Fatal("no func finishInterruptedCommit() with a body in commitrecord.go")
	}
	logs := logsIn(body)
	if len(logs) == 0 || exprText(logs[0].Fun) != "trace.Warning" {
		t.Fatal("finishInterruptedCommit does not first say, at WARNING, that it finishes a commit a previous run left")
	}
	for what, at := range map[string]token.Pos{
		"asked whether that commit still runs (commitStillRunning)": firstPos(body, func(n ast.Node) bool {
			call, ok := n.(*ast.CallExpr)
			return ok && isFuncCallNamed(call, "commitStillRunning")
		}),
		"worked out what to commit (planCommitFinish)": firstPos(body, func(n ast.Node) bool {
			call, ok := n.(*ast.CallExpr)
			return ok && isFuncCallNamed(call, "planCommitFinish")
		}),
		"looked for every delta file (RemotePathExists)": firstPos(body, func(n ast.Node) bool {
			call, ok := n.(*ast.CallExpr)
			return ok && isMethodCallNamed(call, "RemotePathExists")
		}),
	} {
		if at == token.NoPos {
			t.Fatalf("finishInterruptedCommit has no place where it has %s: this test can only vouch for the order it recognises", what)
		}
		if at > logs[0].Pos() {
			t.Errorf("finishInterruptedCommit announces the finish before it has %s", what)
		}
	}
	commits := firstPos(body, func(n ast.Node) bool {
		call, ok := n.(*ast.CallExpr)
		return ok && source(call.Fun) == "f.commit"
	})
	if commits == token.NoPos || commits < logs[0].Pos() {
		t.Error("finishInterruptedCommit commits before it has said so")
	}
}

// commitGuard returns the statement of run() that acts on a commit record:
// `if committing := commitRecordDisks(replicaCommitting); len(committing) > 0`.
func commitGuard(t *testing.T) *ast.IfStmt {
	t.Helper()
	var guard *ast.IfStmt
	for _, s := range ifWithCondition(runBody(t), "len(...) > 0") {
		if argsText(s.Cond.(*ast.BinaryExpr).X.(*ast.CallExpr)) == "committing" {
			if guard != nil {
				t.Fatalf("%s() tests `len(committing) > 0` more than once", runFuncName)
			}
			guard = s
		}
	}
	if guard == nil {
		t.Fatalf("%s() has no `if ...; len(committing) > 0`: a commit record on the target is not acted on", runFuncName)
	}
	if guard.Init == nil || source(guard.Init) != "committing := commitRecordDisks(replicaCommitting)" || guard.Else != nil {
		t.Fatalf("the statement that acts on a commit record does not start with `committing := commitRecordDisks(replicaCommitting)`, or has an else")
	}
	return guard
}

// firstPos returns the position of the first node under root that match accepts.
func firstPos(root ast.Node, match func(ast.Node) bool) token.Pos {
	at := token.NoPos
	ast.Inspect(root, func(n ast.Node) bool {
		if n != nil && at == token.NoPos && match(n) {
			at = n.Pos()
		}
		return at == token.NoPos
	})
	return at
}

// assignedFrom reports whether a statement under n assigns lhs from an
// expression whose source is rhs.
func assignedFrom(n ast.Node, lhs, rhs string) bool {
	found := false
	ast.Inspect(n, func(n ast.Node) bool {
		a, ok := n.(*ast.AssignStmt)
		if !ok || len(a.Rhs) != 1 {
			return true
		}
		names := make([]string, 0, len(a.Lhs))
		for _, l := range a.Lhs {
			names = append(names, exprText(l))
		}
		if strings.Join(names, ", ") == lhs && source(a.Rhs[0]) == rhs {
			found = true
		}
		return !found
	})
	return found
}

// A sync that finds a commit record finishes that commit before it reads
// anything else about the replica, and before it changes anything on the
// source. Finished later, the file times would be judged while the disks are
// still to be written, the pending checkpoint would be gone from the source
// for a run that may still stand down, and the copy would write its own
// delta files over the ones the finish needs.
func TestASyncFinishesAnInterruptedCommitBeforeAnythingElse(t *testing.T) {
	run := runBody(t)
	guard := commitGuard(t)

	// The record is read from the target's own definition.
	if !assignedFrom(run, "replicaCommitting, _", "libvirtsync.ParseMetadata(tgtXML, libvirtsync.MetadataFieldReplicaCommitting)") {
		t.Error("replicaCommitting is not read from the target's definition (`replicaCommitting, _ := libvirtsync.ParseMetadata(tgtXML, libvirtsync.MetadataFieldReplicaCommitting)`)")
	}

	// The finish, and what a run does with its answer.
	var finish *ast.IfStmt
	for _, stmt := range guard.Body.List {
		if s, ok := stmt.(*ast.IfStmt); ok {
			if call := initCall(s); call != nil && isFuncCallNamed(call, "finishInterruptedCommit") {
				finish = s
			}
		}
	}
	if finish == nil {
		t.Fatal("the statement that acts on a commit record holds no top-level `if err := finishInterruptedCommit(...); err != nil`")
	}
	call := initCall(finish)
	if len(call.Args) != 6 {
		t.Fatalf("finishInterruptedCommit is given %d arguments, want 6", len(call.Args))
	}
	if got := argsText(&ast.CallExpr{Fun: call.Fun, Args: append([]ast.Expr{call.Args[0]}, call.Args[2:]...)}); got != "ctx, committing, bases, lastCheckpoint, writtenAt" {
		t.Errorf("finishInterruptedCommit(%s) apart from what it is given to work with, want (ctx, committing, bases, lastCheckpoint, writtenAt)", got)
	}
	ret, ok := finish.Body.List[0].(*ast.ReturnStmt)
	if exprText(finish.Cond) != "err != nil" || len(finish.Body.List) != 1 || !ok || len(ret.Results) != 1 || exprText(ret.Results[0]) != "err" {
		t.Error("a finish that did not end well does not end the run with that very error (`return err`): wrapped away or passed over, main() cannot stand down for a commit that still runs")
	}

	// What it is given to work with: the target, the watched commit, and the
	// write that takes the record away.
	given, ok := call.Args[1].(*ast.CompositeLit)
	if !ok || exprText(given.Type) != "commitFinisher" || len(given.Elts) != 3 {
		t.Fatal("the second argument of finishInterruptedCommit is not a commitFinisher of three fields")
	}
	fields := map[string]string{}
	for _, elt := range given.Elts {
		kv := elt.(*ast.KeyValueExpr)
		if fn, ok := kv.Value.(*ast.FuncLit); ok && len(fn.Body.List) == 1 {
			fields[exprText(kv.Key)] = source(fn.Body.List[0])
		} else {
			fields[exprText(kv.Key)] = source(kv.Value)
		}
	}
	for field, want := range map[string]string{
		"runner": "targetSSHClient",
		// Watched and never signalled, exactly like the commit of a run's own
		// delta: a commit interrupted part-way is what this is here to repair.
		"commit": `return runTargetCommandWarnOnStall(commitCommand(c.base, c.delta), fmt.Sprintf("committing changes for %s", c.delta))`,
		"close":  "return closeCommitRecord(tgtMgr, cfg.TargetDomain, stamp)",
	} {
		if fields[field] != want {
			t.Errorf("commitFinisher.%s is `%s`, want `%s`", field, fields[field], want)
		}
	}

	// The disks are those of the replica's own definition, and the delta
	// files and times are named by what that same definition records.
	for lhs, rhs := range map[string]string{
		"replicaDisks, err": "disk.ParseQcowDisks(tgtXML)",
		"lastCheckpoint, _": "libvirtsync.ParseMetadata(tgtXML, libvirtsync.MetadataFieldLastCheckpoint)",
		"writtenAt, _":      "libvirtsync.ParseMetadata(tgtXML, libvirtsync.MetadataFieldReplicaWrittenAt)",
	} {
		if !assignedFrom(guard.Body, lhs, rhs) {
			t.Errorf("before the finish, `%s` is not taken from `%s`", lhs, rhs)
		}
	}
	covers := false
	for _, stmt := range guard.Body.List {
		loop, ok := stmt.(*ast.RangeStmt)
		if !ok || loop.Pos() > finish.Pos() || exprText(loop.X) != "replicaDisks" || len(loop.Body.List) != 1 {
			continue
		}
		if a, ok := loop.Body.List[0].(*ast.AssignStmt); ok && exprText(a.Lhs[0]) == "bases[d.TargetDev]" && exprText(a.Rhs[0]) == "d.Source" {
			covers = true
		}
	}
	if !covers {
		t.Error("bases is not filled with the file of every disk of the replica's definition before the finish (`for _, d := range replicaDisks { bases[d.TargetDev] = d.Source }`)")
	}

	// The finish changed what the target says, so its definition is read
	// again before anything below goes by it.
	reread := firstPos(guard.Body, func(n ast.Node) bool {
		a, ok := n.(*ast.AssignStmt)
		return ok && a.Tok == token.ASSIGN && len(a.Lhs) == 2 && exprText(a.Lhs[0]) == "tgtXML" && source(a.Rhs[0]) == "finishedDom.GetXMLDesc(libvirt.DOMAIN_XML_INACTIVE)"
	})
	if reread == token.NoPos || reread < finish.End() {
		t.Error("the target's definition is not read again after the finish (`tgtXML, err = finishedDom.GetXMLDesc(libvirt.DOMAIN_XML_INACTIVE)`): the file times would be compared with the times the target carried before the finish, and every finished disk refused")
	}
	if !assignedFrom(guard.Body, "finishedDom, err", "tgtMgr.LookupDomain(cfg.TargetDomain)") {
		t.Error("the definition is not read again through a fresh lookup (`finishedDom, err := tgtMgr.LookupDomain(cfg.TargetDomain)`): the finish may have reconnected")
	}

	// run() itself says nothing here. finishInterruptedCommit does, once it
	// knows that it finishes anything.
	if logs := logsIn(guard.Body); len(logs) != 0 {
		t.Error("run() logs inside the statement that acts on a commit record: a run that stands down would announce something it does not do")
	}

	// A replica that is running is refused before anything is committed into
	// its disks.
	running := firstPos(run, func(n ast.Node) bool { return hasOwnStringLit(n, "is active require shutoff before sync") })
	if running == token.NoPos || running > guard.Pos() {
		t.Error("the finish comes before the refusal of a target domain that is running")
	}

	// Before anything judges or changes what that commit left.
	for what, at := range map[string]token.Pos{
		"the file times of the replica are read (stat -c '%Y')": firstPos(run, func(n ast.Node) bool { return hasOwnStringLit(n, "stat -c '%Y'") }),
		"the file times are compared (targetFileNewerThanSync)": firstPos(run, func(n ast.Node) bool {
			call, ok := n.(*ast.CallExpr)
			return ok && isFuncCallNamed(call, "targetFileNewerThanSync")
		}),
		"the last checkpoint is read for the run itself (metadataEntryCheckpoint)": firstPos(run, func(n ast.Node) bool {
			a, ok := n.(*ast.AssignStmt)
			return ok && len(a.Lhs) == 2 && exprText(a.Lhs[0]) == "metadataEntryCheckpoint"
		}),
		"the pending checkpoint is dealt with (planCheckpointRecovery)": firstPos(run, func(n ast.Node) bool {
			call, ok := n.(*ast.CallExpr)
			return ok && isFuncCallNamed(call, "planCheckpointRecovery")
		}),
		"a delta file is named for the copy (deltaFile)": firstPos(run, func(n ast.Node) bool {
			call, ok := n.(*ast.CallExpr)
			return ok && isFuncCallNamed(call, "deltaFile")
		}),
	} {
		if at == token.NoPos {
			t.Fatalf("%s() has no place where %s: this test can only vouch for the order it recognises", runFuncName, what)
		}
		if at < guard.End() {
			t.Errorf("%s before the run has finished the commit a previous run left", what)
		}
	}
}

// hasOwnStringLit reports whether n is itself a string literal containing text.
func hasOwnStringLit(n ast.Node, text string) bool {
	lit, ok := n.(*ast.BasicLit)
	if !ok || lit.Kind != token.STRING {
		return false
	}
	s, err := strconv.Unquote(lit.Value)
	return err == nil && strings.Contains(s, text)
}

// No disk is excused a file newer than the time on record for it. A disk a
// commit record named has been finished by then, and the finish recorded its
// new time; a file that is newer all the same was written by somebody else.
func TestNoDiskIsExcusedANewerReplicaFile(t *testing.T) {
	run := runBody(t)

	ast.Inspect(run, func(n ast.Node) bool {
		if idx, ok := n.(*ast.IndexExpr); ok && exprText(idx.X) == "committing" {
			t.Errorf("%s() looks a disk up in the commit record (`%s`): nothing may be decided per disk from a record that is finished or refused as a whole", runFuncName, exprText(idx))
		}
		return true
	})

	var order []string
	ast.Inspect(run, func(n ast.Node) bool {
		s, ok := n.(*ast.IfStmt)
		if !ok || !strings.HasPrefix(exprText(s.Cond), "newer") {
			return true
		}
		order = append(order, exprText(s.Cond))
		if ret, ok := s.Body.List[len(s.Body.List)-1].(*ast.ReturnStmt); !ok || len(ret.Results) != 1 || exprText(ret.Results[0]) != "fmt.Errorf(...)" {
			t.Errorf("`if %s` does not end the run with an error", exprText(s.Cond))
		}
		return true
	})
	if got, want := strings.Join(order, " | "), "newer && fromWrittenAt | newer"; got != want {
		t.Errorf("the checks on a newer replica file are [%s], want [%s]", got, want)
	}
}

// The copy names its delta file the way the finish of an interrupted commit
// looks for it. Two spellings of that name would be one run writing a file
// that the next cannot find.
func TestTheCopyNamesItsDeltaFileTheWayTheFinishLooksForIt(t *testing.T) {
	named := 0
	ast.Inspect(runBody(t), func(n ast.Node) bool {
		a, ok := n.(*ast.AssignStmt)
		if !ok || len(a.Lhs) != 1 || len(a.Rhs) != 1 || exprText(a.Lhs[0]) != "targetPathInc" {
			return true
		}
		named++
		if got := source(a.Rhs[0]); got != "deltaFile(targetPath, bitmapForRead)" {
			t.Errorf("targetPathInc = %s, want deltaFile(targetPath, bitmapForRead)", got)
		}
		return true
	})
	if named == 0 {
		t.Fatalf("%s() never names targetPathInc: this test can only vouch for the name it recognises", runFuncName)
	}

	plan := funcBodyNamed(reclaimWiringFile(t, "commitrecord.go"), "planCommitFinish")
	if plan == nil {
		t.Fatal("no func planCommitFinish() with a body in commitrecord.go")
	}
	finds := false
	ast.Inspect(plan, func(n ast.Node) bool {
		if call, ok := n.(*ast.CallExpr); ok && source(call) == "deltaFile(base, lastCheckpoint)" {
			finds = true
		}
		return true
	})
	if !finds {
		t.Error("planCommitFinish does not name the delta file of a disk with deltaFile(base, lastCheckpoint)")
	}
}

// A rebuild replaces the disks and finishes nothing. The delta files beside a
// disk go first, and the way the disk goes: set aside under the name the disk
// is set aside with, or removed. A delta file that stayed where it was is one
// no later run names again, and a promotion refuses over any file named like
// one.
func TestARebuildSendsTheDeltaFilesTheWayItSendsTheirDisk(t *testing.T) {
	var loop *ast.RangeStmt
	ast.Inspect(runBody(t), func(n ast.Node) bool {
		l, ok := n.(*ast.RangeStmt)
		if ok && exprText(l.X) == "qcowDisks" && len(l.Body.List) > 0 && source(l.Body.List[0]) == "reinitTargetPath := replicaPath(cfg, d)" {
			loop = l
		}
		return true
	})
	if loop == nil || len(loop.Body.List) < 4 {
		t.Fatalf("%s() has no `for _, d := range qcowDisks` that starts with `reinitTargetPath := replicaPath(cfg, d)`: this test can only vouch for the rebuild it recognises", runFuncName)
	}

	// ONE name for where the disk goes, built once, from the stamp every disk
	// of this run shares.
	if got, want := source(loop.Body.List[1]), "reinitAside := reinitTargetPath + replacedDiskSuffix + reinitStamp"; got != want {
		t.Errorf("the rebuild goes on with `%s`, want `%s`", got, want)
	}

	// The very next thing, for every disk: ahead of the `continue` of a disk
	// that is not there, since a delta file can outlive its disk. With the
	// action the operator chose for the disk, and with the disk's own new name.
	displaced, ok := loop.Body.List[2].(*ast.IfStmt)
	if !ok || displaced.Init == nil {
		t.Fatalf("the third statement of the rebuild's loop is `%s`, want `if err := displaceDeltaFiles(...); err != nil`", source(loop.Body.List[2]))
	}
	if got, want := source(displaced.Init), "err := displaceDeltaFiles(ctx, targetSSHClient, cfg.ReplacedDiskAction, reinitTargetPath, reinitAside)"; got != want {
		t.Errorf("the delta files beside a disk are dealt with by `%s`, want `%s`", got, want)
	}
	if exprText(displaced.Cond) != "err != nil" || len(displaced.Body.List) != 1 || source(displaced.Body.List[0]) != "return err" {
		t.Error("a delta file that could not be set aside or removed does not end the rebuild with that error")
	}

	// The disk is then set aside under that same name. Two spellings would be
	// a delta file named after a disk that is somewhere else.
	renames := 0
	ast.Inspect(loop.Body, func(n ast.Node) bool {
		if a, ok := n.(*ast.AssignStmt); ok && len(a.Lhs) == 1 && exprText(a.Lhs[0]) == "cmd" && hasStringLit(a, "mv -n") {
			renames++
			if got, want := source(a.Rhs[0]), `"mv -n " + util.ShQuote(reinitTargetPath) + " " + util.ShQuote(reinitAside)`; got != want {
				t.Errorf("the disk is set aside with `%s`, want `%s`", got, want)
			}
		}
		return true
	})
	if renames != 1 {
		t.Errorf("the rebuild's loop sets a disk aside in %d places, want 1", renames)
	}
}

// A promotion refuses over any file beside a replica disk that is named
// "<disk>_...". The name a delta file is set aside with is chosen so that this
// does not find it (TestSetAsideDeltaFilesCommandOnARealShell asks the same
// pattern of real files), so the pattern has to be this one.
func TestAPromotionLooksForDeltaFilesBesideTheDiskByThisPattern(t *testing.T) {
	body := funcBodyNamed(reclaimWiringFile(t, "failover.go"), "inspectReplicaDisks")
	if body == nil {
		t.Fatal("no func inspectReplicaDisks() with a body in failover.go")
	}
	globs := 0
	ast.Inspect(body, func(n ast.Node) bool {
		if call, ok := n.(*ast.CallExpr); ok && exprText(call.Fun) == "filepath.Glob" {
			globs++
			if got, want := source(call), `filepath.Glob(d.Source + "_*")`; got != want {
				t.Errorf("inspectReplicaDisks looks for delta files with `%s`, want `%s`", got, want)
			}
		}
		return true
	})
	if globs != 1 {
		t.Errorf("inspectReplicaDisks globs in %d places, want 1", globs)
	}
}

// main() stands down for a commit that still runs before it counts failures.
// Counted, a commit that takes long reaches -reinit-after-failures and is
// answered with a full copy over the replica it is writing.
func TestMainStandsDownForARunningCommitBeforeFailuresAreCounted(t *testing.T) {
	body := funcBodyNamed(reclaimWiringFile(t, runSourceFile), "main")
	if body == nil {
		t.Fatalf("no func main() with a body in %s", runSourceFile)
	}

	var standsDown, counts token.Pos
	ast.Inspect(body, func(n ast.Node) bool {
		switch n := n.(type) {
		case *ast.IfStmt:
			if cond, ok := n.Cond.(*ast.CallExpr); ok && exprText(cond.Fun) == "errors.Is" && hasIdentArg(cond, "errReplicaCommitRunning") {
				exits := false
				ast.Inspect(n.Body, func(inner ast.Node) bool {
					if call, ok := inner.(*ast.CallExpr); ok && isMethodCallNamed(call, "Exit") && strings.Contains(exprText(call.Args[0]), "ExitBusy") {
						exits = true
					}
					return true
				})
				if exits {
					standsDown = n.Pos()
				}
			}
		case *ast.CallExpr:
			if isMethodCallNamed(n, "RecordTargetSyncFailure") {
				counts = n.Pos()
			}
		}
		return true
	})
	if standsDown == token.NoPos || counts == token.NoPos {
		t.Fatalf("main() stands down for errReplicaCommitRunning with ExitBusy: %t, counts failures: %t, want both", standsDown != token.NoPos, counts != token.NoPos)
	}
	if standsDown > counts {
		t.Error("main() counts the failure before it stands down for a commit that still runs")
	}
}
