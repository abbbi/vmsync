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
	"strings"
	"testing"
)

// run() cannot be executed in a test, so the order of what it does around the
// freeze is pinned by its shape. What the start does with libvirt is tested in
// pkg/libvirtsync, and what freezeStartThaw and sourceFreeze do with the thaw
// in sourcefreeze_test.go. Left to pin here is what only run() decides: what
// happens before the guest is frozen, that nothing which can wait happens
// while it is, and that every way out thaws.

// frozenParts are the pieces of run() that hold the guest frozen: the call to
// freezeStartThaw, the freeze it is handed and the start it is handed.
type frozenParts struct {
	call   *ast.CallExpr
	freeze *ast.FuncLit // what the variable freeze is set to
	start  *ast.FuncLit // freezeStartThaw's fourth argument
	// running is the `if freezeState == libvirt.DOMAIN_RUNNING` that sets freeze.
	running *ast.IfStmt
}

func frozenWindow(t *testing.T) frozenParts {
	t.Helper()
	var p frozenParts
	ast.Inspect(runBody(t), func(n ast.Node) bool {
		switch n := n.(type) {
		case *ast.CallExpr:
			if isFuncCallNamed(n, "freezeStartThaw") {
				if p.call != nil {
					t.Fatalf("%s() calls freezeStartThaw more than once", runFuncName)
				}
				p.call = n
			}
		case *ast.IfStmt:
			if exprText(n.Cond) != "freezeState == libvirt.DOMAIN_RUNNING" {
				return true
			}
			for _, s := range n.Body.List {
				a, ok := s.(*ast.AssignStmt)
				if ok && len(a.Lhs) == 1 && len(a.Rhs) == 1 && exprText(a.Lhs[0]) == "freeze" {
					p.freeze, _ = a.Rhs[0].(*ast.FuncLit)
					p.running = n
				}
			}
		}
		return true
	})
	if p.call == nil || p.freeze == nil {
		t.Fatalf("%s() must set freeze under `if freezeState == libvirt.DOMAIN_RUNNING` and call freezeStartThaw once", runFuncName)
	}
	if len(p.call.Args) != 6 {
		t.Fatalf("freezeStartThaw takes %d arguments in %s(), want 6", len(p.call.Args), runFuncName)
	}
	p.start, _ = p.call.Args[3].(*ast.FuncLit)
	if p.start == nil {
		t.Fatalf("freezeStartThaw's start is not a function literal in %s()", runFuncName)
	}
	return p
}

// assignsTrue returns where name is set to true, in order.
func assignsTrue(body ast.Node, name string) []token.Pos {
	var at []token.Pos
	ast.Inspect(body, func(n ast.Node) bool {
		a, ok := n.(*ast.AssignStmt)
		if ok && len(a.Lhs) == 1 && len(a.Rhs) == 1 && exprText(a.Lhs[0]) == name && exprText(a.Rhs[0]) == "true" {
			at = append(at, a.Pos())
		}
		return true
	})
	return at
}

// callsIn lists, in order, the functions and methods called anywhere under n.
func callsIn(n ast.Node) []string {
	var calls []string
	ast.Inspect(n, func(n ast.Node) bool {
		if call, ok := n.(*ast.CallExpr); ok {
			calls = append(calls, exprText(call.Fun))
		}
		return true
	})
	return calls
}

// Everything the freeze and the start do is done with the guest frozen, or
// about to be. Each call there is one of these, and nothing else.
func TestNothingThatCanWaitSitsInTheFreezeOrTheStart(t *testing.T) {
	p := frozenWindow(t)
	for _, part := range []struct {
		what     string
		body     *ast.FuncLit
		harmless map[string]bool
	}{
		{"freeze", p.freeze, map[string]bool{
			"srcFreeze.begin": true, "srcFreeze.took": true, "srcFreeze.holds": true,
			"errors.New":             true,
			"injectFreezeFault":      true,                                // -test only, and returns at once in a real run
			"injectLateFreezeAnswer": true, "lateFreezeAnswerAfter": true, // the same
			"injectLogStall":  true, // the same
			"srcDom.FSFreeze": true,
			"thawGuest":       true, // the thaw of a freeze that took too late
			"trace.Warning":   true, // a freeze that failed, which holds no guest frozen
			"setFreezeFailed": true,
		}},
		{"start", p.start, map[string]bool{
			"bkStart.begin": true, "bkStart.answered": true, // a lock taken and given back, and no call to anything
			"fmt.Errorf":              true, // a start that may not begin
			"time.Now":                true, // the instant the replica holds
			"libvirtsync.StartBackup": true,
			"injectStartFault":        true, // -test only, and nil at once in a real run
			"srcFreeze.holds":         true,
		}},
	} {
		for _, name := range callsIn(part.body.Body) {
			if !part.harmless[name] {
				t.Errorf("%s calls %s while the guest is frozen. Only the freeze and the start of the backup belong there: move it before freezeStartThaw or after it", part.what, name)
			}
		}
	}

	// checkpointAt is the instant of the start, so it is taken in the start,
	// right before libvirt is asked.
	var instant, started token.Pos
	ast.Inspect(p.start.Body, func(n ast.Node) bool {
		switch n := n.(type) {
		case *ast.AssignStmt:
			if len(n.Lhs) == 1 && len(n.Rhs) == 1 && exprText(n.Lhs[0]) == "checkpointAt" && exprText(n.Rhs[0]) == "time.Now(...)" {
				instant = n.Pos()
			}
		case *ast.CallExpr:
			if exprText(n.Fun) == "libvirtsync.StartBackup" {
				started = n.Pos()
			}
		}
		return true
	})
	if instant == token.NoPos || instant > started {
		t.Error("checkpointAt is not taken in the start, right before libvirtsync.StartBackup, so it is not the instant the replica holds")
	}
}

