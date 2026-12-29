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
	"errors"
	"os"
	"strconv"
	"strings"
	"testing"
	"time"

	"libvirt.org/go/libvirtxml"
)

func TestUriUsesSSH(t *testing.T) {
	cases := []struct {
		name string
		raw  string
		want bool
	}{
		{"ssh scheme", "qemu+ssh://host/system", true},
		{"plain qemu scheme", "qemu:///system", false},
		{"mixed case ssh scheme", "QEMU+SSH://host/system", true},
		{"invalid uri", "://not a uri", false},
		{"empty string", "", false},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			if got := UriUsesSSH(tc.raw); got != tc.want {
				t.Errorf("UriUsesSSH(%q) = %v, want %v", tc.raw, got, tc.want)
			}
		})
	}
}

func TestHostFromURIOrLocal(t *testing.T) {
	cases := []struct {
		name string
		raw  string
		want string
	}{
		{"host present", "qemu+ssh://myhost/system", "myhost"},
		{"host with user and port", "qemu+ssh://user@myhost:2222/system", "myhost"},
		{"no host at all", "qemu:///system", "127.0.0.1"},
		{"invalid uri", "://bad", "127.0.0.1"},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			if got := HostFromURIOrLocal(tc.raw); got != tc.want {
				t.Errorf("HostFromURIOrLocal(%q) = %q, want %q", tc.raw, got, tc.want)
			}
		})
	}
}

func TestConnectHostFromBindOrURI(t *testing.T) {
	cases := []struct {
		name   string
		bind   string
		rawURI string
		want   string
	}{
		{"specific bind ip wins", "192.168.1.5", "qemu+ssh://myhost/system", "192.168.1.5"},
		{"unspecified ipv4 bind falls back to uri host", "0.0.0.0", "qemu+ssh://myhost/system", "myhost"},
		{"unspecified ipv6 bind falls back to uri host", "::", "qemu+ssh://myhost/system", "myhost"},
		{"non-ip bind falls back to uri host", "somehostname", "qemu+ssh://myhost/system", "myhost"},
		{"empty bind falls back to uri host", "", "qemu+ssh://myhost/system", "myhost"},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			if got := ConnectHostFromBindOrURI(tc.bind, tc.rawURI); got != tc.want {
				t.Errorf("ConnectHostFromBindOrURI(%q, %q) = %q, want %q", tc.bind, tc.rawURI, got, tc.want)
			}
		})
	}
}

func TestShQuote(t *testing.T) {
	cases := []struct {
		name string
		in   string
		want string
	}{
		{"plain word", "hello", "'hello'"},
		{"with spaces", "hello world", "'hello world'"},
		{"single quote", "it's", `'it'\''s'`},
		{"empty string", "", "''"},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			if got := ShQuote(tc.in); got != tc.want {
				t.Errorf("ShQuote(%q) = %q, want %q", tc.in, got, tc.want)
			}
		})
	}
}

func TestSetTargetPath(t *testing.T) {
	cases := []struct {
		name           string
		targetDiskPath string
		diskPath       string
		want           string
	}{
		{"empty target path returns disk path unchanged", "", "/var/lib/libvirt/images/disk.qcow2", "/var/lib/libvirt/images/disk.qcow2"},
		{"target path joins with disk basename", "/mnt/target", "/var/lib/libvirt/images/disk.qcow2", "/mnt/target/disk.qcow2"},
		{"target path with trailing slash still joins cleanly", "/mnt/target/", "/some/dir/disk.qcow2", "/mnt/target/disk.qcow2"},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			if got := SetTargetPath(tc.targetDiskPath, tc.diskPath); got != tc.want {
				t.Errorf("SetTargetPath(%q, %q) = %q, want %q", tc.targetDiskPath, tc.diskPath, got, tc.want)
			}
		})
	}
}

func TestIgnoreDevice(t *testing.T) {
	cases := []struct {
		name string
		d    libvirtxml.DomainDisk
		want bool
	}{
		{
			name: "cdrom ignored even with qcow2 driver",
			d: libvirtxml.DomainDisk{
				Device: "cdrom",
				Driver: &libvirtxml.DomainDiskDriver{Type: "qcow2"},
			},
			want: true,
		},
		{
			name: "nil driver ignored (no <driver> element)",
			d: libvirtxml.DomainDisk{
				Device: "disk",
				Driver: nil,
			},
			want: true,
		},
		{
			name: "non-qcow2 driver ignored",
			d: libvirtxml.DomainDisk{
				Device: "disk",
				Driver: &libvirtxml.DomainDiskDriver{Type: "raw"},
			},
			want: true,
		},
		{
			name: "qcow2 disk not ignored",
			d: libvirtxml.DomainDisk{
				Device: "disk",
				Driver: &libvirtxml.DomainDiskDriver{Type: "qcow2"},
			},
			want: false,
		},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			if got := IgnoreDevice(tc.d); got != tc.want {
				t.Errorf("IgnoreDevice(%+v) = %v, want %v", tc.d, got, tc.want)
			}
		})
	}
}

