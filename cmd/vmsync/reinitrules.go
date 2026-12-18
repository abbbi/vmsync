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
	"strings"

	"vmsync/pkg/disk"
	"vmsync/pkg/libvirtsync"
	"vmsync/pkg/util"

	"libvirt.org/go/libvirt"
)

// Two rules about a rebuild nobody typed -reinit for: when a missing target VM
// forces one, and the one file no rebuild may ever replace.

// missingTargetReinit decides whether -reinit-after-failures must force a
// rebuild although no failure was ever counted. It returns what an earlier run
// left behind, for the log, or "" when no rebuild is due.
//
// The failure count lives in the target VM's metadata, so while that VM does
// not exist nothing can be counted and the threshold is never reached. That is
// the state a failed FIRST sync leaves: no target VM, and a checkpoint on the
// source or a disk on the target that every later sync refuses over.
//
// So a missing target VM, plus anything left behind, counts as the threshold
// reached. With nothing left behind the run is an ordinary first sync and stays
// one: a rebuild would only add a query that marks the source VM as tainted.
//
// Whose disk it is that sits on the target is NOT checked. A mistyped
// -target-domain, or two VMs whose replicas share one file name, look exactly
// like a failed first sync from here. Keeping VM names and target directories
// apart is the operator's job; see refuseReinitOverSourceDisk for the one file
// vmsync does protect.
func missingTargetReinit(threshold int, targetExists bool, sourceCheckpoints []string, targetDisk string) string {
	switch {
	case threshold <= 0 || targetExists:
		return ""
	case targetDisk != "":
		return "the disk " + targetDisk + " on the target"
	case len(sourceCheckpoints) > 0:
		return "the checkpoint " + sourceCheckpoints[len(sourceCheckpoints)-1] + " on the source"
	}
	return ""
}

// leftForMissingTarget gathers what missingTargetReinit decides on. Every read
// that fails is an error: this decides whether disks get displaced, so an
// answer that could not be had must not read as "nothing there".
func leftForMissingTarget(ctx context.Context, tgtMgr *libvirtsync.Manager, srcDom *libvirt.Domain, target commandRunner, cfg syncConfig, disks []disk.QcowDisk) (string, error) {
	exists, err := libvirtsync.DomainExists(tgtMgr.Conn, cfg.TargetDomain)
	if err != nil {
		return "", fmt.Errorf("check whether target domain %s exists: %w", cfg.TargetDomain, err)
	}
	if exists {
		return "", nil
	}
	checkpoints, err := libvirtsync.ListManagedCheckpoints(srcDom)
	if err != nil {
		return "", err
	}
	targetDisk := ""
	for _, d := range disks {
		p := util.SetTargetPath(cfg.TargetDiskPath, d.RootSource)
		present, err := util.RemotePathExists(ctx, target, p)
		if err != nil {
			return "", err
		}
		if present {
			targetDisk = p
			break
		}
	}
	return missingTargetReinit(cfg.ReinitAfterFailures, exists, checkpointNames(checkpoints), targetDisk), nil
}

// sourceDiskAtTargetPath returns the first target path that is also one of the
// source VM's own disk files, or "".
//
// By name, so a path that reaches the same file through a symlink is not seen.
func sourceDiskAtTargetPath(sourceFiles, targetPaths []string) string {
	own := make(map[string]bool, len(sourceFiles))
	for _, f := range sourceFiles {
		if f != "" {
			own[path.Clean(f)] = true
		}
	}
	for _, p := range targetPaths {
		if own[path.Clean(p)] {
			return p
		}
	}
	return ""
}

// bootIDCommand prints an id the kernel draws at boot. Two hosts never share
// one, and two host NAMES can be equal, which is why this is not a name test.
const bootIDCommand = "cat /proc/sys/kernel/random/boot_id"

// sameMachine reports whether the source and the target are one machine.
func sameMachine(ctx context.Context, source, target commandRunner) (bool, error) {
	var ids [2]string
	for i, side := range []struct {
		name   string
		runner commandRunner
	}{{"source", source}, {"target", target}} {
		out, err := side.runner.Run(ctx, bootIDCommand)
		if err != nil {
			return false, fmt.Errorf("read the %s host's boot id: %w", side.name, err)
		}
		ids[i] = strings.TrimSpace(out)
		if ids[i] == "" {
			return false, fmt.Errorf("the %s host printed no boot id", side.name)
		}
	}
	return ids[0] == ids[1], nil
}

// refuseReinitOverSourceDisk refuses a rebuild that would replace a disk of the
// SOURCE VM itself.
//
// With no -target-disk-path a replica takes the source's own path, on the other
// host. When both sides are one machine that path is the image the source is
// running on, and a rebuild begins by renaming or deleting whatever is there.
//
// An equal path alone is the ordinary two-host layout, so the machines are
// compared as well, and only when a path matches. Two hosts that share the
// storage the disk is on are not detected.
//
// sourceByDev is the file every disk of the source runs on, replicated or not.
// The base of each replicated disk's backing chain is protected too: it is the
// file a replica is named after, and for a linked clone it is a template that
// other VMs run on as well.
func refuseReinitOverSourceDisk(ctx context.Context, source, target commandRunner, cfg syncConfig, sourceByDev map[string]string, disks []disk.QcowDisk) error {
	sourceDomain := cfg.SourceDomain
	sourceFiles := make([]string, 0, len(sourceByDev)+len(disks))
	for _, f := range sourceByDev {
		sourceFiles = append(sourceFiles, f)
	}
	targetPaths := make([]string, 0, len(disks))
	for _, d := range disks {
		sourceFiles = append(sourceFiles, d.RootSource)
		targetPaths = append(targetPaths, util.SetTargetPath(cfg.TargetDiskPath, d.RootSource))
	}
	own := sourceDiskAtTargetPath(sourceFiles, targetPaths)
	if own == "" {
		return nil
	}
	same, err := sameMachine(ctx, source, target)
	if err != nil {
		return fmt.Errorf("reinit: the replica would be written to %s, which is also a disk of the source VM %s, and whether the two hosts are one machine could not be established: %w", own, sourceDomain, err)
	}
	if !same {
		return nil
	}
	return fmt.Errorf("reinit: refusing to replace %s: it is a disk of the source VM %s itself. The source and the target are the same machine and no -target-disk-path separates them, so the replica resolves to the source's own file. Give the replica its own directory with -target-disk-path", own, sourceDomain)
}