func TestTheIntentIsRecordedAndTheSourceAskedAgainBeforeTheFreeze(t *testing.T) {
	p := frozenWindow(t)
	freeze := p.running.Pos()

	// The intent: the pending checkpoint, written on the target.
	var intent token.Pos
	ast.Inspect(runBody(t), func(n ast.Node) bool {
		call, ok := n.(*ast.CallExpr)
		if !ok || exprText(call.Fun) != "libvirtsync.SetDomainMetadataFields" {
			return true
		}
		ast.Inspect(call, func(n ast.Node) bool {
			if kv, ok := n.(*ast.KeyValueExpr); ok && exprText(kv.Key) == "libvirtsync.MetadataFieldPendingCheckpoint" && exprText(kv.Value) == "checkpointName" {
				intent = call.Pos()
			}
			return true
		})
		return true
	})
	if intent == token.NoPos {
		t.Fatalf("%s() does not record checkpointName as the target's pending checkpoint", runFuncName)
	}
	if intent > freeze {
		t.Error("the pending checkpoint is written on the target after the freeze: the guest would sit frozen for as long as the link to the target takes")
	}

	// The second look at the source's jobs: after the intent, so that nothing
	// slow separates it from the freeze, and refusing the run when it refuses.
	asked := false
	ast.Inspect(runBody(t), func(n ast.Node) bool {
		stmt, ok := n.(*ast.IfStmt)
		if !ok || stmt.Pos() < intent || stmt.Pos() > freeze {
			return true
		}
		init, ok := stmt.Init.(*ast.AssignStmt)
		if !ok || len(init.Rhs) != 1 {
			return true
		}
		call, ok := init.Rhs[0].(*ast.CallExpr)
		if !ok || exprText(call.Fun) != "libvirtsync.EnsureSourceIdle" || exprText(stmt.Cond) != "err != nil" {
			return true
		}
		for _, s := range stmt.Body.List {
			if ret, ok := s.(*ast.ReturnStmt); ok && len(ret.Results) == 1 && exprText(ret.Results[0]) == "err" {
				asked = true
			}
		}
		return true
	})
	if !asked {
		t.Error("the source is not asked about its jobs between the intent and the freeze, with a refusal ending the run. A backup job another tool started since the first look would hold the frozen guest until the freeze timeout")
	}
}

// The one clock: -freeze-timeout, handed to the one function that freezes,
// starts and thaws.
func TestTheFreezeAndTheStartShareTheFreezeTimeout(t *testing.T) {
	p := frozenWindow(t)
	for i, want := range map[int]string{0: "freezeTimeout", 1: "freeze", 2: "srcFreeze.holds", 4: "thawSource", 5: "callOnSrcDom"} {
		if got := exprText(p.call.Args[i]); got != want {
			t.Errorf("freezeStartThaw's argument %d is %s, want %s", i, got, want)
		}
	}
	fromFlag := false
	ast.Inspect(runBody(t), func(n ast.Node) bool {
		a, ok := n.(*ast.AssignStmt)
		if !ok || len(a.Lhs) != 1 || len(a.Rhs) != 1 || exprText(a.Lhs[0]) != "freezeTimeout" {
			return true
		}
		mul, ok := a.Rhs[0].(*ast.BinaryExpr)
		if !ok || mul.Op != token.MUL || exprText(mul.Y) != "time.Second" {
			return true
		}
		if conv, ok := mul.X.(*ast.CallExpr); ok && exprText(conv.Fun) == "time.Duration" && len(conv.Args) == 1 && exprText(conv.Args[0]) == "cfg.FreezeTimeoutSec" {
			fromFlag = true
		}
		return true
	})
	if !fromFlag {
		t.Error("freezeTimeout is not time.Duration(cfg.FreezeTimeoutSec) * time.Second, so -freeze-timeout does not set how long a guest stays frozen")
	}

	// One freeze and one start in the whole of run(), each inside the function
	// freezeStartThaw is handed, so that neither can be left without its thaw.
	for _, only := range []struct {
		call string
		in   *ast.FuncLit
	}{{"srcDom.FSFreeze", p.freeze}, {"libvirtsync.StartBackup", p.start}} {
		inside, all := 0, 0
		for _, name := range callsIn(only.in.Body) {
			if name == only.call {
				inside++
			}
		}
		for _, name := range callsIn(runBody(t)) {
			if name == only.call {
				all++
			}
		}
		if inside != 1 || all != 1 {
			t.Errorf("%s() calls %s %d times, %d of them inside what freezeStartThaw is handed: want once, inside", runFuncName, only.call, all, inside)
		}
	}
}

// The freeze tells srcFreeze of every step. That is what lets a thaw asked for
// before the freeze stop it, and one asked for during it wait for its answer.
func TestTheFreezeTellsTheTrackerOfEveryStep(t *testing.T) {
	p := frozenWindow(t)
	stmts := p.freeze.Body.List

	// First of all: no freeze once a thaw has been asked for.
	first, ok := stmts[0].(*ast.IfStmt)
	if !ok || exprText(first.Cond) != "!srcFreeze.begin(...)" || len(first.Body.List) != 1 {
		t.Fatal("freeze does not begin with `if !srcFreeze.begin() { return ... }`: a signal that arrived first would be followed by a freeze nobody thaws")
	}
	if ret, ok := first.Body.List[0].(*ast.ReturnStmt); !ok || len(ret.Results) != 1 || exprText(ret.Results[0]) != "errors.New(...)" {
		t.Error("a freeze that may not begin does not end the run with an error")
	}

	// The freeze, and right after it, before anything is logged, its answer.
	at := -1
	for i, s := range stmts {
		if a, ok := s.(*ast.AssignStmt); ok && len(a.Rhs) == 1 && exprText(a.Rhs[0]) == "srcDom.FSFreeze(...)" {
			at = i
		}
	}
	if at < 0 || at+5 >= len(stmts) {
		t.Fatal("freeze has no `err := srcDom.FSFreeze(nil, 0)` followed by what is done about its answer")
	}
	// Only the two faults that take effect once the freeze has taken may stand
	// between the freeze and the tracker, and both return at once in a real run.
	late, ok := stmts[at+1].(*ast.ExprStmt)
	if !ok || exprText(late.X) != "injectLateFreezeAnswer(...)" {
		t.Fatal("the statement after the freeze is not injectLateFreezeAnswer(...), the one thing that may come before the tracker is told")
	}
	if arg := late.X.(*ast.CallExpr).Args; len(arg) != 3 || exprText(arg[0]) != "cfg.TestFault" || exprText(arg[1]) != "err == nil" || exprText(arg[2]) != "lateFreezeAnswerAfter(...)" {
		t.Error("injectLateFreezeAnswer is not called with (cfg.TestFault, err == nil, lateFreezeAnswerAfter(freezeTimeout))")
	} else if d := arg[2].(*ast.CallExpr).Args; len(d) != 1 || exprText(d[0]) != "freezeTimeout" {
		t.Error("the late answer is not timed from freezeTimeout")
	}
	stall, ok := stmts[at+2].(*ast.ExprStmt)
	if !ok || exprText(stall.X) != "injectLogStall(...)" {
		t.Fatal("the statement after injectLateFreezeAnswer is not injectLogStall(...), the other thing that may come before the tracker is told")
	}
	if arg := stall.X.(*ast.CallExpr).Args; len(arg) != 3 || exprText(arg[0]) != "cfg.TestFault" || exprText(arg[1]) != "err == nil" || exprText(arg[2]) != "testLogStall" {
		t.Error("injectLogStall is not called with (cfg.TestFault, err == nil, testLogStall)")
	}
	at += 2
	told, ok := stmts[at+1].(*ast.IfStmt)
	if !ok || exprText(told.Cond) != "srcFreeze.took(...)" {
		t.Fatal("the tracker is not told right after the freeze (`if srcFreeze.took(err == nil) { ... }`): until it knows, nobody can thaw this guest")
	}
	if arg := told.Cond.(*ast.CallExpr).Args; len(arg) != 1 || exprText(arg[0]) != "err == nil" {
		t.Error("srcFreeze.took is not told whether the freeze took (err == nil)")
	}
	if got := callsIn(told.Body); len(got) != 1 || got[0] != "thawGuest" {
		t.Errorf("a freeze that took after everybody stopped waiting must be thawed there and then, by thawGuest; found %v", got)
	}

	// A freeze that failed is not the run's failure. One that was undone
	// meanwhile is: nothing is to be started on a guest that is not frozen any
	// more.
	if f, ok := stmts[at+2].(*ast.IfStmt); !ok || exprText(f.Cond) != "err != nil" || !callsNamed(f.Body, "setFreezeFailed") {
		t.Error("a freeze that failed is not recorded with setFreezeFailed right after the tracker was told")
	} else if ret, ok := f.Body.List[len(f.Body.List)-1].(*ast.ReturnStmt); !ok || len(ret.Results) != 1 || exprText(ret.Results[0]) != "nil" {
		t.Error("a freeze that failed fails the run: a guest with no agent could never be copied")
	}
	if l, ok := stmts[len(stmts)-2].(*ast.IfStmt); !ok || exprText(l.Cond) != "!srcFreeze.holds(...)" {
		t.Error("freeze does not end by checking that the guest is still frozen (`if !srcFreeze.holds() { return ... }`): a guest a signal thawed meanwhile would get a backup started on it")
	} else if ret, ok := l.Body.List[0].(*ast.ReturnStmt); !ok || len(ret.Results) != 1 || exprText(ret.Results[0]) != "errors.New(...)" {
		t.Error("a guest thawed again before its backup could start does not end the run")
	}
}

