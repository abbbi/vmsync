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

// The sentences that speak of the record a full copy leaves on its replica,
// where they are LOG LINES. Nothing returns them, so no test can read them off
// a result, and each is read by somebody who has to decide what to put back or
// what may be removed.
//
// What they may claim is what the record proves. It is the record of the first
// copy that did not end (failover.KeepExistingReplicaIncomplete). It does not
// say that this copy reached every disk, and it does not hold the copies that
// came after it. So none of these sentences calls what was set aside "the
// complete replica", and none tells an operator to re-run a sync: a sync that
// is not a rebuild is refused while the record stands
// (incompleteReplicaRefusal).
//
// The sentences that ARE returned are pinned where they are built:
// pkg/failover (the promotion's refusal), journal_test.go (-explain-domain),
// pkg/inventory (what the agent reports).

// stringLiteralsOf is every string literal of one source file, unquoted.
func stringLiteralsOf(t *testing.T, path string) []string {
	t.Helper()
	var lits []string
	ast.Inspect(reclaimWiringFile(t, path), func(n ast.Node) bool {
		lit, ok := n.(*ast.BasicLit)
		if !ok || lit.Kind != token.STRING {
			return true
		}
		if s, err := strconv.Unquote(lit.Value); err == nil {
			lits = append(lits, s)
		}
		return true
	})
	return lits
}

// sentenceStarting is the one string literal of path that starts with prefix.
// Exactly one, or the test stops: it can only vouch for a sentence it found.
func sentenceStarting(t *testing.T, path, prefix string) string {
	t.Helper()
	var found []string
	for _, s := range stringLiteralsOf(t, path) {
		if strings.HasPrefix(s, prefix) {
			found = append(found, s)
		}
	}
	if len(found) != 1 {
		t.Fatalf("%s holds %d string literals that start with %q, want exactly 1", path, len(found), prefix)
	}
	return found[0]
}

// sentenceSays fails the test for every phrase of must that the sentence lacks
// and every phrase of mustNot that it holds.
func sentenceSays(t *testing.T, sentence string, must, mustNot []string) {
	t.Helper()
	for _, want := range must {
		if !strings.Contains(sentence, want) {
			t.Errorf("the sentence does not say %q:\n%s", want, sentence)
		}
	}
	for _, claim := range mustNot {
		if strings.Contains(sentence, claim) {
			t.Errorf("the sentence says %q, which the record does not prove:\n%s", claim, sentence)
		}
	}
}

// The sweep of displaced sets stands down on a replica marked incomplete. Why
// it does is that what the first copy set aside MAY be the only complete copy
// of a disk: it is not so when that copy deleted what it replaced, and what a
// later rebuild set aside is what was half-written before it.
func TestTheSweepSaysOfWhatWasSetAsideOnlyWhatTheRecordProves(t *testing.T) {
	sentenceSays(t, sentenceStarting(t, "leftovers.go", "REFUSING to reclaim displaced sets"),
		[]string{
			"what that copy set aside may be the only complete copy of a disk",
			"Nothing that was set aside is removed while the record stands",
			"A rebuild that runs to its end (-reinit) clears it",
		},
		[]string{
			"these aside files are the complete replica",
			"putting them back over the disks is the recovery",
			"re-run the sync",
		})

	sentenceSays(t, sentenceStarting(t, "leftovers.go", "not reclaiming any displaced set: the target's replica_incomplete marker could not be read"),
		[]string{"these asides may hold the only complete copy of a disk"},
		[]string{"these asides are the only complete replica there is"})
}

// The note a run prints when reclaiming is on gives the same reason, in the
// same terms.
func TestTheReclaimNoteSaysWhatMayBeLost(t *testing.T) {
	sentenceSays(t, sentenceStarting(t, runSourceFile, "a replica marked incomplete is never reclaimed"),
		[]string{"what was set aside there may be the only complete copy of a disk"},
		[]string{"the aside set is the only complete copy there is"})
}

