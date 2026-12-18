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
	"go/token"
	"strings"
	"testing"

	"vmsync/pkg/disk"
)

func TestMissingTargetReinit(t *testing.T) {
	cp := []string{"vmsync-cpt-2612171110-ca8a-000001"}
	const left = "/replicas/web01.qcow2"

	for _, tc := range []struct {
		name         string
		threshold    int
		targetExists bool
		checkpoints  []string
		targetDisk   string
		want         string // a word the reason must contain, "" for no rebuild
	}{
		{"a brand-new VM stays an ordinary first sync", 3, false, nil, "", ""},
		{"a first sync that failed with an error left its half-written disk", 3, false, nil, left, left},
		{"a first sync killed before it wrote anything left its checkpoint", 3, false, cp, "", cp[0]},
		{"a first sync killed while copying left both", 3, false, cp, left, left},
		{"with the option off, nothing is forced", 0, false, cp, left, ""},
		{"an existing target VM is counted the usual way", 3, true, cp, left, ""},
		{"a threshold of one behaves like any other", 1, false, nil, left, left},
	} {
		t.Run(tc.name, func(t *testing.T) {
			got := missingTargetReinit(tc.threshold, tc.targetExists, tc.checkpoints, tc.targetDisk)
			if (got != "") != (tc.want != "") || !strings.Contains(got, tc.want) {
				t.Errorf("missingTargetReinit() = %q, want it to mention %q", got, tc.want)
			}
		})
	}
}

func TestSourceDiskAtTargetPath(t *testing.T) {
	source := []string{"/images/web01.qcow2", "/images/web01-data.qcow2", "", "/templates/base.qcow2"}

	for _, tc := range []struct {
		name    string
		targets []string
		want    string
	}{
		{"a replica in its own directory", []string{"/replicas/web01.qcow2", "/replicas/web01-data.qcow2"}, ""},
		{"no -target-disk-path: the replica takes the source's path", []string{"/images/web01.qcow2"}, "/images/web01.qcow2"},
		{"only the second disk collides", []string{"/replicas/web01.qcow2", "/images/web01-data.qcow2"}, "/images/web01-data.qcow2"},
		{"the base image a source disk is cloned from", []string{"/templates/base.qcow2"}, "/templates/base.qcow2"},
		{"the same path spelled differently", []string{"/images/../images//web01.qcow2"}, "/images/../images//web01.qcow2"},
		{"an empty source entry matches nothing", []string{""}, ""},
	} {
		t.Run(tc.name, func(t *testing.T) {
			if got := sourceDiskAtTargetPath(source, tc.targets); got != tc.want {
				t.Errorf("sourceDiskAtTargetPath() = %q, want %q", got, tc.want)
			}
		})
	}
}

// bootIDHost answers bootIDCommand like one host would.
type bootIDHost struct {
	id    string
	err   error
	asked int
}

func (h *bootIDHost) Run(_ context.Context, command string) (string, error) {
	h.asked++
	if command != bootIDCommand {
		return "", errors.New("unexpected command: " + command)
	}
	return h.id, h.err
}

func TestRefuseReinitOverSourceDisk(t *testing.T) {
	const own = "/images/web01.qcow2"
	const bootA, bootB = "0b4b1c2e-6d1a-4f0e-9c55-0d6f5a3e7a11\n", "77d0c1a4-0a3f-4b7e-8f1d-2c9e6b5a4d33\n"
	flat := []disk.QcowDisk{{TargetDev: "vda", Source: own, RootSource: own}}
	// A linked clone: the VM runs on its own overlay, and the replica is named
	// after the template underneath it.
	clone := []disk.QcowDisk{{TargetDev: "vda", Source: own, RootSource: "/templates/base.qcow2"}}
	// The same, with the overlay named like its template. The replica is named
	// after the template, so in the overlay's directory it lands on the overlay.
	namesake := []disk.QcowDisk{{TargetDev: "vda", Source: "/images/base.qcow2", RootSource: "/templates/base.qcow2"}}
	oneMachine := func() (bootIDHost, bootIDHost) {
		return bootIDHost{id: bootA}, bootIDHost{id: strings.TrimSpace(bootA)}
	}

	for _, tc := range []struct {
		name      string
		targetDir string // -target-disk-path
		disks     []disk.QcowDisk
		twoHosts  bool
		source    *bootIDHost // overrides the default answer
		target    *bootIDHost
		wantErr   bool
		wantSaid  []string
		wantAsked int
	}{
		{name: "a replica in its own directory needs no question asked of either host", targetDir: "/replicas", disks: flat},
		{name: "the same path on two machines is the ordinary layout", disks: flat, twoHosts: true, wantAsked: 2},
		{
			name: "the same path on one machine is the source's own disk", disks: flat,
			wantErr: true, wantSaid: []string{own, "web01", "-target-disk-path"}, wantAsked: 2,
		},
		{
			name: "-target-disk-path naming the source's own directory changes nothing", targetDir: "/images", disks: flat,
			wantErr: true, wantSaid: []string{own}, wantAsked: 2,
		},
		{
			name: "the template under a linked clone is protected as well", disks: clone,
			wantErr: true, wantSaid: []string{"/templates/base.qcow2"}, wantAsked: 2,
		},
		{
			name: "the file the VM is running on is protected when the replica lands on it", targetDir: "/images", disks: namesake,
			wantErr: true, wantSaid: []string{"/images/base.qcow2"}, wantAsked: 2,
		},
		{
			name: "a source that cannot be asked is not taken for another machine", disks: flat,
			source:  &bootIDHost{err: errors.New("ssh: connection lost")},
			wantErr: true, wantSaid: []string{"connection lost"}, wantAsked: 1,
		},
		{
			name: "nor is a target that cannot be asked", disks: flat,
			target:  &bootIDHost{err: errors.New("ssh: connection lost")},
			wantErr: true, wantAsked: 2,
		},
		{
			name: "two hosts that both print nothing are not thereby the same machine", disks: flat,
			source: &bootIDHost{id: "\n"}, target: &bootIDHost{id: ""},
			wantErr: true, wantSaid: []string{"no boot id"}, wantAsked: 1,
		},
	} {
		t.Run(tc.name, func(t *testing.T) {
			src, tgt := oneMachine()
			if tc.twoHosts {
				tgt = bootIDHost{id: bootB}
			}
			if tc.source != nil {
				src = *tc.source
			}
			if tc.target != nil {
				tgt = *tc.target
			}
			cfg := syncConfig{SourceDomain: "web01", TargetDiskPath: tc.targetDir}
			running := map[string]string{}
			for _, d := range tc.disks {
				running[d.TargetDev] = d.Source
			}
			err := refuseReinitOverSourceDisk(context.Background(), &src, &tgt, cfg, running, tc.disks)
			if (err != nil) != tc.wantErr {
				t.Fatalf("error = %v, want an error: %t", err, tc.wantErr)
			}
			for _, want := range tc.wantSaid {
				if !strings.Contains(err.Error(), want) {
					t.Errorf("the refusal does not mention %q: %v", want, err)
				}
			}
			if got := src.asked + tgt.asked; got != tc.wantAsked {
				t.Errorf("hosts were asked %d time(s), want %d", got, tc.wantAsked)
			}
		})
	}
}