// closureNamed returns the function literal run() assigns to name.
func closureNamed(t *testing.T, name string) *ast.FuncLit {
	t.Helper()
	var found *ast.FuncLit
	ast.Inspect(runBody(t), func(n ast.Node) bool {
		a, ok := n.(*ast.AssignStmt)
		if ok && len(a.Lhs) == 1 && len(a.Rhs) == 1 && exprText(a.Lhs[0]) == name {
			found, _ = a.Rhs[0].(*ast.FuncLit)
		}
		return true
	})
	if found == nil {
		t.Fatalf("%s() has no %s closure", runFuncName, name)
	}
	return found
}

// logsIn lists the trace calls under n, in order.
func logsIn(n ast.Node) []*ast.CallExpr {
	var logs []*ast.CallExpr
	ast.Inspect(n, func(n ast.Node) bool {
		if c, ok := n.(*ast.CallExpr); ok && strings.HasPrefix(exprText(c.Fun), "trace.") {
			logs = append(logs, c)
		}
		return true
	})
	return logs
}

// A log write waits for as long as whatever reads the log does not read. So
// nothing is logged from the freeze to the thaw: not by a freeze that took, not
// by the start, not on the way to the thaw, and not by the thaw before it has
// answered. What there is to say is said once, after it.
func TestNothingIsLoggedFromTheFreezeToTheThaw(t *testing.T) {
	p := frozenWindow(t)

	// The freeze logs one thing, the freeze that failed: no guest is held then.
	var failed *ast.IfStmt
	for _, stmt := range p.freeze.Body.List {
		if f, ok := stmt.(*ast.IfStmt); ok && exprText(f.Cond) == "err != nil" {
			failed = f
		}
	}
	if failed == nil {
		t.Fatal("freeze has no `if err != nil { ... }` for a freeze that failed")
	}
	for _, c := range logsIn(p.freeze.Body) {
		if c.Pos() < failed.Pos() || c.End() > failed.End() {
			t.Errorf("freeze logs with %s outside `if err != nil`: when the freeze took, the guest is frozen while that line is written, and for as long as nobody reads it", exprText(c.Fun))
		}
	}
	if logs := logsIn(p.start.Body); len(logs) != 0 {
		t.Errorf("start logs with %s: the guest is frozen while that line is written", exprText(logs[0].Fun))
	}
	if logs := logsIn(closureNamed(t, "thawSource").Body); len(logs) != 0 {
		t.Errorf("thawSource logs with %s on the way to the thaw", exprText(logs[0].Fun))
	}

	// thawGuest is the thaw and nothing before it.
	guest := closureNamed(t, "thawGuest")
	if len(guest.Body.List) != 1 {
		t.Fatalf("thawGuest has %d statements, want the one that thaws (`if err := callOnSrcDom(...); err != nil { ... }`): whatever comes before it is done with the guest frozen", len(guest.Body.List))
	}
	var call *ast.CallExpr
	if thaw, ok := guest.Body.List[0].(*ast.IfStmt); ok {
		if a, isAssign := thaw.Init.(*ast.AssignStmt); isAssign && len(a.Rhs) == 1 {
			call, _ = a.Rhs[0].(*ast.CallExpr)
		}
	}
	if call == nil || exprText(call.Fun) != "callOnSrcDom" || len(call.Args) != 3 {
		t.Fatal("thawGuest is not `if err := callOnSrcDom(name, timeout, func() error { ... }); err != nil { ... }`")
	}
	fn, ok := call.Args[2].(*ast.FuncLit)
	if !ok {
		t.Fatal("what thawGuest hands to callOnSrcDom is not a function literal")
	}

	// How long the guest was kept is read as the thaw is sent, first of all.
	if a, ok := fn.Body.List[0].(*ast.AssignStmt); !ok || len(a.Lhs) != 1 || exprText(a.Lhs[0]) != "freezeToThaw" || exprText(a.Rhs[0]) != "srcFreeze.sinceAsked(...)" {
		t.Error("the thaw does not begin with `freezeToThaw := srcFreeze.sinceAsked()`: read later, it would count the thaw and whatever the log held up")
	}
	var thawed, recorded token.Pos
	ast.Inspect(fn.Body, func(n ast.Node) bool {
		c, ok := n.(*ast.CallExpr)
		if !ok {
			return true
		}
		switch exprText(c.Fun) {
		case "libvirtsync.ThawFs":
			thawed = c.Pos()
		case "setThawState":
			if len(c.Args) == 1 && exprText(c.Args[0]) == "thawOK" {
				recorded = c.Pos()
			}
		}
		return true
	})
	if thawed == token.NoPos {
		t.Fatal("the thaw does not call libvirtsync.ThawFs")
	}
	var said *ast.CallExpr
	for _, c := range logsIn(fn.Body) {
		if c.Pos() < thawed {
			t.Errorf("the thaw logs with %s before libvirtsync.ThawFs: the guest stays frozen for as long as nobody reads that line", exprText(c.Fun))
		}
		if exprText(c.Fun) == "trace.Info" {
			said = c
		}
	}

	// And once it has answered: recorded first, then said, with what the lines
	// that are no longer written used to tell.
	if said == nil {
		t.Fatal("a thaw that took is not said with trace.Info: nothing in the log would tell that the guest was frozen at all")
	}
	if recorded == token.NoPos || recorded > said.Pos() {
		t.Error("a thaw that took is said before it is recorded (setThawState(thawOK)): a log nobody reads would keep it from counting")
	}
	var args []string
	for _, a := range said.Args {
		args = append(args, exprText(a))
	}
	want := []string{`"the source filesystems were frozen and are thawed again"`, `"freeze_to_thaw_ms"`, "freezeToThaw.Milliseconds(...)", `"trigger"`, "trigger"}
	if strings.Join(args, " | ") != strings.Join(want, " | ") {
		t.Errorf("a thaw that took is said with\n  %s\nwant\n  %s", strings.Join(args, " | "), strings.Join(want, " | "))
	}
}

