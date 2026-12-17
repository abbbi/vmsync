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
	"strings"
	"testing"
	"time"

	"vmsync/pkg/disk"

	"libvirt.org/go/libvirt"
)

// testMark is the run every job in this package's tests belongs to, unless a
// test says otherwise.
var testMark = BackupMark{Host: "hyper01p.example.net", Checkpoint: "vmsync-cpt-2612171110-ca8a-000002"}

// jobXML spells a running job the way libvirt 12.0.0 reports one. Each disk is
// "name=exportname", or "name" for a disk the job leaves out.
func jobXML(disks ...string) string {
	var b strings.Builder
	b.WriteString("<domainbackup mode='pull'>\n  <server transport='tcp' name='0.0.0.0' port='10887'/>\n  <disks>\n")
	for _, d := range disks {
		name, export, exported := strings.Cut(d, "=")
		if !exported {
			fmt.Fprintf(&b, "    <disk name='%s' backup='no'/>\n", name)
			continue
		}
		fmt.Fprintf(&b, "    <disk name='%s' backup='yes' type='file' backupmode='full' exportname='%s' index='2'>\n"+
			"      <driver type='qcow2'/>\n      <scratch file='/images/vm.qcow2.1797508113'/>\n    </disk>\n", name, export)
	}
	b.WriteString("  </disks>\n</domainbackup>\n")
	return b.String()
}

// ownJob is a job testMark's run started over these disks.
func ownJob(m BackupMark, devs ...string) string {
	disks := make([]string, 0, len(devs))
	for _, d := range devs {
		disks = append(disks, d+"="+m.ExportName(d))
	}
	return jobXML(disks...)
}

func TestMarkOfBackupJob(t *testing.T) {
	other := BackupMark{Host: testMark.Host, Checkpoint: "vmsync-cpt-2612171110-ca8a-000003"}

	for _, tc := range []struct {
		name string
		xml  string
		want BackupMark // zero: not vmsync's
	}{
		{"one disk", ownJob(testMark, "vda"), testMark},
		{"several disks", ownJob(testMark, "vda", "vdb"), testMark},
		{"a disk the job leaves out carries no export", jobXML("vda="+testMark.ExportName("vda"), "vdb"), testMark},

		{"another tool, exporting under the disk's own name", jobXML("vda=vda"), BackupMark{}},
		{"a job with no export name, such as a push backup", "<domainbackup mode='push'><disks><disk name='vda' backup='yes' type='file'/></disks></domainbackup>", BackupMark{}},
		// Not a hypothetical: this is what vmsync's incrementals look like to a
		// tool that only checks for the checkpoint prefix.
		{"another tool's export name that merely mentions a vmsync checkpoint", jobXML("vda=vmsync-cpt-2612171110-ca8a-000002-vda"), BackupMark{}},
		{"one disk marked and one not", jobXML("vda="+testMark.ExportName("vda"), "vdb=vdb"), BackupMark{}},
		{"two disks marked by different runs", jobXML("vda="+testMark.ExportName("vda"), "vdb="+other.ExportName("vdb")), BackupMark{}},
		{"a mark made for another disk", jobXML("vda=" + testMark.ExportName("vdb")), BackupMark{}},
		{"a mark with something in front", jobXML("vda=x" + testMark.ExportName("vda")), BackupMark{}},
		{"no disk exported at all", jobXML("vda"), BackupMark{}},
		{"no disks", "<domainbackup mode='pull'/>", BackupMark{}},
		{"not XML", "domain backup job id not found", BackupMark{}},
		{"cut short", ownJob(testMark, "vda")[:120], BackupMark{}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			got, ok := markOfBackupJob(tc.xml)
			if got != tc.want || ok != (tc.want != BackupMark{}) {
				t.Errorf("markOfBackupJob() = %+v, %t, want %+v", got, ok, tc.want)
			}
		})
	}
}

// Whatever a machine is called, the mark it writes has to read back as its own:
// a host that cannot recognise its own leftover refuses every later sync.
func TestAMarkReadsBackOnAnyHostName(t *testing.T) {
	for _, host := range []string{
		"hyper01p", "hyper01p.badmin.local", "vmsync-01", "host-vmsync-cpt-1", "node_7", "hôte <&'\"> %41/#", "localhost",
	} {
		m := BackupMark{Host: markHost(host), Checkpoint: testMark.Checkpoint}
		name := m.ExportName("sda")
		if strings.ContainsAny(name, "<>&'\"%/# ") {
			t.Errorf("host %q gives the export name %q, which is not safe in an XML attribute and an NBD URL", host, name)
		}
		if got, ok := markOfBackupJob(jobXML("sda=" + name)); !ok || got != m {
			t.Errorf("host %q: the mark %q read back as %+v, %t, want %+v", host, name, got, ok, m)
		}
	}
}

