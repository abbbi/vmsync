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
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"reflect"
	"sort"
	"strings"
	"testing"

	"vmsync/pkg/libvirtsync"
	"vmsync/pkg/restorepoint"
	"vmsync/pkg/util"
)

func TestCommitRecordValue(t *testing.T) {
	for _, tc := range []struct {
		devs []string
		want string
	}{
		{nil, ""},
		{[]string{"vda"}, "vda"},
		// Sorted: the disks finish copying in any order, and the same set has
		// to read the same on the target every time.
		{[]string{"vdc", "vda", "vdb"}, "vda,vdb,vdc"},
	} {
		given := append([]string(nil), tc.devs...)
		if got := commitRecordValue(tc.devs); got != tc.want {
			t.Errorf("commitRecordValue(%v) = %q, want %q", given, got, tc.want)
		}
		// The caller's list is the order the commits run in. It stays as it was.
		if !reflect.DeepEqual(tc.devs, given) {
			t.Errorf("commitRecordValue reordered its argument: %v, was %v", tc.devs, given)
		}
	}
}

func TestCommitRecordDisks(t *testing.T) {
	for _, tc := range []struct {
		raw  string
		want []string
	}{
		{"", nil},
		{"vda", []string{"vda"}},
		{"vda,vdb", []string{"vda", "vdb"}},
		// Tolerant of what a hand edit leaves behind, and never a name made of
		// nothing: an empty name would match no disk, but it would make the
		// record read as present on a replica that names none.
		{" vda , ,vdb,", []string{"vda", "vdb"}},
		{" , ", nil},
	} {
		got := commitRecordDisks(tc.raw)
		if len(got) != len(tc.want) {
			t.Errorf("commitRecordDisks(%q) names %d disk(s), want %d: %v", tc.raw, len(got), len(tc.want), got)
		}
		for _, dev := range tc.want {
			if !got[dev] {
				t.Errorf("commitRecordDisks(%q) does not name %s", tc.raw, dev)
			}
		}
	}

	// What a run writes is what the next run reads.
	written := commitRecordValue([]string{"vdb", "vda"})
	if got := commitRecordDisks(written); len(got) != 2 || !got["vda"] || !got["vdb"] {
		t.Errorf("commitRecordDisks(commitRecordValue(vdb, vda)) = %v, want vda and vdb", got)
	}
}

// imageHost answers RemoteImageHeldForWriting for a set of images, by path,
// and keeps the paths it was asked about.
type imageHost struct {
	// held lists the images a writer has open.
	held map[string]bool
	// broken lists the images the check cannot be made for.
	broken map[string]bool
	asked  *[]string
}

func (h imageHost) Run(_ context.Context, cmd string) (string, error) {
	for _, path := range []string{"/r/vda.qcow2", "/r/vdb.qcow2", "/r/vdc.qcow2", "/r/gone.qcow2"} {
		if !strings.Contains(cmd, util.ShQuote(path)) {
			continue
		}
		*h.asked = append(*h.asked, path)
		switch {
		case h.broken[path]:
			return "", errors.New("ssh: connection lost")
		case h.held[path]:
			return "VMSYNC_IMAGE_HELD\n", nil
		default:
			return "VMSYNC_IMAGE_FREE\n", nil
		}
	}
	return "", errors.New("asked about an image this test does not know: " + cmd)
}

func TestCommitStillRunning(t *testing.T) {
	// The disks of the replica, and where their bases are on the target.
	copied := map[string]string{"vda": "/r/vda.qcow2", "vdb": "/r/vdb.qcow2", "vdc": "/r/vdc.qcow2"}

	for _, tc := range []struct {
		name      string
		named     []string
		held      []string
		broken    []string
		wantAsked []string
		// wantBusy: the run stands down. wantErr: it fails.
		wantBusy, wantErr bool
		wantNamed         string
	}{
		{
			name:      "the commit has ended: nothing named is being written",
			named:     []string{"vda", "vdb"},
			wantAsked: []string{"/r/vda.qcow2", "/r/vdb.qcow2"},
		},
		{
			name:      "the commit still writes a named base",
			named:     []string{"vda", "vdb"},
			held:      []string{"/r/vdb.qcow2"},
			wantAsked: []string{"/r/vda.qcow2", "/r/vdb.qcow2"},
			wantBusy:  true,
			wantNamed: "vdb (/r/vdb.qcow2)",
		},
		{
			// The first in the order of their names, so that the same state
			// always stands down with the same message.
			name:      "two named bases are being written",
			named:     []string{"vdb", "vda"},
			held:      []string{"/r/vda.qcow2", "/r/vdb.qcow2"},
			wantAsked: []string{"/r/vda.qcow2"},
			wantBusy:  true,
			wantNamed: "vda (/r/vda.qcow2)",
		},
		{
			// Somebody writing a disk the record does not name is not the
			// commit of a previous run. That disk is not asked about here: its
			// file time is judged by the check that follows.
			name:      "a base the record does not name is being written",
			named:     []string{"vda"},
			held:      []string{"/r/vdc.qcow2"},
			wantAsked: []string{"/r/vda.qcow2"},
		},
		{
			// A disk the record names and the replica does not have is not
			// asked about here. planCommitFinish is what refuses it.
			name:      "a named disk the replica does not have",
			named:     []string{"vda", "vdz"},
			wantAsked: []string{"/r/vda.qcow2"},
		},
		{
			// Not "nothing is running", and not a stand-down either: a run
			// that cannot find out must not start a copy, and one that stood
			// down for it would do so at every run without anyone being told.
			name:      "whether a named base is being written cannot be found out",
			named:     []string{"vda"},
			broken:    []string{"/r/vda.qcow2"},
			wantAsked: []string{"/r/vda.qcow2"},
			wantErr:   true,
			wantNamed: "vda (/r/vda.qcow2)",
		},
		{
			name: "no record",
		},
	} {
		t.Run(tc.name, func(t *testing.T) {
			set := func(list []string) map[string]bool {
				m := map[string]bool{}
				for _, v := range list {
					m[v] = true
				}
				return m
			}
			// Many times over: the disks are named by a set, and the order
			// a set is walked in changes from one walk to the next. What the
			// run asks and what it says must not.
			for round := 0; round < 25; round++ {
				var asked []string
				host := imageHost{held: set(tc.held), broken: set(tc.broken), asked: &asked}

				err := commitStillRunning(context.Background(), host, set(tc.named), copied)

				if !reflect.DeepEqual(asked, tc.wantAsked) {
					t.Fatalf("asked about %v, want %v", asked, tc.wantAsked)
				}
				if (err != nil) != (tc.wantBusy || tc.wantErr) {
					t.Fatalf("error = %v, want one: %t", err, tc.wantBusy || tc.wantErr)
				}
				if got := errors.Is(err, errReplicaCommitRunning); got != tc.wantBusy {
					t.Fatalf("the error is errReplicaCommitRunning: %t, want %t (%v)", got, tc.wantBusy, err)
				}
				// What main() and the journal make of it.
				if got := stoodDown(err); got != tc.wantBusy {
					t.Fatalf("stoodDown(%v) = %t, want %t", err, got, tc.wantBusy)
				}
				if err != nil && !strings.Contains(err.Error(), tc.wantNamed) {
					t.Fatalf("error = %q, want it to name %q", err, tc.wantNamed)
				}
			}
		})
	}
}