// The thaw is handed the source's URI and the domain's name beside the run's
// own handle on it. That connection may be closed by the time the guest has to
// be thawed, which is what a restart of the libvirt daemon does to it, and
// libvirtsync.ThawFs then asks again on a new one.
func TestTheThawCanAskAgainOnANewConnection(t *testing.T) {
	var thaw *ast.CallExpr
	ast.Inspect(closureNamed(t, "thawGuest").Body, func(n ast.Node) bool {
		if c, ok := n.(*ast.CallExpr); ok && exprText(c.Fun) == "libvirtsync.ThawFs" {
			thaw = c
		}
		return true
	})
	if thaw == nil {
		t.Fatal("thawGuest does not call libvirtsync.ThawFs")
	}
	var args []string
	for _, a := range thaw.Args {
		args = append(args, exprText(a))
	}
	if got, want := strings.Join(args, ", "), "srcDom, cfg.SourceURI, cfg.SourceDomain"; got != want {
		t.Errorf("thawGuest calls libvirtsync.ThawFs(%s), want (%s): a thaw asked again anywhere else than on the source domain thaws nothing, or another guest", got, want)
	}
}

// thawSource is what the signal handler, the freeze timeout and run() all call.
func TestThawSourceAsksTheTrackerWhoThaws(t *testing.T) {
	var thaw *ast.FuncLit
	ast.Inspect(runBody(t), func(n ast.Node) bool {
		a, ok := n.(*ast.AssignStmt)
		if ok && len(a.Lhs) == 1 && len(a.Rhs) == 1 && exprText(a.Lhs[0]) == "thawSource" {
			thaw, _ = a.Rhs[0].(*ast.FuncLit)
		}
		return true
	})
	if thaw == nil || len(thaw.Body.List) != 3 {
		t.Fatalf("thawSource is not a closure of three statements in %s(): the claim, the freeze that never answered, the thaw", runFuncName)
	}
	claim, ok := thaw.Body.List[0].(*ast.AssignStmt)
	if !ok || len(claim.Lhs) != 2 || exprText(claim.Lhs[0]) != "thawNow" || exprText(claim.Lhs[1]) != "unanswered" || exprText(claim.Rhs[0]) != "srcFreeze.claim(...)" {
		t.Fatal("thawSource does not start with `thawNow, unanswered := srcFreeze.claim(...)`")
	}
	if arg := claim.Rhs[0].(*ast.CallExpr).Args; len(arg) != 1 || exprText(arg[0]) != "freezeAnswerWait(...)" {
		t.Error("a freeze still out is not waited for as long as freezeAnswerWait says")
	} else if w := arg[0].(*ast.CallExpr).Args; len(w) != 1 || exprText(w[0]) != "cfg.TestFault" {
		t.Error("freezeAnswerWait is not asked with cfg.TestFault")
	}
	never, ok := thaw.Body.List[1].(*ast.IfStmt)
	if !ok || exprText(never.Cond) != "unanswered" {
		t.Fatal("thawSource has no `if unanswered { ... }`")
	}
	recorded := false
	ast.Inspect(never.Body, func(n ast.Node) bool {
		if c, ok := n.(*ast.CallExpr); ok && exprText(c.Fun) == "setThawState" && len(c.Args) == 1 && exprText(c.Args[0]) == "thawTimedOut" {
			recorded = true
		}
		return true
	})
	if !recorded || !callsNamed(never.Body, "queueThaw") || callsNamed(never.Body, "thawGuest") {
		t.Error("a freeze that never answered must be recorded as a thaw that did not answer (thawTimedOut) and have a thaw left queued for it (queueThaw), without the thaw that cannot work yet")
	}
	if _, ok := never.Body.List[len(never.Body.List)-1].(*ast.ReturnStmt); !ok {
		t.Error("a freeze that never answered falls through to a thaw")
	}
	now, ok := thaw.Body.List[2].(*ast.IfStmt)
	if !ok || exprText(now.Cond) != "thawNow" || len(callsIn(now.Body)) != 1 || callsIn(now.Body)[0] != "thawGuest" {
		t.Error("thawSource does not end with `if thawNow { thawGuest(trigger) }`: the guest is thawed by somebody the tracker did not choose, or by nobody")
	}
}

// queueThaw is what leaves a thaw in libvirt for a freeze that is still out.
func TestTheQueuedThawIsAPlainThawLeftBehindAndItsOutcomeIsSaid(t *testing.T) {
	var queue *ast.FuncLit
	ast.Inspect(runBody(t), func(n ast.Node) bool {
		a, ok := n.(*ast.AssignStmt)
		if ok && len(a.Lhs) == 1 && len(a.Rhs) == 1 && exprText(a.Lhs[0]) == "queueThaw" {
			queue, _ = a.Rhs[0].(*ast.FuncLit)
		}
		return true
	})
	if queue == nil {
		t.Fatalf("%s() has no queueThaw closure", runFuncName)
	}
	var left *ast.CallExpr
	var thawed *ast.FuncLit
	ast.Inspect(queue.Body, func(n ast.Node) bool {
		switch n := n.(type) {
		case *ast.CallExpr:
			if exprText(n.Fun) == "leaveThawQueued" {
				left = n
			}
		case *ast.AssignStmt:
			if len(n.Lhs) == 1 && len(n.Rhs) == 1 && exprText(n.Lhs[0]) == "thawed" {
				thawed, _ = n.Rhs[0].(*ast.FuncLit)
			}
		}
		return true
	})
	if left == nil || len(left.Args) != 4 || thawed == nil {
		t.Fatal("queueThaw must define thawed and call leaveThawQueued(queuedThawWait, <the thaw>, thawed, callOnSrcDom)")
	}
	for i, want := range map[int]string{0: "queuedThawWait", 2: "thawed", 3: "callOnSrcDom"} {
		if got := exprText(left.Args[i]); got != want {
			t.Errorf("leaveThawQueued's argument %d is %s, want %s", i, got, want)
		}
	}
	// One plain thaw, not ThawFs: its retries and its alarm are for a guest
	// that is frozen, and this one is not frozen yet.
	if call, ok := left.Args[1].(*ast.FuncLit); !ok || len(callsIn(call.Body)) != 1 || callsIn(call.Body)[0] != "srcDom.FSThaw" {
		t.Error("the thaw left queued is not a single srcDom.FSThaw(nil, 0)")
	}
	ok := false
	ast.Inspect(thawed.Body, func(n ast.Node) bool {
		if c, isCall := n.(*ast.CallExpr); isCall && exprText(c.Fun) == "setThawState" && len(c.Args) == 1 && exprText(c.Args[0]) == "thawOK" {
			ok = true
		}
		return true
	})
	if !ok {
		t.Error("a queued thaw that takes is not recorded as thawOK, so the run stays an error over a guest that is thawed")
	}
	// Left queued, or refused: both are said at ERROR, since either can end with a frozen guest.
	said := 0
	ast.Inspect(queue.Body, func(n ast.Node) bool {
		if stmt, isIf := n.(*ast.IfStmt); isIf {
			cond := exprText(stmt.Cond)
			if (cond == "errors.Is(...)" || cond == "err != nil") && callsNamed(stmt.Body, "trace.Error") {
				said++
			}
		}
		return true
	})
	if said != 2 {
		t.Errorf("queueThaw says %d of its two bad outcomes at ERROR: a thaw left queued, and a thaw libvirt refused", said)
	}
}

