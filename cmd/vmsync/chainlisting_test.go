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
	"reflect"
	"testing"
)

// Which checkpoint ends the chain is decided in pkg/libvirtsync, from a list
// whose links were followed through other tools' checkpoints
// (ListManagedChain). The plain list (ListManagedCheckpoints) carries libvirt's
// links as they are, and with another tool's checkpoint between two of vmsync's
// it shows two ends.
//
// This pins that run() gives the chain list, and never the plain one, to the
// two functions that take the end of the chain from it: NextCheckpointName,
// which builds the next incremental on it, and planCheckpointRecovery, which
// deletes it.
func TestTheEndOfTheChainIsTakenFromTheChainListing(t *testing.T) {
	const list = "existing"

	assignedFrom := map[string]int{}
	takers := 0
	ast.Inspect(runBody(t), func(n ast.Node) bool {
		switch n := n.(type) {
		case *ast.AssignStmt:
			if id, ok := n.Lhs[0].(*ast.Ident); !ok || id.Name != list || len(n.Rhs) != 1 {
				return true
			}
			from := "something that is not a call"
			if call, ok := n.Rhs[0].(*ast.CallExpr); ok {
				from = exprText(call.Fun)
			}
			assignedFrom[from]++
		case *ast.CallExpr:
			if isMethodCallNamed(n, "NextCheckpointName") || isFuncCallNamed(n, "planCheckpointRecovery") {
				takers++
				if !hasIdentArg(n, list) {
					t.Errorf("%s is not given %q, so this test no longer knows which list it reads", exprText(n.Fun), list)
				}
			}
		}
		return true
	})

	// The first listing, and the one taken again after a pending checkpoint
	// was removed.
	if want := map[string]int{"libvirtsync.ListManagedChain": 2}; !reflect.DeepEqual(assignedFrom, want) {
		t.Errorf("%q is assigned from %v, want %v: a list whose links were not followed shows two ends as soon as another tool's checkpoint sits between two of vmsync's", list, assignedFrom, want)
	}
	// NextCheckpointName twice, planCheckpointRecovery once.
	if takers != 3 {
		t.Errorf("found %d calls that take the end of the chain in run(), want 3", takers)
	}
}