// devSet is the set of disks a record names.
func devSet(devs ...string) map[string]bool {
	set := map[string]bool{}
	for _, dev := range devs {
		set[dev] = true
	}
	return set
}

func TestDeltaFile(t *testing.T) {
	// The disk's own name, an underscore, the checkpoint: what the copy
	// creates is what the finish looks for, and what a promotion finds.
	got := deltaFile("/r/web01.qcow2", "vmsync-cpt-2612281445-2fac-000001")
	if want := "/r/web01.qcow2_vmsync-cpt-2612281445-2fac-000001"; got != want {
		t.Errorf("deltaFile = %q, want %q", got, want)
	}
}

func TestCommitCommand(t *testing.T) {
	for _, tc := range []struct {
		base, delta, want string
	}{
		// The base after -b, then the delta file. The other way round, the
		// disk would be read into its own delta.
		{"/r/web01.qcow2", "/r/web01.qcow2_c1", "qemu-img commit -b '/r/web01.qcow2' '/r/web01.qcow2_c1'"},
		// Each name is one argument, whatever is in it.
		{"/r/web 01.qcow2", "/r/web 01.qcow2_c1", "qemu-img commit -b '/r/web 01.qcow2' '/r/web 01.qcow2_c1'"},
		{"/r/it's.qcow2", "/r/it's.qcow2_c1", `qemu-img commit -b '/r/it'\''s.qcow2' '/r/it'\''s.qcow2_c1'`},
	} {
		if got := commitCommand(tc.base, tc.delta); got != tc.want {
			t.Errorf("commitCommand(%q, %q) = %q, want %q", tc.base, tc.delta, got, tc.want)
		}
	}
}

func TestPlanCommitFinish(t *testing.T) {
	disks := map[string]string{"vda": "/r/vda.qcow2", "vdb": "/r/vdb.qcow2", "vdc": "/r/vdc.qcow2"}
	const cpt = "vmsync-cpt-2612281445-2fac-000007"

	t.Run("every named disk, in the order of their names, with the delta file its copy made", func(t *testing.T) {
		want := []unfinishedCommit{
			{dev: "vda", base: "/r/vda.qcow2", delta: "/r/vda.qcow2_" + cpt},
			{dev: "vdc", base: "/r/vdc.qcow2", delta: "/r/vdc.qcow2_" + cpt},
		}
		// Many times over: the record is a set, and the order a set is walked
		// in changes from one walk to the next. The plan must not.
		for round := 0; round < 25; round++ {
			plan, err := planCommitFinish(devSet("vdc", "vda"), disks, cpt)
			if err != nil || !reflect.DeepEqual(plan, want) {
				t.Fatalf("plan = %v, %v, want %v", plan, err, want)
			}
		}
	})

	t.Run("a replica that records no last_checkpoint", func(t *testing.T) {
		plan, err := planCommitFinish(devSet("vdb", "vda"), disks, "")
		if err == nil || plan != nil {
			t.Fatalf("plan = %v, %v, want no plan and an error: without the checkpoint no delta file can be named", plan, err)
		}
		for _, want := range []string{"vda,vdb", "last_checkpoint", "-reinit"} {
			if !strings.Contains(err.Error(), want) {
				t.Errorf("error = %q, want it to contain %q", err, want)
			}
		}
	})

	t.Run("a named disk the replica's definition does not have", func(t *testing.T) {
		plan, err := planCommitFinish(devSet("vda", "vdz"), disks, cpt)
		// No plan at all, and not one for the disks that are there: finishing
		// those would move them to another point in time than the one left out.
		if err == nil || plan != nil {
			t.Fatalf("plan = %v, %v, want no plan and an error", plan, err)
		}
		for _, want := range []string{"vdz", "-reinit"} {
			if !strings.Contains(err.Error(), want) {
				t.Errorf("error = %q, want it to contain %q", err, want)
			}
		}
	})

	t.Run("no record", func(t *testing.T) {
		if plan, err := planCommitFinish(devSet(), disks, cpt); err != nil || len(plan) != 0 {
			t.Fatalf("plan = %v, %v, want nothing to finish", plan, err)
		}
	})
}

