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

package util

import (
	"context"
	"fmt"
	"net"
	"net/url"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"

	"libvirt.org/go/libvirtxml"
)

// UriUsesSSH answers "would reaching this URI go over ssh", which is only
// ever a question about whether a caller needs an ssh runner, a key and a
// known_hosts entry.
//
// IT IS NOT A TEST FOR "IS THIS LOCAL", and reading it as one is a mistake
// this codebase has already made. qemu+tcp://otherhost/system, qemu+tls://,
// a bare qemu://otherhost/ and qemu+ext:// are all remote hypervisors that
// this function reports false for -- five of libvirt's twelve transports.
// A guard built on it therefore admits a remote host while believing it has
// excluded one, and the caller goes on to pair that remote libvirt with
// local files, local locks and local /proc.
//
// If the question is "does this URI name the machine I am running on", the
// answer is cmd/vmsync's uriRunsCommandsLocally, not this.
func UriUsesSSH(raw string) bool {
	u, err := url.Parse(raw)
	if err != nil {
		return false
	}
	return strings.Contains(strings.ToLower(u.Scheme), "ssh")
}

// HostFromURIOrLocal answers "what address do I CONNECT to for this URI",
// falling back to loopback when the URI names no host because a URI with no
// authority means this machine.
//
// For connectivity only. It is the wrong function for recording who a
// replica belongs to -- see ReplicaHost, and the warning there about what
// happens when the two are confused.
func HostFromURIOrLocal(raw string) string {
	u, err := url.Parse(raw)
	if err != nil || u.Hostname() == "" {
		return "127.0.0.1"
	}
	return u.Hostname()
}

// ReplicaHost answers a different question from HostFromURIOrLocal: "what
// do I call this host when writing it down for someone else to read".
//
// The distinction is not academic. replica_source and replica_targets are
// read by other hosts and by the control plane, which correlates a pair by
// matching "<host>:<domain>" against the hostname an agent reports. A
// connectivity answer of "127.0.0.1" is correct for opening a socket and
// useless as an identity: written into metadata it names every machine and
// therefore none, so every agent-driven pair fails to correlate, and
// anything reasoning about which source a promotion displaced gets a
// constant instead of a name.
//
// localName lets a caller supply the name the rest of the system knows this
// host by -- an agent reports under a configurable hostname, and metadata
// that disagreed with it would break the same correlation a different way.
// Empty falls back to the system hostname.
//
// The loopback literal survives only as a last resort, so a host whose name
// cannot be determined at all still writes something rather than an empty
// reference.
func ReplicaHost(rawURI, localName string) string {
	if u, err := url.Parse(rawURI); err == nil && u.Hostname() != "" {
		return u.Hostname()
	}
	if localName != "" {
		return localName
	}
	if h, err := os.Hostname(); err == nil && h != "" {
		return h
	}
	return "127.0.0.1"
}

func ConnectHostFromBindOrURI(bind, rawURI string) string {
	if ip := net.ParseIP(bind); ip != nil && !ip.IsUnspecified() {
		return bind
	}
	return HostFromURIOrLocal(rawURI)
}

// ConnectHostFromBindSameHost answers "what address do I connect to for an
// export bound like this, from the machine it is running ON".
//
// The sibling of ConnectHostFromBindOrURI above, and the suffix names the
// only difference: where that one falls back to the host in the URI -- the
// right answer for something dialling ACROSS the network -- this one falls
// back to loopback, which is the right answer for something already on the
// box.
//
// It exists because two things vmsync starts on the target host dial the
// target's own qemu-nbd: vmsync-bridge-helper, and the digest helper during
// -verify. Both hardcoded 127.0.0.1, which is correct for the default
// wildcard bind and wrong for every other value of -target-nbd-bind: a
// narrowed bind means qemu-nbd is NOT listening on loopback, so those
// connections are refused and the feature they implement fails outright.
//
// A hostname is returned as given. qemu-nbd resolved it to bind, and the
// same name resolves the same way on the same host.
func ConnectHostFromBindSameHost(bind string) string {
	ip := net.ParseIP(bind)
	switch {
	case bind == "":
		// qemu-nbd's own default is every interface, so loopback is there.
		return "127.0.0.1"
	case ip == nil:
		// A hostname. Hand it back rather than guessing.
		return bind
	case ip.IsUnspecified():
		// 0.0.0.0 or ::. Bound everywhere, so loopback is the cheapest
		// and most robust of the addresses that reach it.
		return "127.0.0.1"
	}
	return bind
}

