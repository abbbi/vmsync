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
	"fmt"
	"path"

	"libvirt.org/go/libvirt"

	"vmsync/pkg/disk"
	"vmsync/pkg/libvirtsync"
	"vmsync/pkg/trace"
	"vmsync/pkg/util"
)

// Where a disk's replica is on the target.
//
// A replica is named after the bottom file of the source disk's backing chain
// (disk.QcowDisk.RootSource). That name holds while snapshots are stacked on
// the disk and committed back into it. It does not hold when the disk itself
// moves to another file: `virsh blockpull` makes the overlay the only file,
// `virsh blockcopy` moves the disk to a new one, and an operator can rename the
// file while the VM is off. libvirt carries a checkpoint's bitmap across the
// first two and a rename does not touch it, so the next incremental is as
// correct as before, but the derived name now points at a file the target does
// not have.
//
// So the replica keeps the file its own definition names (keepReplicaNames),
// and every replica path is built by replicaPath. Nothing is renamed on the
// target: its definition describes its disks at every moment, which is what a
// promotion relies on.

// replicaNamedAfter is the path a disk's replica takes its file name from: the
// replica file it kept, or the bottom of the source's backing chain.
//
// run() hands this to DefineDomain for each disk, so the target's definition
// and the copy agree on the name.
func replicaNamedAfter(d disk.QcowDisk) string {
	if d.ReplicaPath != "" {
		return d.ReplicaPath
	}
	return d.RootSource
}

// replicaPath is where a disk's replica is on the target.
func replicaPath(cfg syncConfig, d disk.QcowDisk) string {
	return util.SetTargetPath(cfg.TargetDiskPath, replicaNamedAfter(d))
}

// keptReplicaPath returns defined when it is a file in the same directory as
// derived under another name, and "" otherwise.
//
// derived is where the name taken from the source puts a disk's replica, and
// defined is the file the target's definition names for the same device.
//
// The same directory only: a -target-disk-path that points elsewhere is the
// operator moving the replicas, and that stays refused until a -reinit.
func keptReplicaPath(derived, defined string) string {
	if defined == "" {
		return ""
	}
	derived, defined = path.Clean(derived), path.Clean(defined)
	if defined == derived || path.Dir(defined) != path.Dir(derived) {
		return ""
	}
	return defined
}

// keepReplicaNames sets ReplicaPath on each disk whose replica is on the target
// under another file name than the source's disk has today.
//
// definedOnTarget is what the target's own definition lists
// (replicaDisksOnTarget), nil when the target is not defined. A disk is matched
// to its replica by device name, which is how libvirt matches a disk to its
// checkpoint bitmap.
//
// It steps in only where the run would otherwise be refused for a missing
// replica:
//   - the file under the derived name is not there, and the one the definition
//     names is. A replica under the derived name is used as before, whatever
//     the definition says.
//   - no other disk's replica goes to the kept file by the name of its own
//     source. Two disks written into one image is the one outcome worse than a
//     refusal, and disk files exchanged between two devices would produce it.
//
// A disk it leaves alone keeps the derived name, so the incremental preflight
// still refuses it by name and -reinit still rebuilds it.
func keepReplicaNames(ctx context.Context, target commandRunner, cfg syncConfig, disks, definedOnTarget []disk.QcowDisk) error {
	defined := make(map[string]string, len(definedOnTarget))
	for _, td := range definedOnTarget {
		defined[td.TargetDev] = td.Source
	}
	derivedBy := make(map[string]string, len(disks))
	for _, d := range disks {
		derivedBy[path.Clean(util.SetTargetPath(cfg.TargetDiskPath, d.RootSource))] = d.TargetDev
	}

	for i, d := range disks {
		derived := util.SetTargetPath(cfg.TargetDiskPath, d.RootSource)
		kept := keptReplicaPath(derived, defined[d.TargetDev])
		if d.TargetDev == "" || kept == "" {
			continue
		}
		if other, taken := derivedBy[kept]; taken {
			trace.Warning("the target's definition names a replica file for this disk that another disk's replica goes to by the name of its own source file, so it is not used. The source's disk files were renamed or exchanged since the last sync",
				"disk", d.TargetDev, "replica_in_definition", kept, "also_the_replica_of", other)
			continue
		}
		derivedThere, err := util.RemotePathExists(ctx, target, derived)
		if err != nil {
			return fmt.Errorf("find the replica of %s on the target: %w", d.TargetDev, err)
		}
		if derivedThere {
			continue
		}
		keptThere, err := util.RemotePathExists(ctx, target, kept)
		if err != nil {
			return fmt.Errorf("find the replica of %s on the target: %w", d.TargetDev, err)
		}
		if !keptThere {
			continue
		}
		disks[i].ReplicaPath = kept
		trace.Info("the source's disk file has another name than when this replica was made (a blockpull, a blockcopy or a rename); the replica keeps its own file",
			"disk", d.TargetDev, "source_file", d.RootSource, "replica", kept)
	}
	return nil
}

// replicaDisksOnTarget returns the qcow2 disks the target's persistent
// definition lists, nil when the target domain does not exist.
//
// A definition that cannot be parsed is reported and treated as listing none:
// every disk then keeps the name derived from the source, which is what this
// program did before it read the definition for names at all.
func replicaDisksOnTarget(tgtMgr *libvirtsync.Manager, domain string) ([]disk.QcowDisk, error) {
	exists, err := libvirtsync.DomainExists(tgtMgr.Conn, domain)
	if err != nil {
		return nil, fmt.Errorf("check whether target domain %s exists: %w", domain, err)
	}
	if !exists {
		return nil, nil
	}
	dom, err := tgtMgr.Conn.LookupDomainByName(domain)
	if err != nil {
		return nil, fmt.Errorf("look up target domain %s: %w", domain, err)
	}
	defer dom.Free()
	// INACTIVE: the persistent definition is the one vmsync writes.
	domXML, err := dom.GetXMLDesc(libvirt.DOMAIN_XML_INACTIVE)
	if err != nil {
		return nil, fmt.Errorf("read target domain %s: %w", domain, err)
	}
	disks, err := disk.ParseQcowDisksQuiet(domXML)
	if err != nil {
		trace.Warning("could not read the disks out of the target's definition, so each replica is looked for under the name of its source file",
			"vm", domain, "error", err)
		return nil, nil
	}
	return disks, nil
}

// formerReplicaFiles lists the disk files the target's definition names for the
// disks this run copies, where they are not the files the run writes to.
//
// -force-clean removes that definition, and with it the only record of such a
// file. The usual one is the overlay an external snapshot of the replica
// creates: libvirt points the definition at it and leaves the replica's own
// file underneath, so the rebuild replaces the file underneath and nothing
// names the overlay again.
func formerReplicaFiles(cfg syncConfig, disks, definedOnTarget []disk.QcowDisk) []string {
	defined := make(map[string]string, len(definedOnTarget))
	for _, td := range definedOnTarget {
		defined[td.TargetDev] = td.Source
	}
	var left []string
	for _, d := range disks {
		file := defined[d.TargetDev]
		if d.TargetDev == "" || file == "" || path.Clean(file) == path.Clean(replicaPath(cfg, d)) {
			continue
		}
		left = append(left, file)
	}
	return left
}
