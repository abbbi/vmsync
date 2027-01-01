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
	"go/parser"
	"go/token"
	"testing"
)

// THE WIRING of the two reclaim decisions, not the decisions themselves.
//
// Both are pure and both are tested where they live: leftoversToReclaim and
// sweepDisplacedSets in leftovers_test.go and reclaimsweep_test.go,
// failover.KeepExistingReplicaIncomplete in pkg/failover. What no test can
// reach is whether their callers hand them the right thing, because both
// callers need two libvirt connections to enter. refusalwiring_test.go makes
// the same argument for incompleteReplicaRefusal and names this file as its
// sibling; the file did not exist until the mutations below needed it.
//
// Each assertion here exists because a mutation walked through everything
// else. Both of those mutations restore behaviour this tree shipped, which is
// what makes them the plausible future edit rather than vandalism: somebody
// reads the sweep's marker parameter, decides the read belongs beside the call
// that uses it, and puts it back.
func reclaimWiringFile(t *testing.T, path string) *ast.File {
	t.Helper()
	file, err := parser.ParseFile(token.NewFileSet(), path, nil, 0)
	if err != nil {
		t.Fatalf("this test guards wiring nothing else can guard, so it must not pass by failing to look: parse %s: %v", path, err)
	}
	return file
}

func funcBodyNamed(file *ast.File, name string) *ast.BlockStmt {
	for _, decl := range file.Decls {
		fn, ok := decl.(*ast.FuncDecl)
		if ok && fn.Name.Name == name && fn.Body != nil {
			return fn.Body
		}
	}
	return nil
}

// markerArgIdent is the variable the displaced-set sweep must be handed as its
// replica_incomplete argument, and it is deliberately NOT a fresh read.
//
// runorder_test.go pins WHERE the read happens -- ahead of both armings. That
// is half the property: a read in the right place proves nothing if the value
// the sweep decides on comes from somewhere else. Passing a late expression
// instead keeps the early read in place, satisfies every ordering assertion,
// and restores the defect in full, because what the sweep refuses on is its
// argument and not the line above it.
const markerArgIdent = "replicaIncompleteAtStart"

// sweepMarkerArgPos is which of sweepDisplacedSets' parameters carries it. Its
// signature is (ctx, cfg, runner, replicaIncomplete, markerErr, paths, now),
// so the marker is the fourth.
const sweepMarkerArgPos = 3

func TestTheSweepDecidesOnTheMarkerReadBeforeThisRunArmedIt(t *testing.T) {
	body := funcBodyNamed(reclaimWiringFile(t, runSourceFile), runFuncName)
	if body == nil {
		t.Fatalf("no func %s() with a body in %s", runFuncName, runSourceFile)
	}

	found := 0
	ast.Inspect(body, func(n ast.Node) bool {
		call, ok := n.(*ast.CallExpr)
		if !ok || !isFuncCallNamed(call, "sweepDisplacedSets") {
			return true
		}
		found++
		if len(call.Args) <= sweepMarkerArgPos {
			t.Errorf("sweepDisplacedSets is called with %d arguments, so argument %d -- the replica_incomplete value it refuses on -- cannot be checked. If the signature changed, move sweepMarkerArgPos with it rather than deleting this test: the value it guards is the one that decides whether a full-size aside set is deleted",
				len(call.Args), sweepMarkerArgPos+1)
			return true
		}
		arg := call.Args[sweepMarkerArgPos]
		id, ok := arg.(*ast.Ident)
		if !ok || id.Name != markerArgIdent {
			t.Errorf("sweepDisplacedSets' replica_incomplete argument is %s, not the identifier %q read at the top of the run lock.\n\nThe field means a PREVIOUS full copy did not finish. Any expression evaluated here instead -- a fresh ReadDomainMetadataFields, a re-parse of the target XML -- is read after this run armed the field for its own copy, so the sweep stands down on every rebuild and the run that renames a full-size set aside becomes the only run that can never reclaim an older one. That is the ENOSPC sweepDisplacedSets sits before the copy to prevent.",
				exprText(arg), markerArgIdent)
		}
		return true
	})
	if found != 1 {
		t.Errorf("found %d calls to sweepDisplacedSets inside %s(), want exactly 1: a second call would sweep on a second answer, and this test can only vouch for the one it checked", found, runFuncName)
	}
}

