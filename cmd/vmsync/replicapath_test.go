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
	"context"
	"errors"
	"go/ast"
	"go/parser"
	"go/token"
	"os"
	"reflect"
	"strings"
	"testing"

	"vmsync/pkg/disk"
)

// A replica keeps the file its own definition names when the source's disk file
// is renamed under it. These tests pin when that applies, and that every path
// on the target is built from the answer.

// replicaHost is the target: which files are there, and which were asked for.
type replicaHost struct {
	files map[string]bool
	// failAt makes the probe of one path fail, as a lost connection would.
	failAt string
	asked  []string
}

func (h *replicaHost) Run(_ context.Context, cmd string) (string, error) {
	const open, shut = "if [ -e '", "' ]; then"
	if !strings.HasPrefix(cmd, open) || !strings.Contains(cmd, shut) {
		return "", errors.New("unexpected command on the target: " + cmd)
	}
	p := cmd[len(open):strings.Index(cmd, shut)]
	h.asked = append(h.asked, p)
	if p == h.failAt {
		return "", errors.New("ssh went away")
	}
	if h.files[p] {
		return "VMSYNC_PATH_EXISTS\n", nil
	}
	return "VMSYNC_PATH_MISSING\n", nil
}

// onSource is a disk as the sync path knows it once its chain is resolved.
func onSource(dev, root string) disk.QcowDisk {
	return disk.QcowDisk{TargetDev: dev, Source: root, RootSource: root}
}

// inDefinition is a disk as the target's definition lists it.
func inDefinition(dev, file string) disk.QcowDisk {
	return disk.QcowDisk{TargetDev: dev, Source: file}
}

func TestReplicaPath(t *testing.T) {
	for _, tc := range []struct {
		name           string
		targetDiskPath string
		d              disk.QcowDisk
		wantNamedAfter string
		want           string
	}{
		{
			name:           "named after the bottom of the source's chain, in the replica directory",
			targetDiskPath: "/replicas",
			d:              disk.QcowDisk{Source: "/images/web01.snap1", RootSource: "/images/web01.qcow2"},
			wantNamedAfter: "/images/web01.qcow2",
			want:           "/replicas/web01.qcow2",
		},
		{
			name:           "with no -target-disk-path, the source's own path",
			d:              disk.QcowDisk{Source: "/images/web01.qcow2", RootSource: "/images/web01.qcow2"},
			wantNamedAfter: "/images/web01.qcow2",
			want:           "/images/web01.qcow2",
		},
		{
			name:           "a kept replica file wins over the source's name",
			targetDiskPath: "/replicas",
			d:              disk.QcowDisk{Source: "/images/web01.s1", RootSource: "/images/web01.s1", ReplicaPath: "/replicas/web01.qcow2"},
			wantNamedAfter: "/replicas/web01.qcow2",
			want:           "/replicas/web01.qcow2",
		},
		{
			name:           "a kept replica file with no -target-disk-path",
			d:              disk.QcowDisk{Source: "/images/web01.s1", RootSource: "/images/web01.s1", ReplicaPath: "/images/web01.qcow2"},
			wantNamedAfter: "/images/web01.qcow2",
			want:           "/images/web01.qcow2",
		},
	} {
		t.Run(tc.name, func(t *testing.T) {
			if got := replicaNamedAfter(tc.d); got != tc.wantNamedAfter {
				t.Errorf("replicaNamedAfter = %q, want %q", got, tc.wantNamedAfter)
			}
			if got := replicaPath(syncConfig{TargetDiskPath: tc.targetDiskPath}, tc.d); got != tc.want {
				t.Errorf("replicaPath = %q, want %q", got, tc.want)
			}
		})
	}
}

func TestKeptReplicaPath(t *testing.T) {
	for _, tc := range []struct {
		name             string
		derived, defined string
		want             string
	}{
		{"the definition lists no file for the device", "/replicas/web01.s1", "", ""},
		{"no file for the device, and a source path with no directory", "web01.s1", "", ""},
		{"the same file", "/replicas/web01.qcow2", "/replicas/web01.qcow2", ""},
		{"the same file spelled differently", "/replicas/web01.qcow2", "/replicas/./web01.qcow2", ""},
		{"the same directory, another name", "/replicas/web01.s1", "/replicas/web01.qcow2", "/replicas/web01.qcow2"},
		{"the same directory spelled differently", "/replicas/web01.s1", "/replicas//web01.qcow2", "/replicas/web01.qcow2"},
		{"another directory, the same name", "/new/web01.qcow2", "/replicas/web01.qcow2", ""},
		{"another directory and another name", "/new/web01.s1", "/replicas/web01.qcow2", ""},
		{"a directory below", "/replicas/web01.s1", "/replicas/old/web01.qcow2", ""},
	} {
		t.Run(tc.name, func(t *testing.T) {
			if got := keptReplicaPath(tc.derived, tc.defined); got != tc.want {
				t.Errorf("keptReplicaPath(%q, %q) = %q, want %q", tc.derived, tc.defined, got, tc.want)
			}
		})
	}
}