// A refused start can leave the checkpoint, and a start given up on never
// returns to run(). So what the two cleanups go by is set, and both are
// deferred, before the start is asked: checkpointAdvanced, and the mark the job
// is stopped by. And of everything run() defers there, the thaw runs first and
// the verdict on it right after.
func TestTheCleanupsAreArmedBeforeTheStartAndTheThawRunsFirst(t *testing.T) {
	p := frozenWindow(t)
	at := assignsTrue(runBody(t), "checkpointAdvanced")
	if len(at) != 1 || at[0] > p.call.Pos() {
		t.Errorf("checkpointAdvanced must be set to true once, before freezeStartThaw: found %d, armed before it: %v", len(at), len(at) == 1 && at[0] < p.call.Pos())
	}
	marked := 0
	ast.Inspect(runBody(t), func(n ast.Node) bool {
		a, ok := n.(*ast.AssignStmt)
		if !ok || len(a.Lhs) != 1 || len(a.Rhs) != 1 || exprText(a.Lhs[0]) != "backupMark" {
			return true
		}
		marked++
		if exprText(a.Rhs[0]) != "mark" || a.Pos() > p.call.Pos() {
			t.Errorf("backupMark is set to %s, before freezeStartThaw: %v. It has to be the mark the start is handed, set before the start is asked: abortBackup stops the job by it", exprText(a.Rhs[0]), a.Pos() < p.call.Pos())
		}
		return true
	})
	if marked != 1 {
		t.Errorf("backupMark is set %d times in %s(), want once", marked, runFuncName)
	}
	// The order they are deferred in, last deferred first to run.
	var order []string
	ast.Inspect(runBody(t), func(n ast.Node) bool {
		d, ok := n.(*ast.DeferStmt)
		if !ok || d.Pos() < p.running.Pos() || d.Pos() > p.call.Pos() {
			return true
		}
		for _, name := range []string{"cleanupOrphanedCheckpoint", "abortBackup", "withThawFailure", "thawSource"} {
			if callsNamed(d, name) {
				order = append(order, name)
			}
		}
		return false
	})
	want := []string{"cleanupOrphanedCheckpoint", "abortBackup", "withThawFailure", "thawSource"}
	if len(order) != len(want) {
		t.Fatalf("deferred between the freeze being prepared and freezeStartThaw: %v, want %v", order, want)
	}
	for i := range want {
		if order[i] != want[i] {
			t.Errorf("deferred in the order %v, want %v: the thaw is deferred last so that it runs first, before cleanups that take seconds, and the verdict on the thaw right before it so that it runs right after", order, want)
			break
		}
	}
}

// The start tells bkStart of both its steps. That is what lets a cleanup asked
// for before the start keep it from being made, and one asked for during it
// wait for libvirt's answer.
func TestTheStartTellsTheTrackerWhenItBeginsAndWhenLibvirtHasAnswered(t *testing.T) {
	p := frozenWindow(t)
	stmts := p.start.Body.List

	// First of all: no start once a cleanup has been asked for.
	first, ok := stmts[0].(*ast.IfStmt)
	if !ok || exprText(first.Cond) != "!bkStart.begin(...)" || len(first.Body.List) != 1 || first.Else != nil {
		t.Fatal("start does not begin with `if !bkStart.begin() { return ... }`: a signal that arrived first would be followed by a backup job nobody stops")
	}
	stopped := false
	if ret, ok := first.Body.List[0].(*ast.ReturnStmt); ok && len(ret.Results) == 1 {
		if call, ok := ret.Results[0].(*ast.CallExpr); ok && exprText(call.Fun) == "fmt.Errorf" && len(call.Args) == 2 &&
			strings.HasPrefix(exprText(call.Args[0]), `"%w`) && exprText(call.Args[1]) == "errStoppedBeforeRecording" {
			stopped = true
		}
	}
	if !stopped {
		t.Error("a start that may not begin does not end the run with an error wrapping errStoppedBeforeRecording (`return fmt.Errorf(\"%w: ...\", errStoppedBeforeRecording)`): main() tells a run that was stopped from a failed sync by that")
	}

	// libvirt's answer is told right after the call that asks it: a -test
	// fault, or anything else that came between, would keep a cleanup waiting
	// for an answer libvirt has given.
	at := -1
	for i, s := range stmts {
		if a, ok := s.(*ast.AssignStmt); ok && len(a.Rhs) == 1 && exprText(a.Rhs[0]) == "libvirtsync.StartBackup(...)" {
			at = i
		}
	}
	if at < 0 || at+1 >= len(stmts) {
		t.Fatal("start has no `advanced, err = libvirtsync.StartBackup(...)` followed by what is done about its answer")
	}
	if told, ok := stmts[at+1].(*ast.ExprStmt); !ok || exprText(told.X) != "bkStart.answered(...)" {
		t.Error("the statement after libvirtsync.StartBackup is not `bkStart.answered()`: until the tracker knows that libvirt has answered, a cleanup waits for it, and past its wait it leaves the job on the source")
	}
	for _, step := range []string{"bkStart.begin", "bkStart.answered"} {
		if n := countMethodCalls(runBody(t), step); n != 1 {
			t.Errorf("%s() calls %s %d times, want once, in the start", runFuncName, step, n)
		}
	}
}

