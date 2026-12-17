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

// THE HELPER'S HALF of trace.ProgressRate's caller contract.
//
// The rate rule itself is tested in pkg/trace, and the completion line's
// average is asserted through the real path by
// TestRunChecksumReportsProgressSeparatelyFromTheResponse. What neither reaches
// is the beat closure advancing lastLine and lastBytes together: asserting that
// behaviourally would need the rate over two separate intervals, and therefore
// an injectable clock this code does not have -- the timestamps come from
// time.Now() inside the closure.
//
// So it is pinned in the source, the same way pkg/nbdsync does it for vmsync's
// three reporters, and for the same reason: a half-advanced pair still prints a
// well-formed line with a plausible rate on it. The number is simply wrong, and
// no amount of reading the log says so.

const progressSourceFile = "checksum.go"

func progressWiringFile(t *testing.T) *ast.File {
	t.Helper()
	file, err := parser.ParseFile(token.NewFileSet(), progressSourceFile, nil, 0)
	if err != nil {
		t.Fatalf("parsing %s: %v", progressSourceFile, err)
	}
	return file
}

func assignsBoth(as *ast.AssignStmt, a, b string) (hasA, hasB bool) {
	for _, lhs := range as.Lhs {
		id, ok := lhs.(*ast.Ident)
		if !ok {
			continue
		}
		switch id.Name {
		case a:
			hasA = true
		case b:
			hasB = true
		}
	}
	return hasA, hasB
}

// TestTheDigestBeatAdvancesTheByteMarkWithTheClock -- in the same statement.
//
// Not merely in the same block: two adjacent assignments are a pair that has to
// be written twice, and one of those copies eventually is not written.
func TestTheDigestBeatAdvancesTheByteMarkWithTheClock(t *testing.T) {
	file := progressWiringFile(t)

	advances := 0
	ast.Inspect(file, func(n ast.Node) bool {
		as, ok := n.(*ast.AssignStmt)
		if !ok || as.Tok == token.DEFINE {
			return true
		}
		hasLine, hasBytes := assignsBoth(as, "lastLine", "lastBytes")
		if !hasLine && !hasBytes {
			return true
		}
		advances++
		if !hasLine || !hasBytes {
			t.Error("lastLine and lastBytes are advanced apart: every progress line after that " +
				"covers two intervals and halves its own rate, which nothing in the output reveals " +
				"-- see trace.ProgressRate's doc comment")
		}
		return true
	})

	if advances != 1 {
		t.Errorf("found %d statements advancing the window, want 1 (the digest beat)", advances)
	}
}

// TestTheCompletionLineAsksForTheAverage pins the one argument that decides
// which question the final line answers. Passed false it becomes the interval
// since the last beat -- which, for a pass that finishes just after a tick, is
// 0.00 MiB/s on a pass that succeeded.
func TestTheCompletionLineAsksForTheAverage(t *testing.T) {
	file := progressWiringFile(t)

	var dones []string
	ast.Inspect(file, func(n ast.Node) bool {
		call, ok := n.(*ast.CallExpr)
		if !ok {
			return true
		}
		sel, ok := call.Fun.(*ast.SelectorExpr)
		if !ok || sel.Sel.Name != "ProgressRate" {
			return true
		}
		if pkg, ok := sel.X.(*ast.Ident); !ok || pkg.Name != "trace" {
			return true
		}
		if len(call.Args) != 6 {
			t.Errorf("trace.ProgressRate called with %d arguments, want 6", len(call.Args))
			return true
		}
		id, ok := call.Args[5].(*ast.Ident)
		if !ok {
			t.Error("trace.ProgressRate's done argument is not a plain true/false, so which " +
				"line reports an average is no longer decidable by reading this file")
			return true
		}
		dones = append(dones, id.Name)
		return true
	})

	// Exactly two callers, and they must disagree: the beat reports intervals,
	// the line written after the beat has stopped reports the average.
	if len(dones) != 2 {
		t.Fatalf("found %d trace.ProgressRate calls, want 2 (the beat and the completion line): %v", len(dones), dones)
	}
	if dones[0] != "false" || dones[1] != "true" {
		t.Errorf("trace.ProgressRate's done arguments are %v, want [false true] in file order: "+
			"the beat's periodic lines are intervals and the completion line is the average", dones)
	}
}
