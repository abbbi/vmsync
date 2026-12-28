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
	"encoding/xml"
	"errors"
	"fmt"
	"os"
	"regexp"
	"strings"
	"time"

	"vmsync/pkg/disk"
	"vmsync/pkg/trace"

	"libvirt.org/go/libvirt"
)

// WHOSE JOB IS IT?
//
// A domain runs one backup job at a time, and libvirt's abort call ends
// whatever is running without asking whose it is. vmsync shares its sources
// with other backup tools, so it may only abort a job it can prove is its own.
//
// The proof is a mark in the NBD export name, the one free-text field a backup
// job has. libvirt reports it back for as long as the job lives, so it is a
// property of the running job and cannot be stale the way a separate record
// could.
//
// What the mark proves depends on the run lock. A vmsync holds the source's run
// lock for its whole life, so whoever holds it now knows that the run which
// started a marked job is dead -- but only for runs on this machine, because
// the lock is a local file. That is why the mark names the host.
//
// libvirt has no "abort only if it is this job" call, so a gap remains between
// reading the mark and aborting. A leftover vmsync job never ends on its own,
// so something else would have to end it and start another job in that instant.

// ErrSourceJobRunning means the source is busy with a job vmsync must not
// touch. The run stands down, as it does for a held run lock: the replica is
// fine, and counting this as a failure would let -reinit-after-failures answer
// another tool's long backup with a full recopy.
var ErrSourceJobRunning = errors.New("the source is busy with a job this run may not stop")

// BackupMark says which vmsync run started a backup job.
type BackupMark struct {
	// Host is the machine vmsync runs ON, not the source's host: it has to
	// name the machine whose run lock says whether that run is still alive.
	Host string
	// Checkpoint is the checkpoint that run was creating.
	Checkpoint string
}

// backupMarkRe reads a marked export name back. The checkpoint's own grammar is
// what separates the three parts, since a host name may contain dashes.
var backupMarkRe = regexp.MustCompile(
	`^vmsync-([A-Za-z0-9._-]+)-(` + regexp.QuoteMeta(CheckpointPrefix) + `-[0-9]{10}-[0-9a-f]{4}-[0-9]{6,})-(.+)$`)

// ExportName names the source's NBD export for one disk. Every reader of that
// export has to ask for it by this name.
func (m BackupMark) ExportName(targetDev string) string {
	return "vmsync-" + m.Host + "-" + m.Checkpoint + "-" + targetDev
}

// LocalMarkHost is how this machine is named in a mark.
//
// os.Hostname and not -local-host-name: that flag can differ between the agent
// and a command typed by hand, and two names for one machine would make vmsync
// refuse its own leftovers.
func LocalMarkHost() (string, error) {
	host, err := os.Hostname()
	if err != nil {
		return "", fmt.Errorf("read this machine's host name, which marks vmsync's backup jobs as its own: %w", err)
	}
	return markHost(host), nil
}

// markHost keeps a host name to what is safe in an XML attribute and an NBD URL.
func markHost(host string) string {
	return strings.Map(func(r rune) rune {
		switch {
		case r >= 'a' && r <= 'z', r >= 'A' && r <= 'Z', r >= '0' && r <= '9', r == '.', r == '-':
			return r
		}
		return '_'
	}, host)
}

// markOfBackupJob reads the mark out of a running job's XML, and reports false
// for a job vmsync did not start.
//
// Every exported disk must carry the same mark, made for that very disk. A job
// this cannot read is not vmsync's as far as anyone can prove.
func markOfBackupJob(jobXML string) (BackupMark, bool) {
	var job struct {
		Disks []struct {
			Name       string `xml:"name,attr"`
			Backup     string `xml:"backup,attr"`
			ExportName string `xml:"exportname,attr"`
		} `xml:"disks>disk"`
	}
	if err := xml.Unmarshal([]byte(jobXML), &job); err != nil {
		return BackupMark{}, false
	}

	var mark BackupMark
	for _, d := range job.Disks {
		if d.Backup == "no" {
			// A disk the job leaves out, such as one named in -ignore-disk.
			continue
		}
		m := backupMarkRe.FindStringSubmatch(d.ExportName)
		if m == nil || m[3] != d.Name {
			return BackupMark{}, false
		}
		this := BackupMark{Host: m[1], Checkpoint: m[2]}
		if mark != (BackupMark{}) && mark != this {
			return BackupMark{}, false
		}
		mark = this
	}
	return mark, mark != (BackupMark{})
}

