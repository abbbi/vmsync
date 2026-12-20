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
	"context"
	"errors"
	"go/ast"
	"go/parser"
	"go/token"
	"log"
	"os"
	"reflect"
	"strconv"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

// The relay on the source host ends itself when nothing connects to it for its
// idle lease, and -verify needs it long after the copy let go of it. These
// tests pin the keepalive that bridges that gap: how the loop behaves, that its
// period is paired with the relay's lease, and that run() points it through the
// bridge.

func TestRelayKeepaliveLoop(t *testing.T) {
	down := errors.New("connection refused")

	// drive runs the loop against one tick per scripted probe result, and
	// returns how often it probed and what it reported.
	//
	// The clock is unbuffered, so a tick is only taken once the loop is back
	// at its select with the previous result fully dealt with. One tick more
	// than there are results is what ends it: that last probe stops the loop
	// from inside, which the loop has to swallow without a report.
	drive := func(t *testing.T, results []error) (probes int, said []error) {
		t.Helper()
		stop := make(chan struct{})
		tick := make(chan time.Time)
		probed := make(chan struct{})
		finished := make(chan struct{})
		go func() {
			defer close(finished)
			relayKeepaliveLoop(stop, tick,
				func() error {
					if probes == len(results) {
						close(stop)
						return nil
					}
					err := results[probes]
					probes++
					probed <- struct{}{}
					return err
				},
				func(err error) { said = append(said, err) })
		}()
		for range results {
			tick <- time.Time{}
			<-probed
		}
		tick <- time.Time{}
		<-finished
		return probes, said
	}

	t.Run("one probe a tick, and nothing to say while the relay answers", func(t *testing.T) {
		probes, said := drive(t, []error{nil, nil, nil})
		if probes != 3 || len(said) != 0 {
			t.Errorf("probed %d times and reported %v, want 3 probes and no report", probes, said)
		}
	})

	t.Run("a run of failures is said once, and so is its end", func(t *testing.T) {
		_, said := drive(t, []error{nil, down, down, down, nil, nil, down})
		want := []error{down, nil, down}
		if !reflect.DeepEqual(said, want) {
			t.Errorf("reported %v, want %v: one WARNING when the relay stops answering and one line when it answers again, not one a tick", said, want)
		}
	})

	t.Run("a failed probe does not end the loop", func(t *testing.T) {
		probes, _ := drive(t, []error{down, down, nil})
		if probes != 3 {
			t.Errorf("probed %d times, want 3: the relay may answer the next probe, so the loop goes on", probes)
		}
	})

	// select picks at random between a ready stop and a ready tick, so the
	// loop has to look at stop again before it probes. Repeated, because a
	// loop without the second look still gets it right half the time.
	t.Run("a tick that arrives with the stop is not probed", func(t *testing.T) {
		for i := 0; i < 400; i++ {
			stop := make(chan struct{})
			close(stop)
			tick := make(chan time.Time, 1)
			tick <- time.Time{}
			relayKeepaliveLoop(stop, tick,
				func() error {
					t.Fatalf("round %d: probed a relay the run was already stopping", i)
					return nil
				},
				func(error) { t.Fatalf("round %d: reported on a run that was stopping", i) })
		}
	})

	t.Run("a stop during a probe swallows what the probe found", func(t *testing.T) {
		stop := make(chan struct{})
		tick := make(chan time.Time, 1)
		tick <- time.Time{}
		relayKeepaliveLoop(stop, tick,
			func() error {
				close(stop)
				return down
			},
			func(err error) {
				t.Errorf("reported %v for a relay that was being stopped while it was probed", err)
			})
	})

	t.Run("a closed clock ends the loop", func(t *testing.T) {
		tick := make(chan time.Time)
		close(tick)
		relayKeepaliveLoop(make(chan struct{}), tick,
			func() error {
				t.Fatal("probed on a clock that had stopped")
				return nil
			},
			func(error) {})
	})
}