// onceBody returns the body of the function a closure of run() hands to
// once.Do, which has to be all that closure does.
func onceBody(t *testing.T, closure, once string) *ast.BlockStmt {
	t.Helper()
	body := closureNamed(t, closure).Body
	if len(body.List) == 1 {
		if stmt, ok := body.List[0].(*ast.ExprStmt); ok {
			if call, ok := stmt.X.(*ast.CallExpr); ok && exprText(call.Fun) == once+".Do" && len(call.Args) == 1 {
				if fn, ok := call.Args[0].(*ast.FuncLit); ok {
					return fn.Body
				}
			}
		}
	}
	t.Fatalf("%s is not `%s.Do(func() { ... })` and nothing else", closure, once)
	return nil
}

// abortBackup asks about the start before anything else, and so waits for one
// that is out. It stops the job only of a run that asked for one, and says when
// libvirt has not answered. The VM a -start run started is destroyed whatever
// came of the start.
func TestAbortBackupAsksAboutTheStartBeforeItStopsTheJob(t *testing.T) {
	body := onceBody(t, "abortBackup", "abortOnce")
	settledAt, stopAt, destroyAt := -1, -1, -1
	for i, s := range body.List {
		switch s := s.(type) {
		case *ast.AssignStmt:
			if len(s.Rhs) != 1 || exprText(s.Rhs[0]) != "bkStart.settle(...)" {
				continue
			}
			settledAt = i
			if len(s.Lhs) != 2 || exprText(s.Lhs[0]) != "asked" || exprText(s.Lhs[1]) != "answered" {
				t.Error("abortBackup does not keep both answers of bkStart.settle (`asked, answered := ...`)")
			}
			if arg := s.Rhs[0].(*ast.CallExpr).Args; len(arg) != 1 || exprText(arg[0]) != "backupStartAnswerWait" {
				t.Error("abortBackup does not give a start that is out backupStartAnswerWait to answer")
			}
		case *ast.IfStmt:
			switch exprText(s.Cond) {
			case "asked":
				stopAt = i
			case "started":
				destroyAt = i
			}
		}
	}
	if settledAt < 0 || stopAt < 0 || destroyAt < 0 {
		t.Fatalf("abortBackup must be, among its own statements, `asked, answered := bkStart.settle(backupStartAnswerWait)`, `if asked { ... }` and `if started { ... }`: found them at %d, %d, %d", settledAt, stopAt, destroyAt)
	}
	if settledAt > stopAt {
		t.Error("abortBackup looks for the job before it has asked about the start: a start that is out has made no job yet, and the one it makes is stopped by nobody")
	}
	if n := countMethodCalls(body, "bkStart.settle"); n != 1 {
		t.Errorf("abortBackup asks bkStart.settle %d times, want once", n)
	}

	stop := body.List[stopAt].(*ast.IfStmt)
	var stopped token.Pos
	for _, how := range []string{"libvirtsync.StopBackup", "libvirtsync.StopBackupViaReconnect"} {
		if in, all := countMethodCalls(stop.Body, how), countMethodCalls(body, how); in != 1 || all != 1 {
			t.Errorf("abortBackup calls %s %d times, %d of them under `if asked`: want once, under it", how, all, in)
		}
	}
	ast.Inspect(stop.Body, func(n ast.Node) bool {
		if call, ok := n.(*ast.CallExpr); ok && exprText(call.Fun) == "libvirtsync.StopBackup" {
			stopped = call.Pos()
		}
		return true
	})
	var unanswered *ast.IfStmt
	for _, s := range stop.Body.List {
		if is, ok := s.(*ast.IfStmt); ok && exprText(is.Cond) == "!answered" {
			unanswered = is
		}
	}
	if unanswered == nil || !callsNamed(unanswered.Body, "trace.Error") {
		t.Error("abortBackup does not say at ERROR that libvirt has not answered the start (`if !answered { trace.Error(...) }` under `if asked`): a job that libvirt goes on to make stays open on the source, and somebody has to know")
	} else if unanswered.Pos() > stopped {
		t.Error("that libvirt has not answered the start is said after the job is looked for: a stop that does not answer either would be killed with nothing said")
	}

	// How long the stop waited for the start is said with it, counted from
	// before the wait: it is what tells a stop that waited for libvirt from
	// one that hung.
	timed := false
	for _, s := range body.List[:settledAt] {
		if a, ok := s.(*ast.AssignStmt); ok && len(a.Lhs) == 1 && len(a.Rhs) == 1 && exprText(a.Lhs[0]) == "waitBegan" && exprText(a.Rhs[0]) == "time.Now(...)" {
			timed = true
		}
	}
	said := false
	for _, l := range logsIn(stop.Body) {
		if exprText(l.Fun) != "trace.Info" || len(l.Args) == 0 || exprText(l.Args[0]) != `"stopping libvirt backup job"` {
			continue
		}
		for i := 1; i+1 < len(l.Args); i += 2 {
			if exprText(l.Args[i]) == `"waited_for_start_ms"` && exprText(l.Args[i+1]) == "time.Since(...).Milliseconds(...)" {
				if since := l.Args[i+1].(*ast.CallExpr).Fun.(*ast.SelectorExpr).X.(*ast.CallExpr).Args; len(since) == 1 && exprText(since[0]) == "waitBegan" {
					said = true
				}
			}
		}
	}
	if !timed || !said {
		t.Errorf("abortBackup takes waitBegan := time.Now() before it asks about the start: %v, and says \"waited_for_start_ms\", time.Since(waitBegan).Milliseconds() with \"stopping libvirt backup job\": %v", timed, said)
	}

	if countMethodCalls(stop.Body, "srcDom.Destroy") != 0 || countMethodCalls(body.List[destroyAt], "srcDom.Destroy") != 1 {
		t.Error("the VM a -start run started is not destroyed under `if started`, apart from `if asked`: a run stopped before it asked for its start would leave that VM running")
	}
}

// cleanupOrphanedCheckpoint asks about the start before it reads anything:
// libvirt makes the checkpoint in the same call as the job, and what the start
// left can only be read once it has answered. A run that never asked for its
// start has no checkpoint to look for.
func TestTheCheckpointCleanupAsksAboutTheStartBeforeItReadsWhatWasLeft(t *testing.T) {
	body := onceBody(t, "cleanupOrphanedCheckpoint", "checkpointCleanupOnce")
	first, ok := body.List[0].(*ast.IfStmt)
	if !ok || first.Init == nil || exprText(first.Cond) != "!asked" || first.Else != nil {
		t.Fatal("cleanupOrphanedCheckpoint does not begin with `if asked, _ := bkStart.settle(backupStartAnswerWait); !asked { return }`: a checkpoint libvirt is still making can neither be found nor removed")
	}
	if init, ok := first.Init.(*ast.AssignStmt); !ok || len(init.Lhs) != 2 || exprText(init.Lhs[0]) != "asked" || len(init.Rhs) != 1 || exprText(init.Rhs[0]) != "bkStart.settle(...)" {
		t.Error("what cleanupOrphanedCheckpoint asks first is not bkStart.settle")
	} else if arg := init.Rhs[0].(*ast.CallExpr).Args; len(arg) != 1 || exprText(arg[0]) != "backupStartAnswerWait" {
		t.Error("cleanupOrphanedCheckpoint does not give a start that is out backupStartAnswerWait to answer")
	}
	if ret, ok := first.Body.List[0].(*ast.ReturnStmt); !ok || len(first.Body.List) != 1 || len(ret.Results) != 0 {
		t.Error("a run that never asked for its start is not left alone by cleanupOrphanedCheckpoint (`{ return }`)")
	}
	if n := countMethodCalls(body, "bkStart.settle"); n != 1 {
		t.Errorf("cleanupOrphanedCheckpoint asks bkStart.settle %d times, want once", n)
	}
}