type fakeRunner struct {
	out string
	err error
}

func (f fakeRunner) Run(_ context.Context, _ string) (string, error) {
	return f.out, f.err
}

func TestRemotePathExists(t *testing.T) {
	t.Run("path exists", func(t *testing.T) {
		r := fakeRunner{out: "VMSYNC_PATH_EXISTS"}
		exists, err := RemotePathExists(context.Background(), r, "/some/path")
		if err != nil {
			t.Fatalf("unexpected error: %v", err)
		}
		if !exists {
			t.Fatal("expected exists=true")
		}
	})

	t.Run("path missing", func(t *testing.T) {
		r := fakeRunner{out: "VMSYNC_PATH_MISSING"}
		exists, err := RemotePathExists(context.Background(), r, "/some/path")
		if err != nil {
			t.Fatalf("unexpected error: %v", err)
		}
		if exists {
			t.Fatal("expected exists=false")
		}
	})

	t.Run("runner error propagates, is not silently treated as missing", func(t *testing.T) {
		r := fakeRunner{err: errors.New("ssh connection lost")}
		exists, err := RemotePathExists(context.Background(), r, "/some/path")
		if err == nil {
			t.Fatal("expected a non-nil error when the runner itself fails")
		}
		if exists {
			t.Error("exists should be false alongside the error")
		}
	})

	t.Run("unexpected output is an error, not silently missing", func(t *testing.T) {
		r := fakeRunner{out: "garbage unexpected output"}
		exists, err := RemotePathExists(context.Background(), r, "/some/path")
		if err == nil {
			t.Fatal("expected an error for unrecognized output")
		}
		if exists {
			t.Error("exists should be false alongside the error")
		}
	})

	t.Run("marker is trimmed of surrounding whitespace", func(t *testing.T) {
		r := fakeRunner{out: "  VMSYNC_PATH_EXISTS\n"}
		exists, err := RemotePathExists(context.Background(), r, "/some/path")
		if err != nil {
			t.Fatalf("unexpected error: %v", err)
		}
		if !exists {
			t.Fatal("expected exists=true after trimming whitespace")
		}
	})
}

// recordingRunner answers with out and err, and keeps the commands it was given.
type recordingRunner struct {
	out      string
	err      error
	commands *[]string
}

func (r recordingRunner) Run(_ context.Context, cmd string) (string, error) {
	*r.commands = append(*r.commands, cmd)
	return r.out, r.err
}

// What the answer of the remote check means. What the check itself does on a
// host is in imageheld_linux_test.go, which runs it.
func TestRemoteImageHeldForWriting(t *testing.T) {
	for _, tc := range []struct {
		name     string
		out      string
		err      error
		wantHeld bool
		wantErr  bool
	}{
		{name: "another process writes it", out: "VMSYNC_IMAGE_HELD\n", wantHeld: true},
		{name: "nobody has it open for writing", out: "VMSYNC_IMAGE_FREE\n"},
		// Missing or unreadable is a different finding, which the caller's own
		// look at the file names. It is not a writer.
		{name: "it cannot be opened at all", out: "VMSYNC_IMAGE_UNREADABLE\n"},
		{name: "surrounding whitespace is trimmed", out: "  VMSYNC_IMAGE_HELD \n", wantHeld: true},
		// The two that must never read as "nobody is writing": the caller
		// would start a copy beside a commit that may still be running.
		{name: "the check could not be made", err: errors.New("ssh connection lost"), wantErr: true},
		{name: "an answer that is none of the three", out: "qemu-img: command not found", wantErr: true},
		{name: "no answer", out: "", wantErr: true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			var commands []string
			held, err := RemoteImageHeldForWriting(context.Background(), recordingRunner{out: tc.out, err: tc.err, commands: &commands}, "/data/replicas/web01.qcow2")
			if (err != nil) != tc.wantErr {
				t.Fatalf("error = %v, want an error: %t", err, tc.wantErr)
			}
			if held != tc.wantHeld {
				t.Errorf("held = %t, want %t", held, tc.wantHeld)
			}
			if len(commands) != 1 {
				t.Fatalf("the host was asked %d times, want once", len(commands))
			}
		})
	}

	t.Run("the path is quoted for the shell both times it is named", func(t *testing.T) {
		var commands []string
		const awkward = "/data/it's here/web 01.qcow2"
		if _, err := RemoteImageHeldForWriting(context.Background(), recordingRunner{out: "VMSYNC_IMAGE_FREE", commands: &commands}, awkward); err != nil {
			t.Fatalf("unexpected error: %v", err)
		}
		if got := strings.Count(commands[0], ShQuote(awkward)); got != 2 {
			t.Errorf("the quoted path appears %d times in %q, want 2", got, commands[0])
		}
		if strings.Count(commands[0], awkward) != 0 {
			t.Errorf("the path appears unquoted in %q", commands[0])
		}
	})
}

