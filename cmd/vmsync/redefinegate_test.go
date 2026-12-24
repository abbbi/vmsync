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
	"go/token"
	"reflect"
	"strings"
	"testing"

	"vmsync/pkg/disk"
	"vmsync/pkg/libvirtsync"
)

// A snapshot or a managed save image on the replica stops the redefine at the
// end of a run. These tests pin that a run asks at its start instead, what it
// does with the answer, and that -force-clean is the verb that clears it.

func TestTargetRedefineGate(t *testing.T) {
	refusal := fmt.Errorf("%w: web01-replica has 1 snapshot(s)", libvirtsync.ErrTargetCannotBeRedefined)
	unreachable := errors.New("connection to libvirt lost")

	t.Run("a target that can be redefined lets every run through", func(t *testing.T) {
		for _, forceClean := range []bool{false, true} {
			if warning, err := targetRedefineGate(nil, forceClean); warning != "" || err != nil {
				t.Errorf("force-clean=%t: warning %q, error %v, want neither", forceClean, warning, err)
			}
		}
	})

	t.Run("a plain sync and a -reinit are refused, and told nothing was touched", func(t *testing.T) {
		warning, err := targetRedefineGate(refusal, false)
		if !errors.Is(err, libvirtsync.ErrTargetCannotBeRedefined) {
			t.Fatalf("error = %v, want one wrapping ErrTargetCannotBeRedefined: main() keeps it out of the failure count by that", err)
		}
		if warning != "" {
			t.Errorf("a refused run also returned a warning: %q", warning)
		}
		for _, want := range []string{"web01-replica has 1 snapshot(s)", "Nothing has been copied or changed", "-force-clean"} {
			if !strings.Contains(err.Error(), want) {
				t.Errorf("the refusal does not say %q: %v", want, err)
			}
		}
	})

	t.Run("-force-clean goes on, and what it removes comes back to be logged", func(t *testing.T) {
		warning, err := targetRedefineGate(refusal, true)
		if err != nil {
			t.Fatalf("-force-clean was refused: %v. It removes the target domain with its snapshots, which is the way out of this state", err)
		}
		if warning != refusal.Error() {
			t.Errorf("warning = %q, want what was found: %q", warning, refusal.Error())
		}
	})

	t.Run("libvirt failing to answer stops every run, -force-clean included", func(t *testing.T) {
		for _, forceClean := range []bool{false, true} {
			warning, err := targetRedefineGate(unreachable, forceClean)
			if err != unreachable {
				t.Errorf("force-clean=%t: error = %v, want the libvirt failure itself", forceClean, err)
			}
			if warning != "" {
				t.Errorf("force-clean=%t: a failure to ask was turned into a warning: %q", forceClean, warning)
			}
		}
	})
}

func TestFormerReplicaFiles(t *testing.T) {
	for _, tc := range []struct {
		name           string
		targetDiskPath string
		disks          []disk.QcowDisk
		defined        []disk.QcowDisk
		want           []string
	}{
		{
			name:           "no definition",
			targetDiskPath: "/replicas",
			disks:          []disk.QcowDisk{onSource("vda", "/images/web01.qcow2")},
		},
		{
			name:           "the definition names the replica's own files",
			targetDiskPath: "/replicas",
			disks:          []disk.QcowDisk{onSource("vda", "/images/web01.qcow2"), onSource("vdb", "/images/data.qcow2")},
			defined:        []disk.QcowDisk{inDefinition("vda", "/replicas/web01.qcow2"), inDefinition("vdb", "/replicas//data.qcow2")},
		},
		{
			name:           "an external snapshot of the replica: the definition names its overlay",
			targetDiskPath: "/replicas",
			disks:          []disk.QcowDisk{onSource("vda", "/images/web01.qcow2"), onSource("vdb", "/images/data.qcow2")},
			defined:        []disk.QcowDisk{inDefinition("vda", "/replicas/web01.snap1"), inDefinition("vdb", "/replicas/data.qcow2")},
			want:           []string{"/replicas/web01.snap1"},
		},
		{
			name:           "a replica that kept its file is where the run writes",
			targetDiskPath: "/replicas",
			disks: []disk.QcowDisk{
				{TargetDev: "vda", Source: "/images/web01.s1", RootSource: "/images/web01.s1", ReplicaPath: "/replicas/web01.qcow2"},
			},
			defined: []disk.QcowDisk{inDefinition("vda", "/replicas/web01.qcow2")},
		},
		{
			name:           "a changed -target-disk-path leaves the old directory's file",
			targetDiskPath: "/new-replicas",
			disks:          []disk.QcowDisk{onSource("vda", "/images/web01.qcow2")},
			defined:        []disk.QcowDisk{inDefinition("vda", "/replicas/web01.qcow2")},
			want:           []string{"/replicas/web01.qcow2"},
		},
		{
			name:           "a disk this run does not copy is not this run's to report",
			targetDiskPath: "/replicas",
			disks:          []disk.QcowDisk{onSource("vda", "/images/web01.qcow2")},
			defined:        []disk.QcowDisk{inDefinition("vda", "/replicas/web01.qcow2"), inDefinition("vdb", "/elsewhere/data.qcow2")},
		},
		{
			name:           "matched by device, listed in the order of the run's disks",
			targetDiskPath: "/replicas",
			disks:          []disk.QcowDisk{onSource("vda", "/images/web01.qcow2"), onSource("vdb", "/images/data.qcow2")},
			defined:        []disk.QcowDisk{inDefinition("vdb", "/replicas/data.snap1"), inDefinition("vda", "/replicas/web01.snap1")},
			want:           []string{"/replicas/web01.snap1", "/replicas/data.snap1"},
		},
		{
			name:           "a disk with no device name cannot be matched",
			targetDiskPath: "/replicas",
			disks:          []disk.QcowDisk{onSource("", "/images/web01.qcow2")},
			defined:        []disk.QcowDisk{inDefinition("", "/replicas/web01.snap1")},
		},
	} {
		t.Run(tc.name, func(t *testing.T) {
			got := formerReplicaFiles(syncConfig{TargetDiskPath: tc.targetDiskPath}, tc.disks, tc.defined)
			if !reflect.DeepEqual(got, tc.want) {
				t.Errorf("got %v, want %v", got, tc.want)
			}
		})
	}
}