// The other half: the rule that decides whether the record of the first copy
// that did not end survives the copies that come after it.
//
// The rule is pure and pinned in pkg/failover: a record that is there is never
// replaced. Its two callers are what no test there can reach -- a full copy
// (armReplicaIncomplete) and a restore (restoreIncompleteRecord). Each has to
// ask with the record it found and nothing else, and has to do what the answer
// says. A condition joined on at either call site (`&& asideStamp == ""`,
// `&& verb != ...`) compiles, leaves the pure tests green, and lets a later
// copy's record stand for the first: the promotion then names the suffix of
// half-written disks as what to put back.

// restoreSourceFile holds the restore's side of that rule.
const restoreSourceFile = "restore.go"

// keepRuleCallsIn counts the `if` statements of funcName whose whole condition
// is a call to the rule. For each it fails the test unless the rule is asked
// about asked -- the record that was found, and nothing else -- and unless the
// branch taken on a yes ends by returning returned, which is how the caller
// leaves the record where it is.
func keepRuleCallsIn(t *testing.T, file, funcName, asked, returned string) (conditions int) {
	t.Helper()
	body := funcBodyNamed(reclaimWiringFile(t, file), funcName)
	if body == nil {
		t.Fatalf("no func %s() with a body in %s", funcName, file)
	}
	ast.Inspect(body, func(n ast.Node) bool {
		stmt, ok := n.(*ast.IfStmt)
		if !ok {
			return true
		}
		call, ok := stmt.Cond.(*ast.CallExpr)
		if !ok || !isMethodCallNamed(call, "KeepExistingReplicaIncomplete") {
			// Not this if, or the call is buried in a larger condition --
			// which is the mutation. Checked by the caller's count.
			return true
		}
		conditions++
		if len(call.Args) != 1 {
			t.Errorf("%s calls KeepExistingReplicaIncomplete with %d arguments, want 1. The rule rests on the record already on the target and nothing else; a second argument is how the record this run is about to write gets into a decision it must not influence", funcName, len(call.Args))
			return true
		}
		if got := exprText(call.Args[0]); got != asked {
			t.Errorf("%s asks KeepExistingReplicaIncomplete about %s, want %s: asked about anything but the record that was found on the replica, the rule answers for a record that is not there", funcName, got, asked)
		}
		// What a yes leads to. A branch that logs and goes on writes the
		// caller's own record over the one it has just said it keeps.
		var last ast.Stmt
		if n := len(stmt.Body.List); n > 0 {
			last = stmt.Body.List[n-1]
		}
		ret, ok := last.(*ast.ReturnStmt)
		if !ok || len(ret.Results) != 1 || exprText(ret.Results[0]) != returned {
			t.Errorf("in %s, the branch taken when the rule says to keep the record does not end with `return %s`: the statements after it write this caller's own record in its place", funcName, returned)
		}
		return true
	})
	return conditions
}

func TestTheArmKeepsARecordThatIsThereWithoutConsultingItsOwn(t *testing.T) {
	if found := keepRuleCallsIn(t, runSourceFile, "armReplicaIncomplete", "existing", "nil"); found != 1 {
		t.Errorf("armReplicaIncomplete has %d `if` statements whose whole condition is a call to KeepExistingReplicaIncomplete, want exactly 1.\n\nEither the call is gone -- in which case the record of the first copy that did not end is overwritten by the next one, and the only thing on the host that says where the complete replica went is lost -- or the call is now one term of a larger condition, which lets some later copy's record replace it.", found)
	}

	// `existing` has to be the record read off the target domain.
	body := funcBodyNamed(reclaimWiringFile(t, runSourceFile), "armReplicaIncomplete")
	read := 0
	ast.Inspect(body, func(n ast.Node) bool {
		assign, ok := n.(*ast.AssignStmt)
		if !ok || len(assign.Lhs) == 0 || exprText(assign.Lhs[0]) != "existing" || len(assign.Rhs) != 1 {
			return true
		}
		call, ok := assign.Rhs[0].(*ast.CallExpr)
		if ok && isMethodCallNamed(call, "ReadDomainMetadataField") && hasSelectorArgNamed(call, "MetadataFieldReplicaIncomplete") {
			read++
		}
		return true
	})
	if read != 1 {
		t.Errorf("armReplicaIncomplete assigns `existing` from ReadDomainMetadataField(..., MetadataFieldReplicaIncomplete) %d times, want exactly 1: the rule must be asked about the record that is on the target when this copy starts", read)
	}
}