func TestKeepReplicaNames(t *testing.T) {
	const (
		pulled   = "/replicas/web01.s1"    // where the source's name puts the replica after a blockpull
		replica  = "/replicas/web01.qcow2" // where it is
		dataDisk = "/replicas/data.qcow2"
	)

	for _, tc := range []struct {
		name           string
		targetDiskPath string
		disks          []disk.QcowDisk
		defined        []disk.QcowDisk
		files          []string
		failAt         string
		// want is the ReplicaPath of each device that keeps a file.
		want      map[string]string
		wantAsked []string
		wantErr   bool
	}{
		{
			name:           "no target definition: nothing to keep, and the target is not asked",
			targetDiskPath: "/replicas",
			disks:          []disk.QcowDisk{onSource("vda", "/images/web01.s1")},
		},
		{
			name:           "the names agree, which is every ordinary run: the target is not asked",
			targetDiskPath: "/replicas",
			disks:          []disk.QcowDisk{onSource("vda", "/images/web01.qcow2"), onSource("vdb", "/images/data.qcow2")},
			defined:        []disk.QcowDisk{inDefinition("vda", replica), inDefinition("vdb", dataDisk)},
			files:          []string{replica, dataDisk},
		},
		{
			name:           "the source's disk was pulled into its overlay: that disk keeps its replica, the other is untouched",
			targetDiskPath: "/replicas",
			disks:          []disk.QcowDisk{onSource("vda", "/images/web01.s1"), onSource("vdb", "/images/data.qcow2")},
			defined:        []disk.QcowDisk{inDefinition("vda", replica), inDefinition("vdb", dataDisk)},
			files:          []string{replica, dataDisk},
			want:           map[string]string{"vda": replica},
			wantAsked:      []string{pulled, replica},
		},
		{
			name:           "matched by device, not by the order the definition lists them in",
			targetDiskPath: "/replicas",
			disks:          []disk.QcowDisk{onSource("vda", "/images/web01.s1"), onSource("vdb", "/images/data.qcow2")},
			defined:        []disk.QcowDisk{inDefinition("vdb", dataDisk), inDefinition("vda", replica)},
			files:          []string{replica, dataDisk},
			want:           map[string]string{"vda": replica},
			wantAsked:      []string{pulled, replica},
		},
		{
			name:           "a replica under the source's name is used as before, whatever the definition says",
			targetDiskPath: "/replicas",
			disks:          []disk.QcowDisk{onSource("vda", "/images/web01.s1")},
			defined:        []disk.QcowDisk{inDefinition("vda", replica)},
			files:          []string{pulled, replica},
			wantAsked:      []string{pulled},
		},
		{
			name:           "the file the definition names is gone too: the run is left to refuse the missing replica",
			targetDiskPath: "/replicas",
			disks:          []disk.QcowDisk{onSource("vda", "/images/web01.s1")},
			defined:        []disk.QcowDisk{inDefinition("vda", replica)},
			wantAsked:      []string{pulled, replica},
		},
		{
			name:           "the definition names another directory, as after a changed -target-disk-path",
			targetDiskPath: "/replicas",
			disks:          []disk.QcowDisk{onSource("vda", "/images/web01.s1")},
			defined:        []disk.QcowDisk{inDefinition("vda", "/old-replicas/web01.qcow2")},
			files:          []string{"/old-replicas/web01.qcow2"},
		},
		{
			name:           "a disk the definition does not list",
			targetDiskPath: "/replicas",
			disks:          []disk.QcowDisk{onSource("vda", "/images/web01.qcow2"), onSource("vdb", "/images/new.qcow2")},
			defined:        []disk.QcowDisk{inDefinition("vda", replica)},
			files:          []string{replica},
		},
		{
			name:           "a disk with no device name cannot be matched to anything",
			targetDiskPath: "/replicas",
			disks:          []disk.QcowDisk{onSource("", "/images/web01.s1")},
			defined:        []disk.QcowDisk{inDefinition("", replica)},
			files:          []string{replica},
		},
		{
			// vda's file was renamed, and vdb's file now carries the name vda's
			// had. Keeping vda's replica would put two disks in one image.
			name:           "disk files exchanged between two devices: no replica is kept under a name another disk goes to",
			targetDiskPath: "/replicas",
			disks:          []disk.QcowDisk{onSource("vda", "/images/moved.qcow2"), onSource("vdb", "/images/web01.qcow2")},
			defined:        []disk.QcowDisk{inDefinition("vda", replica), inDefinition("vdb", dataDisk)},
			files:          []string{replica, dataDisk},
			wantAsked:      []string{replica},
		},
		{
			name:    "with no -target-disk-path the replica sits at the source's path, and is kept the same way",
			disks:   []disk.QcowDisk{onSource("vda", "/images/web01.s1")},
			defined: []disk.QcowDisk{inDefinition("vda", "/images/web01.qcow2")},
			files:   []string{"/images/web01.qcow2"},
			want:    map[string]string{"vda": "/images/web01.qcow2"},
			wantAsked: []string{
				"/images/web01.s1", "/images/web01.qcow2",
			},
		},
		{
			name:           "a definition that spells the directory differently",
			targetDiskPath: "/replicas",
			disks:          []disk.QcowDisk{onSource("vda", "/images/web01.s1")},
			defined:        []disk.QcowDisk{inDefinition("vda", "/replicas//web01.qcow2")},
			files:          []string{replica},
			want:           map[string]string{"vda": replica},
			wantAsked:      []string{pulled, replica},
		},
		{
			name:           "the target cannot be asked about the source's name",
			targetDiskPath: "/replicas",
			disks:          []disk.QcowDisk{onSource("vda", "/images/web01.s1")},
			defined:        []disk.QcowDisk{inDefinition("vda", replica)},
			files:          []string{replica},
			failAt:         pulled,
			wantAsked:      []string{pulled},
			wantErr:        true,
		},
		{
			name:           "the target cannot be asked about the file the definition names",
			targetDiskPath: "/replicas",
			disks:          []disk.QcowDisk{onSource("vda", "/images/web01.s1")},
			defined:        []disk.QcowDisk{inDefinition("vda", replica)},
			files:          []string{replica},
			failAt:         replica,
			wantAsked:      []string{pulled, replica},
			wantErr:        true,
		},
	} {
		t.Run(tc.name, func(t *testing.T) {
			host := &replicaHost{files: map[string]bool{}, failAt: tc.failAt}
			for _, f := range tc.files {
				host.files[f] = true
			}
			disks := append([]disk.QcowDisk(nil), tc.disks...)

			err := keepReplicaNames(context.Background(), host, syncConfig{TargetDiskPath: tc.targetDiskPath}, disks, tc.defined)
			if (err != nil) != tc.wantErr {
				t.Fatalf("error = %v, want an error: %t", err, tc.wantErr)
			}
			if tc.wantErr && !strings.Contains(err.Error(), "vda") {
				t.Errorf("the error does not name the disk it was looking for: %v", err)
			}

			got := map[string]string{}
			for i, d := range disks {
				if d.ReplicaPath != "" {
					got[d.TargetDev] = d.ReplicaPath
				}
				if d.RootSource != tc.disks[i].RootSource || d.Source != tc.disks[i].Source {
					t.Errorf("%s: the source's own paths were changed to %q / %q", d.TargetDev, d.Source, d.RootSource)
				}
			}
			want := tc.want
			if want == nil {
				want = map[string]string{}
			}
			if !reflect.DeepEqual(got, want) {
				t.Errorf("kept replica files = %v, want %v", got, want)
			}
			if !reflect.DeepEqual(host.asked, tc.wantAsked) {
				t.Errorf("asked the target about %v, want %v", host.asked, tc.wantAsked)
			}
		})
	}
}

