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
	"fmt"
	"go/ast"
	"go/token"
	"log"
	"os"
	"strings"
	"sync/atomic"
	"syscall"
	"testing"
	"time"
)

// sendRepeatedStopSignals runs the watcher, hands it n stop signals one at a
// time, and then ends the run. It returns the lines the watcher logged, which
// is one for each signal it took, and whether it forced the exit.
func sendRepeatedStopSignals(t *testing.T, n int) (logged []string, forced bool) {
	t.Helper()
	var out bytes.Buffer
	log.SetOutput(&out)
	t.Cleanup(func() { log.SetOutput(os.Stderr) })

	// Unbuffered, so that a send returns once the watcher has taken the signal.
	sigCh := make(chan os.Signal)
	done := make(chan struct{})
	finished := make(chan struct{})
	var exits atomic.Int32
	go func() {
		defer close(finished)
		watchRepeatedStopSignals(sigCh, done, func() { exits.Add(1) })
	}()
	for i := 0; i < n; i++ {
		select {
		case sigCh <- syscall.SIGTERM:
		case <-finished:
			// It has forced the exit, and takes no signal after that.
		case <-time.After(5 * time.Second):
			t.Fatalf("the watcher did not take repeated stop signal %d", i+1)
		}
	}
	close(done)
	select {
	case <-finished:
	case <-time.After(5 * time.Second):
		t.Fatal("the watcher did not return once the run was over")
	}
	for _, line := range strings.Split(out.String(), "\n") {
		if line != "" {
			logged = append(logged, line)
		}
	}
	if exits.Load() > 1 {
		t.Errorf("the watcher forced the exit %d times", exits.Load())
	}
	return logged, exits.Load() > 0
}

// The first stop signal starts the cleanup and is the signal handler's, not the
// watcher's. Of those that follow, the second, third and fourth change nothing,
// and the fifth ends the process: so the watcher forces the exit on the fourth
// signal it takes, and takes none after it.
func TestOnlyTheFifthStopSignalForcesTheExit(t *testing.T) {
	if forceExitSignal != 5 {
		t.Fatalf("forceExitSignal = %d, want 5: the second, third and fourth stop signal are logged and the fifth ends the run without its cleanup", forceExitSignal)
	}
	for _, tc := range []struct {
		handed int
		forced bool
		taken  int
	}{
		{handed: 0, forced: false, taken: 0},
		{handed: 1, forced: false, taken: 1},
		{handed: 2, forced: false, taken: 2},
		{handed: 3, forced: false, taken: 3},
		{handed: 4, forced: true, taken: 4},
		{handed: 7, forced: true, taken: 4},
	} {
		t.Run(fmt.Sprintf("%d after the first", tc.handed), func(t *testing.T) {
			logged, forced := sendRepeatedStopSignals(t, tc.handed)
			if forced != tc.forced {
				t.Errorf("the exit was forced: %v, want %v. A cleanup cut short by a second signal leaves a guest frozen; an exit that never comes leaves an operator with kill -9 only",
					forced, tc.forced)
			}
			if len(logged) != tc.taken {
				t.Errorf("the watcher took %d signal(s), one logged line each, want %d:\n%s", len(logged), tc.taken, strings.Join(logged, "\n"))
			}
		})
	}
}

// A stop signal that changes nothing says so, and says which one will. The one
// that ends the process says what it may leave behind.
func TestARepeatedStopSignalSaysWhichOneForcesTheExit(t *testing.T) {
	logged, _ := sendRepeatedStopSignals(t, 4)
	if len(logged) != 4 {
		t.Fatalf("%d line(s) logged for four repeated signals, want four:\n%s", len(logged), strings.Join(logged, "\n"))
	}
	for i, line := range logged[:3] {
		for _, want := range []string{
			"WARNING",
			fmt.Sprintf("received stop signal number %d while the cleanup is running", i+2),
			"the cleanup goes on",
			"Stop signal number 5 forces an immediate exit that skips the rest of the cleanup",
			"signal=terminated",
		} {
			if !strings.Contains(line, want) {
				t.Errorf("the line for stop signal %d does not say %q:\n%s", i+2, want, line)
			}
		}
		if strings.Contains(line, "exiting NOW") {
			t.Errorf("the line for stop signal %d says the process is exiting, and it is not:\n%s", i+2, line)
		}
	}
	for _, want := range []string{
		"ERROR",
		"received stop signal number 5",
		"exiting NOW without finishing the cleanup",
		"frozen",
		"paused",
		"backup job",
		"export",
		"signal=terminated",
	} {
		if !strings.Contains(logged[3], want) {
			t.Errorf("the line for the stop signal that forces the exit does not say %q:\n%s", want, logged[3])
		}
	}
}

// signalHandler returns the goroutine of run() that waits for the first stop
// signal: the function literal started with `go` that takes from sigCh. Found
// by that shape so that it survives edits above it, and required to exist so
// that the tests below cannot pass by finding nothing.
func signalHandler(t *testing.T) *ast.FuncLit {
	t.Helper()
	var handler *ast.FuncLit
	ast.Inspect(runBody(t), func(n ast.Node) bool {
		gos, ok := n.(*ast.GoStmt)
		if !ok {
			return true
		}
		lit, ok := gos.Call.Fun.(*ast.FuncLit)
		if !ok {
			return true
		}
		if handler == nil && receivesFrom(lit.Body, "sigCh") > 0 {
			handler = lit
		}
		return true
	})
	if handler == nil {
		t.Fatalf("could not find the signal-handler goroutine in %s(): it is the `go func()` that takes from sigCh. If that channel was renamed, rename it here too", runFuncName)
	}
	return handler
}