func TestStampAfterFinish(t *testing.T) {
	plan := []unfinishedCommit{
		{dev: "vda", base: "/r/vda.qcow2", delta: "/r/vda.qcow2_c1"},
		{dev: "vdb", base: "/r/vdb.qcow2", delta: "/r/vdb.qcow2_c1"},
	}
	read := map[string]int64{"/r/vda.qcow2": 1766900111, "/r/vdb.qcow2": 1766900222, "/r/vdc.qcow2": 1766900333}

	for _, tc := range []struct {
		name      string
		writtenAt string
		mtimes    map[string]int64
		want      string
		wantErr   string
	}{
		{
			// vdc was not finished, so it keeps the time on record for it:
			// the file-time check that follows still sees a write to it.
			name:      "the finished disks take their new times, every other disk keeps its own",
			writtenAt: "vda=1766800001,vdb=1766800002,vdc=1766800003",
			mtimes:    read,
			want:      "vda=1766900111,vdb=1766900222,vdc=1766800003",
		},
		{
			name:   "a replica that carried no times yet",
			mtimes: read,
			want:   "vda=1766900111,vdb=1766900222",
		},
		{
			name:      "a time on record that cannot be read is no time",
			writtenAt: "vda=yesterday,vdc=1766800003",
			mtimes:    read,
			want:      "vda=1766900111,vdb=1766900222,vdc=1766800003",
		},
		{
			// Not the old time, and not no time: either would have the next
			// run refuse a disk this run has just written.
			name:      "the time of a finished disk could not be read",
			writtenAt: "vda=1766800001,vdb=1766800002",
			mtimes:    map[string]int64{"/r/vda.qcow2": 1766900111},
			wantErr:   "vdb (/r/vdb.qcow2)",
		},
	} {
		t.Run(tc.name, func(t *testing.T) {
			got, err := stampAfterFinish(tc.writtenAt, plan, tc.mtimes)
			if tc.wantErr != "" {
				if err == nil || got != "" || !strings.Contains(err.Error(), tc.wantErr) {
					t.Fatalf("stampAfterFinish = %q, %v, want no value and an error naming %s", got, err, tc.wantErr)
				}
				return
			}
			if err != nil || got != tc.want {
				t.Fatalf("stampAfterFinish = %q, %v, want %q", got, err, tc.want)
			}
		})
	}
}

// The record is only ever taken away together with the times that replace
// it. With no times to write, nothing is written at all: the connection is
// not even touched, which is why this can be asked with none.
func TestCloseCommitRecordNeedsTheTimes(t *testing.T) {
	if err := closeCommitRecord(nil, "web01", ""); err == nil {
		t.Fatal("closeCommitRecord with no times returned nil: the record would go and leave disks newer than anything on record")
	}
}

// finishTarget plays the target for finishInterruptedCommit. It answers the
// short commands, stands in for the commit and for the write that closes the
// record, and writes down everything that was done to it, in order.
type finishTarget struct {
	// held lists the bases a writer has open.
	held map[string]bool
	// gone lists the delta files that are not there.
	gone map[string]bool
	// unanswered is a file whose presence cannot be asked about.
	unanswered string
	// failCommit is the disk whose commit fails.
	failCommit string
	// statFails makes the read of the file times fail.
	statFails bool
	// mtimes is what the read of the file times answers, by base. A base it
	// does not hold is left out of the answer.
	mtimes map[string]int64
	// closeFails makes the write that closes the record fail.
	closeFails bool
	// failRemove is the delta file whose removal fails.
	failRemove string

	did []string
}

// quoted returns the single-quoted words of a command, in order.
func quoted(cmd string) []string {
	var words []string
	parts := strings.Split(cmd, "'")
	for i := 1; i < len(parts); i += 2 {
		words = append(words, parts[i])
	}
	return words
}

func (h *finishTarget) Run(_ context.Context, cmd string) (string, error) {
	paths := quoted(cmd)
	switch {
	case strings.HasPrefix(cmd, "if qemu-img info "):
		h.did = append(h.did, "held? "+paths[0])
		if h.held[paths[0]] {
			return "VMSYNC_IMAGE_HELD\n", nil
		}
		return "VMSYNC_IMAGE_FREE\n", nil
	case strings.HasPrefix(cmd, "if [ -e "):
		h.did = append(h.did, "there? "+paths[0])
		if paths[0] == h.unanswered {
			return "", errors.New("ssh: connection lost")
		}
		if h.gone[paths[0]] {
			return "VMSYNC_PATH_MISSING\n", nil
		}
		return "VMSYNC_PATH_EXISTS\n", nil
	case strings.HasPrefix(cmd, "stat -c "):
		// The first quoted word is the format.
		h.did = append(h.did, "times "+strings.Join(paths[1:], " "))
		if h.statFails {
			return "stat: cannot statx", errors.New("Process exited with status 1")
		}
		var out strings.Builder
		for _, p := range paths[1:] {
			if mtime, known := h.mtimes[p]; known {
				fmt.Fprintf(&out, "%s %d\n", p, mtime)
			}
		}
		return out.String(), nil
	case strings.HasPrefix(cmd, "rm -f "):
		h.did = append(h.did, "remove "+paths[0])
		if paths[0] == h.failRemove {
			return "rm: cannot remove", errors.New("Process exited with status 1")
		}
		return "", nil
	}
	return "", errors.New("a command this test does not know: " + cmd)
}

func (h *finishTarget) finisher() commitFinisher {
	return commitFinisher{
		runner: h,
		commit: func(c unfinishedCommit) error {
			h.did = append(h.did, "commit "+c.delta+" into "+c.base)
			if c.dev == h.failCommit {
				return errors.New("qemu-img: Block job failed: No space left on device")
			}
			return nil
		},
		close: func(stamp string) error {
			h.did = append(h.did, "close "+stamp)
			if h.closeFails {
				return errors.New("virDomainSetMetadata: connection closed")
			}
			return nil
		},
	}
}