// One place builds a replica's path. A second one would look for the replica
// under the source's name again, which is the refusal this rule removes -- and
// in a reinit it would set aside or delete the wrong file.
func TestEveryReplicaPathIsBuiltInOnePlace(t *testing.T) {
	entries, err := os.ReadDir(".")
	if err != nil {
		t.Fatalf("read the package directory: %v", err)
	}
	builtIn := map[string]int{}
	for _, e := range entries {
		name := e.Name()
		if e.IsDir() || !strings.HasSuffix(name, ".go") || strings.HasSuffix(name, "_test.go") {
			continue
		}
		file, err := parser.ParseFile(token.NewFileSet(), name, nil, 0)
		if err != nil {
			t.Fatalf("parse %s: %v", name, err)
		}
		for _, decl := range file.Decls {
			fn, ok := decl.(*ast.FuncDecl)
			if !ok || fn.Body == nil {
				continue
			}
			ast.Inspect(fn.Body, func(n ast.Node) bool {
				if call, ok := n.(*ast.CallExpr); ok && exprText(call.Fun) == "util.SetTargetPath" {
					builtIn[fn.Name.Name]++
				}
				return true
			})
		}
	}
	// keepReplicaNames needs the name the source gives, to compare it with the
	// one the definition has. candidateReplicaPaths names the replicas of disks
	// that are NOT copied, which have no definition entry to keep.
	want := map[string]int{"replicaPath": 1, "keepReplicaNames": 2, "candidateReplicaPaths": 1}
	if !reflect.DeepEqual(builtIn, want) {
		t.Errorf("util.SetTargetPath is called in %v, want %v: every other replica path has to come from replicaPath", builtIn, want)
	}
}