func TestStartRelayKeepalive(t *testing.T) {
	t.Run("it probes until stopped, and not after", func(t *testing.T) {
		var probes atomic.Int64
		stop := startRelayKeepalive(2*time.Millisecond, func() error {
			probes.Add(1)
			return nil
		}, func(error) {})

		deadline := time.Now().Add(5 * time.Second)
		for probes.Load() < 3 {
			if time.Now().After(deadline) {
				t.Fatalf("only %d probes in 5s on a 2ms period", probes.Load())
			}
			time.Sleep(time.Millisecond)
		}
		stop()
		after := probes.Load()
		time.Sleep(30 * time.Millisecond)
		if got := probes.Load(); got != after {
			t.Errorf("%d probe(s) were sent after the keepalive was stopped", got-after)
		}
		stop() // a second call must neither panic nor block
	})

	t.Run("stopping waits for the probe in flight", func(t *testing.T) {
		inFlight := make(chan struct{}, 1)
		release := make(chan struct{})
		stop := startRelayKeepalive(time.Millisecond, func() error {
			select {
			case inFlight <- struct{}{}:
			default:
			}
			<-release
			return nil
		}, func(error) {})

		<-inFlight
		stopped := make(chan struct{})
		go func() {
			stop()
			close(stopped)
		}()
		select {
		case <-stopped:
			t.Fatal("stop returned while a probe was still connecting, so the bridge would be taken down under it")
		case <-time.After(50 * time.Millisecond):
		}
		close(release)
		select {
		case <-stopped:
		case <-time.After(5 * time.Second):
			t.Fatal("stop never returned after the probe finished")
		}
	})
}

// What the keepalive says is the only warning an operator gets before the
// verify fails on a relay that is gone.
func TestSourceRelayKeepaliveSaid(t *testing.T) {
	var buf bytes.Buffer
	log.SetOutput(&buf)
	t.Cleanup(func() { log.SetOutput(os.Stderr) })

	sourceRelayKeepaliveSaid(errors.New("connection refused"))
	failed := buf.String()
	for _, want := range []string{"WARNING", "did not answer its keepalive", "connection refused", "-verify", sourceRelayKeepalive.String()} {
		if !strings.Contains(failed, want) {
			t.Errorf("an unanswered keepalive is logged without %q: %s", want, failed)
		}
	}

	if strings.Contains(failed, "answers its keepalive again") {
		t.Errorf("an unanswered keepalive is logged as answered in the same breath: %s", failed)
	}

	buf.Reset()
	sourceRelayKeepaliveSaid(nil)
	again := buf.String()
	if !strings.Contains(again, "answers its keepalive again") {
		t.Errorf("a relay that answers again is not logged as such: %s", again)
	}
	if strings.Contains(again, "WARNING") {
		t.Errorf("a relay that answers again is logged as a warning: %s", again)
	}
}

// relayLeaseInHelper reads defaultRelayLease out of the helper's source. The
// two programs share no package, and the helper is not told the period.
func relayLeaseInHelper(t *testing.T) time.Duration {
	t.Helper()
	const file = "../vmsync-bridge-helper/relaylease.go"
	parsed, err := parser.ParseFile(token.NewFileSet(), file, nil, 0)
	if err != nil {
		t.Fatalf("parse %s: %v", file, err)
	}
	units := map[string]time.Duration{"Second": time.Second, "Minute": time.Minute, "Hour": time.Hour}
	var lease time.Duration
	ast.Inspect(parsed, func(n ast.Node) bool {
		spec, ok := n.(*ast.ValueSpec)
		if !ok || len(spec.Names) != 1 || spec.Names[0].Name != "defaultRelayLease" || len(spec.Values) != 1 {
			return true
		}
		// The one spelling it has: <integer> * time.<Unit>.
		product, ok := spec.Values[0].(*ast.BinaryExpr)
		if !ok || product.Op != token.MUL {
			return true
		}
		count, ok := product.X.(*ast.BasicLit)
		unit, ok2 := product.Y.(*ast.SelectorExpr)
		if !ok || !ok2 {
			return true
		}
		n64, err := strconv.ParseInt(count.Value, 10, 64)
		if err == nil {
			lease = time.Duration(n64) * units[unit.Sel.Name]
		}
		return true
	})
	if lease <= 0 {
		t.Fatalf("could not read defaultRelayLease as <integer> * time.<Unit> in %s; this test has to be taught its new spelling", file)
	}
	return lease
}

