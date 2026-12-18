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
	"errors"
	"go/ast"
	"go/token"
	"strings"
	"testing"
)

// A target that has a snapshot or a managed save image cannot be redefined.
// DefineDomain refuses it at the end of a run; these tests pin the refusal
// itself, and that it is asked at the start of a run too.

func TestRedefineRefusal(t *testing.T) {
	const name = "web01-replica"

	for _, tc := range []struct {
		name      string
		hasSave   bool
		snapshots int
		// want is what the refusal has to say, nil when there is none.
		want []string
		// not is what it must not say.
		not string
	}{
		{name: "nothing in the way"},
		{
			name:      "one snapshot",
			snapshots: 1,
			want:      []string{name, "1 snapshot(s)", "snapshot-delete " + name, "--metadata"},
			not:       "managed save",
		},
		{
			name:      "every snapshot is counted",
			snapshots: 3,
			want:      []string{"3 snapshot(s)"},
		},
		{
			name:    "a managed save image",
			hasSave: true,
			want:    []string{name, "managed save image", "managedsave-remove " + name},
			not:     "snapshot(s)",
		},
		{
			// The one that restores old RAM over new disks is the one to hear
			// about first.
			name:      "both: the managed save image is named",
			hasSave:   true,
			snapshots: 2,
			want:      []string{"managed save image"},
			not:       "snapshot(s)",
		},
	} {
		t.Run(tc.name, func(t *testing.T) {
			err := redefineRefusal(name, tc.hasSave, tc.snapshots)
			if tc.want == nil {
				if err != nil {
					t.Fatalf("refused a target with nothing in the way: %v", err)
				}
				return
			}
			if !errors.Is(err, ErrTargetCannotBeRedefined) {
				t.Fatalf("error = %v, want one wrapping ErrTargetCannotBeRedefined: that is what keeps it out of the failure count and lets -force-clean past it", err)
			}
			for _, want := range tc.want {
				if !strings.Contains(err.Error(), want) {
					t.Errorf("the refusal does not say %q: %v", want, err)
				}
			}
			if tc.not != "" && strings.Contains(err.Error(), tc.not) {
				t.Errorf("the refusal mentions %q, which is not what was found: %v", tc.not, err)
			}
		})
	}
}

// namesCalledIn lists every function and method name called inside n.
func namesCalledIn(n ast.Node) map[string]token.Pos {
	out := map[string]token.Pos{}
	ast.Inspect(n, func(n ast.Node) bool {
		call, ok := n.(*ast.CallExpr)
		if !ok {
			return true
		}
		name := ""
		switch fun := call.Fun.(type) {
		case *ast.Ident:
			name = fun.Name
		case *ast.SelectorExpr:
			name = fun.Sel.Name
		}
		if _, seen := out[name]; name != "" && !seen {
			out[name] = call.Pos()
		}
		return true
	})
	return out
}

// The parts that need a hypervisor to run are pinned by their shape.
func TestTheRedefineRefusalIsAskedAtBothEndsOfARun(t *testing.T) {
	funcs := libvirtFuncs(t)
	body := func(name string) map[string]token.Pos {
		fn := funcs[name]
		if fn == nil {
			t.Fatalf("no func %s in libvirt.go", name)
		}
		return namesCalledIn(fn.Body)
	}

	asks := body("domainRedefineRefusal")
	for _, want := range []string{"HasManagedSaveImage", "SnapshotNum", "redefineRefusal"} {
		if _, ok := asks[want]; !ok {
			t.Errorf("domainRedefineRefusal does not call %s", want)
		}
	}

	// The start of a run: cmd/vmsync asks through this one.
	early := body("TargetAllowsRedefine")
	for _, want := range []string{"DomainExists", "domainRedefineRefusal"} {
		if _, ok := early[want]; !ok {
			t.Errorf("TargetAllowsRedefine does not call %s", want)
		}
	}

	// The end of a run: still asked, because the copy in between can take
	// hours, and before the definition is touched.
	late := body("DefineDomain")
	asked, ok := late["domainRedefineRefusal"]
	if !ok {
		t.Fatal("DefineDomain no longer asks domainRedefineRefusal, so a snapshot taken while the copy ran is redefined over")
	}
	for _, touches := range []string{"UndefineFlags", "DomainDefineXML"} {
		if at, ok := late[touches]; ok && at < asked {
			t.Errorf("DefineDomain calls %s before asking domainRedefineRefusal", touches)
		}
	}
}

// A sync never drops a snapshot record or a managed save image: it refuses.
// Dropping them is -force-clean's, in cmd/vmsync, and nobody else's.
func TestNoUndefineInThisPackageDropsSnapshotsOrASavedState(t *testing.T) {
	for name, fn := range libvirtFuncs(t) {
		ast.Inspect(fn.Body, func(n ast.Node) bool {
			if sel, ok := n.(*ast.SelectorExpr); ok {
				if sel.Sel.Name == "DOMAIN_UNDEFINE_SNAPSHOTS_METADATA" || sel.Sel.Name == "DOMAIN_UNDEFINE_MANAGED_SAVE" {
					t.Errorf("%s uses %s: redefineRefusal exists so that a sync refuses such a target instead of discarding what somebody put on it", name, sel.Sel.Name)
				}
			}
			return true
		})
	}
}