// TestReplicaHost pins the distinction that HostFromURIOrLocal does not
// make, and getting it wrong is not cosmetic: replica_source is what the
// control plane matches against the hostname an agent reports, so a
// loopback literal there names every machine and therefore none.
func TestReplicaHost(t *testing.T) {
	for _, tc := range []struct {
		name, uri, local, want string
	}{
		{"remote uri wins over the local name", "qemu+ssh://dr01/system", "prod01", "dr01"},
		{"remote uri with a port", "qemu+ssh://dr01:2222/system", "prod01", "dr01"},
		// The case that was broken: an agent always passes a local source
		// URI, so this is every agent-driven pair.
		{"local uri uses the supplied name", "qemu:///system", "prod01", "prod01"},
		{"empty uri uses the supplied name", "", "prod01", "prod01"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			if got := ReplicaHost(tc.uri, tc.local); got != tc.want {
				t.Errorf("ReplicaHost(%q, %q) = %q, want %q", tc.uri, tc.local, got, tc.want)
			}
		})
	}

	// With no name supplied it must fall back to the system hostname, never
	// to the loopback literal HostFromURIOrLocal returns.
	sys, err := os.Hostname()
	if err != nil || sys == "" {
		t.Skip("no system hostname available")
	}
	if got := ReplicaHost("qemu:///system", ""); got != sys {
		t.Errorf("ReplicaHost with no local name = %q, want the system hostname %q", got, sys)
	}
	if got := ReplicaHost("qemu:///system", ""); got == "127.0.0.1" {
		t.Error("fell back to the loopback literal, which is an address and not an identity")
	}

	// And the connectivity helper must keep its old behaviour: something
	// still needs the loopback answer for a local URI.
	if got := HostFromURIOrLocal("qemu:///system"); got != "127.0.0.1" {
		t.Errorf("HostFromURIOrLocal(%q) = %q, want 127.0.0.1 -- connectivity semantics must not change", "qemu:///system", got)
	}
}

// TestParseRemoteEpoch covers what a real SSH session actually returns: the
// answer is not always the only thing on the wire.
func TestParseRemoteEpoch(t *testing.T) {
	for _, tc := range []struct {
		name, out string
		want      int64
		wantErr   bool
	}{
		{"plain", "1800000000", 1800000000, false},
		{"trailing newline", "1800000000\n", 1800000000, false},
		{"surrounding whitespace", "  1800000000  \n", 1800000000, false},
		// Login banners and MOTDs arrive ahead of the answer on plenty of
		// real hosts, which is why the LAST field is taken rather than the
		// first.
		{"after a banner", "Welcome to prod01\nLast login: Tue\n1800000000\n", 1800000000, false},
		{"empty", "", 0, true},
		{"not a number", "date: invalid option\n", 0, true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			got, err := ParseRemoteEpoch(tc.out)
			if tc.wantErr {
				if err == nil {
					t.Fatalf("ParseRemoteEpoch(%q) accepted junk", tc.out)
				}
				return
			}
			if err != nil {
				t.Fatalf("ParseRemoteEpoch(%q): %v", tc.out, err)
			}
			if got.Unix() != tc.want {
				t.Errorf("= %d, want %d", got.Unix(), tc.want)
			}
		})
	}
}