// firstCallOf is where run() first calls name, as a function or as a method.
func firstCallOf(t *testing.T, name string) token.Pos {
	t.Helper()
	pos := token.NoPos
	ast.Inspect(runBody(t), func(n ast.Node) bool {
		if call, ok := n.(*ast.CallExpr); ok && pos == token.NoPos && (isFuncCallNamed(call, name) || isMethodCallNamed(call, name)) {
			pos = call.Pos()
		}
		return true
	})
	if pos == token.NoPos {
		t.Fatalf("%s() does not call %s", runFuncName, name)
	}
	return pos
}

// The answer is known before the run starts, and every step below costs
// something a refusal at the end cannot give back.
func TestTheRedefineRefusalComesBeforeAnythingIsCopiedOrDisplaced(t *testing.T) {
	body := runBody(t)
	var gates []*ast.CallExpr
	ast.Inspect(body, func(n ast.Node) bool {
		if call, ok := n.(*ast.CallExpr); ok && isFuncCallNamed(call, "targetRedefineGate") {
			gates = append(gates, call)
		}
		return true
	})
	if len(gates) != 1 || len(gates[0].Args) != 2 {
		t.Fatalf("want one call targetRedefineGate(refusal, forceClean) in %s(), found %d", runFuncName, len(gates))
	}
	asked, ok := gates[0].Args[0].(*ast.CallExpr)
	if !ok || !isMethodCallNamed(asked, "TargetAllowsRedefine") {
		t.Errorf("the gate is handed %s, want libvirtsync.TargetAllowsRedefine(...)", exprText(gates[0].Args[0]))
	}
	if exprText(gates[0].Args[1]) != "cfg.ForceClean" {
		t.Errorf("the gate is told %s about -force-clean, want cfg.ForceClean: any other run must stop here", exprText(gates[0].Args[1]))
	}

	// Its refusal ends the run: the statement after the call returns the error.
	returned := false
	ast.Inspect(body, func(n ast.Node) bool {
		block, ok := n.(*ast.BlockStmt)
		if !ok {
			return true
		}
		for i, stmt := range block.List {
			assign, ok := stmt.(*ast.AssignStmt)
			if !ok || len(assign.Rhs) != 1 || assign.Rhs[0] != ast.Expr(gates[0]) || i+1 == len(block.List) {
				continue
			}
			if next, ok := block.List[i+1].(*ast.IfStmt); ok && exprText(next.Cond) == "err != nil" && len(next.Body.List) == 1 {
				if ret, ok := next.Body.List[0].(*ast.ReturnStmt); ok && len(ret.Results) == 1 && exprText(ret.Results[0]) == "err" {
					returned = true
				}
			}
		}
		return true
	})
	if !returned {
		t.Errorf("%s() does not return the gate's error right after asking it, so a refused run goes on to copy", runFuncName)
	}

	for _, later := range []string{
		"EnsureSourceIdle",       // the first thing asked of the source
		"ensureTargetDiskDirs",   // the first write to the target
		"armReplicaIncomplete",   // marks the replica unpromotable
		"dropCheckpointChain",    // costs the next sync a full copy
		"forceCleanTargetDomain", // removes the definition
		"StartBackup",            // makes the checkpoint and starts the backup job
	} {
		if at := firstCallOf(t, later); at < gates[0].Pos() {
			t.Errorf("%s() calls %s before targetRedefineGate", runFuncName, later)
		}
	}
}