// THE PAIRING RULE. The relay gives up after its lease with nothing connected,
// so the keepalive has to come round several times within it.
func TestTheSourceRelayKeepaliveIsFarShorterThanTheRelaysLease(t *testing.T) {
	lease := relayLeaseInHelper(t)
	if sourceRelayKeepalive*4 > lease {
		t.Errorf("the keepalive comes every %s and the relay's idle lease is %s: fewer than three probes in a row can be lost before the relay ends itself under a running sync", sourceRelayKeepalive, lease)
	}
	if sourceRelayKeepalive >= time.Minute {
		t.Errorf("the keepalive comes every %s: some firewalls drop what has been idle for a minute, so it has to come sooner", sourceRelayKeepalive)
	}
	if sourceRelayProbeTimeout >= sourceRelayKeepalive {
		t.Errorf("one probe may take %s and the next is due after %s: an unreachable relay would have probes queueing behind each other", sourceRelayProbeTimeout, sourceRelayKeepalive)
	}
}

// -test=relay-gap stands in for a large disk, and only proves anything while
// its own numbers hold together.
func TestTheRelayGapFaultOutlastsTheLeaseItSets(t *testing.T) {
	// The helper looks at its lease every third of it (relayLeaseTick), so it
	// may notice an expired one that much late.
	if testRelayGap <= testRelayLease+testRelayLease/3 {
		t.Errorf("the fault waits %s on a relay whose lease is %s: the relay may not have ended itself by then even with no keepalive at all, and the test would pass on a build that has none", testRelayGap, testRelayLease)
	}
	if testRelayLease <= 2*sourceRelayKeepalive {
		t.Errorf("the fault's lease is %s and the keepalive comes every %s: one lost probe would end a relay the keepalive is keeping, and the bench would fail on a healthy build", testRelayLease, sourceRelayKeepalive)
	}
	if real := relayLeaseInHelper(t); testRelayLease >= real {
		t.Errorf("the fault's lease is %s and the helper's own is %s: the fault no longer shortens anything", testRelayLease, real)
	}
}

func TestWaitOutRelayGap(t *testing.T) {
	t.Run("it waits for as long as it is told", func(t *testing.T) {
		start := time.Now()
		waitOutRelayGap(context.Background(), 60*time.Millisecond)
		if waited := time.Since(start); waited < 60*time.Millisecond {
			t.Errorf("returned after %s, want at least 60ms", waited)
		}
	})
	t.Run("a cancelled run is not held", func(t *testing.T) {
		ctx, cancel := context.WithCancel(context.Background())
		cancel()
		start := time.Now()
		waitOutRelayGap(ctx, time.Hour)
		if waited := time.Since(start); waited > 5*time.Second {
			t.Errorf("held a cancelled run for %s", waited)
		}
	})
}