// The mark must be what reaches libvirt, on every disk of both kinds of job.
func TestABackupJobIsStartedWithItsMark(t *testing.T) {
	disks := []disk.QcowDisk{{TargetDev: "vda"}, {TargetDev: "vdb"}}
	for name, parent := range map[string]string{"full": "", "incremental": "vmsync-cpt-2612171110-ca8a-000001"} {
		t.Run(name, func(t *testing.T) {
			got, ok := markOfBackupJob(buildPullBackupXML(testMark, parent, parent, "0.0.0.0", 10809, disks))
			if !ok || got != testMark {
				t.Errorf("the job vmsync asks for carries %+v, %t, want %+v", got, ok, testMark)
			}
		})
	}
}

// fakeSource is a source domain with at most one backup job.
type fakeSource struct {
	job       string // the running job's XML, "" for none
	jobErr    error  // what asking about it returns instead
	blockJobs map[string]libvirt.DomainBlockJobInfo
	abortErr  error
	// lingers is how many more times an aborted job is still reported.
	lingers int

	aborts  int
	aborted string // the job that was running when AbortJob was called
}

func (f *fakeSource) BackupGetXMLDesc(uint32) (string, error) {
	if f.jobErr != nil {
		return "", f.jobErr
	}
	if f.aborts > 0 && f.abortErr == nil {
		if f.lingers == 0 {
			f.job = ""
		}
		f.lingers--
	}
	if f.job == "" {
		return "", libvirt.Error{Code: libvirt.ERR_NO_DOMAIN_BACKUP, Message: "no domain backup job present"}
	}
	return f.job, nil
}

func (f *fakeSource) GetBlockJobInfo(dev string, _ libvirt.DomainBlockJobInfoFlags) (*libvirt.DomainBlockJobInfo, error) {
	info := f.blockJobs[dev]
	return &info, nil
}

func (f *fakeSource) AbortJob() error {
	f.aborts++
	f.aborted = f.job
	return f.abortErr
}

func TestEnsureSourceIdle(t *testing.T) {
	disks := []disk.QcowDisk{{TargetDev: "vda"}, {TargetDev: "vdb"}}
	elsewhere := BackupMark{Host: "hyper02p.example.net", Checkpoint: testMark.Checkpoint}
	commit := libvirt.DomainBlockJobInfo{Type: libvirt.DOMAIN_BLOCK_JOB_TYPE_ACTIVE_COMMIT, Cur: 40, End: 100}

	for _, tc := range []struct {
		name       string
		source     fakeSource
		wantAborts int
		wantBusy   bool     // stands down with ErrSourceJobRunning
		wantSaid   []string // what the operator has to be told
		wantErr    bool     // fails for a reason that is not somebody's job
	}{
		{name: "nothing is running"},
		{
			name:       "the leftover of a vmsync that died on this machine is aborted",
			source:     fakeSource{job: ownJob(testMark, "vda", "vdb")},
			wantAborts: 1,
		},
		{
			name:       "the abort is waited for, or the next check would trip over the same job",
			source:     fakeSource{job: ownJob(testMark, "vda", "vdb"), lingers: 3},
			wantAborts: 1,
		},
		{
			name:     "another tool's backup is left alone",
			source:   fakeSource{job: jobXML("vda=vda")},
			wantBusy: true,
			wantSaid: []string{"web01", "virsh backup-dumpxml web01"},
		},
		{
			name:     "a vmsync on another machine may still be alive, so its job is left alone and the machine is named",
			source:   fakeSource{job: ownJob(elsewhere, "vda")},
			wantBusy: true,
			wantSaid: []string{elsewhere.Host, testMark.Host, "virsh domjobabort web01"},
		},
		{
			name:     "a block commit on any disk is left alone",
			source:   fakeSource{blockJobs: map[string]libvirt.DomainBlockJobInfo{"vdb": commit}},
			wantBusy: true,
			wantSaid: []string{"vdb", "active block commit", "virsh blockjob web01 vdb", "--pivot"},
		},
		{
			name:       "a block commit still stops the run after its own leftover was cleared",
			source:     fakeSource{job: ownJob(testMark, "vda"), blockJobs: map[string]libvirt.DomainBlockJobInfo{"vdb": commit}},
			wantAborts: 1,
			wantBusy:   true,
		},
		{
			name:    "a libvirt that cannot answer is an error, not an idle source",
			source:  fakeSource{jobErr: libvirt.Error{Code: libvirt.ERR_INTERNAL_ERROR, Message: "connection lost"}},
			wantErr: true,
		},
	} {
		t.Run(tc.name, func(t *testing.T) {
			src := tc.source
			err := EnsureSourceIdle(&src, "web01", testMark.Host, disks)

			if src.aborts != tc.wantAborts {
				t.Errorf("jobs aborted = %d, want %d", src.aborts, tc.wantAborts)
			}
			if errors.Is(err, ErrSourceJobRunning) != tc.wantBusy {
				t.Errorf("error = %v, want it to stand down: %t", err, tc.wantBusy)
			}
			if (err != nil) != (tc.wantBusy || tc.wantErr) {
				t.Errorf("error = %v, want an error: %t", err, tc.wantBusy || tc.wantErr)
			}
			for _, want := range tc.wantSaid {
				if err == nil || !strings.Contains(err.Error(), want) {
					t.Errorf("the refusal does not mention %q: %v", want, err)
				}
			}
		})
	}
}