// deadBackupJob decides whether the job running on domainName is the leftover of
// a vmsync that died on this machine, the only job a new run may abort. Any
// other job comes back as an error wrapping ErrSourceJobRunning.
//
// The caller must hold the source's run lock: that is what makes "started on
// this machine" mean "dead".
func deadBackupJob(domainName, jobXML, localHost string) (BackupMark, error) {
	mark, ok := markOfBackupJob(jobXML)
	switch {
	case !ok:
		return BackupMark{}, fmt.Errorf("%w: a backup job is running on %s and it does not carry vmsync's mark, so it belongs to another tool. It is left alone. `virsh backup-dumpxml %s` shows it; sync again once it has finished",
			ErrSourceJobRunning, domainName, domainName)
	case mark.Host != localHost:
		return BackupMark{}, fmt.Errorf("%w: a backup job is running on %s that a vmsync on host %s started, and this machine (%s) cannot tell whether that vmsync is still alive. It is left alone. If that run is dead, stop its job with `virsh domjobabort %s` and sync again",
			ErrSourceJobRunning, domainName, mark.Host, localHost, domainName)
	}
	return mark, nil
}

// sourceDomain is the part of *libvirt.Domain the job checks use. An interface so
// that which job gets aborted can be tested without libvirt.
type sourceDomain interface {
	BackupGetXMLDesc(flags uint32) (string, error)
	GetBlockJobInfo(disk string, flags libvirt.DomainBlockJobInfoFlags) (*libvirt.DomainBlockJobInfo, error)
	AbortJob() error
}

// currentBackupJob returns the XML of the backup job running on dom, and false
// when there is none.
func currentBackupJob(dom sourceDomain) (jobXML string, running bool, err error) {
	jobXML, err = dom.BackupGetXMLDesc(0)
	if err == nil {
		return jobXML, true, nil
	}
	var lvErr libvirt.Error
	if errors.As(err, &lvErr) && lvErr.Code == libvirt.ERR_NO_DOMAIN_BACKUP {
		return "", false, nil
	}
	return "", false, fmt.Errorf("ask libvirt which backup job is running: %w", err)
}

// backupJobGoneWithin bounds the wait for an aborted job to disappear: libvirt
// accepts the abort first and ends the job a moment later.
const backupJobGoneWithin = 15 * time.Second

// EnsureSourceIdle makes sure nothing runs on the source that a new backup job
// would collide with. It aborts the leftover of a vmsync that died on this
// machine, and refuses with ErrSourceJobRunning over anything else.
//
// The caller must hold the source's run lock; see deadBackupJob.
func EnsureSourceIdle(dom sourceDomain, domainName, localHost string, disks []disk.QcowDisk) error {
	jobXML, running, err := currentBackupJob(dom)
	if err != nil {
		return err
	}
	if running {
		mark, err := deadBackupJob(domainName, jobXML, localHost)
		if err != nil {
			return err
		}
		trace.Warning("a previous vmsync on this machine died and left its backup job running on the source; stopping that job and carrying on",
			"vm", domainName, "started_on", mark.Host, "checkpoint", mark.Checkpoint)
		if err := abortBackupAndWait(dom, backupJobGoneWithin); err != nil {
			return fmt.Errorf("stop the backup job a dead vmsync left on %s: %w", domainName, err)
		}
	}
	return refuseOtherBlockJobs(dom, domainName, disks)
}