// Where the fault acts is what makes it a stand-in for a large disk: on the
// source relay's lease, and between the last source connection of the copy and
// the first one of the verify.
func TestTheRelayGapFaultActsWhereALargeDiskWould(t *testing.T) {
	const armed = "cfg.TestFault == libvirtsync.TestFaultRelayGap"
	body := runBody(t)

	var leaseSet, waits, refusesWithoutRelay token.Pos
	ast.Inspect(body, func(n ast.Node) bool {
		stmt, ok := n.(*ast.IfStmt)
		if !ok {
			return true
		}
		switch exprText(stmt.Cond) {
		case armed:
			for _, s := range stmt.Body.List {
				if a, ok := s.(*ast.AssignStmt); ok && len(a.Lhs) == 1 && len(a.Rhs) == 1 &&
					exprText(a.Lhs[0]) == "srcBridgeCfg.IdleTimeout" && exprText(a.Rhs[0]) == "testRelayLease" {
					leaseSet = a.Pos()
				}
			}
		case armed + " && allDisksReady && commitErr == nil":
			ast.Inspect(stmt.Body, func(n ast.Node) bool {
				if call, ok := n.(*ast.CallExpr); ok && isFuncCallNamed(call, "waitOutRelayGap") &&
					len(call.Args) == 2 && exprText(call.Args[0]) == "ctx" && exprText(call.Args[1]) == "testRelayGap" {
					waits = call.Pos()
				}
				return true
			})
		case armed + " && !(bridgeCfg.Enabled(...) && sourceNeedsSSH)":
			for _, s := range stmt.Body.List {
				if _, ok := s.(*ast.ReturnStmt); ok {
					refusesWithoutRelay = stmt.Pos()
				}
			}
		}
		return true
	})

	if leaseSet == token.NoPos {
		t.Error("under the fault, srcBridgeCfg.IdleTimeout is not set to testRelayLease: the source relay keeps its fifteen minutes and the wait outlasts nothing")
	} else if started := firstCallOf(t, "StartRemote"); leaseSet > started {
		t.Error("the fault sets the relay's lease after the first relay is started")
	}
	if waits == token.NoPos {
		t.Fatal("under the fault, run() does not call waitOutRelayGap(ctx, testRelayGap) once every disk is ready and committed")
	}
	if committed := firstCallOf(t, "commitStaged"); waits < committed {
		t.Error("the fault waits before the commit, while phase one may still hold a connection to the source relay open")
	}
	if verified := firstCallOf(t, "finishDisk"); waits > verified {
		t.Error("the fault waits after phase two has started, so the verify has already connected to the source relay")
	}
	if refusesWithoutRelay == token.NoPos {
		t.Error("the fault is not refused on a run with no relay on the source, where it would wait and pass having tested nothing")
	} else if refusesWithoutRelay > firstCallOf(t, "stageDisk") {
		t.Error("the fault's refusal comes after the copy has started")
	}

	// And refused at startup without -verify, for the same reason.
	mainBody := funcBodyNamed(reclaimWiringFile(t, runSourceFile), "main")
	if mainBody == nil {
		t.Fatal("no func main in " + runSourceFile)
	}
	needsVerify := false
	ast.Inspect(mainBody, func(n ast.Node) bool {
		stmt, ok := n.(*ast.IfStmt)
		if !ok || exprText(stmt.Cond) != armed+` && cfg.Verify == ""` {
			return true
		}
		ast.Inspect(stmt.Body, func(n ast.Node) bool {
			if call, ok := n.(*ast.CallExpr); ok && exprText(call.Fun) == "os.Exit" {
				needsVerify = true
			}
			return true
		})
		return true
	})
	if !needsVerify {
		t.Error("main() accepts -test=relay-gap without -verify, where nothing needs the source relay after the wait")
	}
}

