/*
	Copyright (C) 2026  Michael Ablassmeier <abi@grinser.de>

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

package nbdsync

import (
	"go/ast"
	"go/parser"
	"go/token"
	"testing"
)

// THE CALLER'S HALF OF trace.ProgressRate, which no unit test can reach.
//
// trace.ProgressRate is pure and tested in pkg/trace, but it is only correct if the
// caller advances bytesAtLastLine in step with the lastLog it passes as
// lastLine. The three reporters that do so are closures over the locals of
// functions that need live *nbd.Libnbd handles to enter, so there is no seam to
// drive them through -- the same argument cmd/vmsync's *wiring_test.go files
// make for run(), and the same reason this file exists.
//
// The failure these guard is specifically invisible. A reporter that advanced
// lastLog alone would still print a well-formed line with a plausible MiB/s on
// it; the number would just silently describe two intervals instead of one, for
// every line after the first. Nothing in the output says so, and no amount of
// reading the log reveals it.

const progressSourceFile = "nbd.go"

func progressWiringFile(t *testing.T) *ast.File {
	t.Helper()
	file, err := parser.ParseFile(token.NewFileSet(), progressSourceFile, nil, 0)
	if err != nil {
		t.Fatalf("parsing %s: %v", progressSourceFile, err)
	}
	return file
}

// assignedNames returns the identifiers on the left of an assignment.
func assignedNames(as *ast.AssignStmt) []string {
	names := make([]string, 0, len(as.Lhs))
	for _, lhs := range as.Lhs {
		if id, ok := lhs.(*ast.Ident); ok {
			names = append(names, id.Name)
		}
	}
	return names
}

func contains(names []string, want string) bool {
	for _, n := range names {
		if n == want {
			return true
		}
	}
	return false
}

// TestEveryProgressReporterAdvancesTheByteMarkWithTheClock is the whole point
// of this file: lastLog and lastBytes must move in the same statement.
//
// The same statement, not merely the same block. Two adjacent assignments are
// what the compare reporter used to have -- one per output branch -- and a pair
// that has to be written twice is a pair one of whose copies eventually is not.
func TestEveryProgressReporterAdvancesTheByteMarkWithTheClock(t *testing.T) {
	file := progressWiringFile(t)

	advances := 0
	ast.Inspect(file, func(n ast.Node) bool {
		as, ok := n.(*ast.AssignStmt)
		if !ok {
			return true
		}
		names := assignedNames(as)
		if !contains(names, "lastLog") {
			return true
		}
		// The declarations (`lastLog := start`) are not advances.
		if as.Tok == token.DEFINE {
			return true
		}
		advances++
		if !contains(names, "lastBytes") {
			t.Errorf("an assignment to lastLog does not also assign lastBytes (names: %v): "+
				"every line after it would quote a rate covering two intervals, and nothing in the "+
				"output would say so -- see trace.ProgressRate's doc comment", names)
		}
		return true
	})

	// Copy, digest and compare. A fourth reporter is welcome; one that does not
	// advance the pair is not, and arriving here is how it gets noticed.
	if advances != 3 {
		t.Errorf("found %d statements advancing lastLog, want 3 (copy, digest, compare); "+
			"a new progress reporter must advance lastBytes in the same statement", advances)
	}
}

// TestEveryProgressRateCallPassesTheByteMark guards the other way to get the
// same wrong answer: handing trace.ProgressRate a zero, or the running total, in
// place of the mark. Both compile, and both turn every line into an average.
func TestEveryProgressRateCallPassesTheByteMark(t *testing.T) {
	file := progressWiringFile(t)

	calls := 0
	ast.Inspect(file, func(n ast.Node) bool {
		call, ok := n.(*ast.CallExpr)
		if !ok {
			return true
		}
		// trace.ProgressRate, so a selector rather than a bare identifier: the
		// rule lives in pkg/trace because vmsync-bridge-helper reports the other
		// half of a digest exchange and MiB/s has to mean one thing across both.
		sel, ok := call.Fun.(*ast.SelectorExpr)
		if !ok || sel.Sel.Name != "ProgressRate" {
			return true
		}
		if pkg, ok := sel.X.(*ast.Ident); !ok || pkg.Name != "trace" {
			return true
		}
		calls++
		if len(call.Args) != 6 {
			t.Errorf("trace.ProgressRate called with %d arguments, want 6", len(call.Args))
			return true
		}
		mark, ok := call.Args[1].(*ast.Ident)
		if !ok || mark.Name != "lastBytes" {
			t.Errorf("trace.ProgressRate's second argument is %s, want lastBytes: "+
				"anything else makes the window start at the beginning of the pass, "+
				"which is the average this function exists not to report", exprName(call.Args[1]))
		}
		// And the window's near end must be the same mark's clock.
		line, ok := call.Args[3].(*ast.Ident)
		if !ok || line.Name != "lastLog" {
			t.Errorf("trace.ProgressRate's lastLine argument is %s, want lastLog", exprName(call.Args[3]))
		}
		return true
	})

	if calls != 3 {
		t.Errorf("found %d trace.ProgressRate calls, want 3 (copy, digest, compare)", calls)
	}
}

// TestEveryCompletionLineSharesOneInstantWithItsStructuredSibling pins the fix
// for two lines that disagreed in a real log:
//
//	nbd: copy progress (vda)  100.00% (9909501952/9909501952 bytes) 201.65 MiB/s average
//	nbd copy complete written_bytes=9909501952 device=vda elapsed=47.268s avg_mib_per_sec=199.93
//
// Same copy, same start, 1.7 MiB/s apart -- because the progress line was
// triggered from inside the copy loop by writtenBytes == totalBytes, which fires
// when the last chunk is credited, while the line under it measured to after the
// drain and dst.Flush. The gap was the flush: the call that makes the data
// durable on the target, which is the part a DR tool most wants counted.
//
// The fix is one time.Time per pass, so both lines describe the same instant.
// Neither half of it is reachable by a unit test -- these reporters are closures
// over functions that need live *nbd.Libnbd handles -- so both are pinned here.
func TestEveryCompletionLineSharesOneInstantWithItsStructuredSibling(t *testing.T) {
	file := progressWiringFile(t)

	// Each reporter is called twice: periodically with done=false from its loop,
	// and once with done=true after the work is finished. A loop that still
	// passed its own completion condition would put the line back before the
	// flush.
	periodic, completion := 0, 0
	ast.Inspect(file, func(n ast.Node) bool {
		call, ok := n.(*ast.CallExpr)
		if !ok {
			return true
		}
		id, ok := call.Fun.(*ast.Ident)
		if !ok || (id.Name != "logProgress" && id.Name != "logCompareProgress") {
			return true
		}
		if len(call.Args) != 2 {
			t.Errorf("%s called with %d arguments, want 2 (the instant and done)", id.Name, len(call.Args))
			return true
		}
		arg, ok := call.Args[1].(*ast.Ident)
		if !ok {
			t.Errorf("%s's done argument is %s, not a plain true/false, so which line reports "+
				"the average is no longer decidable by reading this file", id.Name, exprName(call.Args[1]))
			return true
		}
		switch arg.Name {
		case "false":
			periodic++
		case "true":
			completion++
			// From a captured instant, never a fresh one: a time.Now() here
			// and another in the structured line below it is exactly the pair
			// that drifted.
			if at, ok := call.Args[0].(*ast.Ident); !ok || at.Name != "end" {
				t.Errorf("%s's completion call takes its instant from %s, not the captured end: "+
					"the structured line beside it derives from end, and two instants is what this fixed",
					id.Name, exprName(call.Args[0]))
			}
		default:
			t.Errorf("%s's done argument is %s", id.Name, arg.Name)
		}
		return true
	})
	if periodic != 3 || completion != 3 {
		t.Errorf("found %d periodic and %d completion calls, want 3 and 3 (copy, digest, compare)", periodic, completion)
	}

	// And nothing re-reads the clock to describe a pass that has already ended.
	// Every structured completion line derives its elapsed from end.Sub(start);
	// a time.Since(start) beside one of them is a second instant by definition.
	ast.Inspect(file, func(n ast.Node) bool {
		call, ok := n.(*ast.CallExpr)
		if !ok || len(call.Args) != 1 {
			return true
		}
		sel, ok := call.Fun.(*ast.SelectorExpr)
		if !ok || sel.Sel.Name != "Since" {
			return true
		}
		if pkg, ok := sel.X.(*ast.Ident); !ok || pkg.Name != "time" {
			return true
		}
		if id, ok := call.Args[0].(*ast.Ident); ok && id.Name == "start" {
			t.Error("time.Since(start) takes a fresh instant for a pass that has already ended; " +
				"the completion lines derive from the captured end so that they agree with each other")
		}
		return true
	})
}

// exprName renders an argument for an error message without pulling in a
// printer: an identifier by name, anything else by its node type.
func exprName(e ast.Expr) string {
	if id, ok := e.(*ast.Ident); ok {
		return id.Name
	}
	switch e.(type) {
	case *ast.BasicLit:
		return "a literal"
	case *ast.BinaryExpr:
		return "an expression"
	case *ast.CallExpr:
		return "a call"
	}
	return "something other than an identifier"
}