// A guest that was not thawed is the run's error, whatever else it achieved.
func TestAGuestThatWasNotThawedIsTheRunsError(t *testing.T) {
	found := false
	ast.Inspect(runBody(t), func(n ast.Node) bool {
		d, ok := n.(*ast.DeferStmt)
		if !ok {
			return true
		}
		ast.Inspect(d, func(n ast.Node) bool {
			a, ok := n.(*ast.AssignStmt)
			if !ok || len(a.Lhs) != 1 || len(a.Rhs) != 1 || exprText(a.Lhs[0]) != "runErr" {
				return true
			}
			call, ok := a.Rhs[0].(*ast.CallExpr)
			if ok && exprText(call.Fun) == "withThawFailure" && len(call.Args) == 2 && exprText(call.Args[0]) == "runErr" && exprText(call.Args[1]) == "thaw.state(...)" {
				found = true
			}
			return true
		})
		return true
	})
	if !found {
		t.Errorf("%s() does not defer `runErr = withThawFailure(runErr, thaw.state())`: a run could report success over a guest it left frozen", runFuncName)
	}

	// And main() does not count a run whose only failure is the thaw toward a
	// rebuild of a replica that is good.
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
			if !ok || not.Op != token.NOT {
				return true
			}
			if is, ok := not.X.(*ast.CallExpr); ok && exprText(is.Fun) == "errors.Is" && len(is.Args) == 2 && exprText(is.Args[0]) == "err" && exprText(is.Args[1]) == "errThawFailed" {
				exempt = true
			}
			return true
		})
		return true
	})
	if !exempt {
		t.Error("main() counts a run that only failed to thaw its guest toward -reinit-after-failures: `!errors.Is(err, errThawFailed)` is not among the conditions of RecordTargetSyncFailure")
	}
}

// -freeze-timeout is an option of main()'s, refused when nothing could be
// frozen in the time it gives.
func TestTheFreezeTimeoutIsAnOptionAndIsValidated(t *testing.T) {
	file := reclaimWiringFile(t, runSourceFile)
	declared, validated := false, false
	ast.Inspect(file, func(n ast.Node) bool {
		call, ok := n.(*ast.CallExpr)
		if !ok {
			return true
		}
		switch exprText(call.Fun) {
		case "fs.IntVar":
			if len(call.Args) == 4 && exprText(call.Args[1]) == `"freeze-timeout"` && exprText(call.Args[2]) == "defaultFreezeTimeoutSec" {
				if addr, ok := call.Args[0].(*ast.UnaryExpr); ok && exprText(addr.X) == "cfg.FreezeTimeoutSec" {
					declared = true
				}
			}
		case "validateFreezeTimeout":
			if len(call.Args) == 1 && exprText(call.Args[0]) == "cfg.FreezeTimeoutSec" {
				validated = true
			}
		}
		return true
	})
	if !declared {
		t.Error(`no fs.IntVar(&cfg.FreezeTimeoutSec, "freeze-timeout", defaultFreezeTimeoutSec, ...) in main.go`)
	}
	if !validated {
		t.Error("cfg.FreezeTimeoutSec is never handed to validateFreezeTimeout")
	}
	body := funcBodyNamed(file, "main")
	refuses := false
	ast.Inspect(body, func(n ast.Node) bool {
		stmt, ok := n.(*ast.IfStmt)
		if !ok {
			return true
		}
		if init, ok := stmt.Init.(*ast.AssignStmt); ok && len(init.Rhs) == 1 && exprText(init.Rhs[0]) == "validateFreezeTimeout(...)" &&
			exprText(stmt.Cond) == "err != nil" && callsNamed(stmt.Body, "os.Exit") {
			refuses = true
		}
		return true
	})
	if !refuses {
		t.Error("main() does not exit on a -freeze-timeout that validateFreezeTimeout refuses")
	}
}

// What the start is handed decides which checkpoint is made, what the copy is
// incremental from and which job is this run's. All of it is this run's own.
func TestTheStartIsHandedThisRunsOwnMarkParentAndDisks(t *testing.T) {
	var started *ast.CallExpr
	var mark *ast.CompositeLit
	ast.Inspect(runBody(t), func(n ast.Node) bool {
		switch n := n.(type) {
		case *ast.CallExpr:
			if exprText(n.Fun) == "libvirtsync.StartBackup" {
				started = n
			}
		case *ast.AssignStmt:
			if len(n.Lhs) == 1 && len(n.Rhs) == 1 && exprText(n.Lhs[0]) == "mark" {
				mark, _ = n.Rhs[0].(*ast.CompositeLit)
			}
		}
		return true
	})
	if started == nil || mark == nil {
		t.Fatalf("%s() must build mark from a libvirtsync.BackupMark literal and call libvirtsync.StartBackup", runFuncName)
	}
	want := []string{"srcDom", "mark", "parent", "cfg.SourceNBDBind", "cfg.SourceNBDPort", "qcowDisks"}
	if len(started.Args) != len(want) {
		t.Fatalf("libvirtsync.StartBackup takes %d arguments, want %d", len(started.Args), len(want))
	}
	for i, w := range want {
		if got := exprText(started.Args[i]); got != w {
			t.Errorf("libvirtsync.StartBackup's argument %d is %s, want %s", i, got, w)
		}
	}
	fields := map[string]string{}
	for _, e := range mark.Elts {
		if kv, ok := e.(*ast.KeyValueExpr); ok {
			fields[exprText(kv.Key)] = exprText(kv.Value)
		}
	}
	if exprText(mark.Type) != "libvirtsync.BackupMark" || len(fields) != 2 || fields["Host"] != "markHost" || fields["Checkpoint"] != "checkpointName" {
		t.Errorf("mark is %s%v, want libvirtsync.BackupMark{Host: markHost, Checkpoint: checkpointName}: the checkpoint it names is the one the start creates", exprText(mark.Type), fields)
	}
}