// A full copy that finds a record keeps it and says which record that is. The
// sentence is what an operator reads in the log of the SECOND rebuild: it must
// say that what this run sets aside is what the first copy left, because the
// suffix this run logs a few lines further down is not the one to go back to.
func TestTheArmSaysWhichRecordItKeeps(t *testing.T) {
	sentenceSays(t, sentenceStarting(t, runSourceFile, "this replica already carries an interrupted-copy record"),
		[]string{
			"keeping it rather than replacing it",
			"It is the record of the first copy that did not end",
			"what this run sets aside or removes is whatever that copy left under the disks' names",
		},
		[]string{
			"naming the disks a previous rebuild set aside",
			"where the last complete copy went",
		})
}

// The restore says the same of the record it keeps, and says it exactly when
// it keeps one: the line stands in applyRestore under the answer of
// keptFoundRecord, asked about the record that was found and the one the plan
// writes.
func TestTheRestoreSaysWhichRecordItKeeps(t *testing.T) {
	const opening = "restore: this replica already carries an interrupted-copy record"
	sentenceSays(t, sentenceStarting(t, restoreSourceFile, opening),
		[]string{
			"keeping it rather than replacing it with this restore's own",
			"It is the record of the first copy that did not end",
			"what this restore copies aside is whatever that copy left under the disks' names",
		},
		nil)

	body := funcBodyNamed(reclaimWiringFile(t, restoreSourceFile), "applyRestore")
	if body == nil {
		t.Fatalf("no func applyRestore() with a body in %s", restoreSourceFile)
	}
	under := 0
	ast.Inspect(body, func(n ast.Node) bool {
		stmt, ok := n.(*ast.IfStmt)
		if !ok {
			return true
		}
		call, ok := stmt.Cond.(*ast.CallExpr)
		if !ok || !isFuncCallNamed(call, "keptFoundRecord") || len(call.Args) != 2 ||
			exprText(call.Args[0]) != "plan.replicaIncomplete" || exprText(call.Args[1]) != "plan.provenance.ReplicaIncomplete" {
			return true
		}
		ast.Inspect(stmt.Body, func(m ast.Node) bool {
			lit, ok := m.(*ast.BasicLit)
			if ok && lit.Kind == token.STRING {
				if s, err := strconv.Unquote(lit.Value); err == nil && strings.HasPrefix(s, opening) {
					under++
				}
			}
			return true
		})
		return true
	})
	if under != 1 {
		t.Errorf("applyRestore says %q under `if keptFoundRecord(plan.replicaIncomplete, plan.provenance.ReplicaIncomplete)` %d times, want exactly 1: said under any other condition, the restore's log says it kept a record when it wrote its own, or says nothing when it kept one", opening, under)
	}
}

// The assessment can say whose record its replica_incomplete row shows only if
// it is told which record was found on the replica.
func TestTheAssessmentIsToldWhichRecordWasFound(t *testing.T) {
	body := funcBodyNamed(reclaimWiringFile(t, restoreSourceFile), "printRestoreAssessment")
	if body == nil {
		t.Fatalf("no func printRestoreAssessment() with a body in %s", restoreSourceFile)
	}
	calls := 0
	ast.Inspect(body, func(n ast.Node) bool {
		call, ok := n.(*ast.CallExpr)
		if !ok || !isFuncCallNamed(call, "annotateRestoreField") {
			return true
		}
		calls++
		if len(call.Args) != 3 || exprText(call.Args[2]) != "plan.replicaIncomplete" {
			t.Errorf("printRestoreAssessment calls %s; its third argument must be plan.replicaIncomplete, the record found on the replica. Without it a record the restore keeps is shown as one the restore sets", exprText(call))
		}
		return true
	})
	if calls != 1 {
		t.Errorf("printRestoreAssessment calls annotateRestoreField %d times, want exactly 1: this test can only vouch for the call it checked", calls)
	}
}