// -force-clean is the one verb that removes a target with its snapshots and
// its saved state, and it has to say which files that leaves behind.
func TestForceCleanRemovesTheTargetWithItsSnapshotsAndSavedState(t *testing.T) {
	body := funcBodyNamed(reclaimWiringFile(t, "failover.go"), "forceCleanTargetDomain")
	if body == nil {
		t.Fatal("no func forceCleanTargetDomain in failover.go")
	}
	flags := map[string]bool{}
	ast.Inspect(body, func(n ast.Node) bool {
		call, ok := n.(*ast.CallExpr)
		if !ok || !isMethodCallNamed(call, "UndefineFlags") {
			return true
		}
		ast.Inspect(call, func(n ast.Node) bool {
			if sel, ok := n.(*ast.SelectorExpr); ok && strings.HasPrefix(sel.Sel.Name, "DOMAIN_UNDEFINE_") {
				flags[sel.Sel.Name] = true
			}
			return true
		})
		return true
	})
	for _, want := range []string{"DOMAIN_UNDEFINE_SNAPSHOTS_METADATA", "DOMAIN_UNDEFINE_MANAGED_SAVE"} {
		if !flags[want] {
			t.Errorf("forceCleanTargetDomain undefines with %v, without %s: libvirt then refuses a target that has a snapshot or a managed save image, and no vmsync verb is left that clears it", flags, want)
		}
	}

	// The definition is the only record of an overlay an external snapshot
	// made, so the files are named right after it is removed.
	removed := firstCallOf(t, "forceCleanTargetDomain")
	var named *ast.CallExpr
	ast.Inspect(runBody(t), func(n ast.Node) bool {
		if call, ok := n.(*ast.CallExpr); ok && isFuncCallNamed(call, "formerReplicaFiles") {
			named = call
		}
		return true
	})
	if named == nil {
		t.Fatalf("%s() does not call formerReplicaFiles", runFuncName)
	}
	if named.Pos() < removed {
		t.Errorf("formerReplicaFiles is called before forceCleanTargetDomain in %s()", runFuncName)
	}
	if !hasIdentArg(named, "qcowDisks") || !hasIdentArg(named, "definedOnTarget") {
		t.Error("formerReplicaFiles is not given qcowDisks and definedOnTarget, the run's disks and the definition as it was before -force-clean removed it")
	}
}

// A refusal only an operator can clear must not climb towards a forced rebuild
// that the same check refuses.
func TestATargetThatCannotBeRedefinedIsNotCountedAsAFailure(t *testing.T) {
	body := funcBodyNamed(reclaimWiringFile(t, runSourceFile), "main")
	if body == nil {
		t.Fatal("no func main in " + runSourceFile)
	}
	var counting *ast.IfStmt
	ast.Inspect(body, func(n ast.Node) bool {
		stmt, ok := n.(*ast.IfStmt)
		if !ok || counting != nil {
			return true
		}
		// The innermost `if` whose own body records the failure: the outer ones
		// contain the call too, so the search goes on inside them.
		records := false
		ast.Inspect(stmt.Body, func(n ast.Node) bool {
			if call, ok := n.(*ast.CallExpr); ok && isMethodCallNamed(call, "RecordTargetSyncFailure") {
				records = true
			}
			return true
		})
		inner := false
		ast.Inspect(stmt.Body, func(n ast.Node) bool {
			if in, ok := n.(*ast.IfStmt); ok && in != stmt {
				ast.Inspect(in.Body, func(n ast.Node) bool {
					if call, ok := n.(*ast.CallExpr); ok && isMethodCallNamed(call, "RecordTargetSyncFailure") {
						inner = true
					}
					return true
				})
			}
			return true
		})
		if records && !inner {
			counting = stmt
		}
		return true
	})
	if counting == nil {
		t.Fatal("no `if` in main() guards RecordTargetSyncFailure")
	}

	exempt := false
	ast.Inspect(counting.Cond, func(n ast.Node) bool {
		not, ok := n.(*ast.UnaryExpr)
		if !ok || not.Op != token.NOT {
			return true
		}
		if call, ok := not.X.(*ast.CallExpr); ok && exprText(call.Fun) == "errors.Is" && len(call.Args) == 2 &&
			exprText(call.Args[1]) == "libvirtsync.ErrTargetCannotBeRedefined" {
			exempt = true
		}
		return true
	})
	if !exempt {
		t.Error("main() counts ErrTargetCannotBeRedefined towards -reinit-after-failures: the rebuild it would force is refused by the same check, and the first sync after the snapshot is removed would be a full copy")
	}
}
