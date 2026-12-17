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
	"go/parser"
	"go/token"
	"reflect"
	"strings"
	"testing"
)

// A rebuild discards the whole checkpoint chain, so a checkpoint libvirt cannot
// delete because its bitmap is gone must not stop it. These tests pin both
// halves: the rebuild gets past it, and nothing else in the package does.

// missingBitmap is libvirt's refusal, as measured on libvirt 12.0.0.
var missingBitmap = errors.New("internal error: bitmap 'b' not found in backing chain of 'vda'")

func TestDeleteCheckpointsOrRecords(t *testing.T) {
	errRecord := errors.New("connection to libvirt lost")

	for _, tc := range []struct {
		name        string
		names       []string
		deleteFails map[string]error
		recordFails map[string]error
		wantDeletes []string
		wantRecords []string
		wantErr     bool
	}{
		{
			name: "no checkpoints, nothing to do",
		},
		{
			name:        "a healthy chain never takes the fallback, which would leave its bitmaps behind",
			names:       []string{"c", "b", "a"},
			wantDeletes: []string{"c", "b", "a"},
		},
		{
			name:        "only the checkpoint with the missing bitmap loses its record alone, and the rest are still deleted",
			names:       []string{"c", "b", "a"},
			deleteFails: map[string]error{"b": missingBitmap},
			wantDeletes: []string{"c", "b", "a"},
			wantRecords: []string{"b"},
		},
		{
			name:        "every bitmap missing, as after a power loss",
			names:       []string{"b", "a"},
			deleteFails: map[string]error{"a": missingBitmap, "b": missingBitmap},
			wantDeletes: []string{"b", "a"},
			wantRecords: []string{"b", "a"},
		},
		{
			name:        "a record that cannot be dropped either stops the rebuild at that checkpoint",
			names:       []string{"c", "b", "a"},
			deleteFails: map[string]error{"b": missingBitmap},
			recordFails: map[string]error{"b": errRecord},
			wantDeletes: []string{"c", "b"},
			wantRecords: []string{"b"},
			wantErr:     true,
		},
	} {
		t.Run(tc.name, func(t *testing.T) {
			var deletes, records []string
			err := deleteCheckpointsOrRecords(tc.names,
				func(name string) error {
					deletes = append(deletes, name)
					return tc.deleteFails[name]
				},
				func(name string) error {
					records = append(records, name)
					return tc.recordFails[name]
				})

			if !reflect.DeepEqual(deletes, tc.wantDeletes) {
				t.Errorf("full deletes attempted = %v, want %v", deletes, tc.wantDeletes)
			}
			if !reflect.DeepEqual(records, tc.wantRecords) {
				t.Errorf("records dropped alone = %v, want %v", records, tc.wantRecords)
			}
			if (err != nil) != tc.wantErr {
				t.Fatalf("error = %v, want an error: %t", err, tc.wantErr)
			}
			if !tc.wantErr {
				return
			}
			// The operator needs both: why the delete was refused, and why the
			// fallback did not help.
			if !errors.Is(err, missingBitmap) {
				t.Errorf("the error does not wrap libvirt's refusal to delete: %v", err)
			}
			if !strings.Contains(err.Error(), errRecord.Error()) {
				t.Errorf("the error does not say why the record could not be dropped: %v", err)
			}
		})
	}
}

// callsIn lists the plain function calls inside n, in source order.
func callsIn(n ast.Node) []string {
	var out []string
	ast.Inspect(n, func(n ast.Node) bool {
		if call, ok := n.(*ast.CallExpr); ok {
			if id, ok := call.Fun.(*ast.Ident); ok {
				out = append(out, id.Name)
			}
		}
		return true
	})
	return out
}

// libvirtFuncs is every function declared in libvirt.go, by name.
func libvirtFuncs(t *testing.T) map[string]*ast.FuncDecl {
	t.Helper()
	f, err := parser.ParseFile(token.NewFileSet(), "libvirt.go", nil, 0)
	if err != nil {
		t.Fatalf("parse libvirt.go: %v", err)
	}
	out := map[string]*ast.FuncDecl{}
	for _, d := range f.Decls {
		if fn, ok := d.(*ast.FuncDecl); ok && fn.Body != nil {
			out[fn.Name.Name] = fn
		}
	}
	return out
}

// The two functions handed over have the same type, so swapping them compiles
// and passes every case above -- while dropping every record first and leaving
// every bitmap of a healthy chain behind.
func TestTheChainDropTriesTheFullDeleteFirst(t *testing.T) {
	fn := libvirtFuncs(t)["DeleteAllManagedCheckpoints"]
	if fn == nil {
		t.Fatal("no func DeleteAllManagedCheckpoints in libvirt.go")
	}

	found := 0
	ast.Inspect(fn.Body, func(n ast.Node) bool {
		call, ok := n.(*ast.CallExpr)
		if !ok {
			return true
		}
		if id, ok := call.Fun.(*ast.Ident); !ok || id.Name != "deleteCheckpointsOrRecords" {
			return true
		}
		found++
		if len(call.Args) != 3 {
			t.Fatalf("deleteCheckpointsOrRecords is called with %d arguments, want 3", len(call.Args))
		}
		for i, want := range []string{"checkpointDeletionOrder", "DeleteCheckpointIfExists", "deleteCheckpointRecord"} {
			if got := callsIn(call.Args[i]); !reflect.DeepEqual(got, []string{want}) {
				t.Errorf("argument %d of deleteCheckpointsOrRecords calls %v, want only %s", i+1, got, want)
			}
		}
		return true
	})
	if found != 1 {
		t.Errorf("found %d calls to deleteCheckpointsOrRecords in DeleteAllManagedCheckpoints, want 1", found)
	}
}

// Outside a rebuild, dropping a record alone hides a broken chain and leaks a
// bitmap nobody is told about. The prune after a successful sync and the rewind
// of a pending checkpoint both go through DeleteCheckpointIfExists, one flag
// away from doing that.
func TestOnlyAWholeChainDropMayDropARecordAlone(t *testing.T) {
	const flag = "DOMAIN_CHECKPOINT_DELETE_METADATA_ONLY"

	usesFlag := map[string]bool{}
	callsRecord := map[string]bool{}
	for name, fn := range libvirtFuncs(t) {
		ast.Inspect(fn.Body, func(n ast.Node) bool {
			if sel, ok := n.(*ast.SelectorExpr); ok && sel.Sel.Name == flag {
				usesFlag[name] = true
			}
			return true
		})
		for _, callee := range callsIn(fn.Body) {
			if callee == "deleteCheckpointRecord" {
				callsRecord[name] = true
			}
		}
	}

	// ClearOrphanBitmap undoes an adoption it made moments earlier.
	if want := map[string]bool{"deleteCheckpointRecord": true, "ClearOrphanBitmap": true}; !reflect.DeepEqual(usesFlag, want) {
		t.Errorf("functions using %s = %v, want %v", flag, usesFlag, want)
	}
	if want := map[string]bool{"DeleteAllManagedCheckpoints": true, "DeleteAllManagedCheckpointsMetadataOnly": true}; !reflect.DeepEqual(callsRecord, want) {
		t.Errorf("functions calling deleteCheckpointRecord = %v, want %v", callsRecord, want)
	}
}
