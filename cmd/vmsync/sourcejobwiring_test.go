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
	"fmt"
	"go/ast"
	"go/parser"
	"go/token"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"vmsync/pkg/libvirtsync"
	"vmsync/pkg/util"
)

// Which job vmsync may abort is decided and tested in
// pkg/libvirtsync/sourcejob.go. These tests pin how run() and main() use it,
// which needs two hypervisors to execute.

func TestStoodDown(t *testing.T) {
	for _, tc := range []struct {
		err  error
		want bool
	}{
		{nil, false},
		{errors.New("copy failed"), false},
		{fmt.Errorf("target web01: %w", util.ErrLockHeld), true},
		{fmt.Errorf("%w: a backup job is running", libvirtsync.ErrSourceJobRunning), true},
		{fmt.Errorf("%w: vda is still open for writing", errReplicaCommitRunning), true},
	} {
		if got := stoodDown(tc.err); got != tc.want {
			t.Errorf("stoodDown(%v) = %t, want %t", tc.err, got, tc.want)
		}
		if _, exit := journalResult(tc.err); (exit == util.ExitBusy) != tc.want {
			t.Errorf("journalResult(%v) records exit %d, want ExitBusy: %t", tc.err, exit, tc.want)
		}
	}
}

// sourceIsCheckedAt returns the position of each EnsureSourceIdle call in run(),
// and of the first arming of replica_incomplete.
func sourceIsCheckedAt(t *testing.T) (checks []token.Pos, firstArm token.Pos) {
	t.Helper()
	ast.Inspect(runBody(t), func(n ast.Node) bool {
		call, ok := n.(*ast.CallExpr)
		if !ok {
			return true
		}
		if isMethodCallNamed(call, "EnsureSourceIdle") {
			checks = append(checks, call.Pos())
		}
		if isFuncCallNamed(call, "armReplicaIncomplete") && firstArm == token.NoPos {
			firstArm = call.Pos()
		}
		return true
	})
	return checks, firstArm
}

// A check has to come before the replica is marked incomplete: standing down
// after that leaves an untouched replica that cannot be promoted. The first two
// do. The third comes right before the freeze, long after a full copy has set
// that mark, so it must run for an incremental only, which never sets it.
func TestTheSourceIsCheckedBeforeTheReplicaIsTouched(t *testing.T) {
	checks, firstArm := sourceIsCheckedAt(t)
	if len(checks) != 3 {
		t.Fatalf("%s() calls EnsureSourceIdle %d time(s), want 3: once before anything else, once more before a rebuild displaces the replica, and once more before an incremental freezes the guest", runFuncName, len(checks))
	}
	for i, pos := range checks[:2] {
		if pos > firstArm {
			t.Errorf("EnsureSourceIdle call %d comes after armReplicaIncomplete", i+1)
		}
	}
	incrementalOnly := false
	ast.Inspect(runBody(t), func(n ast.Node) bool {
		guard, ok := n.(*ast.IfStmt)
		if ok && guard.Init == nil && exprText(guard.Cond) == `parent != ""` && guard.Else == nil &&
			guard.Body.Pos() < checks[2] && checks[2] < guard.Body.End() {
			incrementalOnly = true
		}
		return true
	})
	if !incrementalOnly {
		t.Error("the EnsureSourceIdle call before the freeze is not under `if parent != \"\"`: asked of a full copy, it stands down after the replica was marked incomplete")
	}
}

// The first check must run on every sync, -reinit included. Put back under
// `if !cfg.Reinit`, it would let a rebuild run into another tool's backup.
func TestTheFirstSourceCheckIsUnconditional(t *testing.T) {
	checks, _ := sourceIsCheckedAt(t)
	if len(checks) == 0 {
		t.Fatalf("no EnsureSourceIdle call in %s()", runFuncName)
	}
	for _, stmt := range runBody(t).List {
		if stmt.Pos() > checks[0] || checks[0] >= stmt.End() {
			continue
		}
		ifStmt, ok := stmt.(*ast.IfStmt)
		if !ok || ifStmt.Init == nil || checks[0] < ifStmt.Init.Pos() || checks[0] >= ifStmt.Init.End() {
			t.Errorf("the first EnsureSourceIdle call is not a top-level `if err := ...; err != nil` in %s(), so something decides whether it runs", runFuncName)
		}
		return
	}
	t.Errorf("the first EnsureSourceIdle call is not inside a top-level statement of %s()", runFuncName)
}

