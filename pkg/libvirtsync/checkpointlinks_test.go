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
	"fmt"
	"go/ast"
	"reflect"
	"slices"
	"strings"
	"testing"
	"time"

	"libvirt.org/go/libvirt"
)

// Another tool's checkpoints share the domain with vmsync's, and libvirt links
// every new checkpoint to whichever one was created last. These tests pin what
// the listing makes of that: the links are followed through the other tool's
// checkpoints, and a list read while that tool changed it is read again.

// linkRec is one checkpoint as libvirt records it, created at second i.
func linkRec(name, parent string, i int) Checkpoint {
	return Checkpoint{Name: name, Parent: parent, Time: time.Unix(1_700_000_000+int64(i), 0)}
}

// own is the name of vmsync's checkpoint number n in the test generation.
func own(n int) string { return checkpointNameFor(testToken, n) }

// betweenTwo is the state measured on libvirt 12 after another tool made a
// checkpoint between two syncs: its checkpoint sits between two of vmsync's.
func betweenTwo() []Checkpoint {
	return []Checkpoint{
		linkRec("other.0", "", 1),
		linkRec(own(4), "other.0", 2),
		linkRec("other.1", own(4), 3),
		linkRec(own(5), "other.1", 4),
	}
}

func TestManagedChain(t *testing.T) {
	stray := checkpointNameFor(otherToken, 42)

	for _, tc := range []struct {
		name string
		all  []Checkpoint
		want []Checkpoint
		// changed is the checkpoint the refusal must name, "" when the list
		// holds together.
		changed string
	}{
		{
			name: "no checkpoints",
		},
		{
			name: "only vmsync's, where libvirt's links are already the answer",
			all:  []Checkpoint{linkRec(own(1), "", 1), linkRec(own(2), own(1), 2), linkRec(own(3), own(2), 3)},
			want: []Checkpoint{linkRec(own(1), "", 1), linkRec(own(2), own(1), 2), linkRec(own(3), own(2), 3)},
		},
		{
			name: "another tool's checkpoint between two of vmsync's",
			all:  betweenTwo(),
			want: []Checkpoint{linkRec(own(4), "", 2), linkRec(own(5), own(4), 4)},
		},
		{
			name: "several of another tool's in a row between two of vmsync's",
			all: []Checkpoint{
				linkRec(own(4), "", 1),
				linkRec("backup.7", own(4), 2),
				linkRec("backup.8", "backup.7", 3),
				linkRec("backup.9", "backup.8", 4),
				linkRec(own(5), "backup.9", 5),
			},
			want: []Checkpoint{linkRec(own(4), "", 1), linkRec(own(5), own(4), 5)},
		},
		{
			name: "another tool's above and below the chain are left out and change nothing",
			all: []Checkpoint{
				linkRec("other.0", "", 1),
				linkRec(own(1), "other.0", 2),
				linkRec(own(2), own(1), 3),
				linkRec("other.1", own(2), 4),
			},
			want: []Checkpoint{linkRec(own(1), "", 2), linkRec(own(2), own(1), 3)},
		},
		{
			name: "only another tool's",
			all:  []Checkpoint{linkRec("other.0", "", 1), linkRec("other.1", "other.0", 2)},
		},
		{
			name: "an interrupted bitmap adoption keeps no parent, so ChainTip still sees a second end",
			all:  append(betweenTwo(), linkRec(stray, "", 9)),
			want: []Checkpoint{linkRec(own(4), "", 2), linkRec(own(5), own(4), 4), linkRec(stray, "", 9)},
		},
		{
			name: "returned oldest first, whatever order libvirt lists them in",
			all:  []Checkpoint{linkRec(own(3), own(2), 3), linkRec(own(1), "", 1), linkRec(own(2), own(1), 2)},
			want: []Checkpoint{linkRec(own(1), "", 1), linkRec(own(2), own(1), 2), linkRec(own(3), own(2), 3)},
		},
		{
			name: "two created in the same second are ordered by name",
			all:  []Checkpoint{linkRec(own(2), own(1), 1), linkRec(own(1), "", 1)},
			want: []Checkpoint{linkRec(own(1), "", 1), linkRec(own(2), own(1), 1)},
		},
		{
			name:    "a link to a checkpoint that was deleted during the read",
			all:     []Checkpoint{linkRec(own(4), "", 1), linkRec(own(5), "other.1", 3)},
			changed: "other.1",
		},
		{
			name: "a deleted checkpoint further up, behind one of another tool's",
			all: []Checkpoint{
				linkRec(own(4), "", 1),
				linkRec("backup.8", "backup.7", 3),
				linkRec(own(5), "backup.8", 4),
			},
			changed: "backup.7",
		},
		{
			// What a delete and a re-create under the same name during one
			// read leaves: 000003 still links to the old other.1, and the new
			// other.1 hangs below 000004. Followed only to the nearest vmsync
			// checkpoint, 000003 and 000004 name each other and 000002 is left
			// as the only end -- the wrong one.
			name: "links that lead back, visible only above the nearest vmsync checkpoint",
			all: []Checkpoint{
				linkRec(own(2), "", 1),
				linkRec(own(3), "other.1", 2),
				linkRec(own(4), own(3), 3),
				linkRec("other.1", own(4), 4),
			},
			changed: own(3),
		},
		{
			name: "a loop among another tool's checkpoints",
			all: []Checkpoint{
				linkRec("other.0", "other.1", 1),
				linkRec("other.1", "other.0", 2),
				linkRec(own(2), "other.1", 3),
			},
			changed: "other.1",
		},
		{
			name:    "a checkpoint named as its own parent",
			all:     []Checkpoint{linkRec(own(2), own(2), 1)},
			changed: own(2),
		},
	} {
		t.Run(tc.name, func(t *testing.T) {
			got, err := managedChain(tc.all)
			if tc.changed != "" {
				if !errors.Is(err, errCheckpointsChanged) {
					t.Fatalf("error = %v (list %v), want errCheckpointsChanged: these links cannot be one chain, so the list must be read again rather than used", err, got)
				}
				if !strings.Contains(err.Error(), tc.changed) {
					t.Errorf("the error does not name %s, so the log cannot say which link broke: %v", tc.changed, err)
				}
				return
			}
			if err != nil {
				t.Fatalf("managedChain: %v", err)
			}
			if !reflect.DeepEqual(got, tc.want) {
				t.Errorf("got  %v\nwant %v", got, tc.want)
			}
		})
	}
}