// The names are decided once, before anything builds a path on the target or
// removes the definition they are read from.
func TestTheReplicaNamesAreDecidedBeforeAnyPathIsBuilt(t *testing.T) {
	const definition = "definedOnTarget"

	var decided []*ast.CallExpr
	readFrom := ""
	ast.Inspect(runBody(t), func(n ast.Node) bool {
		switch n := n.(type) {
		case *ast.CallExpr:
			if isFuncCallNamed(n, "keepReplicaNames") {
				decided = append(decided, n)
			}
		case *ast.AssignStmt:
			if id, ok := n.Lhs[0].(*ast.Ident); ok && id.Name == definition && len(n.Rhs) == 1 {
				if call, ok := n.Rhs[0].(*ast.CallExpr); ok {
					readFrom = exprText(call.Fun)
				}
			}
		}
		return true
	})
	if len(decided) != 1 {
		t.Fatalf("%s() calls keepReplicaNames %d times, want once", runFuncName, len(decided))
	}
	if !hasIdentArg(decided[0], definition) || readFrom != "replicaDisksOnTarget" {
		t.Errorf("keepReplicaNames is not given the target's own definition (%s read from %q, want replicaDisksOnTarget)", definition, readFrom)
	}
	if !hasIdentArg(decided[0], "qcowDisks") {
		t.Error("keepReplicaNames is not given qcowDisks, the slice every later step reads its disks from")
	}

	// Each of these builds a replica path or removes the target's definition.
	for _, later := range []string{"replicaPath", "ensureTargetDiskDirs", "leftForMissingTarget", "newRecorder", "refuseReinitOverSourceDisk", "forceCleanTargetDomain"} {
		if at := firstCallPos(t, later); at < decided[0].Pos() {
			t.Errorf("%s() calls %s before keepReplicaNames, so it acts on the name of the source's file and not on the replica's own", runFuncName, later)
		}
	}
}

// The copy goes to the kept file, so the definition written at the end of the
// run has to name the same one.
func TestTheDefinitionIsWrittenWithTheNameTheCopyUsed(t *testing.T) {
	found := 0
	ast.Inspect(runBody(t), func(n ast.Node) bool {
		assign, ok := n.(*ast.AssignStmt)
		if !ok || len(assign.Lhs) != 1 || len(assign.Rhs) != 1 {
			return true
		}
		index, ok := assign.Lhs[0].(*ast.IndexExpr)
		if !ok || exprText(index.X) != "rootSourceByLiveSource" {
			return true
		}
		found++
		call, ok := assign.Rhs[0].(*ast.CallExpr)
		if !ok || !isFuncCallNamed(call, "replicaNamedAfter") {
			t.Errorf("DefineDomain is handed %s for each disk, want replicaNamedAfter(d): a replica that kept its file would be redefined to point at a file that does not exist", exprText(assign.Rhs[0]))
		}
		return true
	})
	if found != 1 {
		t.Errorf("found %d assignments into rootSourceByLiveSource in %s(), want 1", found, runFuncName)
	}
}

// replicaDisksOnTarget needs a hypervisor to run, so its shape is pinned.
func TestTheReplicasAreReadFromThePersistentDefinition(t *testing.T) {
	body := funcBodyNamed(reclaimWiringFile(t, "replicapath.go"), "replicaDisksOnTarget")
	if body == nil {
		t.Fatal("no func replicaDisksOnTarget in replicapath.go")
	}
	inactive, parsed := false, false
	ast.Inspect(body, func(n ast.Node) bool {
		switch n := n.(type) {
		case *ast.SelectorExpr:
			if n.Sel.Name == "DOMAIN_XML_INACTIVE" {
				inactive = true
			}
		case *ast.CallExpr:
			if isMethodCallNamed(n, "ParseQcowDisksQuiet") {
				parsed = true
			}
		}
		return true
	})
	if !inactive {
		t.Error("replicaDisksOnTarget does not ask for the INACTIVE definition: vmsync writes the persistent one, and a running target's live document can name other files")
	}
	if !parsed {
		t.Error("replicaDisksOnTarget does not parse the definition's qcow2 disks")
	}
}
