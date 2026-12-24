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
	"go/parser"
	"go/printer"
	"go/token"
	"reflect"
	"strings"
	"testing"

	"vmsync/pkg/disk"

	"libvirt.org/go/libvirt"
)

const (
	startTestCheckpoint = "vmsync-cpt-2612240900-ab12-000007"
	startTestParent     = "vmsync-cpt-2612240800-ab12-000006"
)

// startRecorder stands in for the domain: it keeps what libvirt was handed and
// answers with the errors it was given, in order.
type startRecorder struct {
	backupXML, checkpointXML []string
	flags                    []libvirt.DomainBackupBeginFlags
	answers                  []error
}

func (r *startRecorder) BackupBegin(backupXML string, checkpointXML string, flags libvirt.DomainBackupBeginFlags) error {
	r.backupXML = append(r.backupXML, backupXML)
	r.checkpointXML = append(r.checkpointXML, checkpointXML)
	r.flags = append(r.flags, flags)
	if len(r.answers) == 0 {
		return nil
	}
	err := r.answers[0]
	r.answers = r.answers[1:]
	return err
}

var startTestDisks = []disk.QcowDisk{{TargetDev: "vda"}, {TargetDev: "vdb"}}

// The whole point of the call: the checkpoint goes to libvirt WITH the backup,
// in the same BackupBegin, and not in a call of its own.
func TestBeginPullBackupHandsLibvirtTheCheckpointWithTheBackup(t *testing.T) {
	mark := BackupMark{Host: "hv1", Checkpoint: startTestCheckpoint}
	for _, tc := range []struct {
		name               string
		checkpoint, parent string
		wantCheckpointXML  string
	}{
		{"an incremental and its checkpoint", startTestCheckpoint, startTestParent, buildCheckpointXML(startTestCheckpoint, startTestParent, startTestDisks)},
		{"a full copy and its checkpoint", startTestCheckpoint, "", buildCheckpointXML(startTestCheckpoint, "", startTestDisks)},
		{"an incremental without a checkpoint", "", startTestParent, ""},
	} {
		t.Run(tc.name, func(t *testing.T) {
			dom := &startRecorder{}
			if err := beginPullBackup(dom, mark, tc.checkpoint, tc.parent, "127.0.0.1", 10809, startTestDisks); err != nil {
				t.Fatalf("beginPullBackup: %v", err)
			}
			if len(dom.backupXML) != 1 {
				t.Fatalf("libvirt was asked %d times, want once", len(dom.backupXML))
			}
			if want := buildPullBackupXML(mark, tc.parent, tc.parent, "127.0.0.1", 10809, startTestDisks); dom.backupXML[0] != want {
				t.Errorf("backup XML = %s\nwant %s", dom.backupXML[0], want)
			}
			if dom.checkpointXML[0] != tc.wantCheckpointXML {
				t.Errorf("checkpoint XML = %q\nwant %q", dom.checkpointXML[0], tc.wantCheckpointXML)
			}
			if dom.flags[0] != 0 {
				t.Errorf("flags = %d, want 0: libvirt creates the scratch files itself", dom.flags[0])
			}
		})
	}
}

// What the two XML documents must agree on, read from the text libvirt gets and
// not from the builders the code calls.
func TestBeginPullBackupNamesTheSameParentAndDisksInBothDocuments(t *testing.T) {
	mark := BackupMark{Host: "hv1", Checkpoint: startTestCheckpoint}
	dom := &startRecorder{}
	if err := beginPullBackup(dom, mark, startTestCheckpoint, startTestParent, "127.0.0.1", 10809, startTestDisks); err != nil {
		t.Fatalf("beginPullBackup: %v", err)
	}
	backupXML, checkpointXML := dom.backupXML[0], dom.checkpointXML[0]
	for _, want := range []string{
		"<incremental>" + startTestParent + "</incremental>",
		`exportbitmap="` + startTestParent + `"`,
		`exportname="` + mark.ExportName("vda") + `"`,
		`exportname="` + mark.ExportName("vdb") + `"`,
	} {
		if !strings.Contains(backupXML, want) {
			t.Errorf("backup XML lacks %s:\n%s", want, backupXML)
		}
	}
	for _, want := range []string{
		"<name>" + startTestCheckpoint + "</name>",
		"<parent><name>" + startTestParent + "</name></parent>",
		`<disk name="vda" checkpoint="bitmap" bitmap="` + startTestCheckpoint + `"/>`,
		`<disk name="vdb" checkpoint="bitmap" bitmap="` + startTestCheckpoint + `"/>`,
	} {
		if !strings.Contains(checkpointXML, want) {
			t.Errorf("checkpoint XML lacks %s:\n%s", want, checkpointXML)
		}
	}
}

