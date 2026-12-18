/*
	Copyright (C) 2026  Michael Ablassmeier <abi@grinser.de>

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

package disk

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os/exec"
	"strings"
	"vmsync/pkg/trace"
	"vmsync/pkg/util"

	"libvirt.org/go/libvirtxml"
)

type QcowDisk struct {
	TargetDev   string
	Source      string
	Format      string
	DiscardMode string
	ClusterSize int64
	VirtualSize int64
	// RootSource is Source's qcow2 backing chain resolved down to its base
	// file (no further backing file), or equal to Source itself when there
	// is no backing chain. A multi-element chain has two, unrelated possible
	// causes that this resolution deliberately treats the same way: an
	// external snapshot (e.g. virsh snapshot-create --disk-only redirects
	// the domain to a new overlay named after the snapshot, on top of the
	// disk's original file) or a permanent qcow2 linked clone (the domain's
	// disk has always had a backing file, e.g. a template shared by many
	// VMs, unrelated to snapshots). Either way, Source reflects the
	// domain's *currently active* file, and Target-side path naming must
	// use RootSource, not Source, or every target-path lookup breaks
	// against the real target file -- which was created under this same
	// resolved name during an earlier sync, and stays stable across
	// further snapshots since the chain's base file itself doesn't change
	// as more overlays are stacked on top of it.
	RootSource string
	// ReplicaPath is the file on the target that already holds this disk's
	// replica, when the target's definition names it otherwise than RootSource
	// would: the source's disk file was renamed under it, by a blockpull, a
	// blockcopy or by hand. Empty in every other case.
	//
	// Like RootSource it is filled in by the sync path only (cmd/vmsync's
	// keepReplicaNames), and read through replicaPath there.
	ReplicaPath string
}

// Path is where this disk's file actually is: the backing-chain root when it
// has been resolved, and the domain's own <source file> otherwise.
//
// It exists because RootSource is a TRAP. ParseQcowDisks does not populate it
// -- resolving a backing chain means running qemu-img per disk, which the
// inventory scan explicitly refuses to pay on every report -- so it is empty
// for everyone except the sync path, which fills it in itself after doing that
// work. A caller that parses an XML and reads RootSource gets "", and nothing
// about the field says so.
//
// That has already cost one silent bug: cmd/vmsync's inversion warning about
// reversed -target-disk-path values compared path.Dir("") against path.Dir("")
// -- "." on both ends, always equal -- so the warning could never fire, on any
// pair, and the hazard it exists to flag went unmentioned.
//
// Use this instead of reading either field directly, unless you specifically
// need the currently-active overlay (Source) or specifically know the chain
// has been resolved.
func (d QcowDisk) Path() string {
	if d.RootSource != "" {
		return d.RootSource
	}
	return d.Source
}

type QemuImgInfo struct {
	Filename    string                 `json:"filename"`
	Format      string                 `json:"format"`
	VirtualSize int64                  `json:"virtual-size"`
	ClusterSize int64                  `json:"cluster-size"`
	FormatSpec  map[string]interface{} `json:"format-specific"`
}

type CommandRunner interface {
	Run(ctx context.Context, command string) (string, error)
}

func ParseQcowDisks(domainXML string) ([]QcowDisk, error) {
	return parseQcowDisks(domainXML, false)
}

// ParseQcowDisksQuiet is ParseQcowDisks for repeated automated scans: the
// expected cdrom skips log at debug level instead of info, so a scan of every
// domain on every cycle is not a perpetual stream of noise. A disk with an
// unexpected driver still logs at INFO either way -- that one may be a real
// misconfiguration hiding as a healthy VM.
func ParseQcowDisksQuiet(domainXML string) ([]QcowDisk, error) {
	return parseQcowDisks(domainXML, true)
}

// UnreplicableDisk is a device in a domain's XML that vmsync will not copy:
// the other half of what ParseQcowDisks returns.
//
// ParseQcowDisks drops these and logs a line about each. A line is not a
// decision, and the one the operator needs to make is whether a VM whose vdb
// is raw should be replicated at all -- so the set has to be available as
// data, not only as log output.
type UnreplicableDisk struct {
	// TargetDev is the <target dev=> name an operator would pass to
	// -ignore-disk or -drop-disk. Empty for a malformed <disk> with no
	// <target>, which is reported rather than hidden: a disk nobody can name
	// is a disk nobody can opt out of.
	TargetDev string
	// Device is the <disk device=> kind: disk, cdrom, floppy, lun. A cdrom is
	// expected on nearly every domain and carries no replicated data, so
	// callers treat it differently from a disk; this type reports the kind
	// rather than deciding for them.
	Device string
	// Format is <driver type=>, or "none" when the disk declares no driver at
	// all -- which the schema allows and which cannot be confirmed qcow2.
	Format string
	// Source is <source file=>, empty for an empty drive or a non-file disk
	// (block, network, volume). Carried so a refusal can say WHICH volume it
	// is talking about on a domain with several raw disks.
	Source string
}

// UnreplicableDisks returns every device in the domain XML that
// ParseQcowDisks would drop, in the order the XML declares them.
//
// Shares util.IgnoreDevice with ParseQcowDisks rather than restating the rule:
// the two must partition the domain's disks exactly, or a disk could be absent
// from both and so be neither replicated nor reported.
func UnreplicableDisks(domainXML string) ([]UnreplicableDisk, error) {
	domcfg := &libvirtxml.Domain{}
	if err := domcfg.Unmarshal(domainXML); err != nil {
		return nil, err
	}

	var out []UnreplicableDisk
	for _, d := range domcfg.Devices.Disks {
		if !util.IgnoreDevice(d) {
			continue
		}
		dev := ""
		if d.Target != nil {
			dev = d.Target.Dev
		}
		format := "none"
		if d.Driver != nil && d.Driver.Type != "" {
			format = d.Driver.Type
		}
		source := ""
		if d.Source != nil && d.Source.File != nil {
			source = d.Source.File.File
		}
		out = append(out, UnreplicableDisk{
			TargetDev: dev,
			Device:    d.Device,
			Format:    format,
			Source:    source,
		})
	}
	return out, nil
}

// TargetDevs lists the <target dev=> names of a domain's disks, replicable or
// not, in declaration order.
//
// For validating an operator's -ignore-disk/-drop-disk against the domain they
// named: a device that is not in this list is a typo, and a typo that silently
// does nothing is the whole failure mode those flags exist to close.
func TargetDevs(domainXML string) ([]string, error) {
	domcfg := &libvirtxml.Domain{}
	if err := domcfg.Unmarshal(domainXML); err != nil {
		return nil, err
	}
	var out []string
	for _, d := range domcfg.Devices.Disks {
		if d.Target != nil && d.Target.Dev != "" {
			out = append(out, d.Target.Dev)
		}
	}
	return out, nil
}

// SourceByTargetDev maps each disk's <target dev=> to its <source file=>, for
// every disk the domain declares -- replicable or not, any driver.
//
// For reading a path OUT of a definition rather than deciding anything about
// it. Its one use is finding where a replica's disk file actually is, from the
// replica's own definition: that path was written by the sync that created the
// file, so it is right whatever the source's backing chain was doing at the
// time, which a path derived from the source today would not be.
//
// Devices with no <target dev=> or no <source file=> are absent rather than
// present-and-empty: a caller looking up a device wants "not here" to be
// indistinguishable from "here with no path", because it can act on neither.
func SourceByTargetDev(domainXML string) (map[string]string, error) {
	domcfg := &libvirtxml.Domain{}
	if err := domcfg.Unmarshal(domainXML); err != nil {
		return nil, err
	}
	out := map[string]string{}
	for _, d := range domcfg.Devices.Disks {
		if d.Target == nil || d.Target.Dev == "" {
			continue
		}
		if d.Source == nil || d.Source.File == nil || d.Source.File.File == "" {
			continue
		}
		out[d.Target.Dev] = d.Source.File.File
	}
	return out, nil
}

func parseQcowDisks(domainXML string, cdromToDebug bool) ([]QcowDisk, error) {
	domcfg := &libvirtxml.Domain{}
	err := domcfg.Unmarshal(domainXML)
	if err != nil {
		return nil, err
	}

	var out []QcowDisk
	for _, d := range domcfg.Devices.Disks {
		// Target/Source are pointers and can be nil for malformed or
		// unusual disk entries; don't dereference them blindly.
		targetDev := ""
		if d.Target != nil {
			targetDev = d.Target.Dev
		}

		if util.IgnoreDevice(d) == true {
			// The domain name, because this is not only called per-sync:
			// inventory.Scan runs it for EVERY domain on the host on every
			// report cycle, so without it an agent emits a stream of
			// "skipping vda" with nothing saying which of forty VMs it means.
			//
			// The reason too. "incompatible" covers two quite different
			// things -- a cdrom, which is expected and uninteresting, and a
			// disk whose driver is not qcow2, which is a VM somebody may
			// believe is being replicated and is not. Reading the same line
			// for both is what makes the second one easy to miss.
			//
			// The two cases no longer share a level in quiet scans. A cdrom is
			// on nearly every domain, so INFO here on every automated scan is
			// a perpetual stream of noise -- debug only. A disk with an
			// unexpected driver stays INFO: that one may be a real
			// misconfiguration hiding as a healthy VM.
			format := "none"
			if d.Driver != nil && d.Driver.Type != "" {
				format = d.Driver.Type
			}
			args := []any{"vm", domcfg.Name, "device", targetDev, "device_type", d.Device, "format", format}
			if d.Device == "cdrom" && cdromToDebug {
				trace.Debug("skipping incompatible device, it will not be replicated", args...)
			} else {
				trace.Info("skipping incompatible device, it will not be replicated", args...)
			}
			continue
		}

		source := ""
		if d.Source != nil && d.Source.File != nil {
			source = d.Source.File.File
		}

		out = append(out, QcowDisk{
			TargetDev:   targetDev,
			Source:      source,
			Format:      d.Driver.Type,
			DiscardMode: d.Driver.Discard,
		})
	}

	return out, nil
}

func shellEscape(s string) string {
	return "'" + strings.ReplaceAll(s, "'", "'\\''") + "'"
}

// QemuImgInfoChainJSON resolves path's full qcow2 backing chain in one call
// via --backing-chain, returned top (path itself) to base, in that order. A
// path with no backing file returns a single element. Used both for a
// disk's regular size/format info (chain[0]) and to find its stable base
// file (chain's last element) -- either because an external snapshot has
// redirected the domain to a new overlay, or because the disk is a
// permanent qcow2 linked clone of a shared base image -- see
// QcowDisk.RootSource.
func QemuImgInfoChainJSON(path string) ([]QemuImgInfo, error) {
	cmd := exec.Command("qemu-img", "info", "--force-share", "--backing-chain", "--output=json", path)
	b, err := cmd.Output()
	if err != nil {
		return nil, fmt.Errorf("qemu-img info --backing-chain for %s: %w", path, err)
	}

	var chain []QemuImgInfo
	if err := json.Unmarshal(b, &chain); err != nil {
		return nil, fmt.Errorf("parse qemu-img backing-chain json for %s: %w", path, err)
	}
	if len(chain) == 0 {
		return nil, fmt.Errorf("qemu-img info --backing-chain for %s returned no images", path)
	}
	return chain, nil
}

// QemuImgInfoChainJSONRemote is QemuImgInfoChainJSON run over runner instead
// of the local host -- see QemuImgInfoChainJSON.
func QemuImgInfoChainJSONRemote(ctx context.Context, runner CommandRunner, path string) ([]QemuImgInfo, error) {
	if runner == nil {
		return nil, fmt.Errorf("remote command runner is nil")
	}

	cmd := fmt.Sprintf("qemu-img info --force-share --backing-chain --output=json %s", shellEscape(path))
	out, err := runner.Run(ctx, cmd)
	if err != nil {
		return nil, fmt.Errorf("remote qemu-img info --backing-chain for %s: %w", path, err)
	}

	var chain []QemuImgInfo
	if err := json.Unmarshal([]byte(out), &chain); err != nil {
		return nil, fmt.Errorf("parse remote qemu-img backing-chain json for %s: %w", path, err)
	}
	if len(chain) == 0 {
		return nil, fmt.Errorf("qemu-img info --backing-chain for %s returned no images", path)
	}
	return chain, nil
}

// ResolveRootSource walks chain -- as returned by QemuImgInfoChainJSON or
// QemuImgInfoChainJSONRemote, ordered top (the disk's current, active file)
// to base -- down to its last element, the stable base file a backing chain
// eventually bottoms out at, and returns its Filename. This is exactly
// QcowDisk.RootSource's own value: see that field's doc comment for why
// target-side paths must be named after this base rather than source (the
// disk's current, active file), and why a chain longer than one element
// doesn't by itself distinguish an external snapshot from a permanent qcow2
// linked clone -- both look identical from here.
//
// Falls back to source, unchanged, if chain is empty -- defensive only: the
// real callers above always get a non-empty chain or a non-nil error from
// qemu-img itself (see QemuImgInfoChainJSON's own doc comment), so this
// should never actually trigger, but avoids an index-out-of-range panic
// rather than assume that invariant holds for every future caller too.
func ResolveRootSource(chain []QemuImgInfo, source string) string {
	if len(chain) == 0 {
		return source
	}
	return chain[len(chain)-1].Filename
}

// BitmapNames lists the persistent dirty bitmaps qemu-img reports for an
// image, in the order it reported them.
//
// These are what a libvirt checkpoint actually IS on disk. Deleting a
// checkpoint normally has qemu remove its bitmap, which only qemu can
// do and only while the domain runs -- so an offline domain's checkpoints can
// only be removed by dropping libvirt's metadata and then deleting these by
// hand. Getting that pair out of step leaves a bitmap nothing accounts for:
// invisible to `virsh checkpoint-list`, unusable by any incremental, and
// removed by nothing on its own.
//
// It used to be louder than that -- the next chain restarted at the same name
// and qemu refused every future sync with "Bitmap already exists" -- and a
// generation token in the checkpoint name has removed that collision. So this
// list is now the ONLY way such a bitmap is ever noticed, which is what the
// per-sync report in cmd/vmsync reads it for.
//
// Reads the nested shape qemu-img actually emits -- format-specific.data
// .bitmaps[].name -- defensively at every level, because this is
// map[string]interface{} from a program's output and a missing key is a normal
// answer meaning "no bitmaps", not a fault.
func BitmapNames(info QemuImgInfo) []string {
	data, ok := info.FormatSpec["data"].(map[string]interface{})
	if !ok {
		return nil
	}
	raw, ok := data["bitmaps"].([]interface{})
	if !ok {
		return nil
	}
	out := make([]string, 0, len(raw))
	for _, entry := range raw {
		m, ok := entry.(map[string]interface{})
		if !ok {
			continue
		}
		if name, ok := m["name"].(string); ok && name != "" {
			out = append(out, name)
		}
	}
	if len(out) == 0 {
		return nil
	}
	return out
}

// RemoveBitmap deletes one persistent dirty bitmap from an OFFLINE qcow2.
//
// The image must not be in use: qemu-img takes a write lock and refuses while
// a domain has it open, which is the behaviour wanted -- editing an image
// underneath a running guest would be far worse than the error.
//
// -f qcow2 explicitly rather than letting qemu-img probe: probing a file whose
// contents an attacker could influence is how a raw disk gets treated as
// something else, and every image vmsync manages is qcow2 by construction.
func RemoveBitmap(path, name string) error {
	cmd := exec.Command("qemu-img", "bitmap", "--remove", "-f", "qcow2", path, name)
	out, err := cmd.CombinedOutput()
	if err != nil {
		return fmt.Errorf("qemu-img bitmap --remove %s from %s: %w: %s",
			name, path, err, strings.TrimSpace(string(out)))
	}
	return nil
}

// CompareImages runs qemu-img compare between refA and refB -- each any
// qemu-img-recognized image reference (a local file path, or a network URL
// such as "nbd://host:port/export"). It runs as a local subprocess wherever
// this process itself executes; neither ref needs to be a local file on
// this host, since qemu-img's own block layer dials network references
// itself. Returns nil when the two are byte-for-byte identical; otherwise a
// descriptive error, with a mismatch (qemu-img's own documented exit code
// 1, "images differ") distinguished from a genuine failure to even perform
// the comparison (any other non-zero exit).
//
// -U opens the image in shared mode: the caller's own use case includes
// comparing a source disk that may still be open by a suspended (not
// destroyed) qemu process, which would otherwise refuse a second,
// exclusive-by-default open. Harmless (a no-op) for a network reference.
// ErrImagesDiffer marks the one CompareImages outcome that is a FINDING
// about the data rather than a failure to look at it: qemu-img exited 1,
// meaning it read both images and they differ.
//
// Callers need to tell that apart from every other error this can return --
// qemu-img missing, an export unreachable, a read that failed partway --
// because the two call for opposite responses. A compare that could not run
// is an infrastructure problem to retry; a compare that ran and found a
// difference is a replica to stop trusting, and must never be answered by
// automation that discards and recopies it.
var ErrImagesDiffer = errors.New("images differ")

// NOT -s, AND THAT IS DELIBERATE. Do not add it.
//
// qemu-img's strict mode fails on "different image size OR sector allocation
// status", and only the first of those is wanted here. vmsync writes only
// the extents the source's dirty bitmap names and skips extents that read as
// zeros, so a healthy replica routinely has regions left unallocated where
// the source has them allocated-and-zero. Measured over two NBD exports of
// the same size holding identical data and differing only in allocation:
//
//	qemu-img compare -U      -> "Images are identical."           exit 0
//	qemu-img compare -U -s   -> "Offset 0 block status mismatch!"  exit 1
//
// So -s would refuse healthy replicas. It is not a stricter version of this
// check; it is a different check that this system deliberately does not
// satisfy.
//
// What the default mode does about size is also right, and is easy to
// misread as a gap: images of different sizes are reported identical when
// the larger one's extra region reads as zeros, and different when it holds
// data. Measured both ways. That is exactly the question worth asking -- "is
// any data missing from the replica" -- and it answers it. A size difference
// where nothing is at stake is reported through the returned output instead,
// for the caller to surface.
//
// The output is returned on SUCCESS as well as failure, because qemu-img
// prints "Warning: Image size mismatch!" alongside "Images are identical."
// and this function used to return on err == nil without reading it. That
// warning is how an operator learns a resize is mid-flight; discarding it
// made the one signal qemu-img goes to the trouble of printing invisible.
func CompareImages(refA, refB string) (output string, err error) {
	cmd := exec.Command("qemu-img", "compare", "-U", refA, refB)
	out, err := cmd.CombinedOutput()
	said := strings.TrimSpace(string(out))
	if err == nil {
		return said, nil
	}
	var exitErr *exec.ExitError
	if errors.As(err, &exitErr) && exitErr.ExitCode() == 1 {
		return said, fmt.Errorf("%w: %s", ErrImagesDiffer, said)
	}
	return said, fmt.Errorf("qemu-img compare %s vs %s: %w: %s", refA, refB, err, said)
}
