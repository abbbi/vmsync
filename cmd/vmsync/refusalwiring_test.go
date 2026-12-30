package main

import (
	"go/ast"
	"go/parser"
	"go/token"
	"testing"
)

// THE WIRING, not the decision.
//
// incompleteReplicaRefusal is pure and tested as such. What no test of it can
// reach is whether run() acts on it: that function needs two libvirt
// connections and an SSH client to enter. Deleting a call does not always fail
// the build, and DOWNGRADING one to a warning never does: it compiles, keeps
// the pure test green, and lets the sync go on into the half-written image.
// That is the most plausible future edit, made by somebody who finds the
// refusal too strict for a pair that is stuck.
//
// So the shape is asserted, the way sizewiring_test.go and
// reclaimwiring_test.go do for decisions their callers cannot be entered to
// test. A weaker kind of test, and the one available. Where in run() the first
// of the two sits is runorder_test.go's to say.

// refusalGuard is one place run() asks incompleteReplicaRefusal: an
// if-statement that calls it in its init.
type refusalGuard struct {
	stmt *ast.IfStmt
	// record is the identifier passed as the record, "" when it is not a
	// plain identifier.
	record string
	// domain is true when the first argument is cfg.TargetDomain.
	domain bool
	// within is the statement the guard sits in.
	within ast.Node
}

// isSelector answers whether e is the expression x.sel.
func isSelector(e ast.Expr, x, sel string) bool {
	s, ok := e.(*ast.SelectorExpr)
	if !ok || s.Sel == nil || s.Sel.Name != sel {
		return false
	}
	id, ok := s.X.(*ast.Ident)
	return ok && id.Name == x
}

// refusalGuards finds every such place in run(), in source order, and counts
// every call of the refusal there, guarded or not.
func refusalGuards(t *testing.T) (guards []refusalGuard, calls int, fset *token.FileSet) {
	t.Helper()
	fset = token.NewFileSet()
	file, err := parser.ParseFile(fset, "main.go", nil, 0)
	if err != nil {
		t.Fatalf("parse main.go: %v", err)
	}
	var runFn *ast.FuncDecl
	for _, d := range file.Decls {
		fn, ok := d.(*ast.FuncDecl)
		if ok && fn.Recv == nil && fn.Name != nil && fn.Name.Name == "run" {
			runFn = fn
			break
		}
	}
	if runFn == nil {
		t.Fatal("run() is not in main.go any more; this test guards what it does with the refusal and has to move with it")
	}

	refusalCall := func(n ast.Node) *ast.CallExpr {
		c, ok := n.(*ast.CallExpr)
		if !ok {
			return nil
		}
		if id, ok := c.Fun.(*ast.Ident); !ok || id.Name != "incompleteReplicaRefusal" {
			return nil
		}
		return c
	}

	// The statements a node sits in, innermost last.
	var stack []ast.Node
	ast.Inspect(runFn.Body, func(n ast.Node) bool {
		if n == nil {
			stack = stack[:len(stack)-1]
			return true
		}
		if refusalCall(n) != nil {
			calls++
		}
		if is, ok := n.(*ast.IfStmt); ok && is.Init != nil {
			var call *ast.CallExpr
			ast.Inspect(is.Init, func(x ast.Node) bool {
				if c := refusalCall(x); c != nil {
					call = c
				}
				return true
			})
			if call != nil {
				g := refusalGuard{stmt: is}
				if len(call.Args) == 2 {
					g.domain = isSelector(call.Args[0], "cfg", "TargetDomain")
					if id, ok := call.Args[1].(*ast.Ident); ok {
						g.record = id.Name
					}
				}
				// The block the guard is a statement of, then what that block
				// is the body of.
				if len(stack) >= 2 {
					g.within = stack[len(stack)-2]
				}
				guards = append(guards, g)
			}
		}
		stack = append(stack, n)
		return true
	})
	return guards, calls, fset
}