func TestFinishInterruptedCommit(t *testing.T) {
	const cpt = "vmsync-cpt-2612281445-2fac-000007"
	const (
		vda      = "/r/vda.qcow2"
		vdb      = "/r/vdb.qcow2"
		vdaDelta = vda + "_" + cpt
		vdbDelta = vdb + "_" + cpt
	)
	// The replica has three disks; the record names two of them.
	disks := map[string]string{"vda": vda, "vdb": vdb, "vdc": "/r/vdc.qcow2"}
	const writtenAt = "vda=1766800001,vdb=1766800002,vdc=1766800003"
	finished := map[string]int64{vda: 1766900111, vdb: 1766900222}

	// What is asked before anything is written, when nothing stops it.
	asked := []string{"held? " + vda, "held? " + vdb, "there? " + vdaDelta, "there? " + vdbDelta}
	committed := []string{"commit " + vdaDelta + " into " + vda, "commit " + vdbDelta + " into " + vdb}
	and := func(lists ...[]string) []string {
		var all []string
		for _, l := range lists {
			all = append(all, l...)
		}
		return all
	}

	for _, tc := range []struct {
		name           string
		target         finishTarget
		named          []string
		lastCheckpoint string
		// wantDid is everything done to the target, in order.
		wantDid []string
		// wantBusy: the run stands down. wantErr: a part of the error, "" for
		// a finish that ended well.
		wantBusy bool
		wantErr  string
	}{
		{
			// The order is the mechanism. Asked first, committed next, the
			// record closed with the new times of the two finished disks and
			// the old one of the third, and only then the delta files removed.
			name:           "every delta file is there: the commit is finished",
			target:         finishTarget{mtimes: finished},
			named:          []string{"vdb", "vda"},
			lastCheckpoint: cpt,
			wantDid: and(asked, committed, []string{
				"times " + vda + " " + vdb,
				"close vda=1766900111,vdb=1766900222,vdc=1766800003",
				"remove " + vdaDelta,
				"remove " + vdbDelta,
			}),
		},
		{
			name:           "the commit still runs: the run stands down and has done nothing",
			target:         finishTarget{held: map[string]bool{vdb: true}, mtimes: finished},
			named:          []string{"vda", "vdb"},
			lastCheckpoint: cpt,
			wantDid:        []string{"held? " + vda, "held? " + vdb},
			wantBusy:       true,
			wantErr:        "vdb (" + vdb + ")",
		},
		{
			// Not even the disk whose delta file is there: finished alone, it
			// would be at another point in time than the one that cannot be.
			name:           "a delta file is gone: nothing is committed",
			target:         finishTarget{gone: map[string]bool{vdbDelta: true}, mtimes: finished},
			named:          []string{"vda", "vdb"},
			lastCheckpoint: cpt,
			wantDid:        asked,
			wantErr:        "is gone (" + vdbDelta + ")",
		},
		{
			// Not "it is gone", which sends for a rebuild, and not "it is
			// there" either.
			name:           "whether a delta file is there cannot be found out",
			target:         finishTarget{unanswered: vdaDelta, mtimes: finished},
			named:          []string{"vda", "vdb"},
			lastCheckpoint: cpt,
			wantDid:        asked[:3],
			wantErr:        "could not find out whether the delta file",
		},
		{
			name:           "the replica records no last_checkpoint: no delta file can be named",
			target:         finishTarget{mtimes: finished},
			named:          []string{"vda", "vdb"},
			lastCheckpoint: "",
			wantDid:        []string{"held? " + vda, "held? " + vdb},
			wantErr:        "last_checkpoint",
		},
		{
			name:           "the record names a disk the replica does not have",
			target:         finishTarget{mtimes: finished},
			named:          []string{"vda", "vdz"},
			lastCheckpoint: cpt,
			wantDid:        []string{"held? " + vda},
			wantErr:        "vdz",
		},
		{
			// The record stays and so does every delta file, the one that was
			// committed again included: the next run starts from the same state.
			name:           "a commit fails: the record and every delta file stay",
			target:         finishTarget{failCommit: "vdb", mtimes: finished},
			named:          []string{"vda", "vdb"},
			lastCheckpoint: cpt,
			wantDid:        and(asked, committed),
			wantErr:        "No space left on device",
		},
		{
			// With what the target said about it, which is what tells a
			// connection that dropped from a file that is not there.
			name:           "the times of the finished disks cannot be read: the record stays",
			target:         finishTarget{statFails: true, mtimes: finished},
			named:          []string{"vda", "vdb"},
			lastCheckpoint: cpt,
			wantDid:        and(asked, committed, []string{"times " + vda + " " + vdb}),
			wantErr:        "could not be read, so it cannot be recorded as ended: Process exited with status 1",
		},
		{
			name:           "the time of one finished disk is not in the answer: the record stays",
			target:         finishTarget{mtimes: map[string]int64{vda: 1766900111}},
			named:          []string{"vda", "vdb"},
			lastCheckpoint: cpt,
			wantDid:        and(asked, committed, []string{"times " + vda + " " + vdb}),
			wantErr:        "vdb (" + vdb + ")",
		},
		{
			// A record that is still there needs its delta files.
			name:           "the record cannot be closed: no delta file is removed",
			target:         finishTarget{closeFails: true, mtimes: finished},
			named:          []string{"vda", "vdb"},
			lastCheckpoint: cpt,
			wantDid: and(asked, committed, []string{
				"times " + vda + " " + vdb,
				"close vda=1766900111,vdb=1766900222,vdc=1766800003",
			}),
			wantErr: "could not be recorded on the target",
		},
		{
			name:           "a delta file cannot be removed: the run fails",
			target:         finishTarget{failRemove: vdaDelta, mtimes: finished},
			named:          []string{"vda", "vdb"},
			lastCheckpoint: cpt,
			wantDid: and(asked, committed, []string{
				"times " + vda + " " + vdb,
				"close vda=1766900111,vdb=1766900222,vdc=1766800003",
				"remove " + vdaDelta,
			}),
			wantErr: "removing target image " + vdaDelta,
		},
	} {
		t.Run(tc.name, func(t *testing.T) {
			// Many times over, for the reason TestCommitStillRunning gives.
			for round := 0; round < 25; round++ {
				target := tc.target
				target.did = nil

				err := finishInterruptedCommit(context.Background(), target.finisher(), devSet(tc.named...), disks, tc.lastCheckpoint, writtenAt)

				if !reflect.DeepEqual(target.did, tc.wantDid) {
					t.Fatalf("done to the target:\n  %s\nwant:\n  %s", strings.Join(target.did, "\n  "), strings.Join(tc.wantDid, "\n  "))
				}
				if (err != nil) != (tc.wantErr != "") {
					t.Fatalf("error = %v, want one: %t", err, tc.wantErr != "")
				}
				if err != nil && !strings.Contains(err.Error(), tc.wantErr) {
					t.Fatalf("error = %q, want it to contain %q", err, tc.wantErr)
				}
				// Only a commit that still runs is stood down for. Everything
				// else that stops the finish is a failure main() counts.
				if got := stoodDown(err); got != tc.wantBusy {
					t.Fatalf("stoodDown(%v) = %t, want %t", err, got, tc.wantBusy)
				}
			}
		})
	}

	// What a run tells an operator when nothing on the target can finish the
	// commit: which file, and the one thing that repairs the replica.
	target := finishTarget{gone: map[string]bool{vdaDelta: true}}
	err := finishInterruptedCommit(context.Background(), target.finisher(), devSet("vda"), disks, cpt, writtenAt)
	for _, want := range []string{"vda (" + vda + ")", vdaDelta, "-reinit", "-reinit-after-failures"} {
		if err == nil || !strings.Contains(err.Error(), want) {
			t.Errorf("error = %v, want it to contain %q", err, want)
		}
	}
}