func TestBeginPullBackupSaysWhatToDoAboutAMissingBitmap(t *testing.T) {
	mark := BackupMark{Host: "hv1", Checkpoint: startTestCheckpoint}
	inconsistent := libvirt.Error{Code: libvirt.ERR_CHECKPOINT_INCONSISTENT, Message: "checkpoint inconsistent: missing or broken bitmap 'x' for disk 'vda'"}
	for _, tc := range []struct {
		name       string
		parent     string
		answer     error
		wantReinit bool
	}{
		{"an incremental whose parent has lost its bitmap", startTestParent, inconsistent, true},
		{"the same refusal on a full copy, which has no parent to blame", "", inconsistent, false},
		{"any other refusal of an incremental", startTestParent, libvirt.Error{Code: libvirt.ERR_INTERNAL_ERROR, Message: "internal error: boom"}, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			dom := &startRecorder{answers: []error{tc.answer}}
			err := beginPullBackup(dom, mark, startTestCheckpoint, tc.parent, "127.0.0.1", 10809, startTestDisks)
			if err == nil {
				t.Fatal("a refused start was reported as started")
			}
			var lvErr libvirt.Error
			if !errors.As(err, &lvErr) || lvErr.Code != tc.answer.(libvirt.Error).Code {
				t.Errorf("libvirt's own error is not reachable through %v", err)
			}
			if !strings.Contains(err.Error(), tc.answer.(libvirt.Error).Message) {
				t.Errorf("libvirt's own words are missing from %v", err)
			}
			if !strings.Contains(err.Error(), dom.backupXML[0]) {
				t.Errorf("the backup XML is missing from %v", err)
			}
			if got := strings.Contains(err.Error(), "-reinit"); got != tc.wantReinit {
				t.Errorf("error names -reinit: %v, want %v\n%v", got, tc.wantReinit, err)
			}
			if tc.wantReinit && !strings.Contains(err.Error(), `"`+tc.parent+`"`) {
				t.Errorf("the checkpoint that lost its bitmap is not named in %v", err)
			}
		})
	}
}

// startBackupAnswering reads two refusals out of beginPullBackup's error. Both
// readers must still find them through the words beginPullBackup adds.
func TestBeginPullBackupKeepsItsRefusalsReadable(t *testing.T) {
	mark := BackupMark{Host: "hv1", Checkpoint: startTestCheckpoint}
	dom := &startRecorder{answers: []error{
		libvirt.Error{Code: libvirt.ERR_INTERNAL_ERROR, Message: "erreur interne : Impossible d'executer la commande QEMU 'transaction' : Bitmap already exists: " + startTestCheckpoint},
		libvirt.Error{Code: libvirt.ERR_OPERATION_UNSUPPORTED, Message: "cannot create checkpoint while an external snapshot exists"},
	}}
	err := beginPullBackup(dom, mark, startTestCheckpoint, startTestParent, "127.0.0.1", 10809, startTestDisks)
	if name, ok := collidingBitmap(err); !ok || name != startTestCheckpoint {
		t.Errorf("collidingBitmap = %q, %v through the wrapped error, want %q, true\n%v", name, ok, startTestCheckpoint, err)
	}
	err = beginPullBackup(dom, mark, startTestCheckpoint, startTestParent, "127.0.0.1", 10809, startTestDisks)
	if !IsCheckpointBlockedBySnapshot(err) {
		t.Errorf("IsCheckpointBlockedBySnapshot is false through the wrapped error\n%v", err)
	}
}

