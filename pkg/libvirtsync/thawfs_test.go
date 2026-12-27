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
	"bytes"
	"errors"
	"go/ast"
	"go/types"
	"log"
	"reflect"
	"strings"
	"testing"
	"time"
)

// What a thaw is answered in the two cases a new connection is for: by a
// connection the libvirt daemon has closed, and by a daemon that was restarted
// a moment ago and has the guest back but not yet its agent.
var (
	errClosed  = errors.New("internal error: client socket is closed")
	errNoAgent = errors.New("Guest agent is not responding: QEMU guest agent is not connected")
)

// thawPlay runs thawWithRetries against a guest that is played. own is what the
// run's own connection answers, fresh what each new connection answers in turn;
// a new connection past the end of fresh thaws.
//
// It returns what was asked and how long was waited, in order, whether the thaw
// failed, and the lines that were logged.
func thawPlay(t *testing.T, own error, fresh ...error) (asked []string, failed bool, logged []string) {
	t.Helper()
	t.Setenv("NO_COLOR", "1")
	var buf bytes.Buffer
	out, flags := log.Writer(), log.Flags()
	log.SetOutput(&buf)
	log.SetFlags(0)
	defer func() {
		log.SetOutput(out)
		log.SetFlags(flags)
	}()

	opened := 0
	failed = thawWithRetries(
		func() error {
			asked = append(asked, "own")
			return own
		},
		func() error {
			asked = append(asked, "new")
			opened++
			if opened <= len(fresh) {
				return fresh[opened-1]
			}
			return nil
		},
		func(d time.Duration) { asked = append(asked, "wait "+d.String()) })
	if buf.Len() > 0 {
		logged = strings.Split(strings.TrimSuffix(buf.String(), "\n"), "\n")
	}
	return asked, failed, logged
}

// The thaw is asked once on the run's own connection. When that fails it is
// asked on a new connection: at once, then a second apart, three times in all.
func TestTheThawIsAskedOnTheRunsConnectionAndThenOnNewOnes(t *testing.T) {
	for _, tc := range []struct {
		name       string
		own        error
		fresh      []error
		wantAsked  []string
		wantFailed bool
	}{
		{name: "a thaw that takes is asked once",
			wantAsked: []string{"own"}},
		{name: "one that fails is asked again at once, on a new connection", own: errClosed,
			wantAsked: []string{"own", "new"}},
		{name: "a daemon that has not got the agent back is asked again a second later", own: errClosed,
			fresh:     []error{errNoAgent},
			wantAsked: []string{"own", "new", "wait 1s", "new"}},
		{name: "and once more a second after that", own: errClosed,
			fresh:     []error{errNoAgent, errNoAgent},
			wantAsked: []string{"own", "new", "wait 1s", "new", "wait 1s", "new"}},
		{name: "three new connections that fail leave the guest frozen", own: errClosed,
			fresh:      []error{errNoAgent, errNoAgent, errNoAgent},
			wantAsked:  []string{"own", "new", "wait 1s", "new", "wait 1s", "new"},
			wantFailed: true},
		{name: "an agent that is merely busy gets the same three", own: errNoAgent,
			fresh:      []error{errNoAgent, errNoAgent, errNoAgent, errNoAgent},
			wantAsked:  []string{"own", "new", "wait 1s", "new", "wait 1s", "new"},
			wantFailed: true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			asked, failed, _ := thawPlay(t, tc.own, tc.fresh...)
			if !reflect.DeepEqual(asked, tc.wantAsked) {
				t.Errorf("asked %q, want %q", asked, tc.wantAsked)
			}
			if failed != tc.wantFailed {
				t.Errorf("failed = %v, want %v", failed, tc.wantFailed)
			}
		})
	}
}

// A thaw that takes at once says nothing here. Its caller says it (thawGuest in
// cmd/vmsync), in the one line that also says how long the guest was kept
// frozen: a line written here would be written first, and the caller's would
// then carry the time this one took to get through.
func TestAThawThatTakesAtOnceSaysNothing(t *testing.T) {
	if _, _, logged := thawPlay(t, nil); len(logged) != 0 {
		t.Errorf("logged %q, want nothing", logged)
	}
}

// A thaw that needed a new connection says so, with what the run's own
// connection answered: that answer is why the guest stayed frozen longer than
// the run's last line says.
func TestAThawThatNeededANewConnectionSaysSo(t *testing.T) {
	_, _, logged := thawPlay(t, errClosed, errNoAgent)
	want := []string{
		"WARNING filesystem thaw failed on this run's connection to the source; asking again on a new connection error=" + errClosed.Error(),
		"WARNING filesystem thaw failed on a new connection to the source attempt=1 of=3 error=" + errNoAgent.Error(),
		"WARNING thawed the source filesystems on a new connection to the source, after the thaw had failed on this run's own attempt=2",
	}
	if !reflect.DeepEqual(logged, want) {
		t.Errorf("logged\n  %s\nwant\n  %s", strings.Join(logged, "\n  "), strings.Join(want, "\n  "))
	}
}