func TestRemoveDeltaFilesCommand(t *testing.T) {
	got := removeDeltaFilesCommand("/r/web 01.qcow2")
	want := `for f in '/r/web 01.qcow2'_vmsync-cpt-*; do [ -e "$f" ] || continue; rm -f -- "$f" || exit 1; echo "$f"; done`
	if got != want {
		t.Errorf("removeDeltaFilesCommand = %q, want %q", got, want)
	}
}

// The command is run by a shell on the target, so what it does is asked of a
// shell: which files it removes, which it leaves, and what it says.
func TestRemoveDeltaFilesCommandOnARealShell(t *testing.T) {
	if _, err := exec.LookPath("sh"); err != nil {
		t.Skip("no sh on this machine")
	}
	// run executes the command for the disk named base in a directory holding
	// the given files, and returns what it printed, its error, and the files
	// that are left.
	run := func(t *testing.T, base string, files ...string) (printed []string, err error, left []string) {
		t.Helper()
		dir := t.TempDir()
		for _, name := range files {
			if strings.HasSuffix(name, "/") {
				// A directory that is not empty: something `rm -f` refuses.
				if mkErr := os.MkdirAll(filepath.Join(dir, name, "x"), 0o755); mkErr != nil {
					t.Fatal(mkErr)
				}
				continue
			}
			if wErr := os.WriteFile(filepath.Join(dir, name), []byte("x"), 0o644); wErr != nil {
				t.Fatal(wErr)
			}
		}
		out, err := exec.Command("sh", "-c", removeDeltaFilesCommand(filepath.Join(dir, base))).CombinedOutput()
		for _, line := range strings.Split(strings.TrimSpace(string(out)), "\n") {
			if line != "" {
				printed = append(printed, strings.TrimPrefix(line, dir+string(filepath.Separator)))
			}
		}
		entries, readErr := os.ReadDir(dir)
		if readErr != nil {
			t.Fatal(readErr)
		}
		for _, e := range entries {
			left = append(left, e.Name())
		}
		sort.Strings(left)
		return printed, err, left
	}

	t.Run("the delta files of that disk go, and nothing else", func(t *testing.T) {
		const disk = "web 01's.qcow2"
		kept := []string{
			disk,                                  // the disk itself
			disk + ".vmsync-replaced-1766900000",  // what an earlier rebuild set aside
			disk + "_other",                       // not named like a delta file
			"db01.qcow2_vmsync-cpt-a-000001",      // another disk's delta file
			"web 01's.qcow2x_vmsync-cpt-a-000001", // a longer name that starts the same
		}
		deltas := []string{disk + "_vmsync-cpt-2612281445-2fac-000007", disk + "_vmsync-cpt-2501010000-9abc-000001"}

		printed, err, left := run(t, disk, append(append([]string{}, kept...), deltas...)...)
		if err != nil {
			t.Fatalf("the command failed: %v (%v)", err, printed)
		}
		sort.Strings(kept)
		if !reflect.DeepEqual(left, kept) {
			t.Errorf("left on the target:\n  %s\nwant:\n  %s", strings.Join(left, "\n  "), strings.Join(kept, "\n  "))
		}
		sort.Strings(printed)
		sort.Strings(deltas)
		if !reflect.DeepEqual(printed, deltas) {
			t.Errorf("it said it removed %q, want %q: one path to a line and no other word", printed, deltas)
		}
	})

	t.Run("no delta file: nothing is removed and nothing is said", func(t *testing.T) {
		printed, err, left := run(t, "web01.qcow2", "web01.qcow2", "web01.qcow2.vmsync-replaced-1766900000")
		if err != nil || len(printed) != 0 {
			t.Errorf("printed %q, error %v, want nothing and no error: a run would report a removal that did not happen", printed, err)
		}
		if want := []string{"web01.qcow2", "web01.qcow2.vmsync-replaced-1766900000"}; !reflect.DeepEqual(left, want) {
			t.Errorf("left on the target: %q, want %q", left, want)
		}
	})

	t.Run("a removal that fails ends the command with an error, whatever comes after it", func(t *testing.T) {
		// The first name, in the order a shell lists them, cannot be removed
		// by `rm -f`. The second could be: it must still be there, and the
		// command must not answer with the success of that second file.
		printed, err, left := run(t, "web01.qcow2", "web01.qcow2_vmsync-cpt-a-000001/", "web01.qcow2_vmsync-cpt-b-000001")
		if err == nil {
			t.Errorf("the command ended well (printed %q) although a delta file could not be removed", printed)
		}
		if want := []string{"web01.qcow2_vmsync-cpt-a-000001", "web01.qcow2_vmsync-cpt-b-000001"}; !reflect.DeepEqual(left, want) {
			t.Errorf("left on the target: %q, want %q: the command went on after a removal failed", left, want)
		}
	})
}