func ShQuote(s string) string {
	return "'" + strings.ReplaceAll(s, "'", "'\\''") + "'"
}

// RemotePathExists reports whether p exists on the remote host. The check
// runs as a POSIX shell if/else (`[ -e ]`) rather than relying on `stat`'s
// own exit code, specifically so a successful SSH round-trip always exits 0
// regardless of which branch it took -- that makes a non-nil error from
// Run mean exclusively "the check itself couldn't be performed" (a
// transient SSH failure, a permission problem, a wedged connection,
// whatever), which must never be silently treated as "the path doesn't
// exist": doing so previously undermined every safety check built on this
// function, most importantly full sync's own guard against overwriting an
// already-existing target disk.
func RemotePathExists(ctx context.Context, runner interface {
	Run(context.Context, string) (string, error)
}, p string) (bool, error) {
	const existsMarker = "VMSYNC_PATH_EXISTS"
	const missingMarker = "VMSYNC_PATH_MISSING"
	cmd := fmt.Sprintf("if [ -e %s ]; then echo %s; else echo %s; fi", ShQuote(p), existsMarker, missingMarker)
	out, err := runner.Run(ctx, cmd)
	if err != nil {
		return false, fmt.Errorf("check remote path %s: %w", p, err)
	}
	switch strings.TrimSpace(out) {
	case existsMarker:
		return true, nil
	case missingMarker:
		return false, nil
	default:
		return false, fmt.Errorf("check remote path %s: unexpected output %q", p, out)
	}
}

// RemoteImageHeldForWriting reports whether another process on the remote
// host has the qcow2 image at p open for writing: a `qemu-img commit` into
// it, a running guest, a writable export.
//
// qemu says so itself, through the lock it takes on every image it opens:
// `qemu-img info` refuses an image somebody else is writing, and
// `qemu-img info -U` reads it regardless. An image that only opens with -U is
// therefore held by a writer. Nothing else is inferred, and in particular not
// from qemu's message, which this never reads: the two exit codes decide.
//
// An image that opens neither way is reported as NOT held. It is missing or
// unreadable, which is a different finding, and the caller's own look at the
// file is what names it.
//
// The command exits 0 whichever branch it took, like RemotePathExists and
// for the same reason: an error from Run then only ever means the check
// could not be made, and that must never read as "nobody is writing".
//
// What it cannot see: storage that accepts qemu's locks without enforcing
// them between processes. A writer there looks like no writer.
//
// ASK ONLY WHERE NOTHING ELSE CAN BE OPENING THE IMAGE. The first look holds
// qemu's lock for as long as it lasts, as any reader does, and a writer that
// opens the image in that moment is refused. A sync asks under the run lock
// of the target, which no other sync or promotion of that replica can hold
// at the same time.
func RemoteImageHeldForWriting(ctx context.Context, runner interface {
	Run(context.Context, string) (string, error)
}, p string) (bool, error) {
	const freeMarker = "VMSYNC_IMAGE_FREE"
	const heldMarker = "VMSYNC_IMAGE_HELD"
	const unreadableMarker = "VMSYNC_IMAGE_UNREADABLE"
	q := ShQuote(p)
	cmd := fmt.Sprintf("if qemu-img info %s >/dev/null 2>&1; then echo %s; elif qemu-img info -U %s >/dev/null 2>&1; then echo %s; else echo %s; fi",
		q, freeMarker, q, heldMarker, unreadableMarker)
	out, err := runner.Run(ctx, cmd)
	if err != nil {
		return false, fmt.Errorf("check whether %s is open for writing: %w", p, err)
	}
	switch strings.TrimSpace(out) {
	case heldMarker:
		return true, nil
	case freeMarker, unreadableMarker:
		return false, nil
	default:
		return false, fmt.Errorf("check whether %s is open for writing: unexpected output %q", p, out)
	}
}