// firstCallPos returns where run() first calls the named function.
func firstCallPos(t *testing.T, name string) token.Pos {
	t.Helper()
	pos := token.NoPos
	ast.Inspect(runBody(t), func(n ast.Node) bool {
		if call, ok := n.(*ast.CallExpr); ok && isFuncCallNamed(call, name) && pos == token.NoPos {
			pos = call.Pos()
		}
		return true
	})
	if pos == token.NoPos {
		t.Fatalf("%s() does not call %s", runFuncName, name)
	}
	return pos
}

// The rule turns a plain sync into a rebuild, so it has to be settled before
// anything reads which of the two this run is: the journal first, then the
// reinit block itself.
func TestTheMissingTargetRuleIsDecidedBeforeAnythingReadsIt(t *testing.T) {
	decided := firstCallPos(t, "leftForMissingTarget")
	for _, reader := range []string{"newRecorder", "syncJournalMode", "refuseReinitIfTargetRunning", "armReplicaIncomplete"} {
		if at := firstCallPos(t, reader); at < decided {
			t.Errorf("%s() calls %s before leftForMissingTarget, so it acts on a run that may yet become a rebuild", runFuncName, reader)
		}
	}
}

// A forced rebuild that is not marked automatic discards the restore points,
// which only a rebuild somebody asked for may do.
func TestTheForcedRebuildIsMarkedAutomatic(t *testing.T) {
	found := false
	ast.Inspect(runBody(t), func(n ast.Node) bool {
		ifStmt, ok := n.(*ast.IfStmt)
		if !ok || exprText(ifStmt.Cond) != `left != ""` {
			return true
		}
		found = true
		set := map[string]bool{}
		for _, stmt := range ifStmt.Body.List {
			if as, ok := stmt.(*ast.AssignStmt); ok && len(as.Lhs) == 1 && exprText(as.Rhs[0]) == "true" {
				set[exprText(as.Lhs[0])] = true
			}
		}
		if !set["cfg.Reinit"] || !set["cfg.ReinitAutomatic"] {
			t.Errorf("the forced rebuild sets %v to true, want both cfg.Reinit and cfg.ReinitAutomatic", set)
		}
		return true
	})
	if !found {
		t.Fatalf("no `if left != \"\"` in %s(): the missing-target rule is not acted on", runFuncName)
	}
}

// The guard must stand before the first thing a rebuild changes, and beside the
// other refusal that covers every kind of reinit rather than inside a branch.
func TestNoReinitStartsBeforeTheSourceDiskGuard(t *testing.T) {
	guard := firstCallPos(t, "refuseReinitOverSourceDisk")
	if arm := firstCallPos(t, "armReplicaIncomplete"); arm < guard {
		t.Error("the replica is marked incomplete before the source-disk guard has been asked")
	}

	sibling := firstCallPos(t, "refuseReinitIfTargetRunning")
	var sameBlock bool
	ast.Inspect(runBody(t), func(n ast.Node) bool {
		block, ok := n.(*ast.BlockStmt)
		if !ok {
			return true
		}
		var hasGuard, hasSibling bool
		for _, stmt := range block.List {
			ifStmt, ok := stmt.(*ast.IfStmt)
			if !ok || ifStmt.Init == nil {
				continue
			}
			hasGuard = hasGuard || (ifStmt.Init.Pos() <= guard && guard < ifStmt.Init.End())
			hasSibling = hasSibling || (ifStmt.Init.Pos() <= sibling && sibling < ifStmt.Init.End())
		}
		sameBlock = sameBlock || (hasGuard && hasSibling)
		return true
	})
	if !sameBlock {
		t.Error("refuseReinitOverSourceDisk is not a plain `if err := ...` statement next to refuseReinitIfTargetRunning, so some kind of reinit can get past it")
	}
}