// A refused start is looked into with the guest running again.
func TestAFailedStartIsDiagnosedOnlyAfterTheThaw(t *testing.T) {
	p := frozenWindow(t)
	var failed *ast.IfStmt
	ast.Inspect(runBody(t), func(n ast.Node) bool {
		if stmt, ok := n.(*ast.IfStmt); ok && failed == nil && stmt.Pos() > p.call.End() && exprText(stmt.Cond) == "startErr != nil" {
			failed = stmt
		}
		return true
	})
	if failed == nil {
		t.Fatalf("%s() has no `if startErr != nil` after freezeStartThaw", runFuncName)
	}
	last, ok := failed.Body.List[len(failed.Body.List)-1].(*ast.ReturnStmt)
	if !ok || len(last.Results) != 1 || exprText(last.Results[0]) != "startErr" {
		t.Error("a failed start does not end the run with its own error")
	}
	if !callsNamed(failed.Body, "libvirtsync.SourceSnapshotOverlays") {
		t.Error("a failed start is no longer asked whether a snapshot explains it")
	}
}

// checkpointAdvanced is armed before the start. A start that made no
// checkpoint has to take it back, or the run records a checkpoint that does
// not exist as the replica's.
func TestAStartThatMadeNoCheckpointTakesTheFlagBack(t *testing.T) {
	p := frozenWindow(t)
	taken := false
	ast.Inspect(runBody(t), func(n ast.Node) bool {
		stmt, ok := n.(*ast.IfStmt)
		if !ok || stmt.Pos() < p.call.End() || exprText(stmt.Cond) != "!advanced" {
			return true
		}
		ast.Inspect(stmt.Body, func(n ast.Node) bool {
			a, ok := n.(*ast.AssignStmt)
			if ok && len(a.Lhs) == 1 && len(a.Rhs) == 1 && exprText(a.Lhs[0]) == "checkpointAdvanced" && exprText(a.Rhs[0]) == "false" {
				taken = true
			}
			return true
		})
		return true
	})
	if !taken {
		t.Errorf("%s() has no `if !advanced { ... checkpointAdvanced = false ... }` after freezeStartThaw", runFuncName)
	}
}

// What an incremental reads and whether the source counts as stopped are both
// settled before the freeze, from what the run already knows.
func TestWhatIsSettledBeforeTheFreeze(t *testing.T) {
	p := frozenWindow(t)
	settled := map[string]string{}
	ast.Inspect(runBody(t), func(n ast.Node) bool {
		a, ok := n.(*ast.AssignStmt)
		if !ok || len(a.Lhs) != 1 || len(a.Rhs) != 1 || a.Pos() > p.running.Pos() {
			return true
		}
		switch name := exprText(a.Lhs[0]); name {
		case "sourceStoppedAtCheckpoint":
			settled[name] = exprText(a.Rhs[0])
		case "bitmapForRead":
			settled[name] += exprText(a.Rhs[0]) + ";"
		}
		return true
	})
	if got, want := settled["sourceStoppedAtCheckpoint"], "freezeState == libvirt.DOMAIN_SHUTOFF"; got != want {
		t.Errorf("sourceStoppedAtCheckpoint is %q, want %q: SHUTOFF and nothing else, read from the state asked for the freeze", got, want)
	}
	if got, want := settled["bitmapForRead"], "checkpointName;parent;"; got != want {
		t.Errorf("bitmapForRead is assigned %q, want %q: a full copy reads the new checkpoint's bitmap, an incremental its parent's", got, want)
	}
}

// The faults take effect where their names say: the slow freeze right before
// the freeze is asked for, the two about the start once libvirt has accepted
// it, and only then, since over a real refusal they would hide it.
func TestTheFaultsAreInjectedWhereTheirNamesSay(t *testing.T) {
	p := frozenWindow(t)

	var slowFreeze, froze token.Pos
	var freezeArgs []ast.Expr
	ast.Inspect(p.freeze.Body, func(n ast.Node) bool {
		if c, ok := n.(*ast.CallExpr); ok {
			switch exprText(c.Fun) {
			case "injectFreezeFault":
				slowFreeze, freezeArgs = c.Pos(), c.Args
			case "srcDom.FSFreeze":
				froze = c.Pos()
			}
		}
		return true
	})
	if slowFreeze == token.NoPos || slowFreeze > froze || len(freezeArgs) != 2 || exprText(freezeArgs[0]) != "cfg.TestFault" || exprText(freezeArgs[1]) != "freezeTimeout" {
		t.Error("freeze does not call injectFreezeFault(cfg.TestFault, freezeTimeout) before srcDom.FSFreeze")
	}

	var started token.Pos
	var injected *ast.IfStmt
	ast.Inspect(p.start.Body, func(n ast.Node) bool {
		switch n := n.(type) {
		case *ast.CallExpr:
			if exprText(n.Fun) == "libvirtsync.StartBackup" {
				started = n.Pos()
			}
		case *ast.IfStmt:
			if callsNamed(n.Body, "injectStartFault") {
				injected = n
			}
		}
		return true
	})
	if injected == nil || injected.Pos() < started || exprText(injected.Cond) != "err == nil" || injected.Else != nil {
		t.Fatal("start must call injectStartFault under `if err == nil`, after libvirtsync.StartBackup")
	}
	var call *ast.CallExpr
	ast.Inspect(injected.Body, func(n ast.Node) bool {
		if c, ok := n.(*ast.CallExpr); ok && exprText(c.Fun) == "injectStartFault" {
			call = c
		}
		return true
	})
	want := []string{"cfg.TestFault", "srcFreeze.holds(...)", "freezeTimeout"}
	if len(call.Args) != len(want) {
		t.Fatalf("injectStartFault takes %d arguments, want %d", len(call.Args), len(want))
	}
	for i, w := range want {
		if got := exprText(call.Args[i]); got != w {
			t.Errorf("injectStartFault's argument %d is %s, want %s", i, got, w)
		}
	}
}

// -test=stall-after-backup-start holds the run still with the backup job
// running and the guest thawed, so it comes after freezeStartThaw has returned.
func TestTheStallComesAfterTheStartAndItsThaw(t *testing.T) {
	p := frozenWindow(t)
	var stall *ast.IfStmt
	ast.Inspect(runBody(t), func(n ast.Node) bool {
		if stmt, ok := n.(*ast.IfStmt); ok && exprText(stmt.Cond) == "cfg.TestFault == libvirtsync.TestFaultStallAfterBackupStart" {
			stall = stmt
		}
		return true
	})
	if stall == nil {
		t.Fatalf("%s() has no `if cfg.TestFault == libvirtsync.TestFaultStallAfterBackupStart`", runFuncName)
	}
	if stall.Pos() < p.call.End() {
		t.Error("the stall comes before freezeStartThaw has returned, so the guest is still frozen while the run stands still")
	}
	waits := false
	ast.Inspect(stall.Body, func(n ast.Node) bool {
		if c, ok := n.(*ast.CallExpr); ok && exprText(c.Fun) == "time.After" && len(c.Args) == 1 && exprText(c.Args[0]) == "testStallAfterBackupStart" {
			waits = true
		}
		return true
	})
	if !waits {
		t.Error("the stall does not wait for testStallAfterBackupStart")
	}
}