// run() asks twice, and both times a refusal ends the run with that error.
func TestRunActsOnTheIncompleteReplicaRefusal(t *testing.T) {
	guards, calls, fset := refusalGuards(t)

	if len(guards) != 2 || calls != 2 {
		t.Fatalf("run() calls incompleteReplicaRefusal %d time(s), %d of them in the init of an if-statement; want 2 and 2. One as soon as the record is read under the target's run lock, which is where an operator's message comes from, and one at the chain check, which is the interlock for a record the first read did not return. A call outside an if-statement is a refusal nobody acts on", calls, len(guards))
	}

	// Which record each of the two goes by. The first read is the one made
	// under the run lock; the second is the definition the chain check reads.
	for i, want := range []string{"replicaIncompleteAtStart", "metadataEntryReplicaIncomplete"} {
		at := fset.Position(guards[i].stmt.Pos())
		if guards[i].record != want {
			t.Errorf("%s: the refusal is asked about %q, want %s: the two places go by two reads of the record, and the first is the one taken under the run lock", at, guards[i].record, want)
		}
		if !guards[i].domain {
			t.Errorf("%s: the refusal is not given cfg.TargetDomain, so the message names another replica than the one it refuses", at)
		}
	}

	for _, g := range guards {
		at := fset.Position(g.stmt.Pos())

		// Acted on when it refuses, and only then.
		cond, ok := g.stmt.Cond.(*ast.BinaryExpr)
		if !ok || cond.Op != token.NEQ || !isIdentNamed(cond.X, "err") || !isIdentNamed(cond.Y, "nil") {
			t.Errorf("%s: the guard does not test `err != nil`, so run() does not act on a refusal when there is one", at)
		}

		// The error must be RETURNED. Logging it and carrying on is the whole
		// defect with a line of reassurance on top, and returning nil is the
		// same with an exit code that says the sync worked.
		returned := false
		for _, s := range g.stmt.Body.List {
			ret, ok := s.(*ast.ReturnStmt)
			if ok && len(ret.Results) == 1 && isIdentNamed(ret.Results[0], "err") {
				returned = true
			}
		}
		if !returned {
			t.Errorf("%s: run() consults the refusal but does not return its error, so the sync goes on into a half-written replica with the reason merely recorded", at)
		}
		if g.stmt.Else != nil {
			t.Errorf("%s: the guard has an else branch; a refusal ends the run and nothing else hangs on it", at)
		}
	}
}

func isIdentNamed(e ast.Expr, name string) bool {
	id, ok := e.(*ast.Ident)
	return ok && id.Name == name
}

// The first of the two is for an ordinary sync only.
//
// A rebuild is what repairs a replica whose full copy did not end, so it must
// never be refused over the record: with the condition gone, or turned round,
// no -reinit and no automatic rebuild could ever clear the record again, and
// the replica would stay refused for good.
func TestOnlyAnOrdinarySyncIsRefusedOverAnUnfinishedCopy(t *testing.T) {
	guards, _, fset := refusalGuards(t)
	if len(guards) == 0 {
		t.Fatal("run() does not ask incompleteReplicaRefusal at all")
	}
	first := guards[0]
	at := fset.Position(first.stmt.Pos())

	outer, ok := first.within.(*ast.IfStmt)
	if !ok {
		t.Fatalf("%s: the refusal asked first is not inside an if-statement of its own, so it is asked of every run, a rebuild included, and a rebuild is the one thing that clears the record", at)
	}
	not, ok := outer.Cond.(*ast.UnaryExpr)
	if !ok || not.Op != token.NOT || !isSelector(not.X, "cfg", "Reinit") || outer.Init != nil {
		t.Errorf("%s: the refusal asked first sits under another condition than `!cfg.Reinit`. A run that is a rebuild, by -reinit, by -force-clean or by -reinit-after-failures, has cfg.Reinit set, and is what repairs such a replica", fset.Position(outer.Pos()))
	}
	if outer.Else != nil {
		t.Errorf("%s: `if !cfg.Reinit` has an else branch; a rebuild takes nothing from this place", fset.Position(outer.Pos()))
	}
	if len(outer.Body.List) != 1 || outer.Body.List[0] != ast.Stmt(first.stmt) {
		t.Errorf("%s: `if !cfg.Reinit` holds more than the refusal, so something else an ordinary sync does has come to hang on it", fset.Position(outer.Pos()))
	}
}
