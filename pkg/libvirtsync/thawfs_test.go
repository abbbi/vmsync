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

package libvirtsync

import (
	"go/ast"
	"go/token"
	"testing"
)

// ThawFs cannot be run without a guest, so what it logs is pinned by its shape.
//
// A thaw that takes at the first attempt is said by its caller (thawGuest in
// cmd/vmsync), in the one line that also says how long the guest was kept
// frozen. A line written here would be written first, and the caller's would
// then carry the time this one took to get through, not the time of the thaw.
func TestThawFsLeavesAThawThatTookAtOnceToItsCaller(t *testing.T) {
	fn := libvirtFuncs(t)["ThawFs"]
	if fn == nil {
		t.Fatal("libvirt.go has no ThawFs")
	}

	// `if err := srcDom.FSThaw(nil, 0); err == nil { ... }`
	var took *ast.IfStmt
	ast.Inspect(fn.Body, func(n ast.Node) bool {
		stmt, ok := n.(*ast.IfStmt)
		if !ok {
			return true
		}
		if a, isAssign := stmt.Init.(*ast.AssignStmt); isAssign && len(a.Rhs) == 1 && calls(a.Rhs[0], "srcDom", "FSThaw") {
			took = stmt
		}
		return true
	})
	if took == nil {
		t.Fatal("ThawFs has no `if err := srcDom.FSThaw(nil, 0); err == nil { ... }`")
	}

	// `if attempt > 1 { ... }`, the thaw that needed a retry, is its own to say.
	var retried *ast.BlockStmt
	for _, stmt := range took.Body.List {
		s, ok := stmt.(*ast.IfStmt)
		if !ok {
			continue
		}
		cond, isBinary := s.Cond.(*ast.BinaryExpr)
		if !isBinary || cond.Op != token.GTR {
			continue
		}
		if x, isIdent := cond.X.(*ast.Ident); isIdent && x.Name == "attempt" {
			retried = s.Body
		}
	}
	if retried == nil {
		t.Fatal("a thaw that took has no `if attempt > 1 { ... }`: one that needed a retry is not told apart")
	}
	ast.Inspect(took.Body, func(n ast.Node) bool {
		c, ok := n.(*ast.CallExpr)
		if !ok {
			return true
		}
		sel, isSel := c.Fun.(*ast.SelectorExpr)
		if !isSel {
			return true
		}
		if pkg, isIdent := sel.X.(*ast.Ident); isIdent && pkg.Name == "trace" && (c.Pos() < retried.Pos() || c.End() > retried.End()) {
			t.Errorf("ThawFs logs a thaw that took at the first attempt, with trace.%s: its caller says that, with how long the guest was kept frozen", sel.Sel.Name)
		}
		return true
	})
}

// calls reports whether e is a call of pkg.name(...).
func calls(e ast.Expr, pkg, name string) bool {
	c, ok := e.(*ast.CallExpr)
	if !ok {
		return false
	}
	sel, ok := c.Fun.(*ast.SelectorExpr)
	if !ok || sel.Sel.Name != name {
		return false
	}
	x, ok := sel.X.(*ast.Ident)
	return ok && x.Name == pkg
}