// The state that stopped every sync: another tool's checkpoint between two of
// vmsync's, the newer one left behind by a run that failed after its copy.
func TestTheEndOfTheChainIsFoundThroughAnotherToolsCheckpoints(t *testing.T) {
	// The fixture has to be that state. With libvirt's links taken as they are
	// and the other tool's checkpoints dropped, it has two ends.
	var unfollowed []Checkpoint
	for _, c := range betweenTwo() {
		if IsManagedCheckpointName(c.Name) {
			unfollowed = append(unfollowed, c)
		}
	}
	if _, err := ChainTip(unfollowed); err == nil || !strings.Contains(err.Error(), "2 ends") {
		t.Fatalf("the fixture is not the two-ended state this test is about: %v", err)
	}

	managed, err := managedChain(betweenTwo())
	if err != nil {
		t.Fatalf("managedChain: %v", err)
	}
	tip, err := ChainTip(managed)
	if err != nil {
		t.Fatalf("another tool's checkpoint between two of vmsync's still reads as a broken chain: %v", err)
	}
	if tip.Name != own(5) {
		t.Errorf("tip = %s, want %s, the one created last", tip.Name, own(5))
	}
	name, parent, err := NextCheckpointName(managed)
	if err != nil {
		t.Fatalf("NextCheckpointName: %v", err)
	}
	if name != own(6) || parent != own(5) {
		t.Errorf("next checkpoint = %s on parent %s, want %s on %s", name, parent, own(6), own(5))
	}
}

// Following the links must not hide the stray the two-ends refusal exists for.
func TestAnInterruptedAdoptionIsStillASecondEnd(t *testing.T) {
	stray := checkpointNameFor(otherToken, 42)
	managed, err := managedChain(append(betweenTwo(), linkRec(stray, "", 9)))
	if err != nil {
		t.Fatalf("managedChain: %v", err)
	}
	_, err = ChainTip(managed)
	if err == nil {
		t.Fatal("a parentless vmsync checkpoint beside the chain was resolved to one end rather than refused")
	}
	for _, want := range []string{"2 ends", own(5), stray} {
		if !strings.Contains(err.Error(), want) {
			t.Errorf("the refusal does not mention %q: %v", want, err)
		}
	}
}

