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
	"testing"
)

// main() and run() cannot be executed in a test, so where each asks whether the
// source runs on a snapshot, and what it does with the answer, are pinned by
// their shape. What the answer is made of is tested in pkg/libvirtsync.

// callsNamed reports whether anything under n calls the function or method
// whose source text is name, such as "os.Exit".
func callsNamed(n ast.Node, name string) bool {
	found := false
	ast.Inspect(n, func(n ast.Node) bool {
		if call, ok := n.(*ast.CallExpr); ok && exprText(call.Fun) == name {
			found = true
		}
		return true
	})
	return found
}

// isLenOfOverlays matches len(overlays) and nothing else that renders as a
// call to len.
func isLenOfOverlays(e ast.Expr) bool {
	call, ok := e.(*ast.CallExpr)
	return ok && isFuncCallNamed(call, "len") && len(call.Args) == 1 && exprText(call.Args[0]) == "overlays"
}

// isAnyOverlay matches the condition `len(overlays) > 0`.
func isAnyOverlay(e ast.Expr) bool {
	cond, ok := e.(*ast.BinaryExpr)
	return ok && cond.Op == token.GTR && isLenOfOverlays(cond.X) && exprText(cond.Y) == "0"
}

// -ignore-external-snapshot is decided before run() is called, on what the
// disks say, and only a disk found on a snapshot skips the run.
func TestIgnoreExternalSnapshotAsksTheDisksBeforeTheRun(t *testing.T) {
	mainBody := funcBodyNamed(reclaimWiringFile(t, runSourceFile), "main")
	if mainBody == nil {
		t.Fatal("no func main in " + runSourceFile)
	}

	var flagged *ast.IfStmt
	ran := token.NoPos
	ast.Inspect(mainBody, func(n ast.Node) bool {
		switch x := n.(type) {
		case *ast.IfStmt:
			if exprText(x.Cond) == "cfg.IgnoreExternalSnapshot" {
				flagged = x
			}
		case *ast.CallExpr:
			if ran == token.NoPos && isFuncCallNamed(x, runFuncName) {
				ran = x.Pos()
			}
		}
		return true
	})
	if flagged == nil {
		t.Fatal("main() has no `if cfg.IgnoreExternalSnapshot`: the flag does nothing")
	}
	if ran == token.NoPos {
		t.Fatalf("main() never calls %s()", runFuncName)
	}
	if flagged.Pos() > ran {
		t.Errorf("-ignore-external-snapshot is looked at after %s() is called: a run that should have been skipped has synced by then", runFuncName)
	}

	// The disks are asked, on the source this run was given.
	asked := false
	ast.Inspect(flagged.Body, func(n ast.Node) bool {
		if call, ok := n.(*ast.CallExpr); ok && exprText(call.Fun) == "libvirtsync.SourceSnapshotOverlaysViaReconnect" &&
			len(call.Args) == 2 && exprText(call.Args[0]) == "cfg.SourceURI" && exprText(call.Args[1]) == "cfg.SourceDomain" {
			asked = true
		}
		return true
	})
	if !asked {
		t.Error("under -ignore-external-snapshot, main() does not call libvirtsync.SourceSnapshotOverlaysViaReconnect(cfg.SourceURI, cfg.SourceDomain)")
	}

	// `if err != nil { ... } else if len(overlays) > 0 { ...; os.Exit(0) }`.
	var failed, found *ast.IfStmt
	ast.Inspect(flagged.Body, func(n ast.Node) bool {
		stmt, ok := n.(*ast.IfStmt)
		if !ok {
			return true
		}
		switch {
		case exprText(stmt.Cond) == "err != nil":
			failed = stmt
		case isAnyOverlay(stmt.Cond):
			found = stmt
		}
		return true
	})
	if found == nil {
		t.Fatal("under -ignore-external-snapshot, nothing is decided on `len(overlays) > 0`")
	}
	if !callsNamed(found.Body, "os.Exit") {
		t.Error("a source found on a snapshot does not end the run: -ignore-external-snapshot skips nothing")
	}
	if failed == nil {
		t.Fatal("under -ignore-external-snapshot, a check that fails is not handled apart from one that finds nothing")
	}
	// A skip is silent. A domain skipped because the check failed would stop
	// replicating with nothing to say why.
	if callsNamed(failed.Body, "os.Exit") {
		t.Error("a check that FAILED ends the run: the domain is skipped for a reason nobody can see")
	}
	if failed.Else != found {
		t.Error("the skip is not the `else` of the failed check, so a failed check can reach it")
	}
}

// The metric counts the same disks, and is taken before this run makes its own
// checkpoint: the comparison is with the checkpoint the LAST sync made.
func TestTheSnapshotMetricIsTakenFromTheDisksBeforeTheCheckpoint(t *testing.T) {
	var measured *ast.IfStmt
	ast.Inspect(runBody(t), func(n ast.Node) bool {
		stmt, ok := n.(*ast.IfStmt)
		if !ok || measured != nil {
			return true
		}
		init, ok := stmt.Init.(*ast.AssignStmt)
		if !ok || len(init.Rhs) != 1 {
			return true
		}
		if call, ok := init.Rhs[0].(*ast.CallExpr); ok && exprText(call.Fun) == "libvirtsync.SourceSnapshotOverlays" &&
			len(call.Args) == 1 && exprText(call.Args[0]) == "srcDom" {
			measured = stmt
		}
		return true
	})
	if measured == nil {
		t.Fatalf("%s() has no `if overlays, err := libvirtsync.SourceSnapshotOverlays(srcDom); ...`: the metric is not read from the disks", runFuncName)
	}
	if created := firstCallOf(t, "CreateCheckpoint"); measured.Pos() > created {
		t.Error("the disks are compared after this run made its checkpoint. That checkpoint is on the overlay, so no snapshot would ever be seen")
	}
	if exprText(measured.Cond) != "err != nil" || measured.Else == nil {
		t.Fatal("the comparison's failure is not told apart from its answer")
	}

	counted, warned := false, false
	ast.Inspect(measured.Else, func(n ast.Node) bool {
		switch x := n.(type) {
		case *ast.AssignStmt:
			if len(x.Lhs) == 1 && len(x.Rhs) == 1 && exprText(x.Lhs[0]) == "externalSnapshotCount" && isLenOfOverlays(x.Rhs[0]) {
				counted = true
			}
		case *ast.IfStmt:
			if !isAnyOverlay(x.Cond) {
				return true
			}
			ast.Inspect(x.Body, func(n ast.Node) bool {
				if call, ok := n.(*ast.CallExpr); ok && exprText(call.Fun) == "trace.Warning" && callsNamed(call, "libvirtsync.SnapshotOverlaysText") {
					warned = true
				}
				return true
			})
		}
		return true
	})
	if !counted {
		t.Error("externalSnapshotCount is not set to len(overlays): vmsync_external_snapshot_count does not count the disks found on a snapshot")
	}
	if !warned {
		t.Error("a sync that runs on top of a snapshot does not say so in a WARNING that names the disks (trace.Warning with libvirtsync.SnapshotOverlaysText)")
	}
	// A failed comparison must not be counted as "none".
	if callsNamed(measured.Body, "len") {
		t.Error("the failed comparison's branch counts something")
	}
}