func TestSetAsideDeltaFilesCommand(t *testing.T) {
	got := setAsideDeltaFilesCommand("/r/web 01.qcow2", "/r/web 01.qcow2.vmsync-replaced-1766900123")
	want := `b='/r/web 01.qcow2'; a='/r/web 01.qcow2.vmsync-replaced-1766900123'; for f in "$b"_vmsync-cpt-*; do [ -e "$f" ] || continue; t=${f#"$b"}; mv -n -- "$f" "$a$t" && [ ! -e "$f" ] || exit 1; echo "$a$t"; done`
	if got != want {
		t.Errorf("setAsideDeltaFilesCommand = %q, want %q", got, want)
	}
}

// shellsOnThisMachine lists the shells a command for the target can be asked
// of here, each as the words that run one command with it. The target's own
// shell is whatever its SSH user logs in with, so every one that is found is
// asked.
func shellsOnThisMachine() [][]string {
	var found [][]string
	for _, words := range [][]string{{"sh", "-c"}, {"bash", "-c"}, {"dash", "-c"}, {"busybox", "sh", "-c"}} {
		if _, err := exec.LookPath(words[0]); err == nil {
			found = append(found, words)
		}
	}
	return found
}

// deltaDir is a directory of the target as a test stages it: the files in it,
// by name, with what each holds.
type deltaDir struct {
	t   *testing.T
	dir string
}