// receivesFrom counts the receives from the channel called name under n.
func receivesFrom(n ast.Node, name string) int {
	count := 0
	ast.Inspect(n, func(n ast.Node) bool {
		if u, ok := n.(*ast.UnaryExpr); ok && u.Op == token.ARROW && exprText(u.X) == name {
			count++
		}
		return true
	})
	return count
}

// The watcher can only count what the handler leaves it. So the handler starts
// it before its cleanups, with its own channel and the end of the run, takes no
// second signal itself, and does not exit before its cleanups have been waited
// for -- except through the watcher, whose exit is an exit and nothing more.
func TestTheHandlerLeavesRepeatedStopSignalsToTheWatcher(t *testing.T) {
	handler := signalHandler(t)

	var started []*ast.GoStmt
	var firstCleanup, cleanupsWaited token.Pos
	ast.Inspect(handler.Body, func(n ast.Node) bool {
		switch n := n.(type) {
		case *ast.GoStmt:
			if exprText(n.Call.Fun) == "watchRepeatedStopSignals" {
				started = append(started, n)
			}
		case *ast.CallExpr:
			switch exprText(n.Fun) {
			case "cleanupWg.Add":
				if firstCleanup == token.NoPos {
					firstCleanup = n.Pos()
				}
			case "cleanupWg.Wait":
				if cleanupsWaited == token.NoPos {
					cleanupsWaited = n.Pos()
				}
			}
		}
		return true
	})
	if len(started) != 1 {
		t.Fatalf("the signal handler starts watchRepeatedStopSignals %d time(s) with `go`, want once: without it a second stop signal is counted by nobody, and with two the count is split between them", len(started))
	}
	if firstCleanup == token.NoPos || cleanupsWaited == token.NoPos {
		t.Fatal("the signal handler no longer runs its cleanups under cleanupWg (Add, then Wait); if that was renamed, rename it here too")
	}
	watcher := started[0]
	if watcher.Pos() > firstCleanup {
		t.Error("the signal handler starts watchRepeatedStopSignals after its cleanups: a stop signal that arrives while they run would not be counted")
	}

	args := watcher.Call.Args
	if len(args) != 3 || exprText(args[0]) != "sigCh" || exprText(args[1]) != "doneCh" {
		t.Fatalf("watchRepeatedStopSignals is not handed (sigCh, doneCh, exit): it has to count on the handler's own channel, and stop when the run is over")
	}
	exit, ok := args[2].(*ast.FuncLit)
	if !ok || len(exit.Body.List) != 1 {
		t.Fatal("the exit handed to watchRepeatedStopSignals is not `func() { os.Exit(1) }`")
	}
	if stmt, ok := exit.Body.List[0].(*ast.ExprStmt); !ok {
		t.Error("the exit handed to watchRepeatedStopSignals is not `func() { os.Exit(1) }`")
	} else if call, ok := stmt.X.(*ast.CallExpr); !ok || exprText(call.Fun) != "os.Exit" || len(call.Args) != 1 || exprText(call.Args[0]) != "1" {
		t.Error("the exit handed to watchRepeatedStopSignals is not `func() { os.Exit(1) }`: a forced exit is a failed run, and has to end the process")
	}

	if got := receivesFrom(handler.Body, "sigCh"); got != 1 {
		t.Errorf("the signal handler takes from sigCh %d time(s), want once, for the signal that starts the cleanup: every later one is the watcher's to count", got)
	}
	ast.Inspect(handler.Body, func(n ast.Node) bool {
		call, ok := n.(*ast.CallExpr)
		if !ok || exprText(call.Fun) != "os.Exit" || call.Pos() > cleanupsWaited {
			return true
		}
		if call.Pos() < exit.Pos() || call.End() > exit.End() {
			t.Error("the signal handler can exit before its cleanups have been waited for, by a way that is not the watcher's: that exit leaves the guest frozen")
		}
		return true
	})
}

// The runtime drops a signal that finds the channel full, and a dropped signal
// is not counted: the channel has room for every one that counts.
func TestTheSignalChannelHasRoomForEverySignalThatCounts(t *testing.T) {
	found := false
	ast.Inspect(runBody(t), func(n ast.Node) bool {
		a, ok := n.(*ast.AssignStmt)
		if !ok || len(a.Lhs) != 1 || len(a.Rhs) != 1 || exprText(a.Lhs[0]) != "sigCh" {
			return true
		}
		if mk, ok := a.Rhs[0].(*ast.CallExpr); ok && exprText(mk.Fun) == "make" && len(mk.Args) == 2 && exprText(mk.Args[1]) == "forceExitSignal" {
			found = true
		}
		return true
	})
	if !found {
		t.Errorf("%s() does not make sigCh with room for forceExitSignal signals (`make(chan os.Signal, forceExitSignal)`): with less, stop signals sent in a burst are dropped before they are counted, and the one that should force the exit does not", runFuncName)
	}
}