// run() cannot be executed in a test, so where it starts the keepalive, and
// what it points it at, are pinned by its shape.
func TestTheSourceRelayIsKeptInUseForTheWholeRun(t *testing.T) {
	body := runBody(t)

	var started []*ast.CallExpr
	ast.Inspect(body, func(n ast.Node) bool {
		if call, ok := n.(*ast.CallExpr); ok && isFuncCallNamed(call, "startRelayKeepalive") {
			started = append(started, call)
		}
		return true
	})
	if len(started) != 1 || len(started[0].Args) != 3 {
		t.Fatalf("want one call startRelayKeepalive(period, probe, said) in %s(), found %d", runFuncName, len(started))
	}
	start := started[0]

	// The relay on the source exists in one branch only, the one that starts
	// it, and the keepalive has to live there with it.
	var bridged *ast.IfStmt
	ast.Inspect(body, func(n ast.Node) bool {
		stmt, ok := n.(*ast.IfStmt)
		if ok && exprText(stmt.Cond) == "bridgeCfg.Enabled(...) && sourceNeedsSSH" &&
			stmt.Body.Pos() < start.Pos() && start.End() < stmt.Body.End() {
			bridged = stmt
		}
		return true
	})
	if bridged == nil {
		t.Fatal("the keepalive is not started inside `if bridgeCfg.Enabled() && sourceNeedsSSH`, which is where the source relay is started and the only case in which it exists")
	}
	startsRelay := false
	ast.Inspect(bridged.Body, func(n ast.Node) bool {
		if call, ok := n.(*ast.CallExpr); ok && isMethodCallNamed(call, "StartRemote") && call.Pos() < start.Pos() {
			startsRelay = true
		}
		return true
	})
	if !startsRelay {
		t.Error("the branch holding the keepalive does not start the source relay before it (nbdbridge.StartRemote)")
	}
	if exprText(start.Args[0]) != "sourceRelayKeepalive" {
		t.Errorf("the keepalive's period is %s, want sourceRelayKeepalive, the value paired with the relay's lease", exprText(start.Args[0]))
	}
	if exprText(start.Args[2]) != "sourceRelayKeepaliveSaid" {
		t.Errorf("what the keepalive finds goes to %s, want sourceRelayKeepaliveSaid: an unreachable relay has to be in the log before the verify trips over it", exprText(start.Args[2]))
	}

	// The probe has to go THROUGH the bridge. The export itself answers on
	// nbdHost and cfg.SourceNBDPort too, and a probe sent there never touches
	// the relay whose lease this is about.
	probe, ok := start.Args[1].(*ast.FuncLit)
	if !ok {
		t.Fatalf("the probe handed to startRelayKeepalive is %s, want a function literal", exprText(start.Args[1]))
	}
	throughBridge := false
	ast.Inspect(probe, func(n ast.Node) bool {
		call, ok := n.(*ast.CallExpr)
		if !ok || !isMethodCallNamed(call, "WaitForTCPExport") || len(call.Args) != 4 {
			return true
		}
		throughBridge = exprText(call.Args[0]) == "effectiveSourceHost" && exprText(call.Args[1]) == "effectiveSourcePort" &&
			exprText(call.Args[3]) == "sourceRelayProbeTimeout"
		return true
	})
	if !throughBridge {
		t.Error("the probe is not nbdsync.WaitForTCPExport(effectiveSourceHost, effectiveSourcePort, <export>, sourceRelayProbeTimeout): only a connection through the bridge resets the relay's idle clock")
	}

	// And it is stopped when the run ends, after the local end of the bridge
	// was registered, so it stops first.
	stopName := ""
	var stopDeferred, localDeferred token.Pos
	ast.Inspect(bridged.Body, func(n ast.Node) bool {
		switch n := n.(type) {
		case *ast.AssignStmt:
			if len(n.Rhs) == 1 && n.Rhs[0] == ast.Expr(start) {
				stopName = exprText(n.Lhs[0])
			}
		case *ast.DeferStmt:
			switch name := exprText(n.Call.Fun); {
			case name == "stopLocal":
				localDeferred = n.Pos()
			case stopName != "" && name == stopName:
				stopDeferred = n.Pos()
			}
		}
		return true
	})
	if stopDeferred == token.NoPos {
		t.Fatal("the function startRelayKeepalive returns is never deferred, so the probing would outlive the run's own bridge")
	}
	if localDeferred == token.NoPos || stopDeferred < localDeferred {
		t.Error("the keepalive's stop is deferred before stopLocal's, so the bridge would be taken down while a probe may still be going through it")
	}
}