// TestRemoteClockSkewDirection pins the sign, which is the part that would
// silently mislead: positive must mean the REMOTE is ahead.
func TestRemoteClockSkewDirection(t *testing.T) {
	ahead := time.Now().Add(2 * time.Hour).Unix()
	skew, err := RemoteClockSkew(context.Background(), fakeRunner{out: strconv.FormatInt(ahead, 10)})
	if err != nil {
		t.Fatalf("RemoteClockSkew: %v", err)
	}
	if skew < 100*time.Minute || skew > 140*time.Minute {
		t.Errorf("skew = %s, want about +2h for a remote that is ahead", skew)
	}

	behind := time.Now().Add(-2 * time.Hour).Unix()
	skew, err = RemoteClockSkew(context.Background(), fakeRunner{out: strconv.FormatInt(behind, 10)})
	if err != nil {
		t.Fatalf("RemoteClockSkew: %v", err)
	}
	if skew > -100*time.Minute {
		t.Errorf("skew = %s, want about -2h for a remote that is behind", skew)
	}

	// A host whose clock agrees must not register as skewed just because
	// the round trip took time.
	skew, err = RemoteClockSkew(context.Background(), fakeRunner{out: strconv.FormatInt(time.Now().Unix(), 10)})
	if err != nil {
		t.Fatalf("RemoteClockSkew: %v", err)
	}
	if skew < -2*time.Second || skew > 2*time.Second {
		t.Errorf("skew = %s for an in-sync host, want within a second or so", skew)
	}

	// An unreachable host is an error, never a zero skew: reporting "the
	// clocks agree" because the question could not be asked is the one
	// answer that would actively mislead.
	if _, err := RemoteClockSkew(context.Background(), fakeRunner{err: errors.New("ssh connection lost")}); err == nil {
		t.Error("a failed round trip did not produce an error")
	}
}

// ConnectHostFromBindSameHost is asked by two things vmsync starts ON the
// target host -- vmsync-bridge-helper and the digest helper during -verify --
// both of which dial the target's own qemu-nbd. Both hardcoded 127.0.0.1,
// which is right for the default wildcard bind and wrong for every narrowed
// one: qemu-nbd is then not listening on loopback, the connection is
// refused, and the feature fails on every run.
func TestConnectHostFromBindSameHost(t *testing.T) {
	cases := []struct {
		bind string
		want string
		why  string
	}{
		// The default. Bound everywhere, so loopback reaches it and is the
		// cheapest address that does.
		{"0.0.0.0", "127.0.0.1", "the -target-nbd-bind default"},
		{"::", "127.0.0.1", "the IPv6 wildcard"},
		{"", "127.0.0.1", "unset: qemu-nbd's own default is every interface"},

		// THE CASES THAT WERE BROKEN. A narrowed bind means loopback is
		// not listening.
		{"10.0.0.5", "10.0.0.5", "a narrowed bind, the hardening case this exists for"},
		{"192.168.1.20", "192.168.1.20", "another"},
		{"2001:db8::5", "2001:db8::5", "a specific IPv6 address"},

		// Loopback asked for explicitly is still loopback.
		{"127.0.0.1", "127.0.0.1", "loopback by name"},
		{"::1", "::1", "IPv6 loopback, returned as given rather than rewritten"},

		// A hostname resolved the same way on the same host.
		{"dr01.example.org", "dr01.example.org", "a hostname: qemu-nbd resolved it to bind, and so will the dialler"},
	}

	for _, tc := range cases {
		if got := ConnectHostFromBindSameHost(tc.bind); got != tc.want {
			t.Errorf("ConnectHostFromBindSameHost(%q) = %q, want %q -- %s", tc.bind, got, tc.want, tc.why)
		}
	}
}

// The sibling it must not be confused with. ConnectHostFromBindOrURI
// answers the same question for something dialling ACROSS the network, so
// its fallback is the URI's host; using it on the target would send a
// local dialler out over the network to come back to itself.
func TestTheTwoBindHelpersDifferOnlyInTheirFallback(t *testing.T) {
	const uri = "qemu+ssh://dr01/system"

	// A specific bind: both answer the same thing, because the bind is the
	// answer and neither fallback is reached.
	if a, b := ConnectHostFromBindOrURI("10.0.0.5", uri), ConnectHostFromBindSameHost("10.0.0.5"); a != b {
		t.Errorf("a narrowed bind gives %q across the network and %q on the host; it is one address and both must name it", a, b)
	}
	// A wildcard bind: the fallbacks diverge, and that divergence is the
	// whole reason there are two functions.
	across := ConnectHostFromBindOrURI("0.0.0.0", uri)
	onHost := ConnectHostFromBindSameHost("0.0.0.0")
	if across != "dr01" {
		t.Errorf("ConnectHostFromBindOrURI(wildcard) = %q, want the URI's host", across)
	}
	if onHost != "127.0.0.1" {
		t.Errorf("ConnectHostFromBindSameHost(wildcard) = %q, want loopback", onHost)
	}
}