// abortBackupAndWait aborts the domain's backup job and returns once libvirt no
// longer reports one. The caller has already established whose job it is.
func abortBackupAndWait(dom sourceDomain, within time.Duration) error {
	abortErr := dom.AbortJob()
	deadline := time.Now().Add(within)
	for {
		_, running, err := currentBackupJob(dom)
		if err != nil {
			return err
		}
		if !running {
			return nil
		}
		if time.Now().After(deadline) {
			if abortErr != nil {
				return abortErr
			}
			return fmt.Errorf("libvirt accepted the abort and still reports the job %s later", within)
		}
		time.Sleep(100 * time.Millisecond)
	}
}

// StopBackup aborts the backup job carrying exactly this mark: the one this run
// started. Any other job is left alone, including one that another tool started
// in the moment between this run's own check and its refused BackupBegin.
//
// No job at all is a success. A job libvirt is still setting up is not visible
// here yet, which is why vmsync's cleanup waits for the start to answer before
// it calls this (backupStart in cmd/vmsync). One that appears later still is
// found by the next run, by its mark.
func StopBackup(dom sourceDomain, mark BackupMark) error {
	jobXML, running, err := currentBackupJob(dom)
	if err != nil {
		return err
	}
	if !running {
		return nil
	}
	if found, ok := markOfBackupJob(jobXML); !ok || found != mark {
		trace.Warning("the backup job running on the source is not the one this run started, so it is left alone",
			"started_by_vmsync", ok, "started_on", found.Host, "checkpoint", found.Checkpoint)
		return nil
	}
	if err := dom.AbortJob(); err != nil {
		// The job can end by itself between the two calls, which is what
		// this function wanted.
		if _, running, checkErr := currentBackupJob(dom); checkErr == nil && !running {
			return nil
		}
		return fmt.Errorf("abort backup job: %w", err)
	}
	return nil
}

// blockJobNames is what to call the block jobs an operator can meet.
var blockJobNames = map[libvirt.DomainBlockJobType]string{
	libvirt.DOMAIN_BLOCK_JOB_TYPE_PULL:          "block pull",
	libvirt.DOMAIN_BLOCK_JOB_TYPE_COPY:          "block copy",
	libvirt.DOMAIN_BLOCK_JOB_TYPE_COMMIT:        "block commit",
	libvirt.DOMAIN_BLOCK_JOB_TYPE_ACTIVE_COMMIT: "active block commit",
	libvirt.DOMAIN_BLOCK_JOB_TYPE_BACKUP:        "backup",
}

// blockJobRefusal returns the refusal for a block job running on one disk, or
// nil when info describes no job.
//
// None of these can be vmsync's: the only job it starts on a source is a backup,
// and EnsureSourceIdle has dealt with that before asking.
func blockJobRefusal(domainName, dev string, info *libvirt.DomainBlockJobInfo) error {
	// With no job, libvirt reports an unknown type and no progress.
	if info.Type == libvirt.DOMAIN_BLOCK_JOB_TYPE_UNKNOWN && info.Cur == 0 && info.End == 0 {
		return nil
	}
	name, ok := blockJobNames[info.Type]
	if !ok {
		name = fmt.Sprintf("block job of type %d", int(info.Type))
	}
	return fmt.Errorf("%w: a block job is running on disk %s of %s: %s (%d of %d). It is left alone. `virsh blockjob %s %s` shows it; sync again once it has finished. An active commit only finishes when it is given --pivot or --abort",
		ErrSourceJobRunning, dev, domainName, name, info.Cur, info.End, domainName, dev)
}

// refuseOtherBlockJobs refuses while any of the disks has a block job running.
func refuseOtherBlockJobs(dom sourceDomain, domainName string, disks []disk.QcowDisk) error {
	for _, d := range disks {
		info, err := dom.GetBlockJobInfo(d.TargetDev, 0)
		if err != nil {
			return fmt.Errorf("check block job on disk %s: %w", d.TargetDev, err)
		}
		if err := blockJobRefusal(domainName, d.TargetDev, info); err != nil {
			return err
		}
	}
	return nil
}