func SetTargetPath(targetDiskPath string, diskPath string) string {
	var targetPath string
	if targetDiskPath != "" {
		targetPath = filepath.Join(targetDiskPath, filepath.Base(diskPath))
	} else {
		targetPath = diskPath
	}

	return targetPath
}

func IgnoreDevice(d libvirtxml.DomainDisk) bool {
	if d.Device == "cdrom" {
		return true
	}
	// Driver is a pointer and nil whenever <disk> has no <driver> element
	// (allowed by the schema); a disk with no declared driver can't be
	// confirmed qcow2, so treat it the same as any other non-qcow2 disk.
	if d.Driver == nil || d.Driver.Type != "qcow2" {
		return true
	}

	return false
}

// CommandRunner runs a command on a remote host. The one-method seam the
// SSH client already satisfies, so this package needs no dependency on it.
type CommandRunner interface {
	Run(ctx context.Context, command string) (string, error)
}

// RemoteEpochCommand asks a POSIX host for its clock as Unix seconds.
//
// Deliberately the plainest thing that works: `date +%s` exists on every
// system vmsync can already reach over SSH, needs no privilege, and cannot
// be confused by locale.
const RemoteEpochCommand = "date +%s"

// ParseRemoteEpoch reads what RemoteEpochCommand printed.
//
// Split out from the round trip so the parsing has a test that needs no SSH
// server: the interesting cases are a host that printed a warning banner
// before the number, or one whose shell added trailing whitespace.
func ParseRemoteEpoch(out string) (time.Time, error) {
	fields := strings.Fields(strings.TrimSpace(out))
	if len(fields) == 0 {
		return time.Time{}, fmt.Errorf("remote host printed no time")
	}
	// The LAST field, not the first: a login banner or an MOTD arrives
	// ahead of the answer on plenty of real hosts.
	raw := fields[len(fields)-1]
	secs, err := strconv.ParseInt(raw, 10, 64)
	if err != nil {
		return time.Time{}, fmt.Errorf("remote host printed %q, which is not a unix timestamp", raw)
	}
	return time.Unix(secs, 0), nil
}

// RemoteClockSkew reports the remote host's clock minus this host's,
// positive when the remote is ahead.
//
// The local reading is the midpoint of send and receive, so the round trip
// does not read as skew. Resolution is one second at best -- `date +%s`
// emits whole seconds -- which is why callers should treat anything under a
// few seconds as noise.
//
// This matters because vmsync compares timestamps written by two different
// machines: a target's last_sync_timestamp against the source that wrote
// it, a promotion's data-loss window against a checkpoint taken elsewhere,
// and the metadata-vs-file-timestamp consistency check that decides whether
// a target was modified out of band. Every one of those silently returns
// the wrong answer when the two clocks disagree, rather than failing.
func RemoteClockSkew(ctx context.Context, r CommandRunner) (time.Duration, error) {
	sentAt := time.Now()
	out, err := r.Run(ctx, RemoteEpochCommand)
	if err != nil {
		return 0, fmt.Errorf("read the remote host's clock: %w", err)
	}
	receivedAt := time.Now()

	remote, err := ParseRemoteEpoch(out)
	if err != nil {
		return 0, err
	}
	local := sentAt.Add(receivedAt.Sub(sentAt) / 2)
	return remote.Sub(local), nil
}