// checkpointsAsked reads, out of what libvirt was handed, which checkpoint each
// start asked for: "" for a start without one.
func checkpointsAsked(dom *startRecorder) []string {
	var asked []string
	for _, x := range dom.checkpointXML {
		name := ""
		if i := strings.Index(x, "<name>"); i >= 0 {
			name = x[i+len("<name>") : strings.Index(x, "</name>")]
		}
		asked = append(asked, name)
	}
	return asked
}

func TestStartBackupAnswering(t *testing.T) {
	orphan := errors.New("internal error: unable to execute QEMU command 'transaction': Bitmap already exists: " + startTestCheckpoint)
	otherOrphan := errors.New("internal error: unable to execute QEMU command 'transaction': Bitmap already exists: " + startTestParent)
	blocked := errors.New("cannot create checkpoint while an external snapshot exists")
	refused := errors.New("internal error: disk 'vda' has a blockjob assigned")
	again := errors.New("refused a second time")
	clearFailed := errors.New("adopting the bitmap was refused")
	allDisks := []string{"vda", "vdb"}

	for _, tc := range []struct {
		name       string
		checkpoint string
		parent     string
		answers    []error // what libvirt answers each start, in order
		clearErr   error

		wantStarts   []string // the checkpoint each start asked libvirt for
		wantCleared  []string
		wantAdvanced bool
		wantErr      error    // the error returned wraps this one
		wantSays     []string // and its text carries these
	}{
		{
			name: "a start that works is asked once", checkpoint: startTestCheckpoint, parent: startTestParent,
			answers:    []error{nil},
			wantStarts: []string{startTestCheckpoint}, wantAdvanced: true,
		},
		{
			name: "an orphan bitmap of this run's name is cleared and the start asked again", checkpoint: startTestCheckpoint, parent: startTestParent,
			answers:    []error{orphan, nil},
			wantStarts: []string{startTestCheckpoint, startTestCheckpoint}, wantCleared: []string{startTestCheckpoint}, wantAdvanced: true,
		},
		{
			name: "the same on a full copy", checkpoint: startTestCheckpoint, parent: "",
			answers:    []error{orphan, nil},
			wantStarts: []string{startTestCheckpoint, startTestCheckpoint}, wantCleared: []string{startTestCheckpoint}, wantAdvanced: true,
		},
		{
			name: "an orphan that cannot be cleared ends it, with both reasons", checkpoint: startTestCheckpoint, parent: startTestParent,
			answers: []error{orphan, nil}, clearErr: clearFailed,
			wantStarts: []string{startTestCheckpoint}, wantCleared: []string{startTestCheckpoint},
			wantErr: orphan, wantSays: []string{"could not be cleared", clearFailed.Error()},
		},
		{
			name: "a start refused again after the clearing is not asked a third time", checkpoint: startTestCheckpoint, parent: startTestParent,
			answers:    []error{orphan, again, nil},
			wantStarts: []string{startTestCheckpoint, startTestCheckpoint}, wantCleared: []string{startTestCheckpoint},
			wantErr: orphan, wantSays: []string{"refused again", again.Error()},
		},
		{
			name: "a colliding bitmap of another name is not this run's to clear", checkpoint: startTestCheckpoint, parent: startTestParent,
			answers:    []error{otherOrphan, nil},
			wantStarts: []string{startTestCheckpoint}, wantErr: otherOrphan,
		},
		{
			name: "nor is one whose name vmsync did not choose", checkpoint: "manual-backup", parent: "",
			answers:    []error{errors.New("Bitmap already exists: manual-backup"), nil},
			wantStarts: []string{"manual-backup"},
			wantSays:   []string{"Bitmap already exists: manual-backup"},
		},
		{
			name: "an incremental blocked by a snapshot starts without a checkpoint", checkpoint: startTestCheckpoint, parent: startTestParent,
			answers:    []error{blocked, nil},
			wantStarts: []string{startTestCheckpoint, ""}, wantAdvanced: false,
		},
		{
			name: "and reports the second refusal when that start fails too", checkpoint: startTestCheckpoint, parent: startTestParent,
			answers:    []error{blocked, again},
			wantStarts: []string{startTestCheckpoint, ""}, wantErr: again,
		},
		{
			name: "a full copy blocked by a snapshot has nothing to copy against, and fails", checkpoint: startTestCheckpoint, parent: "",
			answers:    []error{blocked, nil},
			wantStarts: []string{startTestCheckpoint}, wantErr: blocked,
		},
		{
			name: "any other refusal goes straight back", checkpoint: startTestCheckpoint, parent: startTestParent,
			answers:    []error{refused, nil},
			wantStarts: []string{startTestCheckpoint}, wantErr: refused,
		},
	} {
		t.Run(tc.name, func(t *testing.T) {
			dom := &startRecorder{answers: tc.answers}
			mark := BackupMark{Host: "hv1", Checkpoint: tc.checkpoint}
			var cleared []string
			clearOrphan := func(bitmap string, devs []string) error {
				cleared = append(cleared, bitmap)
				if !reflect.DeepEqual(devs, allDisks) {
					t.Errorf("the orphan is cleared from disks %q, want every disk of the checkpoint, %q", devs, allDisks)
				}
				return tc.clearErr
			}

			advanced, err := startBackupAnswering(dom, mark, tc.parent, "127.0.0.1", 10809, startTestDisks, clearOrphan)

			if starts := checkpointsAsked(dom); !reflect.DeepEqual(starts, tc.wantStarts) {
				t.Errorf("starts asked for checkpoints %q, want %q", starts, tc.wantStarts)
			}
			for i, x := range dom.backupXML {
				if want := buildPullBackupXML(mark, tc.parent, tc.parent, "127.0.0.1", 10809, startTestDisks); x != want {
					t.Errorf("start %d handed libvirt another backup than the run's own:\n%s", i+1, x)
				}
			}
			if !reflect.DeepEqual(cleared, tc.wantCleared) {
				t.Errorf("cleared %q, want %q", cleared, tc.wantCleared)
			}
			if advanced != tc.wantAdvanced {
				t.Errorf("advanced = %v, want %v", advanced, tc.wantAdvanced)
			}
			failed := tc.wantErr != nil || len(tc.wantSays) > 0
			if (err != nil) != failed {
				t.Fatalf("err = %v, want a failure: %v", err, failed)
			}
			if tc.wantErr != nil && !errors.Is(err, tc.wantErr) {
				t.Errorf("err = %v, which does not wrap %v", err, tc.wantErr)
			}
			for _, say := range tc.wantSays {
				if !strings.Contains(err.Error(), say) {
					t.Errorf("err lacks %q: %v", say, err)
				}
			}
			if err != nil && advanced {
				t.Error("a failed start reports that it made its checkpoint")
			}
		})
	}
}