// The restore's side of the same rule. restoreIncompleteRecord must ask it of
// the record it is given, and loadRestorePlan must give it the record that
// checkRestoreTargetState read from the domain -- not an empty string, and not
// the value this restore built for itself.
func TestTheRestoreKeepsARecordThatIsThere(t *testing.T) {
	if found := keepRuleCallsIn(t, restoreSourceFile, "restoreIncompleteRecord", "existing", "existing"); found != 1 {
		t.Errorf("restoreIncompleteRecord has %d `if` statements whose whole condition is a call to KeepExistingReplicaIncomplete, want exactly 1: a restore started over a replica whose copy did not end would write its own record in place of that copy's, and its stamp names copies of half-written disks", found)
	}

	plan := funcBodyNamed(reclaimWiringFile(t, restoreSourceFile), "loadRestorePlan")
	if plan == nil {
		t.Fatalf("no func loadRestorePlan() with a body in %s", restoreSourceFile)
	}
	assigned := 0
	ast.Inspect(plan, func(n ast.Node) bool {
		assign, ok := n.(*ast.AssignStmt)
		if !ok || len(assign.Lhs) != 1 || len(assign.Rhs) != 1 || exprText(assign.Lhs[0]) != "plan.provenance.ReplicaIncomplete" {
			return true
		}
		assigned++
		call, ok := assign.Rhs[0].(*ast.CallExpr)
		if !ok || !isFuncCallNamed(call, "restoreIncompleteRecord") {
			t.Errorf("loadRestorePlan sets plan.provenance.ReplicaIncomplete to %s, not to what restoreIncompleteRecord answers: the restore would write a record without asking whether the replica already carries one", exprText(assign.Rhs[0]))
			return true
		}
		if len(call.Args) != 2 || exprText(call.Args[0]) != "plan.replicaIncomplete" {
			t.Errorf("loadRestorePlan calls %s; its first argument must be plan.replicaIncomplete, the record read from the domain under the run lock. Anything else and the rule is asked about a record that is not the one on the replica", exprText(call))
		}
		return true
	})
	if assigned != 1 {
		t.Errorf("loadRestorePlan assigns plan.provenance.ReplicaIncomplete %d times, want exactly 1: this test can only vouch for the one it checked", assigned)
	}

	state := funcBodyNamed(reclaimWiringFile(t, restoreSourceFile), "checkRestoreTargetState")
	if state == nil {
		t.Fatalf("no func checkRestoreTargetState() with a body in %s", restoreSourceFile)
	}
	read := 0
	ast.Inspect(state, func(n ast.Node) bool {
		assign, ok := n.(*ast.AssignStmt)
		if !ok || len(assign.Lhs) == 0 || exprText(assign.Lhs[0]) != "plan.replicaIncomplete" || len(assign.Rhs) != 1 {
			return true
		}
		call, ok := assign.Rhs[0].(*ast.CallExpr)
		if ok && isMethodCallNamed(call, "ParseMetadataField") && hasSelectorArgNamed(call, "MetadataFieldReplicaIncomplete") {
			read++
		}
		return true
	})
	if read != 1 {
		t.Errorf("checkRestoreTargetState reads replica_incomplete into plan.replicaIncomplete %d times, want exactly 1: without that read the restore always finds no record and writes its own over the one that is there", read)
	}
}