func TestStopBackupAbortsOnlyThisRunsJob(t *testing.T) {
	gone := libvirt.Error{Code: libvirt.ERR_OPERATION_INVALID, Message: "no job is active on the domain"}
	laterRun := BackupMark{Host: testMark.Host, Checkpoint: "vmsync-cpt-2612171110-ca8a-000003"}
	elsewhere := BackupMark{Host: "hyper02p.example.net", Checkpoint: testMark.Checkpoint}

	for _, tc := range []struct {
		name       string
		source     fakeSource
		wantAborts int
		wantErr    bool
	}{
		{name: "this run's own job", source: fakeSource{job: ownJob(testMark, "vda")}, wantAborts: 1},
		{name: "no job, because it ended or never started"},
		{name: "another tool's job, which is why this run's BackupBegin was refused", source: fakeSource{job: jobXML("vda=vda")}},
		{name: "the job of a different vmsync run on this machine", source: fakeSource{job: ownJob(laterRun, "vda")}},
		{name: "the job of a vmsync on another machine", source: fakeSource{job: ownJob(elsewhere, "vda")}},
		{name: "an abort that fails", source: fakeSource{job: ownJob(testMark, "vda"), abortErr: gone}, wantAborts: 1, wantErr: true},
		{name: "a libvirt that cannot answer", source: fakeSource{jobErr: errors.New("connection lost")}, wantErr: true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			src := tc.source
			err := StopBackup(&src, testMark)
			if src.aborts != tc.wantAborts {
				t.Errorf("jobs aborted = %d, want %d", src.aborts, tc.wantAborts)
			}
			if (err != nil) != tc.wantErr {
				t.Errorf("error = %v, want an error: %t", err, tc.wantErr)
			}
		})
	}
}

// endsDuringAbort is a job that finishes by itself just before the abort lands.
type endsDuringAbort struct{ fakeSource }

func (f *endsDuringAbort) AbortJob() error {
	f.job = ""
	return libvirt.Error{Code: libvirt.ERR_OPERATION_INVALID, Message: "no job is active on the domain"}
}

func TestAJobThatEndsBeforeTheAbortIsNotAFailure(t *testing.T) {
	src := &endsDuringAbort{fakeSource{job: ownJob(testMark, "vda")}}
	if err := StopBackup(src, testMark); err != nil {
		t.Errorf("StopBackup() = %v, want nil: the job is gone, which is what it was asked for", err)
	}
	src = &endsDuringAbort{fakeSource{job: ownJob(testMark, "vda")}}
	if err := abortBackupAndWait(src, time.Second); err != nil {
		t.Errorf("abortBackupAndWait() = %v, want nil", err)
	}
}

func TestAJobThatWillNotEndIsReported(t *testing.T) {
	refused := errors.New("cannot acquire state change lock")

	src := &fakeSource{job: ownJob(testMark, "vda"), lingers: 1 << 30}
	if err := abortBackupAndWait(src, 150*time.Millisecond); err == nil {
		t.Error("an accepted abort that changed nothing was reported as success, so the run would go on into a busy source")
	}
	src = &fakeSource{job: ownJob(testMark, "vda"), abortErr: refused}
	if err := abortBackupAndWait(src, 150*time.Millisecond); !errors.Is(err, refused) {
		t.Errorf("error = %v, want libvirt's own reason for refusing the abort", err)
	}
}

func TestBlockJobRefusal(t *testing.T) {
	if err := blockJobRefusal("web01", "vda", &libvirt.DomainBlockJobInfo{}); err != nil {
		t.Errorf("an idle disk was refused: %v", err)
	}
	for _, info := range []libvirt.DomainBlockJobInfo{
		{Type: libvirt.DOMAIN_BLOCK_JOB_TYPE_COPY},
		{Type: libvirt.DOMAIN_BLOCK_JOB_TYPE_BACKUP, End: 100},
		{Type: libvirt.DomainBlockJobType(99)},
		{Cur: 1},
		{End: 1},
	} {
		if err := blockJobRefusal("web01", "vda", &info); !errors.Is(err, ErrSourceJobRunning) {
			t.Errorf("%+v: error = %v, want it refused with ErrSourceJobRunning", info, err)
		}
	}
}