// A guest left frozen is said at ERROR, once, after the last attempt, with how
// many were made and what the last one was answered.
func TestAGuestLeftFrozenIsSaidOnceAndLast(t *testing.T) {
	last := errors.New("the last answer")
	_, _, logged := thawPlay(t, errClosed, errNoAgent, errNoAgent, last)
	if len(logged) != 5 {
		t.Fatalf("logged %d lines, want one for each of the four attempts and one for the guest left frozen:\n  %s", len(logged), strings.Join(logged, "\n  "))
	}
	for i, line := range logged[:4] {
		if !strings.HasPrefix(line, "WARNING filesystem thaw failed on ") {
			t.Errorf("line %d is %q, want the warning of a failed attempt", i+1, line)
		}
	}
	alarm := logged[4]
	for _, say := range []string{"ERROR FILESYSTEM THAW FAILED", "still FROZEN", "virsh domfsthaw", "attempts=4", "error=" + last.Error()} {
		if !strings.Contains(alarm, say) {
			t.Errorf("the last line lacks %q: %s", say, alarm)
		}
	}
}

// returned is what the function literal e returns, when all it does is return
// one expression.
func returned(e ast.Expr) string {
	lit, ok := e.(*ast.FuncLit)
	if !ok || len(lit.Body.List) != 1 {
		return ""
	}
	ret, ok := lit.Body.List[0].(*ast.ReturnStmt)
	if !ok || len(ret.Results) != 1 {
		return ""
	}
	return types.ExprString(ret.Results[0])
}

// ThawFs cannot be run without a guest, so what it hands to thawWithRetries is
// pinned by its shape: the thaw on the run's own domain handle first, the thaw
// on a new connection to the same source and the same domain after, and a real
// pause between two of those.
func TestThawFsAsksItsOwnConnectionFirstAndNewOnesAfter(t *testing.T) {
	fn := libvirtFuncs(t)["ThawFs"]
	if fn == nil {
		t.Fatal("libvirt.go has no ThawFs")
	}
	var call *ast.CallExpr
	if len(fn.Body.List) == 1 {
		if ret, ok := fn.Body.List[0].(*ast.ReturnStmt); ok && len(ret.Results) == 1 {
			call, _ = ret.Results[0].(*ast.CallExpr)
		}
	}
	if call == nil || types.ExprString(call.Fun) != "thawWithRetries" || len(call.Args) != 3 {
		t.Fatal("ThawFs is not `return thawWithRetries(own, fresh, pause)`")
	}
	if got, want := returned(call.Args[0]), "srcDom.FSThaw(nil, 0)"; got != want {
		t.Errorf("the first attempt is %q, want %q: the run's own connection is the one that is already open", got, want)
	}
	if got, want := returned(call.Args[1]), "thawViaReconnect(sourceURI, domainName)"; got != want {
		t.Errorf("every further attempt is %q, want %q: asked again on srcDom, a thaw that failed because the connection is closed fails every time", got, want)
	}
	if got, want := types.ExprString(call.Args[2]), "time.Sleep"; got != want {
		t.Errorf("the pause is %q, want %q", got, want)
	}
}

// thawViaReconnect cannot be run without a libvirt daemon. What it does is
// pinned by its shape: a connection to the source it is given, the domain it is
// given, the thaw, and both closed again whatever came of it.
func TestThawViaReconnectOpensThawsAndCloses(t *testing.T) {
	fn := libvirtFuncs(t)["thawViaReconnect"]
	if fn == nil {
		t.Fatal("libvirt.go has no thawViaReconnect")
	}
	var does []string
	for _, stmt := range fn.Body.List {
		switch s := stmt.(type) {
		case *ast.AssignStmt:
			if len(s.Rhs) == 1 {
				does = append(does, types.ExprString(s.Rhs[0]))
			}
		case *ast.DeferStmt:
			does = append(does, "defer "+types.ExprString(s.Call))
		case *ast.ReturnStmt:
			if len(s.Results) == 1 {
				does = append(does, "return "+types.ExprString(s.Results[0]))
			}
		}
	}
	want := []string{
		"Connect(sourceURI)",
		"defer mgr.Close()",
		"mgr.LookupDomain(domainName)",
		"defer dom.Free()",
		"return dom.FSThaw(nil, 0)",
	}
	if !reflect.DeepEqual(does, want) {
		t.Errorf("thawViaReconnect does\n  %s\nwant\n  %s", strings.Join(does, "\n  "), strings.Join(want, "\n  "))
	}
}