func TestListManagedChainReadsAgain(t *testing.T) {
	held := []Checkpoint{linkRec(own(1), "", 1), linkRec(own(2), own(1), 2)}
	changed := []Checkpoint{linkRec(own(1), "", 1), linkRec(own(2), "other.1", 2)}
	errLibvirt := errors.New("connection to libvirt lost")

	type result struct {
		all []Checkpoint
		err error
	}
	repeat := func(r result, n int) []result {
		out := make([]result, n)
		for i := range out {
			out[i] = r
		}
		return out
	}

	for _, tc := range []struct {
		name string
		// reads are what libvirt answers, in order. Reading past the end fails
		// the test.
		reads      []result
		wantReads  int
		wantPauses int
		wantErr    error
	}{
		{
			name:      "a read that holds together is used at once",
			reads:     []result{{all: held}},
			wantReads: 1,
		},
		{
			name:       "a read that changed is repeated after a pause",
			reads:      []result{{all: changed}, {all: held}},
			wantReads:  2,
			wantPauses: 1,
		},
		{
			name:       "the last read allowed still counts",
			reads:      append(repeat(result{all: changed}, checkpointReadAttempts-1), result{all: held}),
			wantReads:  checkpointReadAttempts,
			wantPauses: checkpointReadAttempts - 1,
		},
		{
			name:       "checkpoints that never settle fail the run, without a pause after the last read",
			reads:      repeat(result{all: changed}, checkpointReadAttempts),
			wantReads:  checkpointReadAttempts,
			wantPauses: checkpointReadAttempts - 1,
			wantErr:    errCheckpointsChanged,
		},
		{
			name:      "libvirt failing is not a reason to read again",
			reads:     []result{{err: errLibvirt}},
			wantReads: 1,
			wantErr:   errLibvirt,
		},
		{
			name:       "libvirt failing on a later read stops there",
			reads:      []result{{all: changed}, {err: errLibvirt}},
			wantReads:  2,
			wantPauses: 1,
			wantErr:    errLibvirt,
		},
	} {
		t.Run(tc.name, func(t *testing.T) {
			reads := 0
			var pauses []time.Duration
			got, err := listManagedChain(
				func() ([]Checkpoint, error) {
					if reads == len(tc.reads) {
						t.Fatalf("read %d times, more than this case allows", reads+1)
					}
					r := tc.reads[reads]
					reads++
					return r.all, r.err
				},
				func(d time.Duration) { pauses = append(pauses, d) })

			if reads != tc.wantReads {
				t.Errorf("read %d times, want %d", reads, tc.wantReads)
			}
			if len(pauses) != tc.wantPauses {
				t.Errorf("paused %d times, want %d", len(pauses), tc.wantPauses)
			}
			for _, d := range pauses {
				if d != checkpointReadPause {
					t.Errorf("paused for %s, want checkpointReadPause (%s)", d, checkpointReadPause)
				}
			}
			if tc.wantErr != nil {
				if !errors.Is(err, tc.wantErr) {
					t.Fatalf("error = %v, want one wrapping %v", err, tc.wantErr)
				}
				if got != nil {
					t.Errorf("a failed listing returned checkpoints: %v", got)
				}
				if errors.Is(tc.wantErr, errCheckpointsChanged) {
					for _, want := range []string{fmt.Sprintf("read %d times", checkpointReadAttempts), "other.1", "syncing again", "checkpoint-list", "Nothing was changed"} {
						if !strings.Contains(err.Error(), want) {
							t.Errorf("the error does not say %q: %v", want, err)
						}
					}
				}
				return
			}
			if err != nil {
				t.Fatalf("listManagedChain: %v", err)
			}
			if !reflect.DeepEqual(got, held) {
				t.Errorf("got %v, want %v", got, held)
			}
		})
	}
}

// The plain list is what a rebuild deletes from, so it is libvirt's record
// and nothing more: no link followed, and no link able to fail it.
func TestOwnCheckpoints(t *testing.T) {
	for _, tc := range []struct {
		name string
		all  []Checkpoint
		want []Checkpoint
	}{
		{
			name: "no checkpoints",
		},
		{
			name: "vmsync's only, oldest first, with libvirt's own parent",
			all: []Checkpoint{
				linkRec(own(5), "other.1", 4),
				linkRec("other.1", own(4), 3),
				linkRec(own(4), "other.0", 2),
				linkRec("other.0", "", 1),
			},
			want: []Checkpoint{linkRec(own(4), "other.0", 2), linkRec(own(5), "other.1", 4)},
		},
		{
			name: "two created in the same second are ordered by name",
			all:  []Checkpoint{linkRec(own(2), own(1), 1), linkRec(own(1), "", 1)},
			want: []Checkpoint{linkRec(own(1), "", 1), linkRec(own(2), own(1), 1)},
		},
		{
			name: "a link that leads nowhere is still listed, so a rebuild can delete it",
			all:  []Checkpoint{linkRec(own(5), "deleted-during-the-read", 1)},
			want: []Checkpoint{linkRec(own(5), "deleted-during-the-read", 1)},
		},
	} {
		t.Run(tc.name, func(t *testing.T) {
			if got := ownCheckpoints(tc.all); !reflect.DeepEqual(got, tc.want) {
				t.Errorf("got  %v\nwant %v", got, tc.want)
			}
		})
	}
}