func newDeltaDir(t *testing.T, files map[string]string) deltaDir {
	t.Helper()
	d := deltaDir{t: t, dir: t.TempDir()}
	for name, holds := range files {
		if err := os.WriteFile(filepath.Join(d.dir, name), []byte(holds), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	return d
}

// run executes command with shell in that directory. It returns the lines the
// command printed, with the directory taken off the front of each, and its
// error.
func (d deltaDir) run(shell []string, command string) ([]string, error) {
	d.t.Helper()
	out, err := exec.Command(shell[0], append(append([]string{}, shell[1:]...), command)...).CombinedOutput()
	var printed []string
	for _, line := range strings.Split(strings.TrimSpace(string(out)), "\n") {
		if line != "" {
			printed = append(printed, strings.TrimPrefix(line, d.dir+string(filepath.Separator)))
		}
	}
	sort.Strings(printed)
	return printed, err
}

// holds is what is in the directory now: every file by name, with what it
// holds.
func (d deltaDir) holds() map[string]string {
	d.t.Helper()
	entries, err := os.ReadDir(d.dir)
	if err != nil {
		d.t.Fatal(err)
	}
	now := map[string]string{}
	for _, e := range entries {
		data, err := os.ReadFile(filepath.Join(d.dir, e.Name()))
		if err != nil {
			d.t.Fatal(err)
		}
		now[e.Name()] = string(data)
	}
	return now
}

// The command is run by a shell on the target, so what it does is asked of
// every shell there is here: which files it renames, to what, which it leaves,
// and what it says.
func TestSetAsideDeltaFilesCommandOnARealShell(t *testing.T) {
	shells := shellsOnThisMachine()
	if len(shells) == 0 {
		t.Skip("no shell on this machine")
	}
	for _, shell := range shells {
		t.Run(shell[0], func(t *testing.T) {
			t.Run("the delta files of that disk take the name of the disk set aside, and nothing else moves", func(t *testing.T) {
				const (
					disk  = "web 01's.qcow2"
					aside = disk + replacedDiskSuffix + "1766900123"
				)
				kept := map[string]string{
					disk:                                     "the disk itself",
					disk + replacedDiskSuffix + "1766900000": "what an earlier rebuild set aside",
					disk + "_other":                          "not named like a delta file",
					"db01.qcow2_vmsync-cpt-a-000001":         "another disk's delta file",
					"web 01's.qcow2x_vmsync-cpt-a-000001":    "a longer name that starts the same",
				}
				deltas := map[string]string{
					"_vmsync-cpt-2612281445-2fac-000007": "the delta of a commit that did not end",
					"_vmsync-cpt-2501010000-9abc-000001": "the delta of a copy that was killed",
					"_vmsync-cpt-hand made":              "a file somebody named like one",
				}
				staged := map[string]string{}
				want := map[string]string{}
				var wantPrinted []string
				for name, holds := range kept {
					staged[name], want[name] = holds, holds
				}
				for tail, holds := range deltas {
					staged[disk+tail] = holds
					want[aside+tail] = holds
					wantPrinted = append(wantPrinted, aside+tail)
				}
				sort.Strings(wantPrinted)

				d := newDeltaDir(t, staged)
				printed, err := d.run(shell, setAsideDeltaFilesCommand(filepath.Join(d.dir, disk), filepath.Join(d.dir, aside)))
				if err != nil {
					t.Fatalf("the command failed: %v (%v)", err, printed)
				}
				if got := d.holds(); !reflect.DeepEqual(got, want) {
					t.Errorf("on the target:\n  %v\nwant:\n  %v", got, want)
				}
				if !reflect.DeepEqual(printed, wantPrinted) {
					t.Errorf("it said %q, want %q: the new path of each file, one to a line, and no other word", printed, wantPrinted)
				}

				// What the rebuild wrote is what everything else has to read.
				// The sweep finds each of those files for this disk, dates it
				// by the stamp the disk was set aside with, and removes it.
				var scan []restorepoint.ScanEntry
				for name := range want {
					scan = append(scan, restorepoint.ScanEntry{Path: "/r/" + name, MtimeUnix: 1})
				}
				found, _ := restorepoint.AttributeLeftovers(scan, []string{"/r/" + disk}, "web01")
				dated := map[string]int64{}
				for _, l := range found {
					if !l.StampFromName {
						continue
					}
					if _, err := restorepoint.LeftoverRemoveCommand(l); err != nil {
						t.Errorf("the sweep would not remove %s: %v", l.Path, err)
						continue
					}
					dated[strings.TrimPrefix(l.Path, "/r/")] = l.AtUnix
				}
				for _, name := range wantPrinted {
					if dated[name] != 1766900123 {
						t.Errorf("the sweep dates %s %d, want 1766900123, the stamp of the disk it went with: it would never be reclaimed", name, dated[name])
					}
				}
				// And a promotion looks for delta files with this pattern,
				// beside the disk that follows: it must find none of them.
				beside, err := filepath.Glob(filepath.Join(d.dir, disk) + "_*")
				if err != nil {
					t.Fatal(err)
				}
				if want := []string{filepath.Join(d.dir, disk+"_other")}; !reflect.DeepEqual(beside, want) {
					t.Errorf("beside the disk, named like a delta file: %q, want %q", beside, want)
				}
			})

			t.Run("a disk whose name holds pattern characters is taken as it is written", func(t *testing.T) {
				const (
					disk  = "we*b[1]?.qcow2"
					aside = disk + replacedDiskSuffix + "1766900123"
					tail  = "_vmsync-cpt-a-000001"
					// What that name matches when it is read as a pattern.
					other = "weXb1Y.qcow2"
				)
				d := newDeltaDir(t, map[string]string{disk + tail: "its delta", other + tail: "another disk's delta"})
				printed, err := d.run(shell, setAsideDeltaFilesCommand(filepath.Join(d.dir, disk), filepath.Join(d.dir, aside)))
				if err != nil {
					t.Fatalf("the command failed: %v (%v)", err, printed)
				}
				want := map[string]string{aside + tail: "its delta", other + tail: "another disk's delta"}
				if got := d.holds(); !reflect.DeepEqual(got, want) {
					t.Errorf("on the target: %v, want %v", got, want)
				}
				if want := []string{aside + tail}; !reflect.DeepEqual(printed, want) {
					t.Errorf("it said %q, want %q", printed, want)
				}
			})

			t.Run("no delta file: nothing is renamed and nothing is said", func(t *testing.T) {
				staged := map[string]string{"web01.qcow2": "disk", "web01.qcow2" + replacedDiskSuffix + "1766900000": "aside"}
				d := newDeltaDir(t, staged)
				printed, err := d.run(shell, setAsideDeltaFilesCommand(filepath.Join(d.dir, "web01.qcow2"), filepath.Join(d.dir, "web01.qcow2"+replacedDiskSuffix+"1766900123")))
				if err != nil || len(printed) != 0 {
					t.Errorf("printed %q, error %v, want nothing and no error: a run would report a rename that did not happen", printed, err)
				}
				if got := d.holds(); !reflect.DeepEqual(got, staged) {
					t.Errorf("on the target: %v, want %v", got, staged)
				}
			})

			t.Run("a rename that fails ends the command with an error, whatever comes after it", func(t *testing.T) {
				staged := map[string]string{"web01.qcow2_vmsync-cpt-a-000001": "first", "web01.qcow2_vmsync-cpt-b-000001": "second"}
				d := newDeltaDir(t, staged)
				// A name in a directory that is not there: no file can be given it.
				printed, err := d.run(shell, setAsideDeltaFilesCommand(filepath.Join(d.dir, "web01.qcow2"), filepath.Join(d.dir, "gone", "web01.qcow2"+replacedDiskSuffix+"1766900123")))
				if err == nil {
					t.Errorf("the command ended well (printed %q) although a delta file could not be renamed", printed)
				}
				if got := d.holds(); !reflect.DeepEqual(got, staged) {
					t.Errorf("on the target: %v, want %v: the command went on after a rename failed", got, staged)
				}
			})

			t.Run("a file that is already there is not overwritten, and that ends the command with an error", func(t *testing.T) {
				const aside = "web01.qcow2" + replacedDiskSuffix + "1766900123"
				staged := map[string]string{
					"web01.qcow2_vmsync-cpt-a-000001": "the delta file",
					aside + "_vmsync-cpt-a-000001":    "what was there",
					"web01.qcow2_vmsync-cpt-b-000001": "the one after it",
				}
				d := newDeltaDir(t, staged)
				printed, err := d.run(shell, setAsideDeltaFilesCommand(filepath.Join(d.dir, "web01.qcow2"), filepath.Join(d.dir, aside)))
				if err == nil {
					t.Errorf("the command ended well (printed %q) although a delta file stayed beside the disk: a promotion refuses over it", printed)
				}
				if got := d.holds(); !reflect.DeepEqual(got, staged) {
					t.Errorf("on the target: %v, want %v", got, staged)
				}
			})
		})
	}
}

// The name a delta file is set aside with is read by two packages that cannot
// see this one: the sweep (pkg/restorepoint) and, through it, the agent's
// scan. Each holds a copy of what the name is built from.
func TestADeltaFileSetAsideIsReadByTheNameTheRebuildGivesIt(t *testing.T) {
	const checkpoint = "2612290917-d774-000001"
	delta := deltaFile("/r/web01.qcow2", libvirtsync.CheckpointPrefix+"-"+checkpoint)
	if want := "/r/web01.qcow2" + restorepoint.DeltaFileMark + checkpoint; delta != want {
		t.Errorf("a delta file is named %q, and pkg/restorepoint takes it to be named %q: restorepoint.DeltaFileMark is out of step with deltaFile and libvirtsync.CheckpointPrefix", delta, want)
	}
	// Set aside, it is the delta file of the disk it went with.
	aside := deltaFile("/r/web01.qcow2"+replacedDiskSuffix+"1766900123", libvirtsync.CheckpointPrefix+"-"+checkpoint)
	if at, ok := restorepoint.ReplacedStamp(aside); !ok || at != 1766900123 {
		t.Errorf("restorepoint.ReplacedStamp(%q) = %d, %v, want 1766900123, true", aside, at, ok)
	}
}

// deltaTarget is a target that is sent a rebuild's command about the delta
// files of one disk. It keeps what it was sent, and answers as it is told to.
type deltaTarget struct {
	sent  []string
	says  string
	fails error
}

func (d *deltaTarget) Run(_ context.Context, cmd string) (string, error) {
	d.sent = append(d.sent, cmd)
	return d.says, d.fails
}

func TestDisplaceDeltaFiles(t *testing.T) {
	const (
		base  = "/r/web01.qcow2"
		aside = base + replacedDiskSuffix + "1766900123"
	)
	lost := errors.New("ssh: connection lost")

	for _, tc := range []struct {
		name   string
		action string
		target deltaTarget
		// wantSent is the one command the target must be sent.
		wantSent string
		// wantSaid is what the run must log, and wantNotSaid what it must not.
		wantSaid    []string
		wantNotSaid []string
		// wantErr is what a failure must say, empty when the call must end well.
		wantErr []string
	}{
		{
			name:        "a rebuild that sets the disk aside sets its delta files aside with it",
			action:      replacedDiskRename,
			target:      deltaTarget{says: aside + "_vmsync-cpt-a-000001\n" + aside + "_vmsync-cpt-b-000001\n"},
			wantSent:    setAsideDeltaFilesCommand(base, aside),
			wantSaid:    []string{"WARNING", "reinit: set aside the delta files", "path=" + base, aside + "_vmsync-cpt-a-000001, " + aside + "_vmsync-cpt-b-000001"},
			wantNotSaid: []string{"removed the delta files"},
		},
		{
			name:        "a rebuild that deletes the disk deletes its delta files",
			action:      replacedDiskDelete,
			target:      deltaTarget{says: base + "_vmsync-cpt-a-000001\n" + base + "_vmsync-cpt-b-000001\n"},
			wantSent:    removeDeltaFilesCommand(base),
			wantSaid:    []string{"INFO", "reinit: removed the delta files", "path=" + base, base + "_vmsync-cpt-a-000001, " + base + "_vmsync-cpt-b-000001"},
			wantNotSaid: []string{"set aside the delta files"},
		},
		{
			name:        "set aside: no delta file was there, and nothing is said",
			action:      replacedDiskRename,
			target:      deltaTarget{says: "\n"},
			wantSent:    setAsideDeltaFilesCommand(base, aside),
			wantNotSaid: []string{"the delta files"},
		},
		{
			name:        "delete: no delta file was there, and nothing is said",
			action:      replacedDiskDelete,
			target:      deltaTarget{},
			wantSent:    removeDeltaFilesCommand(base),
			wantNotSaid: []string{"the delta files"},
		},
		{
			name:        "set aside: a failure ends the rebuild, and says which disk and what the target answered",
			action:      replacedDiskRename,
			target:      deltaTarget{says: "mv: cannot move", fails: lost},
			wantSent:    setAsideDeltaFilesCommand(base, aside),
			wantNotSaid: []string{"the delta files an earlier run left"},
			wantErr:     []string{"reinit: set aside the delta files beside target disk " + base, lost.Error(), "mv: cannot move"},
		},
		{
			name:        "delete: a failure ends the rebuild, and says which disk and what the target answered",
			action:      replacedDiskDelete,
			target:      deltaTarget{says: "rm: cannot remove", fails: lost},
			wantSent:    removeDeltaFilesCommand(base),
			wantNotSaid: []string{"the delta files an earlier run left"},
			wantErr:     []string{"reinit: remove the delta files beside target disk " + base, lost.Error(), "rm: cannot remove"},
		},
	} {
		t.Run(tc.name, func(t *testing.T) {
			said := captureAsideTrace(t)
			target := tc.target
			err := displaceDeltaFiles(context.Background(), &target, tc.action, base, aside)

			if !reflect.DeepEqual(target.sent, []string{tc.wantSent}) {
				t.Errorf("the target was sent %q, want the one command %q", target.sent, tc.wantSent)
			}
			if len(tc.wantErr) == 0 && err != nil {
				t.Errorf("error = %v, want none", err)
			}
			if len(tc.wantErr) > 0 {
				if !errors.Is(err, lost) {
					t.Errorf("error = %v, want one that wraps what the target's connection said", err)
				}
				for _, want := range tc.wantErr {
					if err == nil || !strings.Contains(err.Error(), want) {
						t.Errorf("error = %v, want it to contain %q", err, want)
					}
				}
			}
			for _, want := range tc.wantSaid {
				if !strings.Contains(said.String(), want) {
					t.Errorf("the run did not say %q: %s", want, said.String())
				}
			}
			for _, not := range tc.wantNotSaid {
				if strings.Contains(said.String(), not) {
					t.Errorf("the run said %q: %s", not, said.String())
				}
			}
		})
	}
}