// StartBackup itself needs a live domain, so what it hands on is pinned by its
// shape: its own arguments, unchanged, and ClearOrphanBitmap on the same
// domain and disks.
func TestStartBackupHandsItsOwnArgumentsOn(t *testing.T) {
	fset := token.NewFileSet()
	file, err := parser.ParseFile(fset, "backupstart.go", nil, 0)
	if err != nil {
		t.Fatal(err)
	}
	text := func(n ast.Node) string {
		var b bytes.Buffer
		if err := printer.Fprint(&b, fset, n); err != nil {
			t.Fatal(err)
		}
		return strings.Join(strings.Fields(b.String()), " ")
	}
	var body *ast.BlockStmt
	for _, d := range file.Decls {
		if fn, ok := d.(*ast.FuncDecl); ok && fn.Name.Name == "StartBackup" {
			body = fn.Body
		}
	}
	if body == nil || len(body.List) != 1 {
		t.Fatal("StartBackup is not a single statement in backupstart.go")
	}
	want := "return startBackupAnswering(dom, mark, parent, bindAddr, port, disks, func(bitmap string, devs []string) error { return ClearOrphanBitmap(dom, bitmap, time.Now().Unix(), disks, devs) })"
	if got := text(body.List[0]); got != want {
		t.Errorf("StartBackup is\n  %s\nwant\n  %s", got, want)
	}
}