// Every reader of the source must ask for the marked export. One that asks for
// the bare device finds nothing, and only in the mode that uses that reader.
func TestEveryReaderOfTheSourceAsksForTheMarkedExport(t *testing.T) {
	readers := 0
	ast.Inspect(runBody(t), func(n ast.Node) bool {
		call, ok := n.(*ast.CallExpr)
		if !ok {
			return true
		}
		for i, arg := range call.Args {
			id, ok := arg.(*ast.Ident)
			if !ok || id.Name != "effectiveSourcePort" {
				continue
			}
			readers++
			if i+1 >= len(call.Args) {
				t.Errorf("%s is given the source port and no export name", exprText(call.Fun))
				continue
			}
			name, ok := call.Args[i+1].(*ast.CallExpr)
			if !ok || !isMethodCallNamed(name, "ExportName") {
				t.Errorf("%s reads the source export %s, want mark.ExportName(...)", exprText(call.Fun), exprText(call.Args[i+1]))
			}
		}
		return true
	})
	// Eight that read a disk, and the keepalive of the relay on the source,
	// which only completes a handshake but has to name an export to do it.
	if readers != 9 {
		t.Errorf("found %d readers of the source export in %s(), want 9: this test can only vouch for the ones it recognises", readers, runFuncName)
	}
}

// libvirt's two abort calls end whatever is running, so every use of them has to
// sit behind the ownership check.
func TestOnlyTheOwnershipCheckMayAbortAJob(t *testing.T) {
	var found []string
	for _, dir := range []string{".", "../../pkg"} {
		err := filepath.WalkDir(dir, func(path string, d os.DirEntry, err error) error {
			if err != nil || d.IsDir() || !strings.HasSuffix(path, ".go") || strings.HasSuffix(path, "_test.go") {
				return err
			}
			f, err := parser.ParseFile(token.NewFileSet(), path, nil, 0)
			if err != nil {
				return err
			}
			for _, decl := range f.Decls {
				fn, ok := decl.(*ast.FuncDecl)
				if !ok || fn.Body == nil {
					continue
				}
				ast.Inspect(fn.Body, func(n ast.Node) bool {
					if sel, ok := n.(*ast.SelectorExpr); ok && slices.Contains([]string{"AbortJob", "AbortJobFlags", "BlockJobAbort"}, sel.Sel.Name) {
						found = append(found, filepath.Base(path)+":"+fn.Name.Name)
					}
					return true
				})
			}
			return nil
		})
		if err != nil {
			t.Fatalf("walk %s: %v", dir, err)
		}
	}
	slices.Sort(found)
	if want := []string{"sourcejob.go:StopBackup", "sourcejob.go:abortBackupAndWait"}; !slices.Equal(found, want) {
		t.Errorf("jobs are aborted in %v, want only %v", found, want)
	}
}

// main() must stand down BEFORE it counts failures. Counted, another tool's long
// backup reaches -reinit-after-failures and is answered with a full recopy.
func TestStandingDownIsDecidedBeforeFailuresAreCounted(t *testing.T) {
	body := funcBodyNamed(reclaimWiringFile(t, runSourceFile), "main")
	if body == nil {
		t.Fatalf("no func main() with a body in %s", runSourceFile)
	}

	var standsDown, counts token.Pos
	ast.Inspect(body, func(n ast.Node) bool {
		switch n := n.(type) {
		case *ast.IfStmt:
			if cond, ok := n.Cond.(*ast.CallExpr); ok && hasSelectorArgNamed(cond, "ErrSourceJobRunning") {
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
		t.Fatalf("main() stands down for ErrSourceJobRunning with ExitBusy: %t, counts failures: %t, want both", standsDown != token.NoPos, counts != token.NoPos)
	}
	if standsDown > counts {
		t.Error("main() counts the failure before it stands down for another tool's job")
	}
}