func TestCheckpointGone(t *testing.T) {
	gone := libvirt.Error{Code: libvirt.ERR_NO_DOMAIN_CHECKPOINT, Message: "no domain checkpoint with matching name 'other.1'"}
	for _, tc := range []struct {
		name string
		err  error
		want bool
	}{
		{"libvirt saying the checkpoint does not exist", gone, true},
		{"the same, wrapped", fmt.Errorf("get xml: %w", gone), true},
		{"another libvirt error", libvirt.Error{Code: libvirt.ERR_INTERNAL_ERROR, Message: "no domain checkpoint"}, false},
		{"an error that is not libvirt's", errors.New("no domain checkpoint with matching name"), false},
		{"no error", nil, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			if got := checkpointGone(tc.err); got != tc.want {
				t.Errorf("checkpointGone(%v) = %t, want %t", tc.err, got, tc.want)
			}
		})
	}
}

// The parts that need a hypervisor to run are pinned by their shape instead.
func TestTheListingFollowsLinksAndReadsAgain(t *testing.T) {
	funcs := libvirtFuncs(t)

	t.Run("ListManagedChain goes through the re-read with the real read and a real pause", func(t *testing.T) {
		fn := funcs["ListManagedChain"]
		if fn == nil {
			t.Fatal("no func ListManagedChain in libvirt.go")
		}
		var calls []*ast.CallExpr
		ast.Inspect(fn.Body, func(n ast.Node) bool {
			if call, ok := n.(*ast.CallExpr); ok {
				if id, ok := call.Fun.(*ast.Ident); ok && id.Name == "listManagedChain" {
					calls = append(calls, call)
				}
			}
			return true
		})
		if len(calls) != 1 || len(calls[0].Args) != 2 {
			t.Fatalf("want one call listManagedChain(read, pause), found %d", len(calls))
		}
		if got := callsIn(calls[0].Args[0]); !reflect.DeepEqual(got, []string{"readCheckpoints"}) {
			t.Errorf("the read handed over calls %v, want only readCheckpoints", got)
		}
		isSleep := false
		if sel, ok := calls[0].Args[1].(*ast.SelectorExpr); ok {
			if pkg, ok := sel.X.(*ast.Ident); ok {
				isSleep = pkg.Name == "time" && sel.Sel.Name == "Sleep"
			}
		}
		if !isSleep {
			t.Error("the pause handed over is not time.Sleep, so a list that changed would be read again with no wait in between")
		}
		// Nothing else in the function may produce the list.
		if got := callsIn(fn.Body); !reflect.DeepEqual(got, []string{"listManagedChain", "readCheckpoints"}) {
			t.Errorf("ListManagedChain calls %v, want only listManagedChain and the read it hands over", got)
		}
	})

	// A rebuild discards the whole chain. Before the links were followed it
	// needed only the names, and it must not start depending on links now: a
	// link that leads nowhere would then stop -reinit, the one verb that
	// clears a broken chain.
	t.Run("ListManagedCheckpoints follows no link and reads once", func(t *testing.T) {
		fn := funcs["ListManagedCheckpoints"]
		if fn == nil {
			t.Fatal("no func ListManagedCheckpoints in libvirt.go")
		}
		if got := callsIn(fn.Body); !reflect.DeepEqual(got, []string{"readCheckpoints", "ownCheckpoints"}) {
			t.Errorf("ListManagedCheckpoints calls %v, want only readCheckpoints and ownCheckpoints", got)
		}
	})

	t.Run("nothing in this package takes the chain listing, least of all the chain drops", func(t *testing.T) {
		for name, fn := range funcs {
			for _, callee := range callsIn(fn.Body) {
				if callee == "ListManagedChain" {
					t.Errorf("%s calls ListManagedChain: only the code that needs the END of the chain may depend on its links, and that is run() in cmd/vmsync", name)
				}
			}
		}
		for _, name := range []string{"DeleteAllManagedCheckpoints", "DeleteAllManagedCheckpointsMetadataOnly", "PruneCheckpointsOlderThan"} {
			fn := funcs[name]
			if fn == nil {
				t.Fatalf("no func %s in libvirt.go", name)
			}
			if !slices.Contains(callsIn(fn.Body), "ListManagedCheckpoints") {
				t.Errorf("%s does not take its list from ListManagedCheckpoints", name)
			}
		}
	})

	t.Run("readCheckpoints reads every checkpoint and tolerates only a deleted one", func(t *testing.T) {
		fn := funcs["readCheckpoints"]
		if fn == nil {
			t.Fatal("no func readCheckpoints in libvirt.go")
		}
		called := map[string]bool{}
		for _, c := range callsIn(fn.Body) {
			called[c] = true
		}
		if called["IsManagedCheckpointName"] {
			t.Error("readCheckpoints filters by name: the links run through other tools' checkpoints, so leaving those out makes every such link lead nowhere")
		}
		if !called["checkpointGone"] {
			t.Error("readCheckpoints does not ask checkpointGone: a checkpoint another tool deletes during the read would fail the whole listing instead of being read again")
		}
		if !called["parseCheckpointXML"] {
			t.Error("readCheckpoints does not parse the description, which is where the parent comes from")
		}
	})
}
