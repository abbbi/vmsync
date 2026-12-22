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
	"fmt"
	"strings"

	"libvirt.org/go/libvirt"
	"libvirt.org/go/libvirtxml"
)

// SnapshotOverlay is one disk of a source domain that runs on an external
// snapshot taken since vmsync last made a checkpoint: the file the disk was on
// then is now a backing file of the file it is on.
type SnapshotOverlay struct {
	TargetDev string // vda
	Overlay   string // the file the disk runs on now
	Was       string // the file it ran on at the checkpoint, now underneath
}

// SourceSnapshotOverlays returns the disks of dom that run on an external
// snapshot taken since the last sync. It backs -ignore-external-snapshot and
// the vmsync_external_snapshot_count metric.
//
// THE DISK IS ASKED, NOT LIBVIRT'S SNAPSHOT LIST. A snapshot record and an
// overlay are independent in libvirt: `snapshot-create-as --no-metadata` makes
// an overlay with no record, and a merge by `blockcommit` leaves the record of
// an overlay that is gone. Counting records was wrong in both directions.
//
// Both halves of the comparison come from libvirt. A checkpoint's description
// holds the domain as it was defined when the checkpoint was made, each disk's
// file included, and the domain's own description holds each disk's backing
// chain. The checkpoint read is the end of vmsync's chain, which is the one the
// last sync made.
//
// SINCE THE LAST SYNC, because a disk on a backing file is not always on a
// snapshot: a linked clone has been on one since it was made, and reporting it
// would have -ignore-external-snapshot skip that domain for ever. What is
// asked is whether the file vmsync last saw the disk on is still there,
// underneath. That leaves three things unseen, by construction:
//
//   - a domain with no vmsync checkpoint (a first sync) has nothing to compare
//     with;
//   - a snapshot a sync has already run on top of is where that sync's
//     checkpoint was made, so it is no longer new;
//   - a snapshot taken on a disk that was moved to another file since the last
//     sync (blockcopy) has the file vmsync knew nowhere in its chain.
func SourceSnapshotOverlays(dom *libvirt.Domain) ([]SnapshotOverlay, error) {
	return sourceSnapshotOverlays(
		func() ([]Checkpoint, error) { return ListManagedChain(dom) },
		func(name string) (string, error) {
			cp, err := dom.CheckpointLookupByName(name, 0)
			if err != nil {
				return "", err
			}
			defer cp.Free()
			return cp.GetXMLDesc(0)
		},
		func() (string, error) { return dom.GetXMLDesc(0) },
	)
}

// SourceSnapshotOverlaysViaReconnect is SourceSnapshotOverlays for a caller
// with no open connection to sourceURI yet: the -ignore-external-snapshot check
// in cmd/vmsync, which runs before run() opens its own.
func SourceSnapshotOverlaysViaReconnect(sourceURI, domainName string) ([]SnapshotOverlay, error) {
	mgr, err := Connect(sourceURI)
	if err != nil {
		return nil, fmt.Errorf("reconnect source libvirt: %w", err)
	}
	defer mgr.Close()
	dom, err := mgr.LookupDomain(domainName)
	if err != nil {
		return nil, fmt.Errorf("lookup domain %s on reconnect: %w", domainName, err)
	}
	defer dom.Free()
	return SourceSnapshotOverlays(dom)
}

// sourceSnapshotOverlays is SourceSnapshotOverlays with its three reads of
// libvirt as parameters, so it is testable without libvirt: vmsync's chain,
// one checkpoint's description, and the domain's.
func sourceSnapshotOverlays(chain func() ([]Checkpoint, error), checkpointXML func(name string) (string, error), domainXML func() (string, error)) ([]SnapshotOverlay, error) {
	checkpoints, err := chain()
	if err != nil {
		return nil, err
	}
	if len(checkpoints) == 0 {
		return nil, nil
	}
	tip, err := ChainTip(checkpoints)
	if err != nil {
		return nil, err
	}
	was, err := checkpointXML(tip.Name)
	if err != nil {
		return nil, fmt.Errorf("read checkpoint %s: %w", tip.Name, err)
	}
	now, err := domainXML()
	if err != nil {
		return nil, fmt.Errorf("read the domain's definition: %w", err)
	}
	overlays, err := snapshotOverlays(was, now)
	if err != nil {
		return nil, fmt.Errorf("compare the disks with checkpoint %s: %w", tip.Name, err)
	}
	return overlays, nil
}

// snapshotOverlays compares where each disk was, in the domain libvirt keeps
// inside checkpointXML, with where it is, in domainXML.
//
// Files are compared as libvirt writes them. Two spellings of one path read as
// two files, and the disk is then not reported: that is the direction to err
// in, since a snapshot reported wrongly makes -ignore-external-snapshot skip a
// domain that nothing is wrong with.
func snapshotOverlays(checkpointXML, domainXML string) ([]SnapshotOverlay, error) {
	var checkpoint libvirtxml.DomainCheckpoint
	if err := checkpoint.Unmarshal(checkpointXML); err != nil {
		return nil, fmt.Errorf("parse the checkpoint's description: %w", err)
	}
	if checkpoint.Domain == nil || checkpoint.Domain.Devices == nil {
		return nil, fmt.Errorf("the checkpoint's description holds no domain definition, so the files its disks were on cannot be read")
	}
	var domain libvirtxml.Domain
	if err := domain.Unmarshal(domainXML); err != nil {
		return nil, fmt.Errorf("parse the domain's definition: %w", err)
	}
	if domain.Devices == nil {
		return nil, nil
	}

	was := make(map[string]string)
	for _, d := range checkpoint.Domain.Devices.Disks {
		dev, file := diskFile(d)
		was[dev] = file
	}

	var overlays []SnapshotOverlay
	for _, d := range domain.Devices.Disks {
		dev, file := diskFile(d)
		// A disk the checkpoint does not know was on no file then, and no
		// chain holds that.
		if before := was[dev]; backedBy(d.BackingStore, before) {
			overlays = append(overlays, SnapshotOverlay{TargetDev: dev, Overlay: file, Was: before})
		}
	}
	return overlays, nil
}

// diskFile returns a disk's target device and the file it is on, each empty
// when the disk has none: an empty cdrom, a network or block disk.
func diskFile(d libvirtxml.DomainDisk) (dev, file string) {
	if d.Target != nil {
		dev = d.Target.Dev
	}
	if d.Source != nil && d.Source.File != nil {
		file = d.Source.File.File
	}
	return dev, file
}

// backedBy reports whether file is anywhere in the backing chain that starts
// at b. No file at all is in no chain.
func backedBy(b *libvirtxml.DomainDiskBackingStore, file string) bool {
	if file == "" {
		return false
	}
	for ; b != nil; b = b.BackingStore {
		if b.Source != nil && b.Source.File != nil && b.Source.File.File == file {
			return true
		}
	}
	return false
}

// SnapshotOverlaysText names the disks in overlays for a log line: the device,
// the file it runs on and the file underneath that vmsync last saw it on.
func SnapshotOverlaysText(overlays []SnapshotOverlay) string {
	parts := make([]string, 0, len(overlays))
	for _, o := range overlays {
		parts = append(parts, fmt.Sprintf("%s runs on %s, over %s", o.TargetDev, o.Overlay, o.Was))
	}
	return strings.Join(parts, "; ")
}
