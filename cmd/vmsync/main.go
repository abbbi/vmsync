/*
	Copyright (C) 2026  Orsiris de Jong <ozy@netpower.fr>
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

package main

import (
	"bytes"
	"context"
	"errors"
	"flag"
	"fmt"
	"io"
	"log"
	"math/rand/v2"
	"net"
	"net/http"
	_ "net/http/pprof"
	"os"
	"os/exec"
	"os/signal"
	"path"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"

	"vmsync/pkg/blockdigest"
	"vmsync/pkg/disk"
	"vmsync/pkg/failover"
	"vmsync/pkg/libvirtsync"
	"vmsync/pkg/metrics"
	"vmsync/pkg/nbdbridge"
	"vmsync/pkg/nbdsync"
	"vmsync/pkg/portalloc"
	"vmsync/pkg/remotessh"
	"vmsync/pkg/restorepoint"
	"vmsync/pkg/runresult"
	"vmsync/pkg/streamrelay"
	"vmsync/pkg/trace"
	"vmsync/pkg/util"
	"vmsync/pkg/version"

	"libvirt.org/go/libvirt"
)

// optionalValueFlag implements flag.Value (plus the IsBoolFlag optimization)
// for a string flag that also works bare -- "-name" alone resolves to
// bareDefault, "-name=x" takes x literally, and "-name=false" (or simply
// omitting the flag) disables it. Plain flag.StringVar can't do this: the
// bare "-name" form (no "=value") is only accepted by the flag package for
// a Value whose IsBoolFlag() returns true, which is otherwise reserved for
// real bools -- this hijacks that same mechanism for a still-string-valued
// flag with a sensible bare default.
type optionalValueFlag struct {
	value       string
	bareDefault string
}

func (f *optionalValueFlag) String() string   { return f.value }
func (f *optionalValueFlag) IsBoolFlag() bool { return true }
func (f *optionalValueFlag) Set(s string) error {
	switch s {
	case "true":
		f.value = f.bareDefault
	case "false":
		f.value = ""
	default:
		f.value = s
	}
	return nil
}

// runLockDir holds both run locks: the source-side one taken in main(), and
// the target-side one taken in run() over SSH. The same directory on
// whichever host the lock belongs to.
//
// Aliased to util.RunLockDir rather than duplicated: vmsync-agent reads these
// same files to find out whether a sync it did not start is still running, so
// the two binaries must not be able to drift apart on the path.
const runLockDir = util.RunLockDir

// targetLockTimeout bounds acquiring the target-side lock. Short on purpose:
// it is a single SSH round trip, and a contended lock answers immediately.
// Anything slower is a sick host, and waiting longer to discover that only
// delays a run which is going to fail anyway.
const targetLockTimeout = 30 * time.Second

// minReclaimLeftoversAfter is the shortest age -reclaim-leftovers-after will
// accept.
//
// An alias rather than a value, so this binary and vmsync-agent -- which checks
// the same floor when a profile is saved -- cannot drift apart. See
// restorepoint.MinReclaimAfter for why the floor is where it is.
const minReclaimLeftoversAfter = restorepoint.MinReclaimAfter

// clockSkewWarnAt is when a difference between two hosts' clocks stops
// being measurement noise and starts corrupting comparisons.
//
// Generous on purpose: `date +%s` has one-second resolution and a WAN round
// trip adds more, so a few seconds means nothing. Tens of seconds is enough
// to invert the comparison between a target's last_sync and a source's
// last_replicated, which is the point at which somebody could restore the
// wrong copy.
const clockSkewWarnAt = 30 * time.Second

// targetLockKey namespaces the target-side lock so it cannot collide with
// the source-side lock of a same-named domain. Both live in runLockDir, and
// a domain that is replicated onto a host which also replicates it onward
// would otherwise contend with itself.
func targetLockKey(targetDomain string) string { return "target-" + targetDomain }

// stampDisk pairs a replica disk's libvirt target dev with the file on the
// target host that holds it.
//
// The pairing is computed in ONE loop, and both the write side (the
// replica_written_at stamp) and the read side (the preflight's per-disk
// comparison) derive their paths from it, so the two provably name the same
// files. Two independent derivations of the same path is how a stamp ends up
// recorded against a file nobody compares.
type stampDisk struct{ dev, path string }

// targetExportName names the NBD export a replica disk is served under.
//
// It carries the DOMAIN, not just the device, and that is the whole point.
// The source side has always named its exports; the target side was
// unnamed, so a connection to a target port got "whatever is listening
// there". Two runs colliding on a port -- misconfigured to the same base,
// or handed overlapping blocks by auto-allocation -- could therefore have
// the loser read from, or WRITE INTO, the winner's disk, with nothing in
// either process able to notice.
//
// With the name, that becomes an NBD handshake failure instead. Port
// hygiene stops being the thing standing between two VMs' data.
//
// The same name is used for the writable copy export and the read-only
// verify one: they identify the same disk and never share a port.
func targetExportName(targetDomain, dev string) string { return targetDomain + "-" + dev }

// Accepted values for -replaced-disk-action.
const (
	replacedDiskDelete = "delete"
	replacedDiskRename = "rename"
	// replacedDiskSuffix precedes the unix timestamp on a renamed-aside disk.
	// Distinctive enough to find with a glob when reclaiming space later,
	// and clearly vmsync's doing rather than something a human left behind.
	replacedDiskSuffix = ".vmsync-replaced-"

	// fenceSourceAuto is what bare -fence-source resolves to: take the
	// source to fence from the target's own replica_source, rather than
	// making an operator retype a reference they can get wrong under
	// pressure. Not a valid host:domain itself -- it has no colon -- so it
	// can never be mistaken for one.
	fenceSourceAuto = "auto"

	// The -verify modes. All three compare the target against the SAME
	// frozen source export the copy read from, so all three answer the same
	// question and none can be confused by a running guest. What separates
	// them is cost and independence, not correctness.
	//
	// verifyModeFast stops at the first differing range. Cheapest answer to
	// "is this replica intact", and the right default for a scheduled run:
	// once one byte is wrong the replica needs attention regardless of how
	// many others are.
	verifyModeFast = "fast"
	// verifyModeFull scans the whole image and reports every differing
	// range and the total bytes. Same verdict as fast, more information for
	// the person who has to act on it: one 4 KiB range is a bad cluster,
	// hundreds scattered across the image is a bad copy path or bad storage.
	verifyModeFull = "full"
	// verifyModeQemuImg shells out to `qemu-img compare` and suspends the
	// source for the duration. The arbiter: an INDEPENDENT implementation,
	// so it is the mode to reach for when one of the others reports a
	// mismatch and the question becomes whether vmsync's own comparator is
	// the thing at fault.
	//
	// It is also the only mode that suspends, and not for the obvious
	// reason: -verify reads the source through the frozen NBD backup
	// export, not as a local FILE (disk.CompareImages(d.RootSource, ...))
	// that a running guest would genuinely corrupt mid-comparison. Pausing
	// production guests to protect a file read nobody performs would be
	// pure cost. The suspend earns its place HERE on its own merits: a
	// stopped guest issues no writes, so the fleecing scratch behind the
	// source export stays empty across what is otherwise the longest read
	// in the tool.
	verifyModeQemuImg = "qemu-img"
)

// syncConfig is every value the CLI accepts, parsed once in main() and
// passed to run() by value.
//
// Deliberately a named type rather than an anonymous struct declared
// identically in main() and run(). Two anonymous struct types are
// identical in Go only when their fields match name-for-name,
// type-for-type, IN ORDER -- so adding a flag would mean editing two lists
// and keeping them in step, and getting it wrong produces a compiler error
// that prints both 30-field type literals in full without naming the field
// that differs. Naming the type makes adding a flag a one-line change and
// turns a mismatch into an "unknown field" error pointing at the mistake.
//
// Not every field is read by run(): UpdateRole and ShowVersion are handled
// entirely in main(), which exits before run() is called. They live here
// anyway because this type is the CLI surface, not run()'s parameter list.
type syncConfig struct {
	// LocalHostName is what to call THIS machine when recording it in
	// replica_source / replica_targets / promoted_from.
	//
	// Only used when the relevant URI names no host, which means "this
	// machine" -- and only for identity, never for connectivity. Empty falls
	// back to the system hostname. It exists because the control plane
	// correlates a pair by matching those references against the hostname an
	// agent reports under, and an agent can be told to report under a name
	// that is not os.Hostname().
	LocalHostName string
	// RunID is an opaque label a supervising agent passes so it can join the
	// run lock this process writes to its own record of having launched it.
	// Never interpreted here.
	RunID string
	// ResultJSON is where to write this run's degradations for a supervising
	// agent to read back -- see pkg/runresult for why neither the exit code
	// nor the log tail can carry them. Empty for a run started by hand, which
	// has nobody to report to.
	ResultJSON string
	// ActionID is the correlation id this invocation records in everything it
	// writes about itself -- the replica_incomplete value above all, so that
	// a refusal on the DR host can be traced back to the exact run that armed
	// it, and every record in the action journal, which is where that run's
	// story is. An opaque hex string; never interpreted here.
	//
	// Set from -action-id, and MINTED in main() when the flag is absent, so
	// every run has one: the id is what joins the marker on the domain to the
	// journal beside its disks, and a refusal naming a run that no journal
	// mentions is half a diagnosis. vmsync-agent passes its operation's id.
	//
	// Every writer nonetheless treats an empty id as "no correlation
	// available" rather than as a reason not to write -- an unarmed replica
	// would be far worse than an unattributed one.
	ActionID string
	// Journal is the -journal level: journalLevelActions (the default) or
	// journalLevelOff. It governs the action journal ONLY, never the
	// replica_incomplete safety field -- that is metadata on the domain, it is
	// what refuses a promotion, and no journal setting may touch it.
	Journal string
	// ExplainDomain names the domain -explain-domain reports on. Handled in
	// main() like the failover modes: it reads this host's own view of one
	// replica, prints it, and changes nothing anywhere.
	ExplainDomain string

	// ReplacedDiskAction selects what happens to a target disk file that is
	// about to be discarded and rebuilt: replacedDiskRename (the default) or
	// replacedDiskDelete. See the switch in run()'s reinit block for why
	// this is the operator's decision rather than vmsync's.
	//
	// Named for what it governs -- a disk being replaced -- rather than for
	// -reinit, both because a name a character away from an existing flag
	// invites passing the wrong one, and because the discard-and-rebuild
	// step is not conceptually tied to that one flag.
	ReplacedDiskAction string
	// IgnoreDisk and DropDisk are the disks this run does not copy, by
	// <target dev=>. They differ only in what the replica's own definition
	// says afterwards: IgnoreDisk leaves the <disk> exactly as the source
	// declares it, DropDisk removes it. See cmd/vmsync/ignoredisk.go, which
	// owns both the flags' parsing and the refusal that makes them necessary.
	//
	// Pointers because they are flag.Value implementations registered with
	// fs.Var, and because a nil one is a programming error worth a panic
	// rather than a silently empty set that would re-open the refusal.
	IgnoreDisk *diskSet
	DropDisk   *diskSet
	// Retention is the raw -retention value; RetentionPolicy is it parsed.
	// Both are kept because the raw string is what an error message should
	// quote back at the operator.
	Retention       string
	RetentionPolicy restorepoint.Policy
	// ReclaimLeftoversAfter is the raw -reclaim-leftovers-after value;
	// ReclaimLeftoversAfterDur is it parsed. Empty and zero mean every run
	// still REPORTS the displaced sets it finds and removes none of them.
	//
	// Kept separate from -retention on purpose, although both are about
	// reclaiming space on the target. Retention governs copies vmsync made in
	// order to be able to go back; this governs copies vmsync made in order to
	// be able to UNDO A REBUILD, which are created by -reinit whether or not
	// retention is on at all. Folding the second into the first would mean an
	// estate that keeps no restore points also never reclaims a single aside.
	ReclaimLeftoversAfter    string
	ReclaimLeftoversAfterDur time.Duration
	// ReinitAutomatic is true when -reinit-after-failures forced this reinit
	// rather than an operator asking for one. The two are not interchangeable
	// where restore points are concerned: see sweepRestorePointsForReinit.
	ReinitAutomatic bool
	// The two read-only restore point verbs. Neither touches the replica,
	// libvirt, or any replication state.
	ListRestorePoints   bool
	CloneRestorePoint   string
	CloneRestorePointTo string
	// RestoreRestorePoint names the restore point to put back over the
	// replica, and ForceRestore is what turns the assessment into the act.
	// Two flags rather than one because the assessment is the useful half
	// during an incident: it names every file that would change and the exact
	// replication state that would follow, and it can be run against a
	// production replica while deciding.
	RestoreRestorePoint string
	ForceRestore        bool
	// RestoredBy is whoever asked for the rollback, recorded on the domain.
	// The counterpart of -promoted-by, and there for the same reason: an
	// audit log in a control plane does not survive losing the control
	// plane, and domain metadata does.
	RestoredBy string
	// TestFault names a failure to inject into this run, or "" in every real
	// one. See libvirtsync.TestFault for why this exists and why it is a flag
	// rather than an environment variable.
	TestFault string
	// TargetDiskOwner is who should own the disk files vmsync creates on the
	// target. See util.ParseDiskOwner: qemu-img runs over SSH as root, and
	// qemu does not run as root, so an unowned-for disk is one a promoted
	// domain may be unable to open.
	TargetDiskOwner string

	SourceURI      string
	TargetURI      string
	SourceDomain   string
	TargetDomain   string
	TargetDiskPath string
	// TargetRuntimeDir is where the target-side qemu-nbd exports put their
	// sockets and pidfiles. See util.TargetRuntimeDir for why it must not be
	// /tmp on a host that polyinstantiates it.
	TargetRuntimeDir string
	SourceNBDHost    string
	SourceNBDBind    string
	TargetNBDHost    string
	TargetNBDBind    string

	// SourceNBDPortSpec/TargetNBDPortSpec hold the raw -source-nbd-port /
	// -target-nbd-port flag values, which accept a range or one fixed port
	// and DEFAULT to a range (see portalloc.ParseSpec).
	//
	// SourceNBDPort is the resolved SOURCE base port, filled in by run() once
	// the disk count and bridge settings are known; the source bridge sits at
	// +1. There is deliberately no target counterpart: the target side no
	// longer has a base port, because it no longer reserves a contiguous
	// block. Each target export draws a candidate from a portalloc.Allocator
	// and binds it, recording what it actually got -- so there is nothing for
	// a "resolved base" to mean, and a field holding one would be a number
	// nothing derives from.
	SourceNBDPortSpec string
	TargetNBDPortSpec string
	SourceNBDPort     int

	SSHUser       string
	SSHKey        string
	SSHPassword   string
	SSHPort       int
	SSHInsecure   bool
	KnownHosts    string
	SSHTimeoutSec int
	// TimestampToleranceSec is how far a replica disk's mtime may be ahead
	// of last_sync_timestamp before the out-of-band-modification check
	// refuses. Zero, the default, is the behaviour that predates the flag.
	// See targetFileNewerThanSync for why a tolerance is needed at all.
	TimestampToleranceSec int

	Start  bool
	Reinit bool
	// ForceClean is -reinit for a target that is wedged: it additionally
	// removes the target DOMAIN, overrides the promoted/paused replication
	// role interlock, and clears a shut-down source's checkpoint chain
	// bitmaps and all. It never touches a RUNNING target.
	ForceClean          bool
	ReinitAfterFailures int
	// VerifyFailureReinit turns a -verify mismatch into one automatic repair
	// attempt: recopy the replica in full, then verify it again. If that
	// second verify also fails, the run stops and the replica is recorded as
	// faulty (see MetadataFieldVerifyState) rather than being retried a third
	// time.
	//
	// Opt-in, and it has to be. A mismatch is by definition the moment vmsync
	// has been shown to be wrong about the replica, and the automatic response
	// to that is to destroy the replica's disks and copy them again -- which
	// is right when the cause was a bad write, and wrong when the cause was
	// something that will corrupt the recopy too. An operator who has not
	// asked for that should be told, not have it done for them.
	//
	// One attempt, never a loop. A ladder that retried would turn a stable
	// hardware fault into an unbounded rewrite of the same disks, and each
	// pass destroys the evidence the previous one produced. Two data points --
	// "failed" and "failed again after a full recopy" -- is what distinguishes
	// a transient write error from a real one, and a third adds nothing.
	//
	// It is also the flag TargetVerifyStateAllowsSync names as the way past a
	// recorded failure, because it is the only path that recopies AND proves
	// the result before clearing the record.
	VerifyFailureReinit bool
	// VerifyRepairAttempt marks THIS invocation as the repair pass, as
	// distinct from VerifyFailureReinit, which only says a repair is
	// permitted. The two are separate because they answer different
	// questions and one run can have both, either, or neither:
	// VerifyFailureReinit is policy read from the command line and is true
	// for every run of a pair configured to self-repair, while this is a fact
	// about the current process, set by the ladder in main() and never by a
	// flag.
	//
	// It exists so the repair pass can be recognised where the difference
	// matters -- the restore-point sweep must name the real reason it is
	// keeping them, and the log must say plainly that this is the second and
	// final attempt -- rather than being inferred from the policy flag, which
	// would misreport an ordinary run of a self-repairing pair.
	VerifyRepairAttempt    bool
	Verify                 string
	IgnoreExternalSnapshot bool
	IODepth                int

	// NoChecksum disables the pre-commit integrity check, which is ON by
	// default -- hence the negative name. Phrased as an opt-OUT because the
	// check is what makes a successful run mean "these bytes are on the
	// target" rather than "the writes were issued and nothing complained",
	// and a default nobody has to know about is the only kind that protects
	// the estate that never reads the flag list.
	//
	// Not the whole decision on its own: the check also needs a matching
	// vmsync-bridge-helper on the target, and a run that did not pass this
	// flag is REFUSED when there isn't one rather than quietly syncing
	// without the check. See checksumEnabled in run(), the single place that
	// resolves it, and helperMissingRefusal for the wording.
	//
	// Deliberately a bool rather than -checksum=<algo>. The digest algorithm
	// is a wire-compatibility property of a matched vmsync/vmsync-bridge-helper
	// pair (see pkg/blockdigest), not a preference: exposing it would invite
	// tuning a value whose only requirement is that both sides agree, and
	// would multiply the bench matrix by an axis nobody needs.
	NoChecksum bool

	Compress         string
	CompressLevel    string
	NetBuffer        string
	BridgeHelperPath string
	UseSSH           bool

	PrometheusTextfile string
	Debug              bool

	// Handled in main(), never read by run() -- see the type's own comment.
	UpdateRole  string
	ShowVersion bool
	// ReleasePromotion clears a domain's durable record of having served live
	// (libvirtsync.MetadataFieldLastPromotedAt), which is the operator's
	// statement that the data on those disks is disposable.
	//
	// Its own mode rather than a modifier on -force-clean or -update-role, and
	// that is the entire design: a flag that rides along with a destructive
	// command is a flag a control plane can add to an argv, and this is the one
	// guard in vmsync meant to require a person. See
	// libvirtsync.FlagReleasePromotion.
	ReleasePromotion bool
	// BreakTargetLock clears a target-side run lock whose holder is provably
	// gone, so a replica is not held hostage by a session that outlived the
	// driver that opened it. See runBreakTargetLock.
	BreakTargetLock bool
	// RemoteLockLease overrides how long the target waits before releasing a
	// leased run lock. Empty means util.DefaultRemoteLockLease.
	//
	// Exposed for the bench, which cannot spend 90 s per assertion, and for an
	// estate whose links stall longer than the default tolerates.
	RemoteLockLease string

	// The failover modes, all handled in main() like -update-role: each
	// changes state and exits, syncing nothing.
	Promote        bool
	Invert         bool
	ShutdownDomain bool
	// FenceDomain is -shutdown-domain carried out by an automatic fence; it
	// records RoleFenced instead of RolePaused. Its own mode rather than a
	// modifier, because a fence is its own operation -- a peer of -promote and
	// -invert. See runFenceDomain.
	FenceDomain  bool
	ReadFence    bool
	PromoteMode  string
	PromotedBy   string
	ForcePromote bool
	// FenceSource arms a fence against the displaced source: "auto" to take
	// it from the target's own replica_source, an explicit "host:domain", or
	// empty to arm nothing. Empty is the default because a promotion that
	// shuts a production VM down must be asked for, never assumed -- a DR
	// drill is a promotion too.
	FenceSource        string
	ShutdownTimeoutSec int
	// FreezeTimeoutSec is the longest the source guest may stay frozen,
	// counted from the moment its freeze is asked for. See freezeStartThaw.
	FreezeTimeoutSec int
}

// flagGroups is the order and grouping -help prints, replacing the flat
// alphabetical list Go's flag package produces by default.
//
// Alphabetical is the wrong order for this program. It interleaves the nine
// mutually-exclusive ACTIONS with the sixty options that modify them, so
// -promote sorted between -prometheus-textfile and -promoted-by, and nothing
// told a reader that picking two actions is refused. Grouping by what a flag
// is FOR makes that structure visible: the actions are a menu, everything
// else is configuration.
//
// The ACTIONS group is the same set main() enforces as mutually exclusive.
// Those two lists have to agree, and TestFlagGroupsCoverEveryFlag pins it --
// an action missing here would be one a reader cannot discover.
var flagGroups = []struct {
	title string
	note  string
	flags []string
}{
	{"ACTIONS", "each does one thing and exits; at most one per run", []string{
		"promote", "invert", "shutdown-domain", "fence-domain", "read-fence",
		"update-role", "release-promotion", "break-target-lock", "list-restore-points",
		"clone-restore-point", "restore-restore-point", "explain-domain",
	}},
	{"CONNECTION", "which domains, and how to reach libvirt", []string{
		"source-uri", "target-uri", "source-domain", "target-domain",
		"local-host-name",
	}},
	{"SSH", "how remote commands and tunnels authenticate", []string{
		"ssh-user", "ssh-key", "ssh-password", "ssh-port", "ssh-known-hosts",
		"ssh-insecure-host-key", "ssh-timeout-sec",
	}},
	{"SYNC", "what a sync run does", []string{
		"start", "reinit", "force-clean", "reinit-after-failures",
		"ignore-external-snapshot", "timestamp-tolerance-sec", "freeze-timeout",
	}},
	{"STORAGE", "which of the replica's disks exist, where they live and who owns them", []string{
		"target-disk-path", "replaced-disk-action", "target-disk-owner",
		"ignore-disk", "drop-disk",
		"remote-lock-lease",
		"reclaim-leftovers-after",
	}},
	{"TRANSPORT", "how the bytes cross between hosts", []string{
		"compress", "compress-level", "netbuffer", "use-ssh",
		"bridge-helper-path", "io-depth",
	}},
	{"NBD NETWORK", "the addresses, ports and runtime files the exports bind", []string{
		"source-nbd-bind", "source-nbd-port", "source-nbd-host",
		"target-nbd-bind", "target-nbd-port", "target-nbd-host",
		"target-runtime-dir",
	}},
	{"INTEGRITY", "proving the replica matches its source", []string{
		"verify", "verify-failure-reinit", "no-checksum",
	}},
	{"RESTORE POINTS", "keeping and using point-in-time copies", []string{
		"retention", "clone-to", "force-restore", "restored-by",
	}},
	{"FAILOVER OPTIONS", "modifiers for the failover actions above", []string{
		"promote-mode", "promoted-by", "force-promote", "fence-source",
		"shutdown-timeout-sec",
	}},
	{"REPORTING", "what this run tells the outside world", []string{
		"prometheus-textfile", "result-json", "run-id", "action-id", "journal",
		"debug", "v", "version", "test",
	}},
}

// printUsage is flag.Usage. One line per flag, grouped, with the detail in
// docs/HOWTO.md.
//
// Any flag not named in flagGroups is printed under UNGROUPED rather than
// dropped. That direction matters more than it looks: a flag added without
// being grouped would otherwise vanish from -help entirely, which is a worse
// outcome than an ugly heading -- the flag would exist, work, and be
// undiscoverable. The heading is loud enough that whoever added it will see it
// the first time they run -help.
func printUsage() {
	out := flag.CommandLine.Output()
	fmt.Fprintf(out, "vmsync %s -- checkpoint-based incremental replication of libvirt VMs\n\n", version.Version)
	fmt.Fprint(out, "Usage:\n")
	fmt.Fprint(out, "  vmsync -source-uri URI -source-domain NAME -target-uri URI [options]   sync\n")
	fmt.Fprint(out, "  vmsync <action> [options]                                              everything else\n\n")
	fmt.Fprint(out, "Each flag below is one line. The reasoning, the worked examples and the\n")
	fmt.Fprint(out, "caveats are in docs/HOWTO.md -- read that before changing a default.\n")

	grouped := map[string]bool{}
	for _, g := range flagGroups {
		fmt.Fprintf(out, "\n%s", g.title)
		if g.note != "" {
			fmt.Fprintf(out, " -- %s", g.note)
		}
		fmt.Fprintln(out)
		for _, name := range g.flags {
			grouped[name] = true
			printFlagLine(out, flag.Lookup(name))
		}
	}

	var ungrouped []*flag.Flag
	flag.VisitAll(func(f *flag.Flag) {
		if !grouped[f.Name] {
			ungrouped = append(ungrouped, f)
		}
	})
	if len(ungrouped) > 0 {
		fmt.Fprint(out, "\nUNGROUPED -- these are missing from flagGroups in main.go; please file that\n")
		for _, f := range ungrouped {
			printFlagLine(out, f)
		}
	}
	fmt.Fprintln(out)
}

// printFlagLine renders one flag, showing its default only when there is a
// meaningful one. An empty string, false and 0 are all "unset" here, and
// printing "=false" against thirty booleans would add a column of noise to
// the thing this reorganisation exists to make readable.
func printFlagLine(out io.Writer, f *flag.Flag) {
	if f == nil {
		// A name in flagGroups with no such flag. Unreachable while the test
		// passes; skipped rather than crashed, because -help failing to print
		// is a worse way to learn about a typo than the flag being absent.
		return
	}
	left := "  -" + f.Name
	switch f.DefValue {
	case "", "false", "0":
	default:
		left += "=" + f.DefValue
	}
	fmt.Fprintf(out, "%-32s %s\n", left, f.Usage)
}

// stopSignals mean "stop this run". Both of this binary's signal registrations
// use this one list, which is the point: they drifted, and the drift was the
// bug. SIGHUP was added to the sync path's handler alone, leaving the mode
// dispatch -- and with it -promote, -fence-domain, -invert, -shutdown-domain,
// -break-target-lock, -clone-restore-point and -restore-restore-point -- still
// dying silently on a hangup. Two lists are two chances to forget one, and the
// one that was forgotten covered the verbs that change a replica's role.
//
// SIGHUP is in the list because Go's default disposition for it TERMINATES the
// process with no output whatsoever: no error, no traceback, nothing deferred.
// A pass started by hand over SSH, with the session dropping hours later while
// the big disks were still verifying, took four runs down without a line
// between them and left four libvirt backup jobs open -- each of which then
// blocked every subsequent sync of that domain until an operator aborted it by
// hand. Caught, the same event stops the run, says so, and puts the domain
// back. See the sync path's own registration for the rest of that story.
//
// NOT in the list, deliberately: SIGPIPE, which main() ignores instead -- see
// there for why catching it would defeat the cleanup it exists to protect.
var stopSignals = []os.Signal{os.Interrupt, syscall.SIGTERM, syscall.SIGHUP}

// targetDigestQuietGrace is how long the target may say nothing before the
// side waiting on it remarks that it has.
//
// Longer than trace.ProgressInterval ON PURPOSE, and that is the entire reason
// this constant exists rather than the interval being used directly. The
// helper reports once per interval, so its FIRST line lands at about the same
// instant as a heartbeat timed on the same period -- and it did: a real run
// logged "still waiting for the target's digest ... silent_for=1m0s" and the
// helper's own "44.74%" in the same second, once per disk. Two lines
// contradicting each other about the same moment are worse than either alone,
// because they teach a reader that the heartbeat means nothing.
//
// Half an interval of slack loses that race without blunting the signal. A
// helper that is reporting never goes quiet this long, so the heartbeat stays
// silent for the whole of a healthy pass; one that is NOT reporting gets
// remarked on at the second tick instead of the first, which is a minute later
// in a wait measured in tens of them.
//
// Derived from the interval rather than written as 90s so the two cannot drift:
// whoever changes the reporting cadence changes this with it.
const targetDigestQuietGrace = trace.ProgressInterval * 3 / 2

// targetDigestStallBound is how long the target may say NOTHING before the
// side waiting on its digest stops waiting.
//
// SILENCE, never elapsed time. A verify of a terabyte legitimately hashes on
// the target for the better part of an hour, so no cap on how LONG a pass may
// take can be both safe for a healthy one and short enough to bound a held
// lock. What can be bounded is how long the far side may be unheard from,
// because the helper beats on a fixed clock -- one line per
// trace.ProgressInterval whatever it is doing, progress when a block
// completed and a liveness line when none did.
//
// That beat is what makes three intervals defensible. Before it the helper
// only spoke when a BLOCK finished, and a block is up to 32 MiB read in 4 MiB
// requests of three deadlined socket operations each: a helper doing exactly
// what it should could be silent for tens of minutes, so any bound safe
// against that was far too long to bound anything. The beat separates "is it
// alive" from "is it fast", and only the first is decided here. A
// legitimately slow pass runs to completion however long it takes -- that
// judgement belongs to whoever reads the liveness lines piling up against the
// same offset, not to this constant.
//
// THREE, matching pkg/remotessh's keepaliveStrikes, and for its reason: one
// missed beat is a loaded host, an unbroken run of them is a peer that is
// gone. Detection costs one tick on top, so a trip lands in [3, 4) intervals.
//
// Derived from the interval, like targetDigestQuietGrace above, so the ladder
// ProgressInterval < targetDigestQuietGrace < targetDigestStallBound moves as
// one. The helper is always this binary's own version -- nbdbridge.ProbeHelper
// refuses the run otherwise, before anything destructive -- so a bound that
// assumes the beat can never meet a helper that does not send it.
//
// THE INCIDENT THIS CLOSES: this wait had no bound at all. A target whose
// helper started and never answered parked the run forever, holding the
// target's run lock (renewed every 30s by a heartbeat that never consulted
// this wait) and an open libvirt backup job on the source that blocks every
// later checkpoint of that domain -- and, on a -verify=qemu-img run, where
// the pre-commit check still runs, a SUSPENDED production guest. Nothing
// ended it but a signal.
const targetDigestStallBound = 3 * trace.ProgressInterval

func main() {
	// Ignored, not caught, and first of all -- before anything in this process
	// can write a log line.
	//
	// Go's rule for SIGPIPE is specific: a write to a broken pipe on file
	// descriptor 1 or 2 raises it with the DEFAULT disposition, which kills the
	// process silently; on any other descriptor the write simply returns
	// EPIPE. Under contrib/runner those two descriptors are a regular file, so
	// it cannot fire. Under the agent they are a PIPE: opexec.go and fence.go
	// hand exec.Cmd a *bytes.Buffer rather than an *os.File, so os/exec gives
	// the child a pipe, and cmd.WaitDelay closes the read end sixty seconds
	// after a cancellation. A cleanup that runs past that budget -- aborting a
	// backup job, thawing a filesystem, putting a role back -- would be killed
	// by its own next log line, which is the same silent death as the hangup
	// above and in the same place: halfway through putting things back.
	//
	// Ignore rather than Notify because the handler would have to log, and
	// logging is what raises it: a caught SIGPIPE re-arms itself on the first
	// line the cleanup writes. Ignored, the write returns EPIPE, log discards
	// it (nobody is reading that pipe anyway), and the run finishes its unwind.
	//
	// The cost is that `vmsync ... | head` no longer dies when head exits. For
	// a tool whose verbs promote replicas and fence hosts, a closed pager
	// aborting the work mid-way is the worse of the two behaviours.
	signal.Ignore(syscall.SIGPIPE)

	if os.Getenv("PROFILE") == "development" {
		host := "localhost:6060"
		trace.Info("Enabling pprof for profiling", "address", host)
		go func() {
			log.Println(http.ListenAndServe(host, nil))
		}()
	}

	var cfg syncConfig

	compressArg, fenceSourceArg, netBufferArg := registerFlags(flag.CommandLine, &cfg)
	flag.Usage = printUsage
	flag.Parse()
	cfg.FenceSource = fenceSourceArg.value
	cfg.Compress = compressArg.value
	cfg.NetBuffer = netBufferArg.value

	// A flag.Var flag whose Value implements IsBoolFlag (both -compress and
	// -netbuffer, here) never consumes a following space-separated argument
	// as its value -- only "-flag=value" does that (see the flag package's
	// own documented behavior). Passing one anyway (e.g. "-compress zstd")
	// leaves "zstd" as an ordinary positional argument, which stops flag
	// parsing right there and silently drops every flag typed after it --
	// including, for example, a trailing -verify=full. vmsync takes no
	// positional arguments at all, so any leftover ones are unambiguously a
	// mistake -- fail loudly instead of silently ignoring whatever came
	// after them.
	if flag.NArg() > 0 {
		trace.Error("invalid command line", "error", fmt.Errorf("unexpected extra argument(s) %v -- if you meant to pass a value to -compress or -netbuffer, use -compress=value / -netbuffer=value (with an \"=\"), not a space", flag.Args()))
		os.Exit(2)
	}

	if cfg.ShowVersion {
		trace.Info(fmt.Sprintf("vmsync Version: %s", version.Version))
		os.Exit(0)
	}

	// The two journal flags are validated HERE, above the mode dispatch below
	// and above every sync-specific check, because unlike all of those they
	// apply to every mode: a promotion, an inversion and a sync all record
	// themselves, and all three of them exit from the block below without ever
	// reaching the validation further down.
	//
	// Refused rather than defaulted. A typo read as "off" would leave an
	// operator believing every action is being journalled while nothing is,
	// and they would find that out at the one moment the journal was the only
	// evidence left.
	if err := validateJournalLevel(cfg.Journal); err != nil {
		trace.Error("invalid -journal", "error", err)
		os.Exit(2)
	}
	if cfg.Journal == journalLevelOff {
		// Said out loud, once, on every run that asks for it. A diagnostic
		// that is off is indistinguishable from one that is failing, and the
		// difference matters to whoever later comes looking for a record that
		// is not there.
		trace.Warning("the action journal is disabled by -journal=off: this run will leave no record beside the replica's disks of what it set out to do. The replica_incomplete safety field is unaffected -- it is metadata on the domain, and it is what refuses a promotion of an interrupted copy")
	}
	if err := validateActionID(cfg.ActionID); err != nil {
		trace.Error("invalid -action-id", "error", err)
		os.Exit(2)
	}
	if cfg.ActionID == "" {
		// Minted for EVERY run, including one typed by hand. The id is what
		// joins a refusal on the DR host to the journal record of the run that
		// armed it, and a run with no id leaves a marker nobody can trace.
		//
		// A failure to mint is not fatal: an unattributed record is a far
		// smaller loss than a run that refuses to start because the system's
		// entropy pool could not be read.
		id, err := mintActionID()
		if err != nil {
			trace.Warning("could not mint a correlation id for this run; it will still act and still record itself, but its journal records and any replica_incomplete marker it leaves will carry no action id to join them by", "error", err)
		} else {
			cfg.ActionID = id
		}
	}
	trace.Debug("action id for this run", "action_id", cfg.ActionID, "journal", cfg.Journal)
	// -update-role is a mode, not a modifier: it changes one metadata field
	// on one domain and exits, syncing nothing. Handled before the
	// source-side argument check below, and before every sync-specific
	// validation, because none of it applies -- there is no compression,
	// no netbuffer, no NBD transport and no checkpoint involved, no source
	// domain is read (so -source-uri/-source-domain aren't required at
	// all), and in particular there is no requirement that the URI be
	// qemu+ssh://: that constraint exists for the data path, which this
	// never touches, so a purely local qemu:///system domain can have its
	// role set too.
	//
	// It deliberately does NOT take the run lock either. The lock is keyed
	// by SOURCE domain and exists to serialize checkpoint-chain
	// mutations, which this doesn't perform -- and blocking behind an
	// in-flight sync would be actively wrong here, since marking a domain
	// promoted or paused is exactly what an operator needs to be able to
	// do WHILE a misdirected sync is running. SetReplicationRole's own
	// re-read-before-write guard is what protects the field itself from a
	// concurrent writer.
	// The failover modes sit alongside -update-role for the same reasons
	// spelled out above it: each changes state on one or two domains and
	// exits, syncing nothing, so none of the sync-path validation applies.
	//
	// Mutually exclusive with each other and with -update-role. Combining
	// them has no meaning, and quietly running one of them would be a poor
	// way to find that out.
	{
		var chosen []cliMode
		var chosenNames []string
		for _, m := range cliModes(cfg) {
			if m.on {
				chosen = append(chosen, m)
				chosenNames = append(chosenNames, m.name)
			}
		}
		if len(chosen) > 1 {
			trace.Error("conflicting modes", "error", fmt.Errorf("%s cannot be combined; each is a separate operation", strings.Join(chosenNames, " and ")))
			os.Exit(2)
		}

		// On the handler, never on the name: a mode with no handler is one
		// handled by its own block below (modesHandledInline), and one that
		// reaches here with neither would exit 0 having done nothing. See
		// cliMode.
		if len(chosen) == 1 && chosen[0].run != nil {
			trace.SetDebug(cfg.Debug)
			// stopSignals, not a list of its own: this site is the one that
			// was missed when SIGHUP was added to the sync path, and these
			// are the verbs that change a replica's role.
			ctx, stop := signal.NotifyContext(context.Background(), stopSignals...)
			defer stop()

			// The operator's veto, ahead of every verb that does
			// something. One gate here rather than one inside each
			// handler: cliModes is the whole list, so a mode added later
			// is covered the day it is added, and the read-only verbs are
			// named in an allowlist where their exemption is visible.
			if err := refuseExcludedMode(cfg, chosen[0].name); err != nil {
				trace.Error(strings.TrimPrefix(chosen[0].name, "-"), "error", err)
				os.Exit(1)
			}
			if err := chosen[0].run(ctx); err != nil {
				// Nothing was done, so this must not read as a failure. The
				// caller most likely to care is the agent: a terminal result
				// burns the operation's id permanently, and "another vmsync
				// was busy" is the one outcome that deserves another go.
				if errors.Is(err, util.ErrLockHeld) {
					trace.Warning("standing down: another vmsync is already working on this domain, and nothing was changed -- retry once it finishes",
						"vm", cfg.TargetDomain, "error", err)
					os.Exit(util.ExitBusy)
				}
				trace.Error(strings.TrimPrefix(chosen[0].name, "-"), "error", err)
				os.Exit(1)
			}
			os.Exit(0)
		}
	}

	if cfg.ReleasePromotion {
		relDomain := cfg.TargetDomain
		if relDomain == "" {
			relDomain = cfg.SourceDomain
		}
		if cfg.TargetURI == "" || relDomain == "" {
			trace.Error("invalid release-promotion configuration", "error", fmt.Errorf("-%s needs -target-uri and -target-domain (or -source-domain) naming the copy whose promotion record to release", libvirtsync.FlagReleasePromotion))
			os.Exit(2)
		}
		// Gated here rather than at the dispatch above: this mode is one of
		// the two cliModes leaves without a handler (modesHandledInline),
		// because it needs an exit code the shared dispatch cannot give.
		if err := refuseExcludedMode(cfg, "-"+libvirtsync.FlagReleasePromotion); err != nil {
			trace.Error(libvirtsync.FlagReleasePromotion, "error", err)
			os.Exit(1)
		}
		mgr, err := libvirtsync.Connect(cfg.TargetURI)
		if err != nil {
			trace.Error("release-promotion: connect to libvirt", "uri", cfg.TargetURI, "error", err)
			os.Exit(1)
		}
		defer mgr.Close()

		// Journalled like -update-role, and for a sharper version of the same
		// reason: this record IS the authorisation for whatever destructive
		// command follows it. Everything else in the journal says what vmsync
		// did; this says what a person decided, and it is the only place that
		// decision is written down at all. Explicit rather than deferred
		// because both paths exit the process.
		relCtx := context.Background()
		journal := newLocalDomainRecorder(cfg, mgr, cfg.TargetURI, relDomain)
		journal.Intent(relCtx, journalVerbReleasePromotion, map[string]string{"uri": cfg.TargetURI})

		released, err := libvirtsync.ReleasePromotionTrace(mgr, relDomain)
		if err != nil {
			finishAction(relCtx, journal, err, nil)
			trace.Error("release-promotion: refused", "vm", relDomain, "error", err)
			os.Exit(1)
		}
		if released == "" {
			// A no-op is a success, not a failure: an operator who reaches for
			// this after an -invert already cleared the trace, or against a
			// replica that was never promoted, has nothing left to do and
			// should be told so rather than made to wonder what went wrong.
			finishAction(relCtx, journal, nil, map[string]string{"released": ""})
			trace.Info("no promotion record to release; this copy has none recorded", "vm", relDomain, "uri", cfg.TargetURI)
			os.Exit(0)
		}
		finishAction(relCtx, journal, nil, map[string]string{"released": released})
		// ERROR level, on a command that succeeded, and deliberately. This line
		// is the last thing that will ever say those disks held live data: the
		// field is gone, and the -force-clean or -restore-restore-point that
		// follows will report only a role. If a promotion later turns out to
		// have been thrown away, this is the entry that explains why nothing
		// refused it.
		trace.Error("released this copy's promotion record -- it has been declared disposable, and nothing will now refuse a sync, restore or force-clean over it",
			"vm", relDomain, "uri", cfg.TargetURI, "was_promoted_at", released)
		os.Exit(0)
	}

	if cfg.UpdateRole != "" {
		// Validated before connecting, so a typo costs an immediate,
		// readable error rather than a libvirt round trip first.
		if err := libvirtsync.ValidateRole(cfg.UpdateRole); err != nil {
			trace.Error("invalid update-role configuration", "error", err)
			os.Exit(2)
		}
		roleDomain := cfg.TargetDomain
		if roleDomain == "" {
			roleDomain = cfg.SourceDomain
		}
		if cfg.TargetURI == "" || roleDomain == "" {
			trace.Error("invalid update-role configuration", "error", fmt.Errorf("-update-role needs -target-uri and -target-domain (or -source-domain) naming the domain whose role to set"))
			os.Exit(2)
		}
		// The other inline mode, gated here for the same reason.
		//
		// Yes, this means an excluded domain's role cannot be changed
		// until the exclusion is lifted, and that is the intent rather
		// than an oversight: "vmsync will not act on it" has to include
		// vmsync's own metadata, or the field means less than it says.
		// There is no deadlock -- the remedy is `virsh metadata`, which
		// needs nothing from vmsync.
		if err := refuseExcludedMode(cfg, "-update-role"); err != nil {
			trace.Error("update-role", "error", err)
			os.Exit(1)
		}
		mgr, err := libvirtsync.Connect(cfg.TargetURI)
		if err != nil {
			trace.Error("update-role: connect to libvirt", "uri", cfg.TargetURI, "error", err)
			os.Exit(1)
		}
		defer mgr.Close()

		// Journalled explicitly rather than from a defer, because this mode
		// exits the process on both paths and a deferred record would never be
		// written on either. The ctx is a fresh Background: -update-role is one
		// metadata call and registers no signal handling of its own, so there
		// is none to inherit.
		//
		// It is a one-field metadata write, and it is journalled for the same
		// reason the destructive verbs are: -update-role=target is what makes a
		// paused or restored replica syncable again, so it is the step that
		// precedes somebody's replica being overwritten, and it is invisible
		// everywhere else once the terminal is closed.
		roleCtx := context.Background()
		journal := newLocalDomainRecorder(cfg, mgr, cfg.TargetURI, roleDomain)
		journal.Intent(roleCtx, journalVerbUpdateRole, map[string]string{
			"role": cfg.UpdateRole,
			"uri":  cfg.TargetURI,
		})

		// target and none are the two destinations that hand this domain back
		// to the replication machinery: target is what TargetRoleAllowsSync
		// permits outright, and none returns it to the no-role-recorded state
		// that same gate also treats as permission. Every other destination --
		// paused, fenced, source, promoted -- leaves the copy protected or
		// makes it the primary, so none of them needs asking about.
		//
		// This is the step the whole trace exists to interpose on, because it
		// is where a copy that served live stops being protected. Refused
		// rather than waved through with a warning: a warning on a command that
		// then succeeds is read after the fact, and the next thing to run is a
		// scheduled sync.
		//
		// Journalled BEFORE the check, deliberately, so the refusal is on the
		// record too -- an operator who tried three times to re-target a copy
		// that served production is exactly the history somebody needs later.
		if cfg.UpdateRole == libvirtsync.RoleTarget || cfg.UpdateRole == libvirtsync.RoleNone {
			servedLive, traceErr := libvirtsync.ReadPromotionTrace(mgr, roleDomain)
			if traceErr != nil {
				finishAction(roleCtx, journal, traceErr, nil)
				trace.Error("update-role: read promotion history", "vm", roleDomain, "error", traceErr)
				os.Exit(1)
			}
			if err := libvirtsync.ServedLiveAllowsOverwrite(servedLive, fmt.Sprintf("record it as replication_role=%s, which is what makes it syncable again", cfg.UpdateRole)); err != nil {
				finishAction(roleCtx, journal, err, nil)
				trace.Error("update-role: refused", "vm", roleDomain, "role", cfg.UpdateRole, "error", err)
				os.Exit(1)
			}
		}

		previous, droppedFence, err := libvirtsync.SetReplicationRole(mgr, roleDomain, cfg.UpdateRole)
		// The armed fence this write discarded, if it discarded one. Journalled
		// because the log line SetReplicationRole emits is the only other trace,
		// and no role change puts the token back.
		//
		// Built BEFORE the error check, and recorded on the failure path too:
		// SetReplicationRole hands the dropped token back alongside an error on
		// the autostart failure, which is precisely the path where the metadata
		// write already happened. See SetReplicationRole.
		outcome := map[string]string{}
		if droppedFence != "" {
			outcome["dropped_fence_id"] = droppedFence
		}
		if err != nil {
			finishAction(roleCtx, journal, err, outcome)
			trace.Error("update-role: set replication role", "vm", roleDomain, "role", cfg.UpdateRole, "error", err)
			os.Exit(1)
		}
		outcome["previous_role"] = previous
		finishAction(roleCtx, journal, nil, outcome)
		displayRole := func(r string) string {
			if r == "" || r == libvirtsync.RoleNone {
				return "(none)"
			}
			return r
		}
		trace.Info("replication role updated", "vm", roleDomain, "uri", cfg.TargetURI, "from", displayRole(previous), "to", displayRole(cfg.UpdateRole))
		os.Exit(0)
	}

	if cfg.SourceURI == "" || cfg.TargetURI == "" || cfg.SourceDomain == "" {
		flag.Usage()
		os.Exit(2)
	}
	if cfg.TargetDomain == "" {
		cfg.TargetDomain = cfg.SourceDomain
	}
	// Parsed here rather than where it is first used, for the same reason
	// -target-disk-owner is: the first place it would otherwise be read is
	// after the whole disk copy, and refusing a typo'd retention value at
	// that point would throw away the run that just paid for it.
	retentionPolicy, retentionErr := restorepoint.ParsePolicy(cfg.Retention)
	if retentionErr != nil {
		trace.Error("invalid -retention", "error", retentionErr)
		os.Exit(2)
	}
	cfg.RetentionPolicy = retentionPolicy
	if cfg.RetentionPolicy.Enabled() {
		// Said out loud on every run that asks for it. A feature whose whole
		// value is "there will be a copy to go back to tomorrow" should never
		// be something an operator has to infer from the absence of errors.
		trace.Info("restore points enabled", "retention", cfg.RetentionPolicy.String(), "keep", cfg.RetentionPolicy.Count, "interval", cfg.RetentionPolicy.Interval.String(), "kept_per", "target domain")
	}

	// Parsed and floored here, for the same reason -retention is: this value
	// decides that a full-size copy of a replica gets deleted, and the first
	// place it would otherwise be read is on a target host, mid-run.
	//
	// The floor is the substance of the check rather than a sanity limit. A
	// mistyped "0h", or a "30" that the operator meant as days and
	// ParseDuration will not accept at all, are the two ways this flag could
	// sweep an aside made minutes ago -- which is the aside that is still the
	// recovery for the rebuild that made it.
	if cfg.ReclaimLeftoversAfter != "" {
		d, err := time.ParseDuration(cfg.ReclaimLeftoversAfter)
		switch {
		case err != nil:
			trace.Error("invalid -reclaim-leftovers-after", "error", fmt.Errorf("-reclaim-leftovers-after %q is not a duration: write it as a number and a unit, e.g. 720h for thirty days (note that Go durations have no day unit): %w", cfg.ReclaimLeftoversAfter, err))
			os.Exit(2)
		case d < minReclaimLeftoversAfter:
			trace.Error("invalid -reclaim-leftovers-after", "error", fmt.Errorf("-reclaim-leftovers-after %q is %s, under the %s floor: these files are the documented recovery for a rebuild that died half way, so a value short enough to remove one made during the same working day is refused rather than obeyed", cfg.ReclaimLeftoversAfter, d, minReclaimLeftoversAfter))
			os.Exit(2)
		}
		cfg.ReclaimLeftoversAfterDur = d
		trace.Info("reclaiming displaced sets is enabled: runs will remove the disks a -reinit renamed aside, staged copies an interrupted restore left, and restore-point stores a -reinit moved aside, once they are older than this",
			"older_than", d.String(), "note", "a replica marked incomplete is never reclaimed, because what was set aside there may be the only complete copy of a disk")
	}

	// Fault injection, off in every real run. Validated before anything else
	// touches a domain so a typo cannot masquerade as a normal sync, and
	// announced at WARNING so a run doing this is never mistaken for one that
	// is not -- the whole point of it is to make vmsync fail, and a reader
	// finding that failure in a log needs to see why in the same place.
	if err := libvirtsync.ValidateTestFault(cfg.TestFault); err != nil {
		trace.Error("invalid -test", "error", err)
		os.Exit(2)
	}
	if err := validateFreezeTimeout(cfg.FreezeTimeoutSec); err != nil {
		trace.Error("invalid -freeze-timeout", "error", err)
		os.Exit(2)
	}
	if cfg.TestFault != "" {
		libvirtsync.TestFault = cfg.TestFault
		// The stall fault does not fail the run, it never ends it at all, so
		// the usual wording would be wrong about the one thing an operator
		// reading this needs to know. See TestFaultStallAfterLock.
		what := "this run will deliberately fail, and is not a replication anybody should rely on"
		if cfg.TestFault == libvirtsync.TestFaultStallAfterLock {
			what = "this run will take the target-side run lock and then hang for ever on purpose; it has to be killed, and it is not a replication anybody should rely on"
		}
		trace.Warning("FAULT INJECTION ACTIVE: "+what, "test", cfg.TestFault)
	}

	// Validated whether or not -reinit was passed, so a typo is caught at
	// the point it is written rather than lying dormant until the day a
	// -reinit-after-failures threshold trips and silently falls back to
	// deleting disks the operator meant to keep.
	switch cfg.ReplacedDiskAction {
	case replacedDiskDelete, replacedDiskRename:
	default:
		trace.Error("invalid -replaced-disk-action", "error", fmt.Errorf("-replaced-disk-action must be %q or %q, not %q", replacedDiskRename, replacedDiskDelete, cfg.ReplacedDiskAction))
		os.Exit(2)
	}

	// Validated here rather than where it is used: the first place it would
	// otherwise be parsed is after the full disk copy, and refusing a typo'd
	// owner at that point would throw away the whole run.
	if _, err := util.ParseDiskOwner(cfg.TargetDiskOwner); err != nil {
		trace.Error("invalid -target-disk-owner", "error", err)
		os.Exit(2)
	}
	if cfg.Compress != "" {
		if err := nbdbridge.ValidateCompressAlgo(cfg.Compress); err != nil {
			trace.Error("invalid compress configuration", "error", err)
			os.Exit(2)
		}
		// Empty means "the operator did not choose", so resolve it to this
		// algorithm's default before validating -- otherwise an unset level
		// would be rejected as not a zstd number.
		cfg.CompressLevel = streamrelay.ResolveLevel(streamrelay.Algo(cfg.Compress), cfg.CompressLevel)
		if err := nbdbridge.ValidateCompressLevel(cfg.Compress, cfg.CompressLevel); err != nil {
			trace.Error("invalid compress-level configuration", "error", err)
			os.Exit(2)
		}
	}
	if cfg.NetBuffer != "" {
		if _, _, err := nbdbridge.ParseNetBufferSpec(cfg.NetBuffer); err != nil {
			trace.Error("invalid netbuffer configuration", "error", err)
			os.Exit(2)
		}
	}
	if cfg.IODepth < 1 {
		trace.Error("invalid io-depth configuration", "error", fmt.Errorf("-io-depth must be at least 1, got %d", cfg.IODepth))
		os.Exit(2)
	}
	// Parsed here purely to reject a malformed value before doing any work;
	// the result is discarded and re-parsed in run(), where the disk count
	// needed to actually choose a port is finally known. Re-parsing is a
	// string split -- cheaper than threading a parsed type through the CLI
	// config, which is meant to hold plain flag values.
	if _, err := portalloc.ParseSpec(cfg.SourceNBDPortSpec, portalloc.DefaultSourceAutoLow, portalloc.DefaultSourceAutoHigh); err != nil {
		trace.Error("invalid source-nbd-port configuration", "error", err)
		os.Exit(2)
	}
	if _, err := portalloc.ParseSpec(cfg.TargetNBDPortSpec, portalloc.DefaultTargetAutoLow, portalloc.DefaultTargetAutoHigh); err != nil {
		trace.Error("invalid target-nbd-port configuration", "error", err)
		os.Exit(2)
	}
	switch cfg.Verify {
	case "", verifyModeFast, verifyModeFull, verifyModeQemuImg:
	default:
		trace.Error("invalid verify configuration", "error", fmt.Errorf("-verify must be %q, %q or %q (or omitted to disable verification), got %q",
			verifyModeFast, verifyModeFull, verifyModeQemuImg, cfg.Verify))
		os.Exit(2)
	}
	// Refused rather than ignored. Ignoring it would leave an operator
	// believing their replicas repair themselves automatically, which is
	// exactly the belief that makes a silent no-op expensive: the flag would
	// sit in a systemd unit for months and be discovered the night it was
	// needed. It is also how a recorded failure gets cleared, so without
	// -verify it could clear a finding it never re-proved.
	if cfg.VerifyFailureReinit && cfg.Verify == "" {
		trace.Error("invalid verify configuration", "error", errors.New("-verify-failure-reinit needs -verify: it reacts to a verification failure, and without a verification there is nothing for it to react to"))
		os.Exit(2)
	}
	// Same rule, and a worse no-op than the one above. -use-ssh tunnels the
	// BRIDGED connection through the existing SSH connection, and the bridge
	// is -compress/-netbuffer; with neither of those there is no bridge to
	// tunnel, and every place that reads cfg.UseSSH sits inside a
	// bridgeCfg.Enabled() branch. So the flag did nothing at all, silently,
	// while the NBD traffic it was passed to protect crossed the network in
	// the clear -- the one no-op whose cost is not merely a surprise later but
	// a false belief about what is on the wire now.
	//
	// Refused because two other places already say it is: the agent's own
	// profile validation (cmd/vmsync-agent/profile.go) and docs/HOWTO.md
	// both state that -use-ssh without a bridge flag is rejected. The engine
	// was the only one of the three that did not do it, so an operator
	// invoking vmsync directly got the no-op its documentation told them was
	// impossible.
	if err := useSSHWithoutBridgeRefusal(cfg); err != nil {
		trace.Error("invalid transport configuration", "error", err)
		os.Exit(2)
	}
	// -test=corrupt-after-commit deliberately damages the replica, and -verify is
	// what turns that damage into a test result. Without it the run would
	// corrupt the target, report success, and leave a replica that every later
	// run treats as good -- so this combination is refused rather than
	// warned about. See TestFaultCorruptAfterCommit.
	if cfg.TestFault == libvirtsync.TestFaultCorruptAfterCommit && cfg.Verify == "" {
		trace.Error("invalid test configuration", "error", fmt.Errorf("-test=%s needs -verify: the fault exists to make a verification fail, and without one it would corrupt the replica and then report success",
			libvirtsync.TestFaultCorruptAfterCommit))
		os.Exit(2)
	}
	// -test=relay-gap waits between the copy and the verify, so without a
	// verify nothing would need the source relay after the wait and the run
	// would pass whatever the keepalive did. See TestFaultRelayGap.
	if cfg.TestFault == libvirtsync.TestFaultRelayGap && cfg.Verify == "" {
		trace.Error("invalid test configuration", "error", fmt.Errorf("-test=%s needs -verify: the fault makes the wait before the verify longer than the source relay's idle lease, and without a verify nothing needs that relay afterwards",
			libvirtsync.TestFaultRelayGap))
		os.Exit(2)
	}
	// Absolute, or it is not the directory anybody meant. A relative value
	// resolves against whatever the SSH session's working directory happens to
	// be -- root's home, normally -- so the exports would work, the sockets
	// would be somewhere nobody looks, and the reclaim would never find an
	// abandoned one because it searches for a path that no longer matches.
	// Silently-wrong-but-functional is the worst outcome available here, so it
	// is refused at startup instead.
	if !path.IsAbs(cfg.TargetRuntimeDir) {
		trace.Error("invalid target runtime directory", "error", fmt.Errorf("-target-runtime-dir %q must be an absolute path: it names a directory on the TARGET host, and a relative one would resolve against whatever directory the ssh session lands in", cfg.TargetRuntimeDir))
		os.Exit(2)
	}

	trace.SetDebug(cfg.Debug)

	// Scoped to the source domain, not source+target: the shared, non-
	// reentrant resource two concurrent invocations would collide on first
	// is the SOURCE domain's checkpoint chain (proven by a real collision:
	// two processes both got "checkpoint already exists" creating the same
	// checkpoint name at once), so that's what needs protecting regardless
	// of which target either one is writing to. Acquired before any libvirt
	// connection at all, and before -reinit-after-failures's own metadata
	// read just below, so a losing invocation does the least possible work
	// before backing off. Genuine contention (util.ErrLockHeld, i.e.
	// another vmsync really is running for this domain) is not a sync
	// failure: exits 0, doesn't count toward -reinit-after-failures, and
	// (since run() is never called) never touches -prometheus-textfile
	// either -- a clean no-op skip, the same way the wrapper script's own
	// lock already treats "another instance is already running". Any
	// OTHER error (can't create/open the lock file -- e.g. a read-only or
	// permission-denied /run, or the lock file being repeatedly replaced
	// out from under acquisition attempts) means something is actually
	// broken, not that a peer is running: treating that the same way used
	// to silently and permanently stop replication for this domain, since
	// run() is never called, so -prometheus-textfile is never touched and
	// vmsync_sync_state keeps reporting whatever the last successful run
	// left behind -- with the process itself still reporting a clean exit
	// 0 and a log line claiming the benign case.
	lockFile, err := util.AcquireRunLock(runLockDir, cfg.SourceDomain)
	if err != nil {
		if errors.Is(err, util.ErrLockHeld) {
			// ExitBusy, not 0. Nothing was done, and a caller must be able to
			// tell that apart from a sync that ran. Exiting 0 here is what let
			// a restarted agent -- whose in-flight bookkeeping is memory-only
			// -- launch a second vmsync per interval and record each phantom
			// as a SUCCESS, so metrics, the UI and the journal all showed
			// healthy replication while nothing was being copied.
			trace.Info("another vmsync is already syncing this domain, standing down without touching anything", "domain", cfg.SourceDomain, "error", err)
			os.Exit(util.ExitBusy)
		}
		trace.Error("failed to acquire run lock for domain -- this is not lock contention, something is actually broken (permissions, a read-only lock directory, or the lock file being repeatedly replaced)", "domain", cfg.SourceDomain, "error", err)
		os.Exit(1)
	}
	defer lockFile.Close()

	// Stamp who holds this lock into the lock file itself.
	//
	// The lock file is otherwise always empty, and it is the only record whose
	// lifetime is tied to the process it describes: only the exclusive holder
	// can write it, the kernel releases the lock with the holder however it
	// dies, and /run is tmpfs so a reboot clears the whole namespace. That is
	// what lets vmsync-agent tell "a sync I started and forgot about across a
	// restart" from "a stale file", without ever probing the lock itself --
	// probing would mean acquiring it, which is the very skip it would be
	// trying to detect.
	//
	// Best-effort on purpose. This is provenance, not correctness: a failure
	// here costs an agent one wasted process spawn later, and refusing to sync
	// because a diagnostic could not be written would be the wrong trade.
	identity := util.NewRunLockIdentity("sync", cfg.SourceDomain,
		util.ReplicaHost(cfg.TargetURI, cfg.LocalHostName)+":"+cfg.TargetDomain,
		cfg.RunID, time.Now().Unix())
	if err := util.WriteRunLockIdentity(lockFile, identity); err != nil {
		trace.Warning("could not record this process's identity in its run lock; an agent restarting during this sync may launch a second one, which will stand down harmlessly",
			"domain", cfg.SourceDomain, "error", err)
	}

	// -ignore-external-snapshot's whole point is to skip cleanly, not just
	// sync anyway -- so this has to happen before run() is ever called: its
	// -prometheus-textfile defer is registered inside run(), and once that's
	// registered, any return path (including a deliberate early one) writes
	// a metrics record. Checked after the run lock (so only one process per
	// domain pays for the extra libvirt round trip) but before everything
	// else, so a skip here does the least possible work, same reasoning as
	// the run-lock skip above.
	//
	// The disks are asked, not libvirt's list of snapshots, which misses a
	// snapshot taken with --no-metadata and keeps one whose overlay was merged
	// back: see libvirtsync.SourceSnapshotOverlays. A check that fails does
	// not skip, because a skip is silent and a domain skipped for a reason
	// nobody can see stops replicating without a word.
	if cfg.IgnoreExternalSnapshot {
		overlays, err := libvirtsync.SourceSnapshotOverlaysViaReconnect(cfg.SourceURI, cfg.SourceDomain)
		if err != nil {
			trace.Warning("unable to tell whether the source domain runs on an external snapshot, proceeding with sync", "domain", cfg.SourceDomain, "error", err)
		} else if len(overlays) > 0 {
			trace.Info("the source domain runs on an external snapshot taken since the last sync and -ignore-external-snapshot is set, skipping sync", "domain", cfg.SourceDomain, "disks", libvirtsync.SnapshotOverlaysText(overlays))
			os.Exit(0)
		}
	}

	// -force-clean is a -reinit that also removes obstacles, so it turns the
	// flag on rather than duplicating everything the reinit path already does
	// -- the disk removal, the restore point sweep, the ownership carry-over.
	//
	// Not marked ReinitAutomatic: that flag means "nobody asked for this", and
	// it is what stops -reinit-after-failures quietly discarding restore
	// points. Somebody typed this one, so the ordinary rules about what a
	// deliberate reinit takes with it apply.
	if cfg.ForceClean && !cfg.Reinit {
		trace.Warning("-force-clean implies -reinit")
		cfg.Reinit = true
	}

	// Consecutive failure count lives in the target domain's own vmsync
	// metadata (alongside last_checkpoint/last_sync_timestamp), not in local
	// state -- so it survives being tracked from a different host and stays
	// in one place with the rest of vmsync's bookkeeping.
	//
	// Exactly ONE thing is exempt from this counter: a verification that ran
	// and found the images different (isVerifyMismatch). Auto-reinit answers
	// a failure by discarding the checkpoint chain and recopying, which for
	// a corruption finding would destroy the evidence before anybody saw it.
	//
	// Everything else on a -verify run counts. Gating the exemption on
	// `cfg.Verify != ""` -- "verification was REQUESTED" -- is not the same
	// question at all: it would exempt the SSH session that died, the copy
	// that failed, the preflight refusal, and the checkpoint-chain
	// inconsistency that contrib/bench/bench.sh's Stage 3 uses as the
	// canonical thing auto-reinit exists to heal. An operator running
	// -verify on their scheduled syncs, which is the whole point of having
	// it, would then have -reinit-after-failures silently doing nothing:
	// nothing would ever be counted, so the threshold would never be hit.
	//
	// The codebase already draws this line elsewhere -- verificationRan()
	// exists because cfg.Verify alone stays true for a run that never
	// reached the compare at all.
	if cfg.ReinitAfterFailures > 0 {
		failures, err := libvirtsync.ReadTargetFailureCount(cfg.TargetURI, cfg.TargetDomain)
		if err != nil {
			trace.Warning("unable to read failure count from target metadata", "error", err)
		} else if failures >= cfg.ReinitAfterFailures {
			trace.Warning("reinit-after-failures threshold reached, forcing reinit", "consecutive_failures", failures, "threshold", cfg.ReinitAfterFailures)
			cfg.Reinit = true
			// Recorded, because a reinit nobody asked for must not be allowed
			// to discard restore points. See the sweep in run().
			cfg.ReinitAutomatic = true
		}
	}

	// run() logs the failure itself, from a defer positioned to fire just
	// before it writes the Prometheus textfile -- see that defer's own
	// comment. Logging it again here would both duplicate the line and, more
	// to the point, be too late to be counted in vmsync_error_count.
	//
	// The RecordTargetSyncFailure bookkeeping below genuinely cannot move
	// into run(): it must only happen once run() has definitively failed, by
	// which point the textfile is already written. Its own warning on failure
	// is therefore still uncounted -- an accepted, narrow gap (it reports a
	// problem writing the failure counter, not a problem with the sync
	// itself, and the sync's failure is already recorded in
	// vmsync_sync_state).
	// Plain assignment, not ":=": err is already declared at this scope by the
	// run-lock acquisition above.
	err = run(cfg)
	// The verify-failure ladder: one full recopy, one more verify, then stop.
	//
	// Placed here, around run() rather than inside it, because a repair IS an
	// ordinary vmsync run -- a -reinit with -verify -- and the alternative is
	// threading a second copy-and-compare through the middle of a function
	// that has already set up, torn down and reported on one. run() takes its
	// config by value, releases its target lock and unregisters its signal
	// handler on return (defer targetLock.Close(), defer signal.Stop), so a
	// second call starts from a clean slate. What it does NOT do is start over
	// silently: the first attempt has already written its own metrics record
	// and, if it found a mismatch, the finding on the target domain.
	//
	// Triggered on the error rather than on the folded verification outcome,
	// which is a real if narrow asymmetry: on a multi-disk run where one disk
	// mismatched and another failed for an unrelated reason, the drain may
	// return the unrelated error, so the finding is recorded (correctly) but
	// the ladder does not fire. That is the safe direction. A run that was
	// both wrong about the data and broken in its mechanism is a poor
	// candidate for an automatic full recopy, and the record left behind means
	// the next scheduled run picks the repair up anyway.
	if err != nil && cfg.VerifyFailureReinit && isVerifyMismatch(err) {
		err = repairAfterVerifyFailure(cfg, err)
	}
	if err != nil {
		// The target-side counterpart of the source-lock skip above, and it
		// exits the same way for the same reason: nothing was touched, no
		// failure counted, and (see run()'s metrics defer) no metrics record
		// written -- but ExitBusy rather than 0, so the caller can tell "stood
		// down" from "ran". Left as 0, this is the same phantom-success hole
		// as the source lock, reached whenever two sources replicate into one
		// target host.
		if errors.Is(err, util.ErrLockHeld) {
			trace.Info("another vmsync is already working on this target, standing down without touching anything", "vm", cfg.TargetDomain, "error", err)
			os.Exit(util.ExitBusy)
		}
		// A source busy with somebody else's job, for the same reasons. WARNING
		// rather than INFO because nothing guarantees that job ever ends: a
		// block commit nobody pivots holds replication up until someone looks.
		if errors.Is(err, libvirtsync.ErrSourceJobRunning) {
			trace.Warning("standing down without touching anything: the source is busy", "vm", cfg.SourceDomain, "error", err)
			os.Exit(util.ExitBusy)
		}
		// A previous run's commit that is still writing the replica, for the
		// same reasons, and at WARNING for the same one: nothing guarantees
		// that commit ever ends, and one wedged on the replica's storage holds
		// replication up until someone looks.
		if errors.Is(err, errReplicaCommitRunning) {
			trace.Warning("standing down and leaving the replica as it is: a previous run's commit is still writing it", "vm", cfg.TargetDomain, "error", err)
			os.Exit(util.ExitBusy)
		}
		// A role refusal is exempt for the same reason run-lock contention is
		// (see the lock's own comment above): it is not a broken sync. The
		// role gate is an administrative state, it says nothing about whether
		// the incremental mechanism works, and the reinit this counter would
		// eventually force is refused by that same gate -- so the count could
		// only ever climb. It would also do real damage: a non-zero
		// failure_count blocks promotion, so a replica deliberately paused
		// (by -update-role=paused, or by a restore, which pauses precisely so
		// the next sync does NOT overwrite what was just rolled back) would
		// slowly become unpromotable because the scheduler kept being told no.
		// The run still exits 1 and still reports vmsync_sync_state=failure:
		// what is wrong is only counting it against the domain.
		//
		// A verification that RAN and found a difference is exempt for a
		// related but distinct reason: it is not a broken sync either, it is
		// a finding about the data, and the reinit this counter would force
		// is precisely the wrong response to one. A compare that could not
		// run is NOT exempt -- that is a broken sync like any other. See
		// isVerifyMismatch.
		//
		// A recorded-verification-failure refusal is exempt for the role
		// gate's reason exactly: it is an administrative state, the reinit this
		// counter would force is refused by that same gate, so the count could
		// only climb without ever triggering anything. Worse here than for a
		// role, in fact -- a non-zero failure_count is itself reported by
		// evidenceProblems, so the counter would pile a "may be stale" verdict
		// on top of the "may be wrong" one that is the actual finding, and an
		// operator reading the promotion assessment would see two problems
		// where there is one. See ErrVerifyStateRefusesSync.
		// An unreachable NBD export is exempt for a reason of its own, and it
		// is the sharpest of the four: nothing this error can mean is fixed by
		// what the counter would eventually force. A firewall between the
		// hosts, a bind address that does not cover the route, a bridge that
		// is not relaying, an export that bound its port and then died -- a
		// forced full resync addresses none of them. So the count would climb
		// until it triggered a full recopy that cannot help, and a non-zero
		// failure_count blocks promotion the whole time it is climbing.
		//
		// Note this exempts the died-after-binding case too, which is a real
		// broken-mechanism failure. That is deliberate rather than overlooked:
		// a dial that gets no handshake cannot tell that apart from
		// unreachable, and a reinit does not repair it either, so the
		// exemption is right whichever cause it was. See
		// nbdsync.ErrExportUnreachable.
		// A served-live refusal is exempt for the role gate's reason, taken one
		// step further. It is an administrative state; the reinit this counter
		// would force is refused by the same check, so the count could only
		// climb without ever triggering anything; and the one thing that clears
		// it is a person typing -release-promotion, which no amount of counting
		// brings closer. It is also the exemption whose absence would do the
		// most harm: the domain holding the trace is a copy that served
		// production, a non-zero failure_count is itself reported by
		// evidenceProblems, so counting these would make the copy an operator
		// most needs to be able to promote progressively less promotable the
		// longer nobody noticed. See ErrServedLive.
		// A target that cannot be redefined is exempt for the role gate's reason
		// again: a snapshot or a managed save image on the replica is a state
		// only an operator removes, and the reinit this counter would force is
		// refused by the same check. Counted, it would also turn the first sync
		// after the operator removed it into a full copy that an incremental
		// would have done. See ErrTargetCannotBeRedefined.
		// A run a signal stopped before its copy could be recorded is exempt
		// because it says nothing about the replica: somebody stopped the run.
		// Counted, every restart of whatever launches the syncs would bring a
		// healthy replica one step closer to a full copy. See
		// errStoppedBeforeRecording.
		if cfg.ReinitAfterFailures > 0 && !isVerifyMismatch(err) &&
			!errors.Is(err, libvirtsync.ErrRoleRefusesSync) &&
			!errors.Is(err, libvirtsync.ErrExcludeRefusesSync) &&
			!errors.Is(err, libvirtsync.ErrVerifyStateRefusesSync) &&
			!errors.Is(err, libvirtsync.ErrServedLive) &&
			!errors.Is(err, libvirtsync.ErrTargetCannotBeRedefined) &&
			!errors.Is(err, nbdsync.ErrExportUnreachable) &&
			!errors.Is(err, errThawFailed) &&
			!errors.Is(err, errStoppedBeforeRecording) {
			if count, rerr := libvirtsync.RecordTargetSyncFailure(cfg.TargetURI, cfg.TargetDomain); rerr != nil {
				trace.Warning("failed to record sync failure in target metadata", "error", rerr)
			} else if count == 0 {
				// A recorded failure is never 0, so there was no target VM to
				// record it on. missingTargetReinit is what covers that case.
				trace.Info("the target VM does not exist, so this failure could not be counted; the next run with -reinit-after-failures rebuilds if this one left anything behind", "vm", cfg.TargetDomain)
			} else {
				trace.Info("recorded sync failure in target metadata", "consecutive_failures", count)
			}
		}
		os.Exit(1)
	}
	// On success, failure_count is already reset to 0 as part of the normal
	// UpdateSyncMetadata call in run() -- nothing further to do here.
}

// ErrCallTimedOut distinguishes callWithTimeout giving up on its own
// deadline from fn itself returning a real error. Only the former leaves
// fn's goroutine still potentially running in the background (see
// callWithTimeout's own doc comment) -- a caller also holding a
// *libvirt.Domain/*libvirt.Connect handle fn operated on must treat
// errors.Is(err, ErrCallTimedOut) as "this handle may still be in use by
// an abandoned goroutine" and avoid ever Free()/Close()-ing it afterward,
// or risk a native use-after-free the moment that goroutine's cgo call
// eventually does return and touches memory Go has already released. A
// real error from fn carries no such risk: fn already returned, so its
// goroutine is already exiting on its own.
var ErrCallTimedOut = errors.New("underlying goroutine abandoned, may still be running")

// How long each source-domain call is given before its goroutine is
// abandoned. Separate values because they wait on different things.
const (
	// srcDomCallTimeout covers the libvirt-side cleanup calls: resume the
	// VM, abort the backup job, destroy the domain, delete a checkpoint.
	// libvirt either answers these promptly or is wedged, so waiting longer
	// buys nothing and delays the cleanup path after something has already
	// gone wrong.
	srcDomCallTimeout = 5 * time.Second

	// thawCallTimeout covers the filesystem thaw, and is longer on purpose.
	//
	// The thaw is the only call here that waits on the guest's own agent
	// rather than on libvirt, so its latency tracks how busy the GUEST is --
	// a loaded database flushing on FSThaw can take several seconds without
	// anything being wrong. At five seconds a merely-busy agent was
	// indistinguishable from a hung one, and abandoning the call recorded a
	// degradation for a guest that thawed a second later.
	//
	// Giving up still has to happen eventually: the point of the timeout is
	// that run() cannot block forever on a guest that will never answer.
	// Fifteen seconds is chosen to sit well past the agent latency actually
	// observed on a healthy-but-loaded guest, while still bounded.
	thawCallTimeout = 15 * time.Second
)

// thawState is what is known about this run's single thaw attempt.
//
// Three states rather than a bool because "the guest is frozen" and "we
// stopped waiting to find out" are different facts with different actions.
// The first is certain and needs somebody at a terminal now; the second is
// an unknown that usually resolves itself, and reporting it as the first
// turns the loudest alarm in this program into one operators learn to
// ignore.
type thawState int

const (
	// thawUnknown: no thaw was attempted, or it has not returned yet.
	thawUnknown thawState = iota
	// thawOK: the call completed and the guest is not frozen.
	thawOK
	// thawTimedOut: the call did not return within thawCallTimeout and its
	// goroutine was abandoned. INDETERMINATE -- the guest may be frozen, or
	// the agent may simply have been slow and thawed a moment later. This
	// state is superseded if that goroutine reports back before the run
	// writes its result.
	thawTimedOut
	// thawRefused: the call completed and every attempt failed, on this run's
	// connection to the source and on new ones (libvirtsync.ThawFs). The
	// guest IS frozen and stays frozen until a person acts.
	thawRefused
)

// thawTracker records what is known about this run's single thaw attempt.
//
// A type rather than a closure over a bool because two goroutines write to
// it: run()'s own, when it stops waiting, and the one callWithTimeout
// abandoned, whenever the guest agent finally answers. Those genuinely race
// when the call lands near the timeout, and the resolution rule below is the
// whole point of the fix -- so it is worth being able to test it directly.
type thawTracker struct {
	mu sync.Mutex
	st thawState
}

// set records an outcome, resolving the race in favour of certainty.
//
// A DETERMINATE answer (thawOK or thawRefused) always wins over thawTimedOut,
// whichever goroutine gets here first. "We stopped waiting" is only ever the
// answer while nothing better is known: it describes this process's patience,
// not the guest's state, and the abandoned call is the only thing that can
// actually speak to the latter.
//
// thawOK and thawRefused cannot contend with each other: sourceFreeze lets
// one caller thaw, and that attempt returns once.
// It returns whether this call RESOLVED a timeout -- that is, whether the
// abandoned goroutine has just come back with an answer run() had already
// given up on. Reported here rather than left to the caller to infer from a
// separate read, because a read-then-write is not atomic: the timeout can be
// recorded in between, and the caller would then miss that it had anything to
// retract.
func (t *thawTracker) set(s thawState) (resolvedTimeout bool) {
	t.mu.Lock()
	defer t.mu.Unlock()
	if s == thawTimedOut && t.st != thawUnknown {
		return false
	}
	resolvedTimeout = t.st == thawTimedOut && s != thawTimedOut
	t.st = s
	return resolvedTimeout
}

func (t *thawTracker) state() thawState {
	t.mu.Lock()
	defer t.mu.Unlock()
	return t.st
}

// failed is the CERTAIN case: somebody has to run virsh domfsthaw now.
func (t *thawTracker) failed() bool { return t.state() == thawRefused }

// timedOut is the UNKNOWN case: the thaw never reported back, so whether the
// guest is frozen is genuinely not known. Worth a look, not worth a page.
func (t *thawTracker) timedOut() bool { return t.state() == thawTimedOut }

// callWithTimeout runs a blocking libvirt/cgo call in its own goroutine and
// gives up waiting for it after timeout. libvirt calls have no built-in
// cancellation, so a genuinely stuck call still runs to completion in the
// background (and its goroutine/OS thread with it) -- but the *caller* (the
// signal handler) is no longer blocked by it, so the rest of cleanup can
// still proceed instead of requiring a SIGKILL.
func callWithTimeout(name string, timeout time.Duration, fn func() error) error {
	done := make(chan error, 1)
	go func() {
		done <- fn()
	}()
	select {
	case err := <-done:
		return err
	case <-time.After(timeout):
		return fmt.Errorf("%s timed out after %s (%w)", name, timeout, ErrCallTimedOut)
	}
}

// stoodDown reports whether a run ended without doing anything because somebody
// else is at work: another vmsync holding a run lock, another tool running a
// job on the source, or the commit of a previous run still writing the replica.
// None of them is a failure and none is a success, so such a run leaves the
// metrics alone and exits with util.ExitBusy.
func stoodDown(err error) bool {
	return errors.Is(err, util.ErrLockHeld) ||
		errors.Is(err, libvirtsync.ErrSourceJobRunning) ||
		errors.Is(err, errReplicaCommitRunning)
}

// verificationRan reports whether this run's metrics should include the
// vmsync_verification_state/vmsync_verification_timestamp_seconds series --
// true only when verification was both requested (verify != "") and
// actually reached the compare block (attempted), not merely requested.
// Kept as a standalone function (rather than inlined at its one call site
// in writeMetricsTextfile) specifically so this exact guarantee -- a plain
// sync or -reinit run, or a -verify run that failed before comparing
// anything, must never emit verification metrics -- is directly testable.
func verificationRan(verify string, attempted bool) bool {
	return verify != "" && attempted
}

// finalRunState decides what outcome writeMetricsTextfile should report,
// given everything run() (or the signal handler, on its behalf) knows by
// the time it's ready to write. wasInterrupted forcing StateFailure --
// ahead of and regardless of runErr/fsFreezeFailed -- is what makes
// run()'s own deferred metrics write and the signal handler's own direct
// one (metrics.StateFailure, right before os.Exit) compute the IDENTICAL
// result whenever a signal arrives: run()'s goroutine keeps executing
// independently of any signal, so it's not guaranteed to be skipped just
// because a signal handler is heading for os.Exit, and the two calls can
// genuinely race on writing the same textfile. Making them agree removes
// the race's only consequence (which one wins no longer matters, since
// both would write the same thing) instead of trying to prevent the race
// itself. An interrupted run must never be able to report success, no
// matter which write lands last.
func finalRunState(runErr error, wasInterrupted, fsFreezeFailed bool) int {
	if runErr != nil || wasInterrupted {
		return metrics.StateFailure
	}
	if fsFreezeFailed {
		return metrics.StateFSFreezeFailed
	}
	return metrics.StateSuccess
}

// unverifiableCheckpointMetadataError decides whether an unreadable or
// empty last_checkpoint field in the target domain's own metadata must
// abort the run, given the parent checkpoint (per the SOURCE's own
// checkpoint chain) this sync is about to proceed against. Returns nil
// when there's nothing to abort on -- either the metadata was read fine,
// or this is a full sync (parent == "") with no earlier checkpoint to
// verify against in the first place, so an unreadable field is merely
// advisory.
//
// For an incremental sync (parent != ""), this metadata is the ONLY thing
// standing between "the target really is at the checkpoint the source
// thinks it's incrementing from" and "silently apply a partial delta onto
// a target that might be at a completely different point in history" --
// treating it as advisory there (as this function replaces) produces an
// internally-consistent-looking but silently corrupt (mixed-history)
// target file, with the run still reporting success. Kept as a standalone
// function (mirroring verificationRan just above) specifically so this
// exact guarantee is directly testable without a live libvirt domain.
func unverifiableCheckpointMetadataError(targetDomain, parent string, checkpointParseErr error, metadataEntryCheckpoint string) error {
	if checkpointParseErr == nil && metadataEntryCheckpoint != "" {
		return nil
	}
	if parent == "" {
		return nil
	}
	reason := "the last_checkpoint metadata field is empty"
	if checkpointParseErr != nil {
		reason = fmt.Sprintf("its metadata could not be parsed: %v", checkpointParseErr)
	}
	return fmt.Errorf("incremental sync attempted but target domain %s has no verifiable last_checkpoint metadata (%s; parent checkpoint expected: %s) -- if this target was manually redefined, restored from an old XML, or is otherwise missing vmsync's own metadata, its on-disk state cannot be trusted as a base for an incremental copy; run -reinit to establish a fresh baseline", targetDomain, reason, parent)
}

// checkpointChainConsistent is unverifiableCheckpointMetadataError's
// companion guard, for the case that function's own doc comment doesn't
// cover: the target's last_checkpoint metadata was read and parsed fine,
// but names a DIFFERENT checkpoint than parent -- the checkpoint this run
// actually computed as the expected parent from the SOURCE's own
// checkpoint chain (NextCheckpointName, above in run()). That mismatch
// means the two disagree about what the target's on-disk data actually
// represents: the target thinks it's at checkpoint X, but the source's
// chain expects to be incrementing from Y. Proceeding anyway would apply
// this run's delta on top of the wrong base, producing a target that
// looks internally consistent (the sync itself reports success) but is
// silently wrong -- exactly the class of failure this whole metadata
// check exists to catch, and, before this function existed, the one guard
// in this file with no test coverage of its own: unlike
// unverifiableCheckpointMetadataError right above, it was inline in run()
// with nothing to call directly.
//
// metadataEntryCheckpoint == "" (empty or unparsable) is reported as
// consistent here -- not because there's nothing to worry about, but
// because that case is already unverifiableCheckpointMetadataError's own
// responsibility (called separately, earlier, against the same field) --
// this function's only job is judging an actual disagreement between two
// non-empty values.
// errChecksumMismatch marks a pre-commit integrity check that RAN and found
// the target's bytes differing from what was sent.
//
// A sentinel rather than a message match, and the same distinction
// nbdsync.ErrImagesDiffer draws for -verify: this is the one checksum
// failure that is evidence about the DATA. Every other way the check can
// fail -- a helper that would not run, version skew, a plan disagreement --
// means the check could not be carried out, which says nothing about the
// replica and must not be reported as if it did.
var errChecksumMismatch = errors.New("checksum mismatch")

// mergeCheckState folds one disk's check outcome into the run's, for the
// CheckState* values a whole run reports.
//
// Precedence is mismatch > not-performed > passed, and the first of those is
// the interesting one. If one disk's contents differ and another's could not
// be checked at all, the run reports the DIFFERENCE: that is a definite,
// actionable fact about the replica, while "could not check" only means the
// rest is unknown. Reporting the unknown would bury the finding.
func mergeCheckState(current, next int) int {
	if current == metrics.CheckStateMismatch || next == metrics.CheckStateMismatch {
		return metrics.CheckStateMismatch
	}
	if current == metrics.CheckStateNotPerformed || next == metrics.CheckStateNotPerformed {
		return metrics.CheckStateNotPerformed
	}
	return metrics.CheckStatePassed
}

// planCheckpointRecovery decides what to do about a pending_checkpoint the
// previous run left on the target, given what the source's chain actually
// holds. Returns the checkpoint to delete ("" for none), or an error meaning
// refuse the run.
//
// Pure, and separate from the doing, because this is the decision that
// removes a checkpoint from a live chain -- it should be readable and
// testable without a hypervisor.
//
// Every branch is decided by comparing a RECORD against the source's actual
// chain. Nothing here infers intent from divergence: that was the rejected
// design, because "the source is one ahead" has more than one cause and
// guessing wrong either discards a valid baseline or adopts one the target
// only partly holds.
func planCheckpointRecovery(pending, lastAccepted string, existing []libvirtsync.Checkpoint) (deleteName string, err error) {
	if pending == "" {
		return "", nil
	}
	if pending == lastAccepted {
		// The define landed and the clear did not. Cannot happen while both
		// are one atomic DomainDefineXML, but if it ever does there is
		// nothing orphaned -- the target accepted this checkpoint. The
		// intent write later in this run overwrites the stale field.
		return "", nil
	}

	found := false
	for _, c := range existing {
		if c.Name == pending {
			found = true
			break
		}
	}
	if !found {
		// The previous run died between recording the intent and creating
		// the checkpoint. The source never advanced, so there is nothing to
		// undo.
		return "", nil
	}

	// Only ever the TIP. Deleting the newest checkpoint removes its bitmap
	// and leaves the chain exactly as it was before that checkpoint
	// existed. Deleting a mid-chain one is a different operation that later
	// checkpoints depend on, and reaching here with something newer means
	// the chain advanced past a checkpoint the target never accepted --
	// which this design is supposed to make impossible, so refuse rather
	// than improvise.
	//
	// THE PARENT LINKS DECIDE WHICH IS NEWEST, not the slice order. This was
	// existing[len(existing)-1], which asks ListManagedCheckpoints' sort --
	// and that sort is by <creationTime>, a field libvirt does not validate
	// and vmsync's own adoption path writes as time.Now(), with a
	// lexicographic tie-break on the name. The same reasoning removed the
	// positional tip from NextCheckpointName; this copy was left behind, in
	// the one function whose non-empty return is fed straight to
	// DeleteCheckpointIfExists. A sort that put the wrong entry last here
	// deletes a checkpoint, and its bitmap with it.
	tip, tipErr := libvirtsync.ChainTip(existing)
	if tipErr != nil {
		// A chain with two ends, or a cycle. Which checkpoint is newest has
		// no answer, so whether `pending` is safe to delete has none either
		// -- and the answer this function gives is deleted, not merely
		// reported. Refusing hands the operator both problems at once, which
		// is better than resolving one by guessing at the other.
		return "", fmt.Errorf("checkpoint %s was recorded as pending on target %q, and the source's own chain cannot be resolved to a single newest checkpoint, so whether that pending one is still the tip has no answer: %w", pending, lastAccepted, tipErr)
	}
	if tip.Name != pending {
		return "", fmt.Errorf("checkpoint %s was recorded as pending on target %q but is no longer the newest on the source (%s is) -- the chain advanced past a checkpoint the target never accepted, which vmsync does not do on its own. Inspect the source's checkpoints before syncing again; -force-clean plus a full resync is the blunt recovery",
			pending, lastAccepted, tip.Name)
	}
	return pending, nil
}

// incompleteReplicaRefusal refuses a sync into a replica whose own metadata
// says a full copy into it did not end, and says which copy that was.
//
// Pure, and separate from run(), for the same reason checkpointChainConsistent
// below is: run() needs two libvirt connections and an SSH client to enter, and
// this is the decision that keeps a sync off a half-written image.
//
// The record means that what sits under the replica's disk names is whatever
// that copy left: disks it never displaced, no disks at all, or bases that are
// part old and part new with no note of where the join is. No sync can go on
// from any of those. A delta describes changes since a checkpoint; applied to
// a half-written base it gives a file consistent with no point in time, and
// the run then SUCCEEDS, which clears the record on the way out and takes the
// evidence with it.
//
// run() asks this twice.
//
// First as soon as it holds the target's run lock and has read the record,
// when the run is not a rebuild itself. Under that lock no other vmsync is
// working on this replica, so a record that is set is one no running copy is
// about to clear. This is where an operator's message comes from. Every check
// that follows would refuse such a replica as well, each for a reason of its
// own -- a disk that is already there, a disk that is missing, a file newer
// than the last sync, a delta file that is gone -- and none of those reasons
// is the true one.
//
// Then at the chain check, from the definition that is read there. The first
// read can fail, and this is the interlock a delta must never get past.
//
// Non-empty rather than parsed, exactly as pkg/failover's refusal and the
// displaced-set sweep treat it: the field's PRESENCE is the finding, so a value
// this build cannot read still refuses, and is quoted as it stands.
//
// Refused rather than quietly turned into a rebuild: a full copy over the WAN
// is the operator's decision, or the one they handed to
// -reinit-after-failures, which counts this refusal like any other failure.
//
// It opens with the words the promotion uses for the same record
// (pkg/failover's replicaIncompleteProblem), so that one entry of the runbook
// answers both.
func incompleteReplicaRefusal(targetDomain, replicaIncomplete string) error {
	raw := strings.TrimSpace(replicaIncomplete)
	if raw == "" {
		return nil
	}
	ri := failover.ParseReplicaIncomplete(raw)

	var b strings.Builder
	fmt.Fprintf(&b, "refusing to sync into %s: a full copy of this replica was STARTED and never recorded as finished", targetDomain)
	if ri.Parsed {
		fmt.Fprintf(&b, " (%s, begun %s", ri.Verb, time.Unix(ri.AtUnix, 0).UTC().Format(time.RFC3339))
		if ri.Host != "" {
			fmt.Fprintf(&b, " from %s", ri.Host)
		}
		if ri.ActionID != "" {
			fmt.Fprintf(&b, ", action %s", ri.ActionID)
		}
		b.WriteString(")")
	} else {
		fmt.Fprintf(&b, ", and the record it left could not be read (%s=%q)", libvirtsync.MetadataFieldReplicaIncomplete, raw)
	}
	b.WriteString(" -- so what is under this replica's disk names is whatever that copy left, and no sync can go on from it. Rebuild the replica with -reinit; -reinit-after-failures does that on its own once its count is reached")
	// Named for the reason the promotion names it: the stamp is recorded
	// nowhere else on the replica's host. Said of anything that was displaced
	// and not of "the complete replica", because the record is written before
	// the first disk is moved: a copy that stopped in between displaced
	// nothing, and no file carries the stamp.
	if ri.AsideStamp != "" {
		fmt.Fprintf(&b, ". Anything that copy displaced is beside the disks, named with the suffix %s%s, and nothing removes it while this record is set", replacedDiskSuffix, ri.AsideStamp)
	}
	return errors.New(b.String())
}

func checkpointChainConsistent(metadataEntryCheckpoint, parent string) bool {
	if metadataEntryCheckpoint == "" {
		return true
	}
	return metadataEntryCheckpoint == parent
}

// rewoundOverwriteRefusal decides whether a run the pending-checkpoint rewind
// made parentless may copy base images over the disks already on the target,
// and returns nil when it may.
//
// present is the first target disk found to exist, "" when none do.
//
// replica_incomplete is the whole of the decision, because it is the only
// thing that says what those disks ARE:
//
//   - set: a previous full copy into them did not finish, so they are not a
//     replica anybody can use and copying over them is the repair. The copy
//     proceeds, and the caller re-arms the marker so an interruption of THIS
//     copy is survivable too.
//   - absent: the disks hold a replica that was complete as of some earlier
//     checkpoint. Overwriting it is destructive and nothing asked for it,
//     which is exactly what the full-sync preflight refuses -- so this
//     refuses too, and names the verb that does ask.
//
// Pure, and separate from run(), for the same reason checkpointChainConsistent
// is: run() needs two libvirt connections and an SSH client to enter, and this
// is the decision that stands between a rewind and an overwritten replica.
func rewoundOverwriteRefusal(domain, orphan, lastAccepted, replicaIncomplete, present string) error {
	if strings.TrimSpace(replicaIncomplete) != "" {
		return nil
	}
	if present == "" {
		return nil
	}
	return fmt.Errorf("removing checkpoint %s left %s with no checkpoint chain, so this run would copy base images directly over the replica already on the target (%s), which is complete as of %s and which nothing has asked to replace. Re-run with -reinit: it displaces the current disks according to -replaced-disk-action and records what it did, so the copy is undoable",
		orphan, domain, present, lastAccepted)
}

// checkpointChainMismatch says WHY a chain check failed, in the terms that
// tell the two reachable causes apart.
//
// The bare form of this message gave two names and left the reader to spot
// the difference, which for `vmsync-cpt-2610211430-a1b2-000007` against
// `vmsync-cpt-2610221500-9f3c-000001` is thirty-three characters of
// near-identical string. The two causes need different remedies:
//
//   - DIFFERENT GENERATIONS. The source's chain was rebuilt and the target
//     still records a checkpoint from the chain before it. The target's disks
//     describe a copy that no bitmap on the source can produce a delta
//     against, so the only way forward is a full copy. This is the state
//     CI-04 exists to make visible: before the generation token both names
//     were spelled `vmsync-cpt-000001` and this check PASSED.
//   - THE SAME GENERATION, OUT OF STEP. One chain, and the target's record is
//     not the checkpoint this run means to build on. That is the older
//     failure -- a run that advanced the source and never told the target --
//     and planCheckpointRecovery is what normally repairs it.
//
// Pure, for the reason checkpointChainConsistent is: run() cannot be entered
// from a test, and the message is what an operator acts on.
func checkpointChainMismatch(targetDomain, recorded, parent string) error {
	recordedGen, recordedOK := libvirtsync.GenerationToken(recorded)
	parentGen, parentOK := libvirtsync.GenerationToken(parent)

	switch {
	case recordedOK && parentOK && recordedGen != parentGen:
		return fmt.Errorf("refusing to sync an incremental into %s: its disks were last written by checkpoint %s, from generation %s, but this run would build on %s, from generation %s. The source's checkpoint chain has been rebuilt since that copy landed, so no bitmap on the source describes what changed since -- a delta would produce a replica consistent with no point in time. Repair it with a full copy (-reinit), or drop the source's chain so the next run is parentless",
			targetDomain, recorded, recordedGen, parent, parentGen)
	case recordedOK && parentOK:
		return fmt.Errorf("refusing to sync an incremental into %s: its disks were last written by checkpoint %s and this run would build on %s, which is the same generation (%s) at a different position. A previous run advanced the source's chain without the target accepting it. Inspect the source's checkpoints before syncing again; -force-clean plus a full resync is the blunt recovery",
			targetDomain, recorded, parent, recordedGen)
	default:
		// One of the two carries no readable generation, so there is nothing
		// to compare and nothing to claim about why they differ. Said plainly
		// rather than guessed at.
		return fmt.Errorf("refusing to sync an incremental into %s: its disks were last written by checkpoint %s and this run would build on %s, and at least one of those names carries no readable generation, so which chain each belongs to cannot be established. Drop the source's chain to force a full copy",
			targetDomain, recorded, parent)
	}
}

// targetFileNewerThanSync reports whether a replica disk looks like it was
// written to behind vmsync's back since the last sync, and by how much.
//
// THE TWO TIMESTAMPS COME FROM DIFFERENT CLOCKS, and that is the whole reason
// this function takes a tolerance. mtime is `stat -c %Y` on the TARGET host,
// so it is the target's clock; lastSync is last_sync_timestamp, written by
// UpdateSyncMetadata from time.Now() on the host RUNNING vmsync, which is the
// source side. Comparing them is only meaningful to the extent those two
// clocks agree.
//
// With no tolerance -- which is what this was before the flag existed -- a
// target whose clock is even one second ahead of the source's fails this check
// on every incremental sync, forever, with an error blaming out-of-band
// modification. The replica is fine; the clocks are not. That is a permanent,
// self-inflicted replication outage caused by NTP drift, and recovering from
// it needed either a full -reinit or a clock fix on a host an operator may not
// control.
//
// The check is still worth having: it catches somebody writing to the replica
// through the filesystem between syncs, which no checkpoint comparison can
// see. A tolerance narrows it rather than removing it -- an out-of-band write
// is normally minutes or hours after a sync, not inside the window two NTP
// clients disagree by.
//
// Parsed as integers rather than compared as strings. The old string
// comparison happened to order 10-digit unix timestamps correctly and will
// keep doing so until the year 2286, but it silently reported "newer" for any
// value that was not a number at all -- a stat that printed an error, say --
// which is the wrong answer in the dangerous direction.
func targetFileNewerThanSync(mtime, lastSync string, tolerance time.Duration) (newer bool, aheadBy time.Duration, err error) {
	m, err := strconv.ParseInt(strings.TrimSpace(mtime), 10, 64)
	if err != nil {
		return false, 0, fmt.Errorf("target file mtime %q is not a unix timestamp: %w", mtime, err)
	}
	s, err := strconv.ParseInt(strings.TrimSpace(lastSync), 10, 64)
	if err != nil {
		return false, 0, fmt.Errorf("last_sync_timestamp %q is not a unix timestamp: %w", lastSync, err)
	}
	ahead := time.Duration(m-s) * time.Second
	if tolerance < 0 {
		tolerance = 0
	}
	return ahead > tolerance, ahead, nil
}

// repairLockRetries and repairLockWait cover one specific, self-inflicted
// race: the first attempt's target-side run lock is held by a remote shell
// blocking on stdin, and closing the SSH session (heldCommand.Close) does not
// wait for that shell to exit. `flock -n` in the repair attempt can therefore
// find the lock still held -- by its own predecessor, a moment after it let
// go. run()'s startup does enough work before reaching the lock that this is
// unlikely rather than routine, which is precisely why it must be handled
// here: an intermittent "another vmsync is already working on this target"
// after a corruption finding is the least debuggable outcome available.
//
// Small numbers on purpose. A channel teardown takes milliseconds, so if the
// lock is still held after this it belongs to a genuinely different process
// and waiting longer only delays reporting the finding.
const (
	repairLockRetries = 3
	repairLockWait    = 2 * time.Second
)

// repairAfterVerifyFailure runs the second and final attempt: a full recopy
// of the replica, verified again.
//
// firstErr is the mismatch that triggered it, and it is what comes back from
// every path that does not end in a proven-good replica -- including the paths
// where the repair could not be attempted at all. That is deliberate. The
// operator's problem is that a replica did not match its source; a lock this
// process could not take is at most an explanation for why nothing was done
// about it, and returning that instead would hand main() an ErrLockHeld and
// exit ExitBusy, reporting "stood down, nothing to see" for a run that found
// corruption. Wrapped with %w so isVerifyMismatch still classifies it and the
// finding stays exempt from failure_count.
//
// Returns nil only when the repair completed AND its own -verify passed, at
// which point run()'s UpdateSyncMetadata has already removed the recorded
// finding as part of an ordinary successful sync.
func repairAfterVerifyFailure(cfg syncConfig, firstErr error) error {
	trace.Error("-verify-failure-reinit: verification found this replica differing from its source, attempting ONE full recopy and a second verification",
		"vm", cfg.TargetDomain, "finding", firstErr.Error(),
		"note", "the replica's current disks are kept according to -replaced-disk-action (renamed aside by default), and its restore points are kept regardless, because they predate the finding")

	cfg.Reinit = true
	// Not "nobody asked for this" in the literal sense -- somebody passed
	// -verify-failure-reinit -- but the flag's actual job is to stop a reinit
	// discarding the restore points, and here that matters more than anywhere
	// else it fires: those copies predate a replica now known to be wrong, so
	// they are the only candidates for a clean one. See
	// sweepRestorePointsForReinit.
	cfg.ReinitAutomatic = true
	cfg.VerifyRepairAttempt = true

	var err error
	for attempt := 1; ; attempt++ {
		err = run(cfg)
		if !errors.Is(err, util.ErrLockHeld) || attempt >= repairLockRetries {
			break
		}
		trace.Warning("-verify-failure-reinit: the target-side run lock is still held, most likely by the failed attempt's own lock holder not having exited yet; retrying",
			"vm", cfg.TargetDomain, "attempt", attempt, "of", repairLockRetries, "waiting", repairLockWait.String())
		time.Sleep(repairLockWait)
	}

	switch {
	case err == nil:
		trace.Info("-verify-failure-reinit: the full recopy verified clean, so the recorded verification failure has been cleared and this replica is trustworthy again",
			"vm", cfg.TargetDomain)
		return nil
	case isVerifyMismatch(err):
		// The whole point of the ladder. Two independent copies of the same
		// source produced a replica that did not match it, which is no longer
		// consistent with a transient write error. Not retried a third time:
		// each pass destroys the previous one's evidence, and a stable fault
		// would be rewritten forever.
		trace.Error("-verify-failure-reinit: the replica FAILED verification AGAIN after a full recopy -- this is not a transient write error, and vmsync will not try a third time. Replication into this domain is now refused until a human intervenes",
			"vm", cfg.TargetDomain, "first", firstErr.Error(), "second", err.Error(),
			"next", "compare the two runs' compare output for whether the same blocks differed; check the target's storage first, then the source's. -force-clean discards the replica and starts over once the cause is known")
		return fmt.Errorf("the replica failed verification, and failed it again after a full recopy: %w (the recopy reported: %v)", firstErr, err)
	default:
		// The repair could not be carried out -- the copy itself broke, the
		// lock was held, the target went away. Says nothing new about the
		// data, so the original finding is what is reported, and the record
		// on the target is already there to make the next run try again.
		trace.Error("-verify-failure-reinit: the repair attempt could not be completed, so the replica remains recorded as having failed verification; the next run will attempt the repair again",
			"vm", cfg.TargetDomain, "finding", firstErr.Error(), "repair_error", err.Error())
		return fmt.Errorf("the replica failed verification and the repair attempt could not be completed: %w (the repair attempt reported: %v)", firstErr, err)
	}
}

// isVerifyMismatch reports whether err is a verification that RAN and found
// the images genuinely different, as opposed to one that could not be
// performed.
//
// The distinction decides what automation is allowed to do about it, and the
// two answers are opposite. A compare that could not run -- an SSH session
// that died, an export that never came up, a stalled pipeline, a cancelled
// context -- says the sync mechanism is unhealthy, which is exactly what
// -reinit-after-failures exists to notice and heal. A compare that ran and
// found a difference says the DATA is suspect, and answering that by
// automatically discarding the checkpoint chain and recopying would destroy
// the evidence of a corruption finding before anybody saw it.
//
// Both nbdsync and disk raise their own ErrImagesDiffer for exactly this,
// and -verify=full wraps the same sentinel around its collected result, so
// all three modes are classified by one rule rather than by which mode
// happened to run.
func isVerifyMismatch(err error) bool {
	return errors.Is(err, nbdsync.ErrImagesDiffer) || errors.Is(err, disk.ErrImagesDiffer)
}

// sizeMismatchIsExplained reports whether a verify error is a size difference
// this run has an innocent account of, and so must not fail over.
//
// A SIZE DIFFERENCE MEANS DIFFERENT THINGS DEPENDING ON WHAT THE RUN DID,
// which is why the comparators only state the fact and the decision lives
// here.
//
// stagedDelta true: this run created an image for the disk -- a fresh base on
// a full sync, an overlay on an incremental -- both at the source's CURRENT
// size, and qemu-img commit grows a base to its overlay's virtual size
// unconditionally. So the base must now match the source, and a size
// difference afterwards is a real fault. Not explained.
//
// stagedDelta false: an incremental with no dirty extents, which returns
// before creating anything. Nothing grew the base, so an operator who
// resized the source since the last copy leaves exactly this state. It
// clears itself on the next run with any dirty extent at all. Explained --
// and failing over it would turn a supported operation into a broken pair,
// since the recovery for a failed verify is a full re-copy of the replica.
//
// Only ErrSizeMismatch qualifies. A real data difference (ErrImagesDiffer)
// is never explained by anything this function knows about.
func sizeMismatchIsExplained(verr error, stagedDelta bool) bool {
	if verr == nil || stagedDelta {
		return false
	}
	return errors.Is(verr, nbdsync.ErrSizeMismatch)
}

// syncFloor picks the timestamp a replica disk's mtime is judged against,
// and reports whether it came from replica_written_at.
//
// MAX, never "replica_written_at always wins", and the reason is a property
// rather than a preference: max can only ever make the check MORE
// permissive. A change whose whole purpose is removing a spurious refusal
// must not be able to create one, and max makes that provable in a line.
//
// The two floors differ in which clock they were taken on, which is what
// decides the outcome in each direction of skew:
//
//   - Target clock AHEAD of this host's. The only direction that ever
//     produced a false refusal, because it is the only one where a healthy
//     replica's mtime exceeds last_sync_timestamp. Here replica_written_at
//     is the larger value and wins, and it was stat'd on the same clock as
//     the mtime -- so the comparison becomes exact and the NTP false
//     positive that -timestamp-tolerance-sec exists for is simply gone.
//   - Target clock BEHIND. last_sync_timestamp wins, leaving a window as
//     wide as the skew in which an out-of-band write goes unnoticed. That is
//     the permissive direction, which never refused anything, and the skew
//     is sub-second under working NTP -- vmsync warns past 30s on its own.
//     Anyone running -timestamp-tolerance-sec=60 has already accepted a
//     blind spot sixty times larger, deliberately.
//
// So: replica_written_at is the accurate floor, last_sync_timestamp is a
// compatibility floor that can only relax the check. A replica that predates
// the field, or a disk with no entry, keeps exactly today's behaviour.
func syncFloor(lastSync string, writtenAt int64, haveWrittenAt bool) (floor string, fromWrittenAt bool) {
	if !haveWrittenAt {
		return lastSync, false
	}
	s, err := strconv.ParseInt(strings.TrimSpace(lastSync), 10, 64)
	if err != nil {
		// An unparsable last_sync is targetFileNewerThanSync's error to
		// report, not this function's to hide -- but a usable stamp is
		// strictly better than a value that cannot be compared at all.
		return strconv.FormatInt(writtenAt, 10), true
	}
	if writtenAt > s {
		return strconv.FormatInt(writtenAt, 10), true
	}
	return lastSync, false
}

// listeningPorts asks a host which TCP ports are currently in LISTEN state,
// running portalloc.ListeningCommand over SSH or locally depending on
// remote. The same "ss" dependency the bridge's own readiness check already
// relies on (see nbdbridge.BuildReadinessCheckCommand), so this adds no new
// requirement to either host.
func listeningPorts(ctx context.Context, remote bool, client *remotessh.Client) (map[int]bool, error) {
	if remote {
		out, err := client.Run(ctx, portalloc.ListeningCommand)
		if err != nil {
			return nil, fmt.Errorf("%s: %w: %s", portalloc.ListeningCommand, err, out)
		}
		return portalloc.ParseListening(out), nil
	}
	out, err := exec.CommandContext(ctx, "sh", "-c", portalloc.ListeningCommand).Output()
	if err != nil {
		return nil, fmt.Errorf("%s: %w", portalloc.ListeningCommand, err)
	}
	return portalloc.ParseListening(string(out)), nil
}

// formatRemoteStderr renders a remote command's stderr for appending to an
// error message, or "" when there was none.
//
// Its own function so that the empty case is handled in one place: a bare
// ": " with nothing after it, on the many runs where the remote command says
// nothing on stderr, reads as a truncated message and invites a hunt for the
// missing half.
func formatRemoteStderr(stderr string) string {
	if strings.TrimSpace(stderr) == "" {
		return ""
	}
	return " (remote stderr: " + strings.TrimSpace(stderr) + ")"
}

// targetPortsNeeded returns how many ports a run will BIND on the TARGET
// host, given its disk count and which optional stages are on.
//
// Ports actually bound, not the span of a layout -- and the difference is a
// correction, not a rewording. Describing four contiguous blocks of N at fixed
// offsets, with the verify block at +2N whether or not bridging is on, would
// mean verification WITHOUT bridging reserves through 3N and binds only 2N,
// leaving the middle block held and idle: a four-disk -verify=qemu-img run
// with no compression reserving twelve consecutive ports and using eight.
// Harmless for correctness, since it never under-reserves, but it demands a
// 50% larger contiguous span than the run needs -- so it hits "no consecutive
// free ports" on a fragmented range that could have served it.
//
// Nothing reserves a block at all (see portalloc.Allocator: each export binds
// its own port and records what it got), so there is no fixed-offset layout to
// mirror and the honest answer is simply the count. It is used for the
// up-front "your range is smaller than this run wants" diagnosis and for
// the log line, neither of which wants a padded figure.
//
// The integrity check deliberately does NOT appear here, in either of its
// two forms. The pre-commit check exports over a UNIX SOCKET, so it needs no
// port at all; the digest-based -verify reuses the verify export already
// counted. Neither adds to a run's port usage, which is what keeps a check
// that is on by default from silently costing every run more ports -- and
// from shrinking how many runs a range can hold.
func targetPortsNeeded(disks int, bridging, verifying bool) int {
	perDisk := 1 // the qemu-nbd write export
	if bridging {
		perDisk++ // its bridge helper
	}
	if verifying {
		perDisk++ // the read-only verify export
		if bridging {
			perDisk++ // and the verify export's own bridge
		}
	}
	return perDisk * disks
}

// portBindAttempts is how many different ports one export will try before
// giving up.
//
// The cap exists for one reason only: to bound what a NON-port failure costs.
// A retry cannot tell "that port is taken" from "this invocation is broken"
// without matching qemu-nbd's own stderr, which is a third-party message
// string this code would then depend on -- so instead it retries blindly and
// the cap keeps a genuine fault (a bad disk path, a missing binary, no
// permission) from being retried forever. Such a fault costs this many SSH
// round trips and is then reported verbatim.
//
// Sized against the contention it has to survive, which is where a smaller
// number went wrong. Candidates are handed out CONSECUTIVELY from the skew
// offset, and a peer run occupies a CONTIGUOUS stretch: four concurrent
// four-disk syncs with -compress and -verify take sixteen ports each, so a
// run whose skew lands near another's walks into a solid block of sixteen,
// thirty-two or forty-eight busy ports before reaching free ones. A cap of
// five would have given up inside that block and failed a run over a range
// that was wide open a little further along -- reachable with the agent's
// default max_concurrent_syncs of 4, not a hypothetical.
//
// 64 covers that with room to spare and still bounds a broken invocation at a
// few seconds. Exhausting the RANGE is reported separately (see
// bindOnFreePort): "I tried 64 ports" and "the range holds fewer than I
// needed" are different diagnoses with different fixes.
const portBindAttempts = 64

// bindOnFreePort starts something that binds a TCP port, trying successive
// candidate ports until one works, and returns the port that did.
//
// This replaces "probe the host, then trust the probe". The probe could not be
// made correct -- a run's ports are bound at very different times, so the
// verify exports sit unbound for the whole copy and a second run probing then
// sees them free -- and the fix is not a better probe but no probe: the bind
// IS the reservation, which makes the kernel the arbiter. That also covers a
// port held by something which is not vmsync at all, which no amount of
// vmsync-side bookkeeping ever could.
//
// cleanup runs after every failed attempt and is not optional. A start that
// bound its port and then failed for some later reason leaves a process
// holding the replica image open, which blocks the commit and, on a -reinit,
// the rm of the disk file. Doing it here rather than by pre-registering a stop
// command is deliberate: pollStopCommands' index is monotonic, so
// pre-registering would burn the one-shot slot before the pidfile exists, and
// a signal arriving mid-start would then leave an export nothing reaps.
func bindOnFreePort(what string, alloc *portalloc.Allocator, start func(port int) error, cleanup func(port int)) (int, error) {
	var lastErr error
	for attempt := 1; attempt <= portBindAttempts; attempt++ {
		port, ok := alloc.Next()
		if !ok {
			// Exhausting the range and failing to bind are different
			// diagnoses with different fixes -- widen the range, versus find
			// out what is on those ports -- so they get different messages.
			if lastErr != nil {
				return 0, fmt.Errorf("%s: ran out of candidate ports after taking all %d in the range; the last attempt failed with: %w", what, alloc.Span(), lastErr)
			}
			return 0, fmt.Errorf("%s: the port range holds %d ports and this run has already taken every one of them -- widen it, or reduce how many disks or optional stages this run uses", what, alloc.Span())
		}
		if err := start(port); err == nil {
			// Only worth a line when it took more than one go, and then it is
			// worth one: it says the range is carrying real contention, which
			// is the signal that it wants widening before it starts failing
			// runs.
			if attempt > 1 {
				trace.Info("bound "+what+" after skipping busy ports", "port", port, "attempts", attempt)
			}
			return port, nil
		} else {
			lastErr = err
			// The FIRST failure is a warning, the rest are debug. A broken
			// invocation fails identically on every candidate, and 64 copies
			// of the same message would bury the one that mattered -- while
			// staying silent from the first would hide ordinary contention
			// entirely. The summary above reports how many it took.
			if attempt == 1 {
				trace.Warning("could not start "+what+" on this port; cleaning up and trying others",
					"port", port, "attempts_allowed", portBindAttempts, "error", err)
			} else {
				trace.Debug("could not start "+what+" on this port either",
					"port", port, "attempt", attempt, "of", portBindAttempts, "error", err)
			}
			cleanup(port)
		}
	}
	return 0, fmt.Errorf("%s: gave up after %d attempts on %d different ports; the last failed with: %w", what, portBindAttempts, portBindAttempts, lastErr)
}

// sourcePortsNeeded is gone, and its absence is the fix for F8 rather than a
// tidy-up.
//
// It answered "how many consecutive ports does a run occupy on the SOURCE" --
// one for the libvirt backup export, two when a bridge sat at +1. The audit
// item was that its predicate had drifted: it took `bridging`, while the only
// site that actually bound the second port required `bridging && useSSH`, so
// the flag help, the README and the `source_ports=` trace all told an operator
// sizing a range a number that was one too high in a common configuration.
//
// The predicate is not fixed here because there is nothing left to predict.
// The bridge draws its own port from an allocator and binds it, so it no
// longer sits at export+1 and the export no longer has to reserve room for a
// neighbour that may not arrive. A function whose entire job was guessing
// whether a second port would be wanted has no job once the second port asks
// for itself.
//
// targetPortsNeeded survives because it still answers a real question -- how
// many ports the run will want in total, for the up-front "your range is
// smaller than this" warning and the log line -- and nothing derives an
// address from it.

// refuseReinitIfTargetRunning decides whether -reinit must abort before
// touching the target's disk files, given whether the target domain
// exists and (if it does) whether it's currently running. A target that
// doesn't exist at all has nothing running to protect, and one that
// exists but is shut off is exactly the state -reinit expects -- only
// "exists AND running" must refuse: -reinit's very next step is an
// unconditional `rm -f` of the target's disk files, and doing that while
// qemu still has one open leaves the running domain serving off an
// unlinked inode, with the replica silently reverting to nothing the next
// time that domain happens to shut down -- discovered only at a real
// disaster recovery attempt, with the run itself having reported success.
// Kept as a standalone, pure function (taking plain bools, not live
// libvirt handles, which have no interface seam to fake them behind) so
// this exact guard is directly testable: inverting or short-circuiting it
// in some future refactor is the one thing standing between a normal
// -reinit and silently corrupting a live target replica.
func refuseReinitIfTargetRunning(targetDomain string, exists, running bool) error {
	if exists && running {
		return fmt.Errorf("reinit: target domain %s is running, shut it down before reinitializing", targetDomain)
	}
	return nil
}

// reinitVerb names, for the replica_incomplete record, which of the two
// reinit flavours is about to run.
//
// They are told apart rather than collapsed into "reinit" because they leave
// different wreckage: a plain -reinit leaves the target DOMAIN standing with
// its old metadata over half-written disks, while -force-clean removes the
// domain outright. An operator reading a refusal needs to know which one to
// go looking for, and the pair of verbs is the only place that survives.
//
// Pure and standalone, mirroring cleanVerb, so the mapping is testable
// without libvirt.
func reinitVerb(cfg syncConfig) string {
	if cfg.ForceClean {
		return libvirtsync.ReplicaIncompleteVerbForceClean
	}
	return libvirtsync.ReplicaIncompleteVerbReinit
}

// armReplicaIncomplete records on the TARGET domain that a full copy is about
// to start replacing this replica, BEFORE anything is displaced.
//
// The order is the entire mechanism, exactly as it is for
// pending_checkpoint. A full copy renames the good disks aside and writes new
// bases directly, with no overlay, while the domain keeps its old metadata --
// so from the moment the first disk moves until UpdateSyncMetadata records
// success, the domain describes a replica that is no longer under it. A run
// that dies in that window leaves a half-written image behind a clean bill of
// health, and -promote accepts it. Writing this first is what makes that
// window visible; writing it LAST would protect nothing at all.
//
// Only when the target domain exists, and that existence test is the same one
// the pending_checkpoint write makes, for the same reason: on a first-ever
// run there is no domain to write to, and refusing to sync into a target that
// does not exist yet would break the ordinary case in order to guard a
// window that does not exist there either -- nothing is being replaced.
//
// asideStamp is the ONE suffix the whole displaced set was renamed with, or
// "" on the paths that rename nothing. It is passed in rather than taken from
// the clock here because the refusal names it back to an operator as the
// files to recover from, so it has to be the stamp the renames actually used.
//
// A failure here is fatal to the caller by contract: the caller must return
// having destroyed nothing. That is why this only ever returns an error and
// never logs and continues -- proceeding unarmed would mean carrying out
// exactly the destructive sequence that this field exists to make survivable.
func armReplicaIncomplete(tgtMgr *libvirtsync.Manager, cfg syncConfig, verb, asideStamp string) error {
	exists, err := libvirtsync.DomainExists(tgtMgr.Conn, cfg.TargetDomain)
	if err != nil {
		return fmt.Errorf("check whether target domain %s exists before starting a full copy of its disks: %w", cfg.TargetDomain, err)
	}
	if !exists {
		// Nothing to arm and nothing to protect: with no target domain there
		// is no metadata for a later -promote to be misled by, and no replica
		// being replaced.
		return nil
	}
	// A record that is already there is never replaced, and that is a
	// data-recovery rule rather than tidiness: it is the record of the first
	// copy that did not end, the one that found the replica complete, so it is
	// the only thing on this host that says where that replica went.
	// failover.KeepExistingReplicaIncomplete holds the rule and the whole
	// argument for it, kept there because it is a decision about evidence and
	// this file cannot be compiled without libvirt.
	//
	// Neither the verb nor the stamp this run would write enters the
	// decision. A rebuild that follows an unfinished copy sets aside, or
	// removes, what that copy left under the disks' names: its own stamp
	// names half-written disks wherever that copy had begun to write.
	existing, readErr := libvirtsync.ReadDomainMetadataField(tgtMgr, cfg.TargetDomain, libvirtsync.MetadataFieldReplicaIncomplete)
	if readErr != nil {
		return fmt.Errorf("read the existing interrupted-copy record on %s before replacing it: %w", cfg.TargetDomain, readErr)
	}
	if failover.KeepExistingReplicaIncomplete(existing) {
		trace.Warning("this replica already carries an interrupted-copy record; keeping it rather than replacing it. It is the record of the first copy that did not end, and what this run sets aside or removes is whatever that copy left under the disks' names",
			"vm", cfg.TargetDomain, libvirtsync.MetadataFieldReplicaIncomplete, existing)
		return nil
	}
	value, err := libvirtsync.ReplicaIncompleteValue(verb, time.Now().Unix(), cfg.ActionID,
		util.ReplicaHost(cfg.SourceURI, cfg.LocalHostName), asideStamp)
	if err != nil {
		return err
	}
	if err := libvirtsync.SetDomainMetadataFields(tgtMgr, cfg.TargetDomain, map[string]string{
		libvirtsync.MetadataFieldReplicaIncomplete: value,
	}); err != nil {
		return err
	}
	trace.Info("recorded on the target that a full copy is starting, so an interrupted one cannot be promoted as a healthy replica",
		"vm", cfg.TargetDomain, libvirtsync.MetadataFieldReplicaIncomplete, value)
	return nil
}

// targetQemuOwnerOnce caches who should own the target's disks, resolved
// once per run: every disk gets the same answer, and the lookup is several
// SSH round trips for a value that cannot change mid-run.
var targetQemuOwnerOnce struct {
	sync.Once
	owner util.DiskOwner
	// candidates records what DetectQemuAccount found, so an ambiguous
	// host can be reported as ambiguous rather than as undetermined.
	candidates []string
}

// applyTargetDiskOwner gives a freshly created target disk an owner qemu can
// open, and says why it chose the one it did.
//
// The problem it exists for: vmsync creates these files by running qemu-img
// over SSH, so they belong to that SSH user -- root, realistically. qemu does
// not run as root (RHEL: `qemu`, Debian: `libvirt-qemu`), so a root-owned
// disk is one the promoted domain may be unable to open, and that is
// discovered during a failover, on the copy that was supposed to take over.
//
// libvirt's dynamic_ownership normally chowns disks as it starts a domain,
// which is why this can go unnoticed for years. It is not something to lean
// on: it is disabled in plenty of deployments, and on NFS with root_squash
// it cannot work at all -- which is exactly where a DR replica often lives.
//
// A failure to chown fails the RUN rather than being logged and shrugged off.
// The alternative is a sync that reports success and leaves behind a replica
// that cannot boot, which is the failure mode this whole function exists to
// remove.
// The runner is an interface rather than *remotessh.Client because a restore
// can run on the target host itself, where reaching the filesystem is exec
// and not ssh. Nothing in here needed the concrete type: the two qemu-account
// helpers it calls already took this same one-method seam.
// detectTargetQemuOwner works out which account libvirt runs qemu as on the
// target, once per run: every disk gets the same answer and this costs
// several SSH round trips.
//
// Split out because the DIRECTORIES a disk lives in need the same answer, and
// they are created long before the disk itself exists -- so the resolution
// can no longer live inside the function that chowns the file.
func detectTargetQemuOwner(ctx context.Context, client util.CommandRunner) util.DiskOwner {
	targetQemuOwnerOnce.Do(func() {
		targetQemuOwnerOnce.owner = util.ReadQemuConfOwner(ctx, client)
		if !targetQemuOwnerOnce.owner.Empty() {
			return
		}
		// qemu.conf said nothing, which is the ORDINARY case: every
		// distribution ships that setting commented out, so this is where a
		// first-ever sync lands rather than an exotic corner. Fall back to
		// which well-known qemu account the host actually has.
		targetQemuOwnerOnce.owner, targetQemuOwnerOnce.candidates =
			util.DetectQemuAccount(ctx, client)
	})
	return targetQemuOwnerOnce.owner
}

// targetDirOwner is who a newly-created target DIRECTORY should belong to.
//
// The same account the disk inside it will get, resolved the same way, minus
// the "what owned the previous file" evidence -- there is no previous file
// when a directory is being created for the first time.
//
// Returns the zero owner when there is nothing to apply (-target-disk-owner
// off, or auto that resolved to nothing), and the caller then creates the
// directory exactly as it always did.
func targetDirOwner(ctx context.Context, client util.CommandRunner, cfg syncConfig) util.DiskOwner {
	owner, err := util.ParseDiskOwner(cfg.TargetDiskOwner)
	if err != nil || owner.IsOff() {
		return util.DiskOwner{}
	}
	if !owner.Empty() {
		return owner
	}
	return detectTargetQemuOwner(ctx, client)
}

// ensureTargetDiskDirs creates the directories this replica's disks will live
// in, owned by the account qemu runs as.
//
// WHEN this runs is the whole point of it being a step of its own, and the
// reason is not local to this function. The action journal lives BESIDE the
// replica's disks -- its root is the same directory -- and it creates that
// root with a plain `mkdir -p` (see actionlog.AppendCommand), run over SSH as
// the SSH user, which is root. Under a restrictive umask that leaves the whole
// chain 0700 and root-owned. MkdirOwnedCommand deliberately never re-owns a
// directory that already exists, so whichever path creates it FIRST settles
// for good whether qemu can traverse it. Called before the recorder is built,
// this function is that first creator and the journal's mkdir is a no-op.
//
// The other order costs a replica that cannot boot, silently: the disks inside
// are chowned correctly, the sync reports success, and the failure surfaces at
// the next promotion as a permission error naming a disk file whose own
// ownership is right. MkdirOwnedCommand's doc comment says why that is the
// wrong place to go looking.
//
// Runs for an incremental sync too, where the directories exist already and
// every mkdir is a no-op. That costs one command per directory and removes the
// need to know whether this run will be full -- which is not decided until the
// checkpoint chain has been read, long after the journal has written.
func ensureTargetDiskDirs(ctx context.Context, client util.CommandRunner, cfg syncConfig, disks []disk.QcowDisk) error {
	owner := targetDirOwner(ctx, client, cfg)
	// Several disks sharing one directory is the ordinary layout, so this is
	// one mkdir per DIRECTORY rather than one per disk.
	done := make(map[string]bool, len(disks))
	for _, d := range disks {
		dir := path.Dir(replicaPath(cfg, d))
		if done[dir] {
			continue
		}
		done[dir] = true
		// The output, not just the error. MkdirOwnedCommand silences its
		// per-component mkdirs on purpose -- "already exists" is the ordinary
		// case there -- and deliberately leaves the FINAL `mkdir -p`
		// un-silenced so that one reports a genuine problem in its own words.
		// Discarding it threw away the only description of why the directory
		// could not be made: a read-only filesystem, a parent that is a file,
		// an NFS mount that squashed the chown. The caller would be told the
		// path and nothing else.
		if out, err := client.Run(ctx, util.MkdirOwnedCommand(owner, dir)); err != nil {
			return fmt.Errorf("create remote target dir %s: %w: %s", dir, err, strings.TrimSpace(out))
		}
	}
	return nil
}

func applyTargetDiskOwner(ctx context.Context, client util.CommandRunner, cfg syncConfig, targetPath string, replaced util.DiskOwner) error {
	owner, err := util.ParseDiskOwner(cfg.TargetDiskOwner)
	if err != nil {
		return err
	}
	if owner.IsOff() {
		return nil
	}

	if owner.Empty() {
		// auto. What owned the file before wins: it is evidence rather than
		// inference -- this pair has synced before, and that ownership is
		// what libvirt was working with.
		if !replaced.Empty() {
			owner = replaced
		} else {
			// Resolved once per run: every disk gets the same answer, and
			// this is several SSH round trips.
			detectTargetQemuOwner(ctx, client)
			owner = targetQemuOwnerOnce.owner
		}
	}
	if owner.Empty() {
		switch n := len(targetQemuOwnerOnce.candidates); {
		case n > 1:
			// Both a qemu and a libvirt-qemu account. Unusual enough that
			// picking one silently would be a worse answer than saying so.
			trace.Warning("the target host has more than one account libvirt might run qemu as, so the disk is left owned by the SSH user this ran as -- if that is root, the promoted domain may be unable to open it. Say which with -target-disk-owner",
				"disk", targetPath, "candidates", strings.Join(targetQemuOwnerOnce.candidates, ", "))
		default:
			trace.Warning("could not determine who should own the target disk, so it is left owned by the SSH user this ran as -- if that is root, the promoted domain may be unable to open it. Set -target-disk-owner (qemu:qemu on RHEL, libvirt-qemu:kvm on Debian), or set user/group in the target's /etc/libvirt/qemu.conf",
				"disk", targetPath)
		}
		return nil
	}

	if out, err := client.Run(ctx, util.ChownCommand(owner, targetPath)); err != nil {
		return fmt.Errorf("set ownership %s on target disk %s: %w: %s", owner.Spec(), targetPath, err, strings.TrimSpace(out))
	}
	trace.Info("set target disk ownership", "disk", targetPath, "owner", owner.Spec(), "from", owner.Source)
	return nil
}

// checkpointLibvirtError unwraps err down to the libvirt.Error underneath it,
// if there is one.
//
// errors.As rather than a type assertion: libvirtsync.StartBackup wraps with
// %w, and re-wraps again when it retries, so the libvirt.Error is never the
// outermost value. A type assertion on the wrapper reports "not a libvirt
// error" for every one of them.
//
// Exists so a failure can be reported by its NUMERIC code and domain. libvirtd
// formats its message server-side in the daemon's locale, so the prose is the
// one part of a libvirt.Error that cannot be relied on.
func checkpointLibvirtError(err error) (libvirt.Error, bool) {
	var lvErr libvirt.Error
	if errors.As(err, &lvErr) {
		return lvErr, true
	}
	return libvirt.Error{}, false
}

func run(cfg syncConfig) (runErr error) {
	runStart := time.Now()
	defer func() {
		trace.Info("vmsync run finished", "elapsed", time.Since(runStart).Round(time.Millisecond).String(), "success", runErr == nil)
	}()

	// Resolved once, here, instead of re-deriving cfg.Verify's meaning at
	// every consumer site.
	//
	// Only qemu-img suspends, and NOT because suspending affects what is
	// compared -- see verifyModeQemuImg for why it does not, and for the
	// history that left every mode suspending long after it stopped
	// mattering. It suspends because a stopped guest issues no writes, so
	// the fleecing scratch behind the source export stays empty for the
	// whole compare. That is worth having on the one mode meant to be run
	// deliberately, on a full image, as the tie-breaker.
	verifySuspends := cfg.Verify == verifyModeQemuImg
	verifyFast := cfg.Verify == verifyModeFast
	verifyFull := cfg.Verify == verifyModeFull

	var tgtState bool
	var srcState bool
	// sshClientMu guards sourceSSHClient/targetSSHClient against the same
	// kind of cross-goroutine race checkpointMu/backupMu/etc. below guard
	// their own state against: the signal handler's watcher goroutine is
	// spawned (see sigCh below) well before either client is actually
	// dialed further down in run()'s own body, so cleanupSourceBridge/
	// cleanupTargetNBD (defined below, run from that goroutine) could
	// otherwise read these two pointers while run() is concurrently
	// writing them -- a genuine, race-detector-visible data race, even
	// though a signal landing in that exact narrow window is rare and,
	// when it does happen, the closures' own nil-check already does the
	// right thing (there's nothing to clean up yet). Real regardless of
	// how benign the likely outcome is, so it gets the same treatment as
	// every other shared piece of state here rather than being left as
	// the one unsynchronized pair.
	var sshClientMu sync.Mutex
	var targetSSHClient *remotessh.Client
	var sourceSSHClient *remotessh.Client
	// interruptedMu/interrupted close a race between the signal handler's
	// own metrics write (always metrics.StateFailure, right before
	// os.Exit) and run()'s own deferred one (whatever runErr/fsFreezeFailed
	// say once run() actually returns): run()'s goroutine keeps executing
	// independently of any signal, so it's not guaranteed to be skipped
	// just because a signal handler is heading for os.Exit -- the two can
	// genuinely race, each computing a DIFFERENT state and writing the
	// prometheus textfile at roughly the same time, with whichever finishes
	// last winning nondeterministically. Rather than trying to make only
	// one of them actually write (a real ordering constraint, harder to get
	// right here since the two computations are otherwise independent),
	// the signal handler sets this the moment it receives a signal, and
	// run()'s own deferred write checks it: once true, run()'s own write
	// ALSO reports failure regardless of runErr, so if they do race, both
	// end up writing the identical outcome -- an interrupted run must never
	// be able to report success, no matter which write happens to land
	// last.
	var interruptedMu sync.Mutex
	var interrupted bool
	// srcDomMu/srcDomMaybeInUse track whether any callWithTimeout call
	// touching srcDom directly has ever timed out (see ErrCallTimedOut's
	// own doc comment) -- meaning its goroutine might still be inside a
	// cgo call using srcDom when this function is otherwise ready to
	// Free() it. Checked at srcDom's own deferred Free() below: skipping
	// that call and leaking the handle for the remainder of this (already
	// exiting) process's short lifetime is the safe tradeoff, matching the
	// same abandon-rather-than-risk-a-native-use-after-free precedent
	// pkg/nbdsync's own AIO drain-timeout path already established for
	// stuck in-flight buffers.
	var srcDomMu sync.Mutex
	var srcDomMaybeInUse bool
	// defineDomainMu/defineDomainInFlight fence libvirtsync.DefineDomain's
	// own undefine-then-redefine window (near the very end of run(), once
	// the copy has already succeeded) against the signal handler's
	// unconditional os.Exit: this session's own -reinit fix already
	// narrowed that window down to two sequential libvirt calls with
	// nothing in between (down from spanning the entire, much longer copy
	// phase before), but a signal landing in the gap between them is still
	// possible in principle, and DefineDomain's own rollback machinery
	// (restoring the target's prior definition) only ever triggers on a
	// SYNCHRONOUS error one of its own steps returns -- an external
	// os.Exit gives it no chance to run at all, leaving the target
	// genuinely undefined with nothing having ever attempted to restore
	// it. Set true immediately before the call, false immediately after
	// (success or failure) -- the signal handler checks this, right before
	// its own os.Exit, and waits briefly for it to clear first.
	var defineDomainMu sync.Mutex
	var defineDomainInFlight bool
	var abortOnce sync.Once
	// bkStart follows the start of this run's backup job, for the two
	// cleanups that remove what it makes: abortBackup the job, and
	// cleanupOrphanedCheckpoint the checkpoint. See backupStart.
	var bkStart backupStart
	// displacing follows the stretch of a rebuild from the record that says the
	// replica is being replaced to its disks being set aside, for the signal
	// handler: a rebuild that was told to stop first does not begin it, and one
	// that has begun it is waited for. See replicaDisplacement.
	var displacing replicaDisplacement
	// backupMark names this run's own backup job, so that cleanup aborts that
	// one and no other. Guarded by backupMu, and set before the start is
	// asked for.
	var backupMu sync.Mutex
	var backupMark libvirtsync.BackupMark
	var targetCleanupOnce sync.Once
	// stampDisks pairs each replica disk's libvirt target dev with the file
	// on the target host holding it, so replica_written_at is keyed by the
	// same expression on the write side as the preflight uses on the read
	// side. Populated once the disk list is known; read from the signal
	// handler's goroutine too, hence the mutex.
	var stampMu sync.Mutex
	var stampDisks []stampDisk
	var sourceCleanupOnce sync.Once
	var resumeOnce sync.Once
	var suspendedForVerify bool
	var stopMu sync.Mutex
	targetStopCommands := make([]string, 0)
	sourceStopCommands := make([]string, 0)
	// checkpointMu guards checkpointName/checkpointAdvanced against
	// concurrent access from outside run()'s own goroutine -- specifically
	// cleanupOrphanedCheckpoint (defined further down), which decides
	// whether there's a checkpoint to clean up and is called from both
	// run()'s own deferred cleanup AND the signal handler's goroutine.
	// Every other read/write of these two happens sequentially within
	// run()'s own goroutine (checkpoint creation runs entirely before the
	// per-disk goroutines are spawned, and the end-of-run reads happen
	// after wg.Wait() has already joined them), so only the two writes
	// below and cleanupOrphanedCheckpoint's own read actually need it.
	// checkpointCleanupOnce guards cleanupOrphanedCheckpoint's actual
	// execution to exactly once regardless of which of its two callers
	// gets there first -- see that closure's own doc comment for why two
	// separate, duplicated pieces of logic instead of one would themselves
	// be the bug: run()'s own goroutine keeps executing independently of
	// any signal, so its own deferred cleanup is not guaranteed to be
	// skipped just because the signal handler is heading for os.Exit --
	// the two can genuinely run concurrently, and a signal landing while
	// checkpointAdvanced is being set, right before the checkpoint is made,
	// could make an unguarded reader observe a stale "not advanced", skip
	// deleting a checkpoint that genuinely exists, and leave it orphaned
	// for the next run to trip over.
	var checkpointMu sync.Mutex
	var checkpointCleanupOnce sync.Once
	var checkpointName string
	var parent string
	// checkpointAdvanced is true from the moment libvirtsync.StartBackup is
	// asked to create checkpointName in libvirt: set BEFORE the call, since
	// the checkpoint can exist before the call answers, and even when it
	// answers with a refusal. It goes back to false for the rest of run()
	// when checkpoint creation was skipped because an external snapshot
	// blocked it (see IsCheckpointBlockedBySnapshot) -- in that case the sync
	// still proceeds incrementally against the existing parent checkpoint,
	// but nothing downstream (parent cleanup, checkpoint-on-failure cleanup,
	// target metadata) should treat checkpointName as if it exists.
	var checkpointAdvanced bool
	// cptFate settles whether this run's checkpoint is kept or removed,
	// between run() and the cleanup that can run beside it: see
	// checkpointFate. run() keeps it once every disk has finished copying
	// (and verifying, if requested), BEFORE the bookkeeping that follows --
	// redefining the target domain, removing the parent checkpoint. A failure
	// in one of those steps still fails the run, but by then the checkpoint
	// stands for data that did finish copying and the target may already
	// name it: removed, it would cost the pair a full copy.
	cptFate := newCheckpointFate()
	// srcFreeze follows this run's freeze of the source guest. Three parties
	// can have to thaw it -- run() itself, the freeze timeout, and the signal
	// handler's goroutine (thawSource, defined further down) -- and a signal can
	// arrive before the freeze is asked for, or while it is still out. See
	// sourceFreeze for what each of those needs.
	var srcFreeze sourceFreeze
	// fsFreezeFailed needs a mutex because the metrics closure reads it from
	// the SIGNAL HANDLER's goroutine while this one is still running the
	// sync.
	//
	// The thaw outcome needs one for that reason AND a second: the goroutine
	// callWithTimeout abandons keeps writing to it after run() has stopped
	// waiting. It carries its own lock inside thawTracker, which is where
	// the rule for resolving those two writers lives.
	//
	// fsFreezeFailed is guarded because reporting freeze as its own metric
	// makes it shared. Unguarded would be safe only while nothing off this
	// goroutine read it, which holds for the signal handler (it passes a
	// literal state) and for finalRunState (it runs on the normal return
	// path) -- so those two are the premise to re-check before adding a
	// third reader, not a reason the lock is unnecessary.
	//
	// Deliberately kept as two flags: the copy can be perfect and the source
	// still be hung, and reporting one as the other loses whichever it is not.
	var freezeFailedMu sync.Mutex
	var fsFreezeFailed bool
	var thaw thawTracker
	setFreezeFailed := func() {
		freezeFailedMu.Lock()
		fsFreezeFailed = true
		freezeFailedMu.Unlock()
	}
	freezeDidFail := func() bool {
		freezeFailedMu.Lock()
		defer freezeFailedMu.Unlock()
		return fsFreezeFailed
	}
	// The thaw outcome carries its own lock inside thawTracker rather than
	// sharing freezeFailedMu: the two are independent facts, and the sharing
	// was only ever incidental.
	setThawState := thaw.set
	thawDidFail := thaw.failed
	thawDidTimeOut := thaw.timedOut
	var started bool = false
	var metricsMu sync.Mutex
	diskMetrics := make([]metrics.DiskMetric, 0)
	// What the zero-skip did to each disk's verify plan, keyed by device.
	//
	// A map merged in at write time rather than a field set on the DiskMetric
	// directly, because the two are recorded in different PHASES: a disk's
	// metric is appended by its copy worker, and the verify that produces
	// these numbers runs afterwards. Reaching back to mutate an entry already
	// in the slice would work and would also mean two writers for one struct;
	// a map the writer folds in keeps each phase owning what it measures.
	// Guarded by metricsMu like everything else here, because the signal
	// handler can write the textfile while a disk is still verifying.
	verifyPlanStats := make(map[string]nbdsync.PlanStats)
	var nbdHost, targetNBDHost string
	// Declared up here with the rest of the metricsMu-guarded state, not
	// down where the source bridge is actually started: writeMetricsTextfile
	// closes over it and is defined further up still, so a declaration at
	// the assignment site is simply not in scope for it. Nil until the
	// bridge exists, which is the state the signal handler can genuinely
	// observe -- it can fire before setup gets that far.
	var sourceBridgeCounters *nbdbridge.ByteCounters
	// Resolved immediately (rather than deferred until the backup job
	// actually starts) purely from cfg -- no network calls, nothing that
	// depends on anything fallible happening first -- so
	// vmsync_sync_state's source_host/target_host labels are populated
	// even when run() fails before ever reaching the backup job, instead of
	// silently writing empty label values for the earliest-failing runs.
	metricsMu.Lock()
	nbdHost = cfg.SourceNBDHost
	if nbdHost == "" {
		nbdHost = util.ConnectHostFromBindOrURI(cfg.SourceNBDBind, cfg.SourceURI)
	}
	targetNBDHost = cfg.TargetNBDHost
	if targetNBDHost == "" {
		targetNBDHost = util.ConnectHostFromBindOrURI(cfg.TargetNBDBind, cfg.TargetURI)
	}
	metricsMu.Unlock()
	// externalSnapshotCount backs the vmsync_external_snapshot_count metric
	// -- guarded by metricsMu like nbdHost/targetNBDHost above, since
	// writeMetricsTextfile can run concurrently from the signal handler.
	var externalSnapshotCount int
	// verificationAttempted is set once the -verify compare block is
	// actually entered for at least one disk (see the disk workers below) --
	// distinct from cfg.Verify, which is just "was -verify requested" and
	// stays true even when the run fails before ever reaching that block
	// (an early SSH/libvirt error, say). Without this, vmsync_verification_
	// timestamp_seconds would get bumped to "now" on every such early
	// failure, masking real staleness: a persistently failing run could
	// look like it's verifying successfully-recently when no comparison
	// has actually been attempted in a long time. Deliberately does NOT
	// change how a run's overall failure is reported otherwise -- a
	// mismatch, or any later unrelated failure after a passing compare,
	// still fails the whole run via the existing state/runErr handling.
	var verificationAttempted bool

	// What -verify and the pre-commit integrity check each CONCLUDED, as
	// opposed to whether the run as a whole succeeded. Both are folded
	// across disks with mergeCheckState and read at metrics-write time.
	//
	// Tracked separately from runErr on purpose. runErr is whatever failed
	// last, which on a multi-disk run may be some unrelated later error --
	// while these have to say what was learned about the DATA. The
	// verification one especially: deriving it from the run state would make
	// "the replica differs" and "the comparator could not run" the same
	// number, and a -verify=qemu-img that never compared a byte would score
	// as three successful detections in bench.
	//
	// Guarded by metricsMu like verificationAttempted and diskMetrics: disks
	// verify concurrently, and the signal handler can read these while a
	// disk worker is still writing them.
	verificationOutcome := metrics.CheckStatePassed
	checksumOutcome := metrics.CheckStatePassed
	var checksumDecided bool
	var checksumBytes uint64

	// What this run will publish about its restore points, guarded by metricsMu
	// for the same reason as everything above it: the signal handler writes the
	// textfile from its own goroutine and can reach it at any point, including
	// while the retention path is filling this in.
	//
	// Kept here rather than read off the restorePoints value directly, because
	// that value does not exist until well into the run and a forced shutdown
	// before then must still publish an honest "undetermined" rather than race
	// on a pointer being assigned.
	var restorePointsStats restorePointStats
	setRestorePointStats := func(s restorePointStats) {
		metricsMu.Lock()
		restorePointsStats = s
		metricsMu.Unlock()
	}

	// writeMetricsTextfile is called from two places: the deferred call
	// below (the normal return path, any outcome) and the signal handler
	// further down (which calls os.Exit directly on a forced shutdown --
	// os.Exit skips every deferred function unconditionally, by Go's own
	// design, so that defer would otherwise never run at all on Ctrl+C/
	// SIGTERM). The normal path only ever runs after wg.Wait() has already
	// joined every per-disk goroutine, so reading diskMetrics/nbdHost/
	// targetNBDHost there needs no lock -- but the signal handler
	// deliberately does NOT wait for those goroutines (a wedged libnbd call
	// can't be interrupted), so it can genuinely run concurrently with a
	// disk worker still appending to diskMetrics under metricsMu, or
	// even before nbdHost/targetNBDHost are assigned at all. metricsMu (already
	// used for the diskMetrics append) guards all three here so both call
	// sites are race-free regardless of which one gets there first.
	writeMetricsTextfile := func(state int) {
		if cfg.PrometheusTextfile == "" {
			return
		}
		metricsMu.Lock()
		disksSnapshot := append([]metrics.DiskMetric(nil), diskMetrics...)
		// Folded in here, under the same lock, so the two phases that measure
		// a disk each write only their own state. A disk that has not reached
		// its verify yet keeps the zero values, which is why the renderer
		// gates these series on the run having verified at all.
		for i := range disksSnapshot {
			if st, ok := verifyPlanStats[disksSnapshot[i].Disk]; ok {
				disksSnapshot[i].VerifySkippedBytes = st.SkippedBytes
				disksSnapshot[i].VerifyHashedBytes = st.HashingBytes
			}
		}
		sourceHost, targetHost := nbdHost, targetNBDHost
		snapshotCount := externalSnapshotCount
		attempted := verificationAttempted
		// Read under the same lock as everything else here: disks verify and
		// checksum concurrently, and the signal handler can reach this while
		// a disk worker is still folding its outcome in.
		verifyOutcome := verificationOutcome
		checksumRan := checksumDecided
		checksumState := checksumOutcome
		checksumChecked := checksumBytes
		// Read here rather than per disk: the source bridge is one shared
		// listener for the whole run, so its totals belong to the run.
		//
		// Under metricsMu for the same reason as nbdHost above, and it is
		// the POINTER that needs the lock, not the counters: the counters
		// are atomic, but sourceBridgeCounters is assigned once by this
		// goroutine partway through setup, and the signal handler can call
		// this before that assignment has happened.
		var srcBridgeRecv, srcBridgeSent uint64
		if sourceBridgeCounters != nil {
			srcBridgeRecv = sourceBridgeCounters.ReceivedSnapshot()
			srcBridgeSent = sourceBridgeCounters.SentSnapshot()
		}
		rps := restorePointsStats
		metricsMu.Unlock()
		now := time.Now().Unix()
		run := metrics.RunMetric{
			SourceHost: sourceHost,
			TargetHost: targetHost,
			VM:         cfg.SourceDomain,
			State:      state,
			Timestamp:  now,

			SourceBridgeReceivedBytes: srcBridgeRecv,
			SourceBridgeSentBytes:     srcBridgeSent,
			// Read through the accessor: this can run from the signal
			// handler's goroutine while thawSource is setting it from
			// another.
			FSFreezeFailed:        freezeDidFail(),
			FSThawFailed:          thawDidFail(),
			FSThawTimedOut:        thawDidTimeOut(),
			ExternalSnapshotCount: snapshotCount,
			// trace's own counters, not metricsMu-guarded state -- they're
			// already safe for concurrent reads on their own (atomics), and
			// reflect the whole process's lifetime by the time any call to
			// writeMetricsTextfile (run()'s own deferred one, or the signal
			// handler's) reads them here.
			WarningCount: trace.WarningCount(),
			ErrorCount:   trace.ErrorCount(),
			// VerificationRan requires the compare block to have actually
			// been entered this run (see verificationAttempted's own
			// comment) -- cfg.Verify alone would stay true even for a run
			// that failed before ever reaching it, which would otherwise
			// bump VerificationTimestamp to "now" on every such failure and
			// mask real staleness. A -verify mismatch, or any later
			// unrelated failure after a passing compare, still fails the
			// whole run via state/runErr as before -- this only changes
			// whether the verification metrics are emitted at all, not
			// what the overall run's own failure means.
			VerificationRan: verificationRan(cfg.Verify, attempted),
			// What verification CONCLUDED, not whether the run succeeded.
			// These are different questions, and deriving this from the run
			// state would collapse "the replica differs" onto "the
			// comparator could not run".
			VerificationState:     verifyOutcome,
			VerificationTimestamp: now,

			ChecksumRan:   checksumRan,
			ChecksumState: checksumState,
			ChecksumBytes: checksumChecked,

			// Restore points. RetentionAsked comes from configuration rather
			// than from rps, so it is true even on a run refused before the
			// retention decision -- which is exactly the run whose silence
			// would otherwise be indistinguishable from a host not using the
			// feature at all.
			TargetVM:                           cfg.TargetDomain,
			RetentionAsked:                     cfg.RetentionPolicy.Enabled(),
			RestorePointsListed:                rps.Listed,
			RestorePointOutcome:                rps.Outcome,
			RestorePointsPolicyCount:           rps.PolicyCount,
			RestorePointsPolicyIntervalSeconds: rps.PolicyInterval,
			RestorePointsStoreReadable:         rps.Listed,
			RestorePointOverdueSeconds:         rps.OverdueSeconds,
			RestorePoints:                      rps.Count,
			RestorePointsOverCount:             rps.Over,
			RestorePointsStaging:               rps.Staging,
			RestorePointNewestUnix:             rps.Newest,
			RestorePointOldestUnix:             rps.Oldest,
		}
		// A run with -retention that never reached the decision reports
		// undetermined rather than an empty label value, which would render a
		// fifth outcome series nothing alerts on.
		if run.RetentionAsked && run.RestorePointOutcome == "" {
			run.RestorePointOutcome = metrics.RestorePointUndetermined
		}
		// PolicyCount and PolicyInterval are published even then, because they
		// come from the flag and are true whatever the run did.
		if run.RetentionAsked && !rps.Listed {
			run.RestorePointsPolicyCount = cfg.RetentionPolicy.Count
			run.RestorePointsPolicyIntervalSeconds = cfg.RetentionPolicy.Interval.Seconds()
		}
		if err := metrics.WriteTextfile(cfg.PrometheusTextfile, disksSnapshot, run); err != nil {
			trace.Warning("failed to write prometheus textfile", "path", cfg.PrometheusTextfile, "error", err)
		}
	}

	// writeRunResult tells a supervising agent what the exit code cannot.
	//
	// Its own function rather than a branch inside writeMetricsTextfile,
	// because that one returns early when no -prometheus-textfile is set --
	// and an operator running no node_exporter must not thereby lose the
	// report that their guest is still frozen. Called from the same two
	// places, for the same reason: os.Exit skips defers, and the interrupted
	// run is one that very plausibly left a guest frozen.
	writeRunResult := func() {
		if cfg.ResultJSON == "" {
			return
		}
		// Under metricsMu for the reason writeMetricsTextfile reads it under
		// the same lock: the signal handler calls this too, concurrently
		// with the disk workers that set it.
		metricsMu.Lock()
		attempted := verificationAttempted
		metricsMu.Unlock()
		res := runresult.Result{
			VM:             cfg.SourceDomain,
			RunID:          cfg.RunID,
			FSFreezeFailed: freezeDidFail(),
			FSThawFailed:   thawDidFail(),
			FSThawTimedOut: thawDidTimeOut(),
			// The same predicate the metric uses, not a second reading of
			// the same two variables: "was a verify asked for" and "did one
			// happen" differ, and the scheduler's window accounting now
			// turns on the difference.
			VerificationRan: verificationRan(cfg.Verify, attempted),
		}
		if err := runresult.Write(cfg.ResultJSON, res); err != nil {
			// Warning, not Error: this file is how the agent LEARNS about a
			// degradation, so failing to write it cannot itself be counted as
			// one. The agent reports the absence in its own words.
			trace.Warning("failed to write run result", "path", cfg.ResultJSON, "error", err)
		}
	}
	// Registered here, before anything that can fail (SSH setup, checkpoint/
	// backup calls, per-disk syncs, ...), so a run that never gets anywhere
	// near the disk loop still reports failure -- otherwise a sync that dies
	// during early setup would silently never touch the textfile at all,
	// leaving monitoring blind to it. Fires last, once runErr holds its
	// final value -- vmsync_sync_state reflects the whole run's outcome, not
	// any single disk's, since a later step (checkpoint cleanup, metadata
	// update, DefineDomain) can still fail after every disk has already
	// synced successfully.
	defer func() {
		// A run that stood down because another vmsync holds the target lock
		// writes NOTHING, the same as the source-side lock skip -- which
		// happens before run() is entered and so never reaches this defer at
		// all. Neither state would be true here: StateFailure is what the
		// skip exists to avoid, and StateSuccess would claim a sync that did
		// not happen. Leaving the previous run's record in place is what a
		// skip means, and it keeps vmsync_last_run_timestamp_seconds honest
		// about when this pair last actually synced.
		//
		// The same goes for a source busy with somebody else's job.
		if stoodDown(runErr) {
			return
		}
		interruptedMu.Lock()
		wasInterrupted := interrupted
		interruptedMu.Unlock()
		writeMetricsTextfile(finalRunState(runErr, wasInterrupted, freezeDidFail()))
		// After the metrics, and NOT skipped for the lock-held case above: a
		// run that stood down touched no guest, so it has no degradation to
		// report and the agent already knows what exit 75 means.
		writeRunResult()
	}()
	// Registered immediately after the metrics defer above specifically so it
	// runs immediately BEFORE it: defers are LIFO, so the later something is
	// registered here, the earlier it runs. This has to be logged while
	// writeMetricsTextfile can still observe it, because vmsync_error_count
	// is read from trace.ErrorCount() at that moment.
	//
	// Logging it from main()'s own post-run() error branch would be too
	// late: run() has already written the textfile by the time it returns, so
	// a failure during early setup (SSH dial, URI parsing, flag validation)
	// -- none of which log an error of their own, they just return one --
	// would produce vmsync_error_count 0 sitting next to a failure
	// vmsync_sync_state, and any alert built on that counter would miss the
	// run entirely.
	//
	// Every other defer in run() is registered after this one and therefore
	// runs before it, so errors logged during cleanup (a failed qemu-nbd
	// teardown, a failed bridge stop) are still counted here too. The signal
	// handler's own path doesn't reach this at all -- it calls
	// writeMetricsTextfile(StateFailure) and os.Exit(1) directly, bypassing
	// every defer, which is deliberate.
	defer func() {
		if runErr != nil {
			trace.Error("sync failed", "error", runErr)
		}
	}()

	netbufferBlock, netbufferSize, err := nbdbridge.ParseNetBufferSpec(cfg.NetBuffer)
	if err != nil {
		return err
	}
	bridgeCfg := nbdbridge.Config{
		Compress:       cfg.Compress != "",
		CompressLevel:  cfg.CompressLevel,
		CompressAlgo:   cfg.Compress,
		NetBufferBlock: netbufferBlock,
		NetBufferSize:  netbufferSize,
		HelperPath:     cfg.BridgeHelperPath,
		UseSSH:         cfg.UseSSH,
	}
	if err := nbdbridge.CheckLocal(bridgeCfg); err != nil {
		return err
	}

	if bridgeCfg.Enabled() {
		if util.UriUsesSSH(cfg.SourceURI) && cfg.SourceNBDHost != "" {
			if uriHost := util.HostFromURIOrLocal(cfg.SourceURI); cfg.SourceNBDHost != uriHost {
				return fmt.Errorf("--compress/--netbuffer require --source-nbd-host to match the host in --source-uri (got %s, expected %s): the remote bridge only forwards to 127.0.0.1 on that same host", cfg.SourceNBDHost, uriHost)
			}
		}
		if cfg.TargetNBDHost != "" {
			if uriHost := util.HostFromURIOrLocal(cfg.TargetURI); cfg.TargetNBDHost != uriHost {
				return fmt.Errorf("--compress/--netbuffer require --target-nbd-host to match the host in --target-uri (got %s, expected %s): the remote bridge only forwards to 127.0.0.1 on that same host", cfg.TargetNBDHost, uriHost)
			}
		}
	}

	trace.Info(fmt.Sprintf("%s, Version: %s", os.Args, version.Version))

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	srcMgr, err := libvirtsync.Connect(cfg.SourceURI)
	if err != nil {
		return err
	}
	defer srcMgr.Close()
	srcLibvirtVersion, _ := srcMgr.Conn.GetVersion()
	trace.Info("Connected to source libvirt", "version", srcLibvirtVersion)

	tgtMgr, err := libvirtsync.Connect(cfg.TargetURI)
	if err != nil {
		return err
	}
	defer tgtMgr.Close()
	tgtLibvirtVersion, _ := tgtMgr.Conn.GetVersion()
	trace.Info("Connected to target libvirt", "version", tgtLibvirtVersion)

	// Checked here, as early as the target connection allows and well
	// before -reinit's own disk removal (or anything else that writes to
	// the target), because this is the guard that has to hold when the
	// runtime-state ones cannot: a domain promoted by a failover and then
	// shut down for maintenance looks exactly like an ordinary idle target
	// to refuseReinitIfTargetRunning and to DefineDomain's active re-check.
	// See MetadataFieldReplicationRole and TargetRoleAllowsSync for the
	// full reasoning, including why an absent role is permitted.
	targetRole, err := libvirtsync.ReadReplicationRole(tgtMgr, cfg.TargetDomain)
	if err != nil {
		return fmt.Errorf("read target domain replication role: %w", err)
	}
	// The operator's own veto, checked on BOTH ends and before the role
	// gate, because it outranks it: a role says what vmsync has made of
	// this domain, exclude says what a person decided about it.
	//
	// BOTH ENDS, and not because they are expected to agree. The ordinary
	// case is an operator excluding the SOURCE, and the target inheriting
	// the field through the sync redefine. The case this exists for is the
	// other one: a replica excluded on its own, whose source knows nothing
	// about it. Checking only the source would sync straight into it.
	//
	// Unlike the role gate there is no -force-clean override and
	// deliberately no flag to bypass it: the remedy is to remove the
	// metadata, which is the same deliberate act that put it there.
	for _, side := range []struct{ what, domain string }{
		{"source", cfg.SourceDomain},
		{"target", cfg.TargetDomain},
	} {
		mgr := srcMgr
		if side.what == "target" {
			mgr = tgtMgr
		}
		raw, rerr := libvirtsync.ReadDomainMetadataField(mgr, side.domain, libvirtsync.MetadataFieldExclude)
		if rerr != nil {
			// PRESENT BUT UNREADABLE REFUSES; unreachable proceeds.
			//
			// The first justification written here was that a domain whose
			// metadata could not be read "will fail for that reason a few
			// lines further on". That is a different failure: the element
			// can be unparseable while the domain reads perfectly, and the
			// sync then carries on having silently skipped this gate.
			//
			// It is not hypothetical. A malformed vmsync element is
			// precisely what `virsh metadata --set` writes from a prefixed
			// payload -- the shape an operator gets from the obvious wrong
			// spelling -- so the one person most likely to produce it is
			// the one who was trying to exclude this domain. Proceeding
			// overrides them. Excluded() already fails closed on a value it
			// does not recognise; this is the same rule for markup it
			// cannot parse.
			if errors.Is(rerr, libvirtsync.ErrMetadataUnreadable) {
				return fmt.Errorf("%w: %s domain %q carries vmsync metadata that cannot be parsed, so whether it is excluded cannot be established -- refusing rather than assuming it is not. Read it with `virsh metadata` and correct it: %v",
					libvirtsync.ErrExcludeRefusesSync, side.what, side.domain, rerr)
			}
			trace.Debug("could not read the exclude metadata field", "side", side.what, "vm", side.domain, "error", rerr)
			continue
		}
		if ex := libvirtsync.Excluded(raw); ex.ReportOnly || ex.Hidden {
			return fmt.Errorf("%w: %s", libvirtsync.ErrExcludeRefusesSync, libvirtsync.ExcludeRefusal(side.domain, ex))
		}
	}

	if err := libvirtsync.TargetRoleAllowsSync(targetRole); err != nil {
		// -force-clean overrides three of the five refusals, and only those.
		//
		// promoted, paused and fenced all mean "this replica is in a state a
		// sync must not blunder into", and getting out of them is exactly what
		// a deliberate clean is for. Loud rather than silent: a promoted domain
		// is one somebody failed over TO, so its disks are live data, and the
		// operator is told precisely what is being discarded.
		//
		// fenced belongs here for a reason worth stating, because leaving it
		// out is the natural mistake: a fenced domain is the one an operator is
		// MOST likely to need to clean up, since it got there without anybody
		// choosing it. Omitting it would make the state that nobody asked for
		// also the state nobody can get out of.
		//
		// source and an unrecognised role are NOT overridden, and that is not
		// timidity. role=source says this domain is the primary of its pair,
		// so syncing into it overwrites the original with its own replica --
		// which is a reversed -source-uri/-target-uri, not a mess to clean,
		// and no amount of force makes destroying the primary the intent. An
		// unrecognised role was written by a newer vmsync and fails closed for
		// the reason it always does.
		if cfg.ForceClean && (targetRole == libvirtsync.RolePaused || targetRole == libvirtsync.RoleFenced) {
			trace.Warning("-force-clean: overriding the replication role interlock and DISCARDING this domain's current disks",
				"vm", cfg.TargetDomain, "role", targetRole, "refusal", err.Error())
		} else if cfg.ForceClean && targetRole == libvirtsync.RolePromoted {
			// `promoted` is NOT on the override list above, and the three roles the
			// interlock refuses are not equivalent. `paused` and `fenced` say
			// replication is suspended, and discarding a suspension is a
			// convenience worth having a flag for. `promoted` says THIS DOMAIN IS
			// THE LIVE COPY -- its disks are the data a failover produced, and they
			// may be the only copy of it. No flag discards that.
			//
			// Reachable only during an upgrade window. The durable trace refuses
			// every copy promoted by a current binary, so in steady state the
			// served-live gate has already returned before this branch; what
			// reaches here is a domain promoted by a build that predated
			// last_promoted_at. The migration in promotionTraceUpdate fires only on
			// the way OUT of promoted, so until such a domain is demoted its role
			// is the only evidence there is, and reading it here is what holds the
			// guard at both ends of that window.
			//
			// The way through is the same three deliberate acts as for any other
			// served-live copy: stop it, demote it, release it.
			return fmt.Errorf("refusing to sync into %s: %w -- and -force-clean does NOT override this one. A domain marked %s is the live copy of a failover: its disks are what that failover produced. Stop it (-shutdown-domain), demote it (-update-role=%s), release the promotion (-%s), and then -force-clean will proceed. If the failover stands, -invert reverses the pair and keeps this data instead",
				cfg.TargetDomain, err, libvirtsync.RolePromoted, libvirtsync.RolePaused, libvirtsync.FlagReleasePromotion)
		} else {
			return fmt.Errorf("refusing to sync into %s: %w", cfg.TargetDomain, err)
		}
	}
	if targetRole != "" {
		trace.Debug("target replication role permits this sync", "vm", cfg.TargetDomain, "role", targetRole)
	}

	// The one interlock -force-clean does NOT override, checked immediately
	// after the one it does.
	//
	// The block above is where this sync becomes possible at all, and the
	// override in it is the hole: `promoted` is on that list because getting
	// out of a failover is what a deliberate clean is for, but it cannot tell
	// a failover somebody wants undone from the copy that is currently the
	// only place a week of production data exists. Nor can the role, three
	// minutes after a shutdown recorded `paused`. So a promoted peer could be
	// discarded by one -force-clean, with a warning naming a role rather than
	// the data -- and the console offered exactly that button, over a peer it
	// showed as promoted, with nothing between the click and a full recopy.
	//
	// Not an override, and deliberately no flag combination that makes it one:
	// the release is its own command, it refuses while the domain is running,
	// and it has to be typed. Everything else in vmsync can be satisfied by a
	// control plane; this is the one guard that asks for a person. It costs an
	// operator who genuinely wants the recopy one extra command, and it is the
	// only thing standing between a mis-aimed -force-clean and data with no
	// other copy.
	servedLive, err := libvirtsync.ReadPromotionTrace(tgtMgr, cfg.TargetDomain)
	if err != nil {
		return fmt.Errorf("read target domain promotion history: %w", err)
	}
	if err := libvirtsync.ServedLiveAllowsOverwrite(servedLive, "replicate over it"); err != nil {
		return fmt.Errorf("refusing to sync into %s: %w", cfg.TargetDomain, err)
	}

	// The verification interlock, immediately after the role one and for the
	// same structural reason: before -reinit's disk removal, before anything
	// writes to the target.
	//
	// Refusing is what gives the finding a lifetime. A successful sync
	// rebuilds the target's definition from the SOURCE's XML, so an ordinary
	// incremental tonight would silently erase a mismatch recorded this
	// morning and hand the next promotion a replica with a clean record. See
	// TargetVerifyStateAllowsSync for why a plain -reinit is refused too.
	targetVerifyState, targetVerifyFailedAt, err := libvirtsync.ReadVerifyState(tgtMgr, cfg.TargetDomain)
	if err != nil {
		return fmt.Errorf("read target domain verification state: %w", err)
	}
	if err := libvirtsync.TargetVerifyStateAllowsSync(targetVerifyState, targetVerifyFailedAt); err != nil {
		switch {
		case cfg.VerifyFailureReinit:
			// The designed recovery. What clears the record is the -verify at
			// the end of THIS run passing, and nothing else: the record is
			// removed by UpdateSyncMetadata, which only runs on a fully
			// successful sync, so a run that copies and then fails to verify
			// leaves the finding exactly where it was (and rewrites it with a
			// fresh timestamp).
			//
			// Note this permits an ordinary INCREMENTAL past the refusal, not
			// only the ladder's recopy, and that is deliberate rather than an
			// oversight: -verify compares the whole image against the source,
			// not just the extents this run happened to write, so an
			// incremental that verifies clean has proven the entire replica
			// matches. For a pair configured to self-repair, tonight's
			// ordinary run can therefore clear yesterday's finding on its own
			// -- and the expensive full recopy is spent only when a verify
			// genuinely fails again.
			what := "this run must pass -verify before the record is cleared"
			if cfg.VerifyRepairAttempt {
				what = "this is the repair pass: a full recopy, which must itself pass -verify before the record is cleared"
			}
			trace.Warning("-verify-failure-reinit: proceeding past a recorded verification failure -- "+what,
				"vm", cfg.TargetDomain, "finding", err.Error())
		case cfg.ForceClean:
			// The blunt override, allowed for the same reason it overrides a
			// promoted/paused role: -force-clean's entire purpose is getting
			// out of a state an ordinary run must not blunder into. Logged as
			// an ERROR, not a warning -- this is the one path that throws away
			// a finding about real data without replacing it with a new one,
			// so if a promotion later goes wrong this line is what explains
			// why nothing warned about it.
			trace.Error("-force-clean: DISCARDING a recorded verification failure without re-verifying; this replica's contents were known not to match its source, and after this run nothing will say so",
				"vm", cfg.TargetDomain, "finding", err.Error())
		default:
			return fmt.Errorf("refusing to sync into %s: %w", cfg.TargetDomain, err)
		}
	}

	// What DefineDomain refuses at the END of a run, asked before anything is
	// read from the source or written to the target: a snapshot or a managed
	// save image on the target. Met only at the end, every run copies and
	// commits first, and a rebuild displaces the replica first, for a refusal
	// that was certain from the start. See targetRedefineGate.
	redefineWarning, err := targetRedefineGate(libvirtsync.TargetAllowsRedefine(tgtMgr, cfg.TargetDomain), cfg.ForceClean)
	if err != nil {
		return err
	}
	if redefineWarning != "" {
		trace.Warning("-force-clean: removing the target domain together with what stops it being redefined",
			"vm", cfg.TargetDomain, "found", redefineWarning)
	}

	srcDom, err := srcMgr.LookupDomain(cfg.SourceDomain)
	if err != nil {
		return err
	}
	// Conditional, not a bare defer srcDom.Free(): see srcDomMu/
	// srcDomMaybeInUse's own doc comment above. Every signal-handler
	// cleanup closure below that calls callWithTimeout directly on srcDom
	// goes through callOnSrcDom instead, specifically so a timeout there
	// is reflected here before this ever runs.
	defer func() {
		srcDomMu.Lock()
		maybeInUse := srcDomMaybeInUse
		srcDomMu.Unlock()
		if maybeInUse {
			trace.Warning("a prior call against the source domain handle timed out and its goroutine was abandoned -- leaking the handle instead of calling Free() on it, to avoid a native use-after-free if that goroutine is still running")
			return
		}
		srcDom.Free()
	}()
	// callOnSrcDom wraps callWithTimeout for the cleanup calls below that
	// touch srcDom directly (as opposed to the "via reconnect" fallbacks,
	// which open their own separate, self-contained connection and so
	// don't put srcDom itself at risk): a timeout here means srcDom may
	// still be in use by an abandoned goroutine, recorded via
	// srcDomMaybeInUse so the deferred Free() above knows to leak rather
	// than risk a native use-after-free.
	//
	// The timeout is per call rather than one constant for all of them,
	// because these wait on two different things. Most are libvirt-side --
	// abort a job, destroy a domain, delete a checkpoint -- and libvirt
	// either answers quickly or is wedged. The thaw is the odd one out: it
	// waits on the GUEST's agent, whose latency is a property of how busy
	// the guest is, not of the hypervisor. Holding both to the same few
	// seconds is what made a merely-busy agent look like a hung one.
	callOnSrcDom := func(name string, timeout time.Duration, fn func() error) error {
		err := callWithTimeout(name, timeout, fn)
		if errors.Is(err, ErrCallTimedOut) {
			srcDomMu.Lock()
			srcDomMaybeInUse = true
			srcDomMu.Unlock()
		}
		return err
	}

	if srcState, err = libvirtsync.DomainActive(srcDom); err != nil {
		return err
	}

	// Unconditional, and now purely an upgrade path: NOTHING creates a
	// verify-window checkpoint any more. This self-heals one left behind by
	// an older build -- either a crashed run of one, or simply the first run
	// after upgrading past the version that made them. Cheap (one lookup,
	// delete only if found), and safe to run whatever -verify says --
	// AcquireRunLock already
	// rules out any concurrent-run hazard for this domain. See
	// VerifyWindowCheckpointName's own doc comment for why this can never
	// collide with or confuse the regular checkpoint chain.
	if err := libvirtsync.DeleteVerifyWindowCheckpoint(srcDom); err != nil {
		trace.Warning("failed to clean up leftover verify-online window checkpoint from a prior run", "error", err)
	}

	onExit := func() {
		abortOnce.Do(func() {
			if started {
				trace.Info("destroying vm as it was started by sync process")
				srcDom.Destroy()
			}
		})
	}

	if srcState == false {
		if cfg.Start {
			trace.Info("Starting VM in paused mode")
			if err := srcDom.CreateWithFlags(libvirt.DOMAIN_START_PAUSED); err != nil {
				return fmt.Errorf("unable to start domain %s in paused mode: %s", cfg.SourceDomain, err)
			}
			started = true
			defer onExit()
		} else {
			return fmt.Errorf("source domain %s is inactive require running state before sync (or use -start option)", cfg.SourceDomain)
		}
	}

	// -verify's whole point is a byte-for-byte compare against a source that
	// cannot change out from under it -- a domain that's merely active
	// (DomainActive, used above) isn't enough, since a paused domain's disk
	// is already static and a running one's isn't. Suspend only when
	// genuinely running; a domain already paused (including one -start just
	// started, which starts it paused) needs no action of our own.
	if verifySuspends {
		state, _, err := srcDom.GetState()
		if err != nil {
			return fmt.Errorf("check source domain state for -verify: %w", err)
		}
		if state == libvirt.DOMAIN_RUNNING {
			trace.Info("verify: suspending source VM for the duration of this sync", "vm", cfg.SourceDomain)
			if err := srcDom.Suspend(); err != nil {
				return fmt.Errorf("verify: suspend source domain %s: %w", cfg.SourceDomain, err)
			}
			suspendedForVerify = true
		}
	}
	resumeSource := func(trigger string) {
		resumeOnce.Do(func() {
			if !suspendedForVerify {
				return
			}
			resumeErr := callOnSrcDom("resume source vm", srcDomCallTimeout, func() error {
				return srcDom.Resume()
			})
			if resumeErr != nil {
				// A reconnect fallback, like abortBackup's and the
				// checkpoint cleanup's -- and the most
				// availability-critical of the four, because
				// a leftover backup job or checkpoint is an annoyance the
				// next run can clean up or route around, but a source stuck
				// paused (because the primary connection happened to be
				// wedged/stale at exactly the wrong moment) stays paused
				// indefinitely, with production traffic to it stopped, until
				// an operator notices and resumes it by hand.
				trace.Error("resume source vm failed on primary connection", "trigger", trigger, "error", resumeErr)
				retryErr := callWithTimeout("resume source vm via reconnect", 5*time.Second, func() error {
					return libvirtsync.ResumeDomainViaReconnect(cfg.SourceURI, cfg.SourceDomain)
				})
				if retryErr != nil {
					trace.Error("resume source vm retry via reconnect also failed", "trigger", trigger, "error", retryErr)
				} else {
					trace.Info("verify: resumed source VM via reconnect", "trigger", trigger, "vm", cfg.SourceDomain)
				}
			} else {
				trace.Info("verify: resumed source VM", "trigger", trigger, "vm", cfg.SourceDomain)
			}
		})
	}
	defer resumeSource("cleanup")

	abortBackup := func(trigger string) {
		abortOnce.Do(func() {
			// No start of the backup job begins from here on, and one that is
			// out is waited for: libvirt shows no job to stop until it has
			// made one, and this closure runs once (see backupStart).
			//
			// asked gates only the backup-stop logic immediately below, not
			// the whole closure -- an early return for a run that never asked
			// for its start, being inside abortOnce.Do, would not just skip
			// the backup-stop step for this one call: it would consume
			// abortOnce for good, permanently skipping the unrelated "destroy
			// the VM this run itself started" step further down too, for the
			// rest of the process's lifetime. A signal landing before the
			// start is asked for but after a -start'd VM is already running
			// would hit exactly that: abortBackup "runs" once, finds no
			// backup to stop, returns immediately, and the started VM is
			// never destroyed -- leaking a running VM the operator never
			// asked to keep. These two cleanup duties are unrelated and must
			// not be able to suppress each other just because they happen to
			// share one Once-guarded closure.
			waitBegan := time.Now()
			asked, answered := bkStart.settle(backupStartAnswerWait)
			if asked {
				if !answered {
					trace.Error("libvirt has not answered the start of this run's backup job, so this run cannot tell whether a job was made. What exists by now is stopped; a job libvirt makes after this run has gone stays open on the source, with its checkpoint, until the next sync of this VM from this machine stops it, or until somebody runs virsh domjobabort against it",
						"trigger", trigger, "vm", cfg.SourceDomain, "waited", backupStartAnswerWait)
				}
				backupMu.Lock()
				mark := backupMark
				backupMu.Unlock()
				trace.Info("stopping libvirt backup job", "trigger", trigger, "waited_for_start_ms", time.Since(waitBegan).Milliseconds())
				stopErr := callOnSrcDom("abort backup job", srcDomCallTimeout, func() error {
					return libvirtsync.StopBackup(srcDom, mark)
				})
				if stopErr != nil {
					trace.Error("stop backup job failed on primary connection", "trigger", trigger, "error", stopErr)
					retryErr := callWithTimeout("stop backup job via reconnect", 5*time.Second, func() error {
						return libvirtsync.StopBackupViaReconnect(cfg.SourceURI, cfg.SourceDomain, mark)
					})
					if retryErr != nil {
						trace.Error("stop backup retry via reconnect also failed", "trigger", trigger, "error", retryErr)
					}
				}
			}
			if started {
				trace.Info("destroying vm as it was started by sync process")
				if destroyErr := callOnSrcDom("destroy vm", srcDomCallTimeout, func() error {
					return srcDom.Destroy()
				}); destroyErr != nil {
					trace.Error("destroy vm timed out or failed", "trigger", trigger, "error", destroyErr)
				}
			}
		})
	}

	// pollStopCommands repeatedly drains newly-appended entries from a
	// stop-command list instead of taking one instant snapshot -- per-disk
	// workers run in parallel and each only registers its own remote
	// process's stop command once that process has actually started, which
	// can happen at any point during the run. A single snapshot taken the
	// moment an interrupt arrives would silently miss any command
	// registered a moment later by a worker that was still mid-startup (or
	// hadn't reached that step yet for a slower disk), leaving that
	// specific remote qemu-nbd/bridge process running forever with nothing
	// left to ever stop it. Polling for entries new since the last check,
	// for up to maxWait but giving up early once two consecutive checks
	// find nothing new, catches stragglers without either missing them or
	// waiting the full duration on the common case of nothing left to
	// clean up.
	//
	// Runs everything found in REGISTRATION order within each batch, not
	// reverse: for each disk, the qemu-nbd export holding that disk's own
	// write lock is registered first, its bridge helper (if any) second --
	// registration order attempts the lock-holder first, reverse order
	// would attempt it last. Each command gets its own independent
	// timeout below, so a slow or hung one does not eat into a budget
	// shared with the rest, but they still run one at a time, in sequence,
	// within a batch -- if something cuts this short regardless (an
	// operator forcing an immediate exit with forceExitSignal stop signals,
	// say), attempting
	// the disk-lock holder first means it's the one most likely to have
	// actually been reached, not the bridge helper sitting in front of it.
	// A stray bridge helper left running is a harmless orphaned network
	// listener; a stray qemu-nbd export left running holds the disk file
	// open, blocking a future -reinit's rm -f or the next sync's own
	// attempt to reopen it.
	pollStopCommands := func(list *[]string, maxWait time.Duration, run func(cmd string)) {
		processed := 0
		deadline := time.Now().Add(maxWait)
		quietRounds := 0
		for {
			stopMu.Lock()
			pending := append([]string(nil), (*list)[processed:]...)
			processed = len(*list)
			stopMu.Unlock()

			if len(pending) == 0 {
				quietRounds++
			} else {
				quietRounds = 0
			}
			for _, cmd := range pending {
				run(cmd)
			}
			if quietRounds >= 2 || time.Now().After(deadline) {
				return
			}
			time.Sleep(200 * time.Millisecond)
		}
	}
	cleanupTargetNBD := func(trigger string) {
		targetCleanupOnce.Do(func() {
			sshClientMu.Lock()
			client := targetSSHClient
			sshClientMu.Unlock()
			if client == nil {
				return
			}
			pollStopCommands(&targetStopCommands, 5*time.Second, func(cmd string) {
				cctx, ccancel := context.WithTimeout(context.Background(), 5*time.Second)
				defer ccancel()
				if out, err := client.Run(cctx, cmd); err != nil {
					trace.Error("failed to stop target qemu-nbd export", "trigger", trigger, "error", err, "output", out)
				}
			})
		})
	}
	// measureReplicaWrittenAt stats every replica disk this run is
	// responsible for and renders the replica_written_at value describing
	// them (see libvirtsync.MetadataFieldReplicaWrittenAt).
	//
	// context.Background(), NEVER run()'s ctx. reportWorkerErr cancels ctx
	// BEFORE it pushes the error, and wg.Wait() returns strictly after that,
	// so on every failure path -- which is precisely what this stamp exists
	// for -- ctx is already done by the time this runs. remotessh.Client.Run
	// answers a done ctx before it even opens a session, so with ctx this
	// would fail ~100% of the time in its primary case and appear to work in
	// every success-path test. Same reason cleanupTargetNBD above and
	// cleanupSourceBridge below abandon ctx.
	//
	// Returns "" for "nothing to record", which the writer treats as a
	// no-op. Never fails the run: a missing stamp costs precision on the
	// next run's check, and replacing a real failure with this one would be
	// a strictly worse trade.
	measureReplicaWrittenAt := func(trigger string) string {
		stampMu.Lock()
		disks := append([]stampDisk(nil), stampDisks...)
		stampMu.Unlock()
		if len(disks) == 0 {
			return ""
		}
		sshClientMu.Lock()
		client := targetSSHClient
		sshClientMu.Unlock()
		if client == nil {
			return ""
		}

		paths := make([]string, 0, len(disks))
		devByPath := make(map[string]string, len(disks))
		for _, d := range disks {
			paths = append(paths, d.path)
			devByPath[d.path] = d.dev
		}
		sctx, scancel := context.WithTimeout(context.Background(), 30*time.Second)
		defer scancel()
		out, err := client.Run(sctx, util.StatMTimesCommand(paths))
		if err != nil {
			trace.Warning("could not read the replica disks' modification times, so this run will not record when it wrote them; if it fails, the next run's out-of-band-write check may refuse it",
				"trigger", trigger, "error", err, "output", out)
			return ""
		}
		byDev := make(map[string]int64, len(disks))
		for p, mtime := range util.ParseStatMTimes(out) {
			if dev, ok := devByPath[p]; ok {
				byDev[dev] = mtime
			}
		}
		return util.FormatReplicaWrittenAt(byDev)
	}

	// recordReplicaWrittenAt writes the stamp onto the TARGET domain,
	// best-effort, through a connection the CALLER owns.
	//
	// A narrow metadata merge, not a DefineDomain: this can run against a
	// target that is promoted and RUNNING, and rewriting a live domain's
	// whole definition from a typed round-trip is how configuration goes
	// missing. No removals, so failure_count is untouched.
	//
	// THE CONNECTION IS A PARAMETER, not tgtMgr captured, and that is the
	// whole reason this signature is shaped this way. Two of the three
	// callers are run()'s own goroutine and pass tgtMgr; the third is the
	// signal handler, which deliberately does not wait for run() (see the
	// handler below) and so must not touch run()'s connection.
	//
	// What sharing it costs: libvirtsync.Manager carries no lock, and the
	// Reconnect calls below replace its Conn in place. A disk goroutine
	// still using that Manager would read the pointer while this goroutine
	// wrote it -- a data race the detector sees -- and in the bad
	// interleaving would call into a virConnectPtr this goroutine had
	// already closed, which is a use-after-free in C, not a Go panic. On
	// the one path whose entire job is to leave the stamp that stops the
	// NEXT run being refused as an out-of-band write.
	//
	// Captured state is how that happened: every other object this handler
	// shares with run() got a mutex and a written rationale -- sshClientMu,
	// interruptedMu, srcDomMu, defineDomainMu, stampMu, checkpointMu -- and
	// this one was simply missed, because a captured variable needs no
	// declaration to be shared. Passing it in makes the sharing visible at
	// the call site, and tgtmgrhandoff_test.go fails if the handler ever
	// reaches for tgtMgr again.
	recordReplicaWrittenAt := func(trigger string, mgr *libvirtsync.Manager, value string) {
		if value == "" {
			return
		}
		exists, err := libvirtsync.DomainExists(mgr.Conn, cfg.TargetDomain)
		if err != nil {
			// NOT the same as "the domain is not there", and conflating the
			// two is how this failed silently. A connection that has died --
			// which is what an hour-long verify does to an idle qemu+ssh
			// link -- landed here, was reported at Debug as the ordinary
			// shape of a first run, and the stamp was never written. The
			// replica's disks were newer than its recorded timestamp from
			// then on, so every later sync was refused as an out-of-band
			// write, by the guard whose own safety net this is.
			//
			// So: say so, reconnect, and try again. The write below is the
			// only thing standing between a failed run and a replica nobody
			// can sync into without intervening by hand.
			trace.Warning("could not reach the target to record the replica write; reconnecting and retrying once",
				"trigger", trigger, "vm", cfg.TargetDomain, "error", err)
			if reconnErr := mgr.Reconnect(); reconnErr != nil {
				trace.Error("could not reconnect to the target to record when this run wrote the replica disks -- if this run fails, the NEXT one's out-of-band-write check will refuse it, because the disks are now newer than the timestamp on record. Clearing that needs -timestamp-tolerance-sec or a resync",
					"trigger", trigger, "vm", cfg.TargetDomain, "error", reconnErr)
				return
			}
			exists, err = libvirtsync.DomainExists(mgr.Conn, cfg.TargetDomain)
			if err != nil {
				trace.Error("could not reach the target to record when this run wrote the replica disks, even after reconnecting -- if this run fails, the NEXT one's out-of-band-write check will refuse it",
					"trigger", trigger, "vm", cfg.TargetDomain, "error", err)
				return
			}
		}
		if !exists {
			// A first full sync, or -reinit/-force-clean having undefined
			// the target: there is nothing to write to yet, and the run's
			// own DefineDomain carries the value instead. Not a warning --
			// this is the ordinary shape of a first run, and the only case
			// this branch should ever describe.
			trace.Debug("no target domain to record the replica write against yet", "trigger", trigger, "vm", cfg.TargetDomain)
			return
		}
		if err := libvirtsync.SetDomainMetadataFields(mgr, cfg.TargetDomain, map[string]string{
			libvirtsync.MetadataFieldReplicaWrittenAt: value,
		}); err != nil {
			// Same reasoning as above: retry once through a fresh connection
			// before accepting that the replica will refuse its next sync.
			trace.Warning("could not record when this run wrote the replica disks; reconnecting and retrying once",
				"trigger", trigger, "vm", cfg.TargetDomain, "error", err)
			if reconnErr := mgr.Reconnect(); reconnErr != nil {
				trace.Error("could not record when this run wrote the replica disks, and reconnecting to the target failed too; if this run fails, the next one's out-of-band-write check will refuse it",
					"trigger", trigger, "vm", cfg.TargetDomain, "error", reconnErr)
				return
			}
			if err := libvirtsync.SetDomainMetadataFields(mgr, cfg.TargetDomain, map[string]string{
				libvirtsync.MetadataFieldReplicaWrittenAt: value,
			}); err != nil {
				trace.Error("could not record when this run wrote the replica disks, even after reconnecting; if this run fails, the next one's out-of-band-write check will refuse it",
					"trigger", trigger, "vm", cfg.TargetDomain, "error", err)
				return
			}
			trace.Info("recorded the replica write after reconnecting to the target", "trigger", trigger, "vm", cfg.TargetDomain)
		}
	}

	// recordVerifyFailure persists the one finding in this program that has to
	// outlive the process: a comparison that RAN and found the replica's
	// contents differing from the source's.
	//
	// Everything else vmsync learns about a failed run is recoverable by
	// running it again -- a dropped ssh connection, a busy target, a wedged
	// export. This is not. The bytes on the replica are wrong, running again
	// does not by itself establish that they stopped being wrong, and the next
	// promotion has no way to find out. Hence a record on the target itself,
	// read back by TargetVerifyStateAllowsSync (which refuses the next sync)
	// and by failover.evidenceProblems (which refuses the promotion).
	//
	// Only the verdict, deliberately. Which blocks differed is already in this
	// run's log, in far more detail than a metadata field could hold, and
	// duplicating it here would create a second copy to keep honest across
	// reinits and restores. The log is the diagnosis; this is the flag.
	//
	// A write failure here is returned, not warned about: unlike
	// recordReplicaWrittenAt -- whose worst case is a spurious out-of-band-write
	// refusal on the next run, which is conservative -- failing to write THIS
	// leaves a known-bad replica indistinguishable from a good one.
	recordVerifyFailure := func() error {
		exists, err := libvirtsync.DomainExists(tgtMgr.Conn, cfg.TargetDomain)
		if err != nil {
			return fmt.Errorf("check whether target domain %s exists in order to record the verification failure: %w", cfg.TargetDomain, err)
		}
		if !exists {
			// A first full sync that failed verify: the run never reached
			// DefineDomain, so there is no replica definition for a promotion
			// to pick up and nothing to warn it away from. The disks that were
			// written are orphans with no domain pointing at them.
			trace.Warning("verification failed on a target domain that does not exist yet, so the finding cannot be recorded on it; the next run will sync from scratch regardless",
				"vm", cfg.TargetDomain)
			return nil
		}
		if err := libvirtsync.SetDomainMetadataFields(tgtMgr, cfg.TargetDomain, map[string]string{
			libvirtsync.MetadataFieldVerifyState:    libvirtsync.VerifyStateFailed,
			libvirtsync.MetadataFieldVerifyFailedAt: strconv.FormatInt(time.Now().Unix(), 10),
		}); err != nil {
			return err
		}
		trace.Error("recorded a verification FAILURE on the target: this replica's contents do not match its source, so it is not trustworthy for a promotion and vmsync will refuse to sync into it until the finding is cleared",
			"vm", cfg.TargetDomain,
			"evidence", "the compare output earlier in this log names the blocks that differed; this record holds only the verdict",
			"recovery", "-verify-failure-reinit recopies and then re-verifies before clearing this; -force-clean discards the replica outright")
		return nil
	}

	cleanupSourceBridge := func(trigger string) {
		sourceCleanupOnce.Do(func() {
			sshClientMu.Lock()
			client := sourceSSHClient
			sshClientMu.Unlock()
			if client == nil {
				return
			}
			pollStopCommands(&sourceStopCommands, 5*time.Second, func(cmd string) {
				cctx, ccancel := context.WithTimeout(context.Background(), 5*time.Second)
				defer ccancel()
				if out, err := client.Run(cctx, cmd); err != nil {
					trace.Error("failed to stop source nbd bridge", "trigger", trigger, "error", err, "output", out)
				}
			})
		})
	}
	// thawGuest thaws the source guest. It is called by whoever sourceFreeze
	// told to, and records what came of it (thawTracker): a guest left frozen is
	// the one outcome of a run that somebody has to act on at once.
	//
	// NOTHING IS LOGGED UNTIL THE THAW HAS ANSWERED. A log write waits for as
	// long as whatever reads the log does not read, and a line written here
	// before the thaw would keep the guest frozen for that long (see
	// freezeStartThaw). That the guest was frozen, why it was thawed and how
	// long it was kept are said in one line once it runs again.
	thawGuest := func(trigger string) {
		if err := callOnSrcDom("thaw source filesystem", thawCallTimeout, func() error {
			// Read as the thaw is sent: from the freeze being asked for to
			// the thaw being asked for is the time -freeze-timeout limits.
			freezeToThaw := srcFreeze.sinceAsked()
			// Runs on the goroutine callWithTimeout started, which
			// OUTLIVES the timeout. So this may report back long after
			// the call was given up on -- and when it does, it is the
			// authoritative answer and supersedes the timeout.
			//
			// ThawFs asks on srcDom first and, when that fails, on new
			// connections to the source: this run's own may be closed.
			if libvirtsync.ThawFs(srcDom, cfg.SourceURI, cfg.SourceDomain) {
				if setThawState(thawRefused) {
					// The timeout above resolved, and badly. Said out
					// loud so the journal does not leave an operator to
					// guess which of the two lines is current.
					trace.Error("the thaw that timed out has now reported back, and it FAILED: this guest's filesystems ARE frozen and it blocks on every write until somebody runs virsh domfsthaw against it",
						"trigger", trigger)
				}
				return nil
			}
			// Recorded before it is said, so that a log nobody reads cannot
			// keep a thaw that took from counting.
			resolvedTimeout := setThawState(thawOK)
			trace.Info("the source filesystems were frozen and are thawed again",
				"freeze_to_thaw_ms", freezeToThaw.Milliseconds(), "trigger", trigger)
			if resolvedTimeout {
				// The retraction. Without this the journal carries an
				// ERROR saying the guest may be frozen and, a few lines
				// later, an INFO saying it thawed, with nothing to tell
				// an operator which one won.
				trace.Warning("the thaw that timed out has now completed: the guest is NOT frozen, and the timeout reported above can be disregarded",
					"trigger", trigger, "timeout", thawCallTimeout)
			}
			return nil
		}); err != nil {
			// A timeout is NOT a failure. The call did not come back in
			// time, which is a different fact from the guest agent
			// refusing: the thaw may well land a moment later, and this
			// state is superseded if it does.
			//
			// It is still reported, because an unresolved timeout has to
			// reach a person -- but as an unknown to check, not as the
			// certainty that a refusal is.
			setThawState(thawTimedOut)
			trace.Error("thaw source filesystem did not complete in time; the guest MAY still have its filesystems frozen -- if a later line reports the thaw completing, this was a slow guest agent and can be disregarded, otherwise run virsh domfsthaw against it",
				"trigger", trigger, "timeout", thawCallTimeout, "error", err)
		}
	}

	// queueThaw leaves a thaw waiting in libvirt for a freeze that has not
	// answered, because this process will not be there when it does. See
	// leaveThawQueued for what that covers, which is not everything: the run
	// stays recorded as one whose thaw did not answer unless that thaw is seen
	// to take.
	queueThaw := func(trigger string) {
		thawed := func() {
			setThawState(thawOK)
			trace.Info("the thaw queued behind the guest's freeze has run, so the guest is not frozen", "trigger", trigger)
		}
		err := leaveThawQueued(queuedThawWait, func() error { return srcDom.FSThaw(nil, 0) }, thawed, callOnSrcDom)
		if errors.Is(err, ErrCallTimedOut) {
			trace.Error("the guest's freeze was asked for and has not answered, so the guest cannot be thawed yet. A thaw was left queued in libvirt, which runs it when the freeze lands, also after this process has gone, provided that is within thirty seconds. A freeze slower than that leaves the guest FROZEN until somebody runs virsh domfsthaw against it",
				"trigger", trigger)
		} else if err != nil {
			trace.Error("the guest's freeze was asked for and has not answered, and libvirt refused the thaw that was to wait behind it. If that freeze lands, the guest stays FROZEN until somebody runs virsh domfsthaw against it",
				"trigger", trigger, "error", err)
		}
	}

	// thawSource is how the guest gets thawed, from wherever that is decided:
	// run() once the backup job has started or failed, the freeze timeout, a
	// return on the way (deferred), and the signal handler. It can be called
	// any number of times and from any goroutine: sourceFreeze lets exactly one
	// caller thaw, and none when the guest is not frozen.
	//
	// A signal can land while the freeze is still being asked for. That guest
	// cannot be thawed yet and will be frozen in a moment, so the call waits
	// for the freeze to answer rather than leave a frozen guest behind a
	// process that is exiting. When the answer has still not come it leaves a
	// thaw queued in libvirt (queueThaw), and the freeze's own caller thaws
	// the guest as well, if the freeze takes while this process is still
	// there (see freeze in run()).
	thawSource := func(trigger string) {
		thawNow, unanswered := srcFreeze.claim(freezeAnswerWait(cfg.TestFault))
		if unanswered {
			setThawState(thawTimedOut)
			queueThaw(trigger)
			return
		}
		if thawNow {
			thawGuest(trigger)
		}
	}

	// cleanupOrphanedCheckpoint deletes checkpointName if, and only if, it
	// was actually created this run (checkpointAdvanced) but the data copy
	// it's meant to be the baseline for never finished (cptFate.discard)
	// -- otherwise a failed or interrupted run leaves behind a checkpoint
	// the next run would wrongly trust as a valid incremental baseline.
	//
	// Deliberately ONE closure and not two hand-duplicated pieces of logic
	// -- one here as a defer in run()'s own flow, another inline in the
	// signal handler's goroutine below -- however tempting the reasoning
	// that "os.Exit skips defers, so only one of them ever actually runs."
	// That reasoning does not hold: os.Exit only skips run()'s defer if it
	// fires *before* run() returns, but nothing stops run()'s own goroutine
	// from returning on its own (noticing ctx cancellation, or a resource
	// the signal handler already tore down failing an in-flight call) while
	// the signal handler's goroutine is still mid-cleanup, heading for its
	// own os.Exit. In that overlap, two copies would read
	// checkpointName/checkpointAdvanced and the checkpoint's fate independently --
	// one of them easily without checkpointMu at all -- and could reach
	// different conclusions about the exact same checkpoint from a torn or
	// stale read, including the read that decides *not* to delete when
	// deletion was actually warranted: precisely the "orphaned checkpoint"
	// outcome that duplication looks like it rules out.
	//
	// One checkpointCleanupOnce-guarded closure, callable from both places,
	// closes this off completely instead of narrowing the window: whichever
	// caller gets here first is the only one that actually evaluates
	// anything.
	cleanupOrphanedCheckpoint := func(trigger string) {
		checkpointCleanupOnce.Do(func() {
			// No start of the backup job begins from here on, and one that is
			// out is waited for (see backupStart): libvirt makes the
			// checkpoint in that same call, and one it is still making can
			// neither be found nor removed. Asked before anything is read,
			// so that what is read below is what the start left. A run that
			// never asked for its start has made no checkpoint.
			if asked, _ := bkStart.settle(backupStartAnswerWait); !asked {
				return
			}
			// Both under checkpointMu, once, rather than reading each
			// separately -- a signal (or run()'s own defer) landing while
			// the start of the backup is arming checkpointAdvanced must see
			// either the fully-pre-checkpoint state or the
			// fully-post-checkpoint state, never a stale mix of the two.
			checkpointMu.Lock()
			name, advanced := checkpointName, checkpointAdvanced
			checkpointMu.Unlock()
			if name == "" || !advanced {
				return
			}
			// The checkpoint is this cleanup's to remove unless run() has
			// kept it, and run() is told the answer: once this says yes,
			// run() does not record the checkpoint on the target (see
			// checkpointFate, and discard for what the wait is for).
			if !cptFate.discard(checkpointKeepGrace) {
				return
			}
			if err := callOnSrcDom("delete checkpoint", srcDomCallTimeout, func() error {
				return libvirtsync.DeleteCheckpointIfExists(srcDom, name)
			}); err != nil {
				trace.Error("failed to delete checkpoint", "trigger", trigger, "checkpoint", name, "error", err)
				retryErr := callWithTimeout("delete checkpoint via reconnect", 5*time.Second, func() error {
					return libvirtsync.DeleteCheckpointViaReconnect(cfg.SourceURI, cfg.SourceDomain, name)
				})
				if retryErr != nil {
					trace.Error("failed to delete checkpoint via reconnect", "trigger", trigger, "checkpoint", name, "error", retryErr)
				} else {
					trace.Info("removed checkpoint via reconnect path", "trigger", trigger, "checkpoint", name)
				}
			} else {
				trace.Info("removed checkpoint", "trigger", trigger, "checkpoint", name)
			}
		})
	}

	// Room for every stop signal that counts (see forceExitSignal): the
	// runtime drops a signal that finds this channel full.
	sigCh := make(chan os.Signal, forceExitSignal)
	doneCh := make(chan struct{})
	// SIGHUP is in the list because Go's default disposition for it is to
	// terminate the process -- immediately, with no traceback, no deferred
	// "vmsync run finished", and none of the cleanup below. A hangup is
	// therefore the ONE signal that could take a run down leaving no trace
	// whatsoever of why, which is exactly as mysterious as it sounds when
	// what it leaves behind is a libvirt backup job that blocks every
	// subsequent sync of that domain.
	//
	// It reaches a run through the controlling terminal: a replication pass
	// started by hand over SSH, and the session dropping (or the window
	// closing) hours later while the long disks are still verifying. Every
	// vmsync in that process group gets it at once, which is why it takes
	// out "all the big VMs" and none of the small ones -- those had already
	// finished. Treated exactly like SIGTERM rather than ignored: the run
	// should still stop, it should just stop the way an interrupted run is
	// supposed to, saying so and putting the domain back.
	signal.Notify(sigCh, stopSignals...)
	defer signal.Stop(sigCh)
	defer close(doneCh)
	go func() {
		select {
		case sig := <-sigCh:
			trace.Info("received signal", "signal", sig.String())
			interruptedMu.Lock()
			interrupted = true
			interruptedMu.Unlock()
			// A rebuild that has not come to its record yet does not write it
			// any more: run() goes on beside this goroutine, and the record
			// would be the next thing it does to the replica. Said before the
			// cleanups below and not with the wait that follows them, so that
			// a rebuild still at work on the source ends there. One that has
			// asked already goes on, and is waited for below. See
			// replicaDisplacement.
			displacing.stop()
			// The stop signals that follow this one are counted and logged
			// while the cleanup below runs, and only number forceExitSignal
			// ends the process: see that constant for why a second one must
			// not. This goroutine reads sigCh no further, so the watcher is
			// its only reader from here on.
			go watchRepeatedStopSignals(sigCh, doneCh, func() { os.Exit(1) })
			// These touch independent connections (source libvirt, target
			// SSH) with no dependency on each other, so run them
			// concurrently -- worst-case wait is the slowest ONE of them,
			// not their sum, before the process can actually exit.
			var cleanupWg sync.WaitGroup
			// Six, not seven: cleanupVerifyWindow is gone along with the
			// second backup job it existed to tear down. abortBackup now
			// covers the only backup job a run ever has.
			cleanupWg.Add(6)
			go func() { defer cleanupWg.Done(); abortBackup(sig.String()) }()
			go func() { defer cleanupWg.Done(); cleanupTargetNBD(sig.String()) }()
			go func() { defer cleanupWg.Done(); cleanupSourceBridge(sig.String()) }()
			go func() { defer cleanupWg.Done(); resumeSource(sig.String()) }()
			go func() { defer cleanupWg.Done(); thawSource(sig.String()) }()
			go func() { defer cleanupWg.Done(); cleanupOrphanedCheckpoint(sig.String()) }()
			cleanupWg.Wait()

			// A REBUILD THAT HAS BEGUN TO REPLACE THE REPLICA GETS TO SET ITS
			// DISKS ASIDE, and this wait stands before cancel() for that reason.
			// cancel()
			// fails every command run() still has to send to the target, the
			// renames among them: a rebuild cut off there leaves the disks of
			// the last sync in place, whole, under a record that calls them
			// half-written and names files set aside that do not exist.
			//
			// After the cleanups, which have given the source back by now and
			// did not have to wait for this. A rebuild that never began the
			// stretch is not waited for at all. See replicaDisplacement.
			if began, ended := displacing.settle(displacementWait); began && !ended {
				trace.Error("a rebuild has begun to replace the replica and has not set its disks aside in the time this cleanup waits for that; leaving all the same. It may have written its record on the replica (replica_incomplete) by now. A disk of this replica that is still under its own name on the target was not touched by this rebuild: it is what was there before it, whatever that record and a refused promotion say of it. docs/RUNBOOK.md says how to tell for each disk",
					"signal", sig.String(), "vm", cfg.TargetDomain, "waited", displacementWait)
			}
			cancel()

			// Give DefineDomain's own undefine-then-redefine window (see
			// defineDomainInFlight's own doc comment for why it's narrow
			// but not zero) a brief, bounded chance to finish on its own
			// before force-exiting through it -- its own rollback
			// machinery already handles a synchronous failure correctly,
			// but only os.Exit landing *outside* this window lets it ever
			// run at all. Two sequential libvirt RPCs finish in a small
			// fraction of this budget in the overwhelmingly common case,
			// so this adds negligible delay to a normal interrupt; it
			// exists entirely for the rare case where a signal happens to
			// land inside the window.
			defineDomainWaitDeadline := time.Now().Add(2 * time.Second)
			for {
				defineDomainMu.Lock()
				inFlight := defineDomainInFlight
				defineDomainMu.Unlock()
				if !inFlight || time.Now().After(defineDomainWaitDeadline) {
					if inFlight {
						trace.Warning("timed out waiting for the target domain redefine to finish before exiting -- its own definition may be left in an inconsistent state; verify it by hand (virsh dumpxml) before trusting this target", "signal", sig.String())
					}
					break
				}
				time.Sleep(50 * time.Millisecond)
			}

			// Everything externally visible (backup job, target bridge/
			// qemu-nbd, checkpoint) is now torn down above. Don't wait for
			// wg.Wait() in run() below to unblock: if a sync goroutine is
			// stuck inside a synchronous libnbd call (Pread/Pwrite/
			// BlockStatus) against a wedged connection, context cancellation
			// alone can never force it to return -- Go has no way to
			// interrupt a blocked cgo call from another goroutine, so the
			// process could otherwise sit there forever despite a clean
			// signal handler. Exit directly instead.
			trace.Warning("cleanup complete, forcing process exit", "signal", sig.String())
			// Record what was written to the replica, for the same reason as
			// the two writes below: os.Exit skips run() entirely, so the
			// stamp taken there never happens on this path. An interrupted
			// run has usually written disks -- vmsync-agent SIGTERMs every
			// scheduled sync on shutdown or reload -- and without this the
			// next run refuses on a fresh mtime nothing accounts for.
			//
			// The cleanup goroutines above have already killed every target
			// export, so nothing there still holds a replica disk open.
			//
			// PARTIAL BY DESIGN: this handler deliberately does not wait for
			// the disk goroutines, so a disk still inside qemu-img commit
			// right now is not recorded. That under-records -- the next run
			// may still refuse, exactly as it does today -- and never
			// over-records, which is the safe direction. See
			// MetadataFieldReplicaWrittenAt.
			// Through a connection of its OWN, never tgtMgr.
			//
			// This goroutine does not wait for run() -- that is decided
			// just above, for reasons that have nothing to do with
			// libvirt -- so run() may still be using tgtMgr right now, and
			// recordReplicaWrittenAt reconnects on failure by replacing
			// that Manager's Conn in place. Sharing it would race a disk
			// goroutine's dereference and, in the bad interleaving, call
			// into a connection this goroutine had just closed.
			//
			// A one-shot connection is the right shape HERE in a way it is
			// not in run(): Reconnect's own comment explains that it heals
			// the Manager because run()'s later calls -- the role read,
			// then DefineDomain -- have to complete as a unit. Nothing
			// follows this one but the metrics file, the result file and
			// os.Exit. It is also what the SOURCE side of this handler
			// already does: resume, stop-backup and delete-checkpoint all
			// go through ViaReconnect helpers that open their own
			// connection, which is why srcMgr was never exposed this way.
			//
			// The DIAL is bounded at five seconds, like those three.
			// Reusing run()'s open connection used to make this step free;
			// dialling our own does not, and a libvirt dial has no timeout
			// of its own, so a wedged target network would hang the one
			// path whose job is to exit promptly. A dial still running when
			// the bound fires is abandoned, as theirs are. Only the dial:
			// the measure already carries its own 30s ssh deadline and the
			// metadata write was unbounded here before this change, so this
			// bounds the one thing the change added rather than redefining
			// the path's budget.
			//
			// Measured FIRST, and the dial skipped when there is nothing to
			// write. measureReplicaWrittenAt returns "" after two mutex
			// reads and no I/O when no disk has been stamped yet or the
			// target ssh client was never dialled -- which is most
			// interrupts, since vmsync-agent SIGTERMs every scheduled sync
			// on shutdown or reload, often before a byte has moved. Dialling
			// before measuring would spend a libvirt connection on every one
			// of those for a value that is about to be discarded.
			if stamp := measureReplicaWrittenAt(sig.String()); stamp != "" {
				var stampMgr *libvirtsync.Manager
				stampErr := callWithTimeout("connect to the target to record the replica write", 5*time.Second, func() error {
					m, err := libvirtsync.Connect(cfg.TargetURI)
					if err != nil {
						return err
					}
					stampMgr = m
					return nil
				})
				// If the dial fails there is nothing to be done but say so,
				// and say what it costs: the same outcome the
				// reconnect-failed branches inside recordReplicaWrittenAt
				// already report, with the same consequence for the next run.
				if stampErr != nil {
					trace.Error("could not reach the target to record when this run wrote the replica disks -- if this run is retried, the NEXT one's out-of-band-write check may refuse it, because the disks are now newer than the timestamp on record. Clearing that needs -timestamp-tolerance-sec or a resync",
						"trigger", sig.String(), "vm", cfg.TargetDomain, "uri", cfg.TargetURI, "error", stampErr)
				} else {
					recordReplicaWrittenAt(sig.String(), stampMgr, stamp)
					_ = stampMgr.Close()
				}
			}
			// Mirrors the deferred metrics write further up in run() --
			// duplicated here for the same reason as the checkpoint cleanup
			// above: os.Exit below skips that defer entirely. An interrupted
			// run is always recorded as a failure, regardless of how far the
			// sync had gotten.
			writeMetricsTextfile(metrics.StateFailure)
			// And the result file, for the same reason -- with more at stake.
			// The cleanup above has just tried to thaw the guest, and this is
			// the path where that thaw is most likely to have failed: the
			// process is already being torn down, possibly because something
			// is wedged. If it did fail, this file is the only thing that will
			// ever tell the agent that a production guest was left frozen.
			writeRunResult()
			os.Exit(1)
		case <-doneCh:
			return
		}
	}()

	srcXML, err := srcDom.GetXMLDesc(0)
	if err != nil {
		return fmt.Errorf("read source domain xml: %w", err)
	}
	trace.Info("discovered source domain", "domain", cfg.SourceDomain)

	qcowDisks, err := disk.ParseQcowDisks(srcXML)
	if err != nil {
		return err
	}

	// THE GATE, and it is here for what has not happened yet. Nothing above
	// this line has written to either host: ensureTargetDiskDirs is the first
	// target write, journal.Intent the first durable record, and the target run
	// lock is taken later still. A domain whose disks cannot all be replicated
	// is refused having cost nothing -- no lock, no directory, no checkpoint.
	//
	// Above the len(qcowDisks) == 0 check below, deliberately: a domain whose
	// ONLY disk is raw is the likeliest shape of this, and that check would
	// otherwise answer it with "no qcow2 disks found", which reads as a domain
	// with no storage rather than as one with storage vmsync cannot copy.
	//
	// Decided from the LIVE XML, as read above. The agent's inventory reads the
	// persistent one, so `virsh attach-disk --config` without --live can make
	// the two disagree; the refusal says which document it read so an operator
	// seeing that disagreement knows which half to believe.
	unreplicable, err := disk.UnreplicableDisks(srcXML)
	if err != nil {
		return fmt.Errorf("read the source domain's unreplicable disks: %w", err)
	}
	allDevs, err := disk.TargetDevs(srcXML)
	if err != nil {
		return fmt.Errorf("read the source domain's disk devices: %w", err)
	}
	sourceByDev, err := disk.SourceByTargetDev(srcXML)
	if err != nil {
		return fmt.Errorf("read the source domain's disk paths: %w", err)
	}
	selection := diskSelection{
		domain:       cfg.SourceDomain,
		all:          allDevs,
		unreplicable: unreplicable,
		sourceByDev:  sourceByDev,
		ignore:       cfg.IgnoreDisk,
		drop:         cfg.DropDisk,
	}
	if err := selection.check(); err != nil {
		return err
	}
	// After the gate, so the list every later stage iterates is the set that
	// was approved -- and before the emptiness check, so excluding every disk
	// is caught by the gate's own message rather than by this one.
	qcowDisks = replicatedDisks(qcowDisks, cfg.IgnoreDisk, cfg.DropDisk)
	if len(qcowDisks) == 0 {
		return fmt.Errorf("no qcow2 disks found for domain %s", cfg.SourceDomain)
	}
	trace.Info("discovered qcow2 disks", "count", len(qcowDisks))
	if excluded := selection.excludedDevices(); len(excluded) > 0 {
		// Every run, at WARNING, because a deliberately partial replica is a
		// standing condition with nothing that clears it: unlike a failed
		// sync, no later run makes it whole, so the only thing that can keep
		// it visible is saying so each time.
		trace.Warning("this replica is deliberately partial: the disks below are not copied, and a failover to it brings up a VM without them",
			"domain", cfg.SourceDomain,
			"not_replicated", strings.Join(excluded, ","),
			"kept_in_definition", strings.Join(cfg.IgnoreDisk.Names(), ","),
			"removed_from_definition", strings.Join(cfg.DropDisk.Names(), ","))
	}

	// Clears the backup job of a vmsync that died here, and stands down for
	// anybody else's job -- under -reinit too, which is asked to rebuild a
	// replica and not to cancel another tool's backup. main() took the source's
	// run lock before calling run(), which is what proves that vmsync dead.
	markHost, err := libvirtsync.LocalMarkHost()
	if err != nil {
		return err
	}
	if err := libvirtsync.EnsureSourceIdle(srcDom, cfg.SourceDomain, markHost, qcowDisks); err != nil {
		return err
	}

	sourceNeedsSSH := util.UriUsesSSH(cfg.SourceURI)
	if sourceNeedsSSH {
		sourceSSHConfig, err := remotessh.ConfigFromLibvirtURI(
			cfg.SourceURI,
			cfg.SSHUser,
			cfg.SSHKey,
			cfg.SSHPassword,
			cfg.KnownHosts,
			cfg.SSHPort,
			cfg.SSHInsecure,
			time.Duration(cfg.SSHTimeoutSec)*time.Second,
		)
		if err != nil {
			return err
		}
		trace.Info("source URI uses SSH; qemu-img info will run remotely", "user", sourceSSHConfig.User, "host", sourceSSHConfig.Address, "port", sourceSSHConfig.Port)
		sourceClient, dialErr := remotessh.Dial(sourceSSHConfig)
		if dialErr != nil {
			return fmt.Errorf("connect ssh for source qemu-img execution: %w", dialErr)
		}
		sshClientMu.Lock()
		sourceSSHClient = sourceClient
		sshClientMu.Unlock()
		defer sourceSSHClient.Close()
		if err := nbdbridge.CheckRemote(ctx, sourceSSHClient, bridgeCfg, sourceSSHConfig.Address); err != nil {
			return err
		}
	} else {
		trace.Info("source URI does not use SSH; qemu-img info will run locally")
	}

	for i, d := range qcowDisks {
		var chain []disk.QemuImgInfo
		if sourceNeedsSSH {
			trace.Info("running remote qemu-img info", "disk", d.TargetDev, "path", d.Source)
			chain, err = disk.QemuImgInfoChainJSONRemote(ctx, sourceSSHClient, d.Source)
		} else {
			trace.Info("running local qemu-img info", "disk", d.TargetDev, "path", d.Source)
			chain, err = disk.QemuImgInfoChainJSON(d.Source)
		}
		if err != nil {
			return err
		}
		info := chain[0]
		qcowDisks[i].VirtualSize = info.VirtualSize
		qcowDisks[i].ClusterSize = info.ClusterSize

		// --backing-chain returns the chain ordered top (d.Source itself)
		// to base; the last element is the disk's real, stable base file.
		// d.Source is whatever the domain's disk currently points at, which
		// differs from that stable base both when an external snapshot
		// exists (virsh snapshot-create --disk-only redirects the domain to
		// a new overlay named after the snapshot) and, unrelated to
		// snapshots, when the disk is a permanent qcow2 linked clone of a
		// shared base image -- this resolution can't tell the two apart
		// (see QcowDisk.RootSource), so the log below doesn't assert which
		// one it is. Target-side paths are named after this base, not
		// d.Source, so they keep matching the real target file that
		// earlier syncs already created under the same resolved name.
		rootPath := disk.ResolveRootSource(chain, d.Source)
		if rootPath != d.Source {
			trace.Info("disk has a backing file chain, resolved target-side naming to its base (external snapshot or linked clone)", "disk", d.TargetDev, "active", d.Source, "base", rootPath)
		}
		qcowDisks[i].RootSource = rootPath

		trace.Info("disk info", "disk", d.TargetDev, "format", info.Format, "virtual_size", d.VirtualSize, "path", d.Source, "discard", d.DiscardMode)
	}

	// THE ONE CALL SITE of the unsupported monitor route.
	//
	// Deleting that route touches three things: this closure's body, the
	// adapter in cmd/vmsync/unsupportedcensus.go, and the package it calls.
	// This file does not import that package and names none of its
	// identifiers -- everything goes through the adapter -- which is what
	// keeps the deletion a bounded change rather than an audit of all 8,900
	// lines here.
	//
	// Defined here because this is the first point at which every captured
	// value exists: qcowDisks with its backing chains resolved immediately
	// above, the source's SSH client, the domain handle, and the bounded-call
	// helper that keeps an unresponsive qemu from parking the run while it
	// holds the source's run lock.
	//
	// WHY THE IMAGE READ IS STILL HERE. Neither reader is a superset of the
	// other: qemu-img reports the bitmap directory the FILE holds, so it
	// cannot see one made during the running qemu's life, and the monitor
	// reports what qemu HOLDS, so it cannot see one left in a file that qemu
	// never reloaded. The census unions them and only ever adds.
	//
	// USED BY THE REINIT PATH ONLY -- the read after the chain drop and the
	// re-read after a clearing. Deliberately not by the pre-drop read, which
	// would mark a domain tainted on a run that may still refuse having
	// changed nothing, and not by the per-sync dead-generation report, which
	// runs on every sync of every pair.
	bitmapCensusFor := func(ctx context.Context) (censusResult, error) {
		fromFile, fileErr := leftoverCheckpointBitmaps(ctx, sourceNeedsSSH, sourceSSHClient, qcowDisks)
		active, activeErr := libvirtsync.DomainActive(srcDom)
		res := bitmapCensus(censusInput{
			Domain:    cfg.SourceDomain,
			Disks:     qcowDisks,
			FromFile:  fromFile,
			FileErr:   fileErr,
			Active:    active,
			ActiveErr: activeErr,
			Query: func() (string, error) {
				return censusQuery(srcDom, cfg.SourceDomain, callOnSrcDom, srcDomCallTimeout)
			},
		})
		for _, n := range res.Notes {
			if n.Level == censusInfo {
				trace.Info(n.Text, "vm", cfg.SourceDomain)
				continue
			}
			trace.Warning(n.Text, "vm", cfg.SourceDomain)
		}
		return res, fileErr
	}

	targetNeedsSSH := util.UriUsesSSH(cfg.TargetURI)
	if !targetNeedsSSH {
		return fmt.Errorf("target URI must be ssh-based for remote target file creation")
	}
	targetSSHConfig, err := remotessh.ConfigFromLibvirtURI(
		cfg.TargetURI,
		cfg.SSHUser,
		cfg.SSHKey,
		cfg.SSHPassword,
		cfg.KnownHosts,
		cfg.SSHPort,
		cfg.SSHInsecure,
		time.Duration(cfg.SSHTimeoutSec)*time.Second,
	)
	if err != nil {
		return err
	}
	trace.Debug("resolved target ssh connection", "user", targetSSHConfig.User, "host", targetSSHConfig.Address, "port", targetSSHConfig.Port, "key", targetSSHConfig.PrivateKeyPath)
	targetClient, dialErr := remotessh.Dial(targetSSHConfig)
	if dialErr != nil {
		return fmt.Errorf("connect ssh for target file/export execution: %w", dialErr)
	}
	sshClientMu.Lock()
	targetSSHClient = targetClient
	sshClientMu.Unlock()
	defer targetSSHClient.Close()

	// The action journal, opened at the FIRST moment both of the things it
	// needs exist: a path to the replica's disks on the target (resolved just
	// above, with each disk's chain walked to its base) and a way to reach the
	// host holding them. It is written beside those disks, on that host,
	// because the disks are what it is about and because the machine running
	// this sync is the one most likely to be the thing that died.
	//
	// The intent lands BEFORE the reinit block below, which is the first step
	// in a sync that can displace anything, and before the first qemu-img
	// create of a base on the non-reinit full-sync path. That ordering is the
	// whole mechanism: a record flushed at exit would be removed by exactly
	// the events worth recording.
	//
	// EARLIER THAN THIS IS NOT POSSIBLE, and it is worth being honest about
	// what that costs. Everything before this point is source-side reading and
	// preflight -- connecting, listing disks, resolving backing chains -- with
	// one exception, the unconditional cleanup of a leftover verify-window
	// checkpoint from an older build, which touches the SOURCE's checkpoint
	// metadata and not the replica. Nothing that can leave the replica
	// half-written happens above this line.
	// What the displaced-set sweep did, filled in further down and read by the
	// outcome closure below. Journalled rather than only logged: this run may
	// have deleted a full-size copy of a replica, and an operator asking later
	// what became of an aside they were relying on has to be able to find the
	// answer beside the replica rather than in whatever kept the run's stdout.
	var displaced leftoverSweep

	// Which file is each disk's replica. Decided here, before the first path on
	// the target is built: everything below asks replicaPath, and -force-clean
	// removes the definition this reads. See replicapath.go.
	definedOnTarget, err := replicaDisksOnTarget(tgtMgr, cfg.TargetDomain)
	if err != nil {
		return err
	}
	if err := keepReplicaNames(ctx, targetSSHClient, cfg, qcowDisks, definedOnTarget); err != nil {
		return err
	}

	// BEFORE the recorder, and the ordering is load-bearing: the journal's root
	// is the directory the disks live in, and it creates that directory unowned.
	// See ensureTargetDiskDirs for what the other order leaves behind.
	//
	// This is also the first thing in a run that writes to the target at all,
	// which is what makes the guarantee hold for everything after it -- the
	// target-side run lock and the restore-point store both create their own
	// directories under this one.
	if err := ensureTargetDiskDirs(ctx, targetSSHClient, cfg, qcowDisks); err != nil {
		return err
	}

	// -reinit-after-failures with no target VM to count failures on: see
	// missingTargetReinit. Decided here so the journal below records the kind
	// of run this really is. cfg is this function's own copy.
	if cfg.ReinitAfterFailures > 0 && !cfg.Reinit {
		left, err := leftForMissingTarget(ctx, tgtMgr, srcDom, targetSSHClient, cfg, qcowDisks)
		if err != nil {
			return err
		}
		if left != "" {
			trace.Warning("-reinit-after-failures: the target VM does not exist, so no failure could ever be counted, and an earlier run left something behind; forcing a reinit",
				"vm", cfg.TargetDomain, "left_behind", left)
			cfg.Reinit = true
			// Nobody asked for this one either, so it keeps the restore points.
			cfg.ReinitAutomatic = true
		}
	}

	journal := newRecorder(cfg, targetSSHClient, replicaPath(cfg, qcowDisks[0]), cfg.TargetDomain)
	syncIntent := map[string]string{
		"mode":          syncJournalMode(cfg),
		"source":        util.ReplicaHost(cfg.SourceURI, cfg.LocalHostName) + ":" + cfg.SourceDomain,
		"disks":         strconv.Itoa(len(qcowDisks)),
		"replaced_disk": cfg.ReplacedDiskAction,
	}
	// Named, not merely counted. "disks" above is the number this run copied,
	// so a two-disk machine with one excluded records "1" -- the same record a
	// genuinely one-disk machine writes. At failover time, beside the replica,
	// those two have to be distinguishable.
	if len(cfg.IgnoreDisk.Names()) > 0 {
		syncIntent["ignored_disks"] = strings.Join(cfg.IgnoreDisk.Names(), ",")
	}
	if len(cfg.DropDisk.Names()) > 0 {
		syncIntent["dropped_disks"] = strings.Join(cfg.DropDisk.Names(), ",")
	}
	journal.Intent(ctx, journalVerbSync, syncIntent)
	// Registered AFTER the SSH client's own Close defer, so it runs BEFORE it:
	// the outcome has to cross the connection the record is written over.
	//
	// A run killed by a signal never reaches this, because the handler calls
	// os.Exit and nothing deferred runs. That is deliberate rather than a gap
	// -- the intent with no outcome IS the evidence that the run stopped
	// mid-flight, which is the CI-02 signature, and adding an SSH round trip
	// to a signal path that is already racing several timeouts would risk the
	// cleanup that actually matters.
	defer func() {
		checkpointMu.Lock()
		effective, effectiveParent := checkpointName, parent
		checkpointMu.Unlock()
		detail := map[string]string{
			"mode":       syncOutcomeMode(cfg, effectiveParent),
			"checkpoint": effective,
			"parent":     effectiveParent,
		}
		// Only when there is something to say, so this does not add three keys
		// to every record on every estate that has no displaced sets at all.
		if len(displaced.Found) > 0 {
			detail["displaced_sets"] = strconv.Itoa(len(displaced.Found))
			detail["displaced_bytes"] = strconv.FormatInt(displaced.FoundBytes, 10)
		}
		if len(displaced.Unreclaimable) > 0 {
			// Recorded even though no run will act on it: a journal that shows
			// only what changed cannot answer "why is this disk still full".
			detail["unreclaimable_sets"] = strconv.Itoa(len(displaced.Unreclaimable))
			detail["unreclaimable_bytes"] = strconv.FormatInt(displaced.UnreclaimableBytes, 10)
		}
		if len(displaced.Removed) > 0 {
			detail["reclaimed_sets"] = strconv.Itoa(len(displaced.Removed))
			detail["reclaimed_bytes"] = strconv.FormatInt(displaced.RemovedBytes, 10)
		}
		if displaced.Refused != "" {
			detail["reclaim_refused"] = displaced.Refused
		}
		finishAction(ctx, journal, runErr, detail)
		if n := journal.Failures(); n > 0 {
			trace.Warning("this run could not write part of its action journal, so the record beside the replica is incomplete. The sync itself is unaffected: the journal is evidence, never an input to a decision",
				"vm", cfg.TargetDomain, "lost_records", n)
		}
	}()

	// checksumEnabled is THE decision about the pre-commit integrity check
	// for this run, resolved once, here.
	//
	// Resolved in one place rather than re-derived at each use, and that is
	// not tidiness: the port layout reserves a block for this check, and the
	// copy and the check itself each consult it. Three copies of a predicate
	// that must agree is precisely how a run ends up binding outside the
	// range it reserved -- the hazard targetPortsNeeded's own comment exists
	// to warn about. It sits here because this is the earliest point where
	// both things it depends on exist: the flag, and an SSH connection to
	// the target to ask about the helper.
	//
	// Note what it does NOT depend on: -compress/-netbuffer. The check runs
	// vmsync-bridge-helper as a ONE-SHOT command over SSH, so it needs no
	// relay running, no bridge port and no compression -- only the binary
	// present at -bridge-helper-path. Tying it to bridging would have denied
	// the check to every estate that deploys the helper but syncs over a
	// fast local link, purely because bridging is where that binary was
	// historically needed. Asking the target directly costs two cheap SSH
	// commands per run and answers the actual question.
	// targetHelper is the one answer to "does this target have a usable
	// helper", and it is deliberately wider than the integrity check that
	// used to own the question. Two things turn on it now: the digests, and
	// whether the commands this run issues on the target are SUPERVISED --
	// which has nothing to do with checksums, and must not quietly switch
	// off with -no-checksum. So the probe runs on every path and the
	// checksum decision is derived from it rather than the reverse.
	//
	// The cost is two cheap SSH commands on a -no-checksum run, which asked
	// the target nothing at all before.
	var targetHelper nbdbridge.HelperStatus
	checksumEnabled := false
	switch {
	case cfg.NoChecksum:
		targetHelper = nbdbridge.ProbeHelper(ctx, targetSSHClient, bridgeCfg, targetSSHConfig.Address)
		trace.Info("checksum: pre-commit integrity check disabled by -no-checksum")
	case bridgeCfg.Enabled():
		// nbdbridge.CheckRemote below hard-fails on a helper that is missing
		// or version-mismatched, so on a bridged run there is nothing to
		// probe for: either the helper is good or the run does not proceed.
		// Skipping the probe here avoids asking the same two questions twice.
		targetHelper = nbdbridge.HelperStatus{Present: true, Usable: true}
		checksumEnabled = true
		trace.Info("checksum: pre-commit integrity check enabled", "algo", blockdigest.DefaultAlgo, "helper", cfg.BridgeHelperPath)
	default:
		targetHelper = nbdbridge.ProbeHelper(ctx, targetSSHClient, bridgeCfg, targetSSHConfig.Address)
		st := targetHelper
		if !st.Usable {
			// Refused, not degraded. The integrity check is on by default, so a
			// run that did not pass -no-checksum asked for it, and a missing or
			// mismatched helper means it cannot happen. Continuing would copy a
			// replica nobody compared against its source while reporting
			// success -- and whether that is acceptable is the operator's
			// decision to state, not vmsync's to make on their behalf. Both
			// ways of stating it are named by helperMissingRefusal, which is a
			// function rather than an Errorf here precisely because handing the
			// decision over is the point and an incomplete message takes it
			// back: the wording it replaced named the binary to deploy and
			// never named -no-checksum at all.
			//
			// NOT the refusal for compression or buffering, though a comment
			// here claimed to be: `case bridgeCfg.Enabled()` above is matched
			// first, and that case IS -compress-or-netbuffer, so this arm is
			// reachable only on a run that asked for neither. Those are
			// refused by nbdbridge.CheckRemote, which -no-checksum does not
			// get past; helperMissingRefusal says so rather than leaving an
			// operator to discover it by passing the flag.
			//
			// Here rather than later because this is the last cheap moment: the
			// target lock and everything destructive are still ahead, so a
			// refusal costs an SSH round trip and changes nothing.
			return helperMissingRefusal(cfg.TargetDomain, st.Reason, cfg.BridgeHelperPath, util.HostFromURIOrLocal(cfg.TargetURI))
		}
		checksumEnabled = true
		trace.Info("checksum: pre-commit integrity check enabled", "algo", blockdigest.DefaultAlgo, "helper", cfg.BridgeHelperPath, "helper_version", st.Version)
	}

	// Whether the commands this run issues on the target are supervised,
	// said once, every run, because its absence is otherwise invisible
	// precisely when it matters.
	//
	// Supervised, the helper runs each command in its own process group,
	// reports every minute while it runs, and can signal it. Unsupervised,
	// a command that never returns parks this run for as long as it takes:
	// sshd goes on answering keepalives because sshd does not touch the
	// disk, so nothing here notices, while the target's run lock stays held
	// and the source's libvirt backup job stays open. A log that did not
	// say which of the two this run was leaves nobody able to tell that
	// afterwards.
	superviseTargetCommands := targetHelper.Usable
	logSupervisionDecision := func() {
		if superviseTargetCommands {
			trace.Debug("target commands are supervised by the helper", "host", util.HostFromURIOrLocal(cfg.TargetURI), "helper", cfg.BridgeHelperPath)
			return
		}
		trace.Warning("target commands run UNSUPERVISED: no usable vmsync-bridge-helper on the target, so a command that wedges on the target's storage cannot be bounded or signalled from here and will park this run indefinitely, holding the target's run lock and the source's backup job",
			"host", util.HostFromURIOrLocal(cfg.TargetURI), "helper", cfg.BridgeHelperPath,
			"reason", targetHelper.Reason,
			"remedy", "deploy a matching vmsync-bridge-helper at "+cfg.BridgeHelperPath+" on the target")
	}
	// WHEN this is said depends on how it was decided.
	//
	// On every other path the probe above asked the target directly, so the
	// answer is already a fact and the line can be written now. A BRIDGED
	// run has not asked anything: it takes the helper on trust because
	// nbdbridge.CheckRemote refuses the run if that trust is misplaced --
	// and CheckRemote has not run yet. Saying "supervised" here would claim
	// something not yet established, which a bridged run against a missing
	// helper would print immediately before failing for that exact reason.
	// So that case waits for the check that settles it.
	if !bridgeCfg.Enabled() {
		logSupervisionDecision()
	}

	// Add a metric that allows us to track whether checksum was performed
	metricsMu.Lock()
	checksumDecided = true
	if !checksumEnabled {
		checksumOutcome = metrics.CheckStateNotPerformed
	}
	metricsMu.Unlock()

	// Take the TARGET-side run lock before anything touches the target.
	//
	// The lock in main() is on the SOURCE host, keyed by the source domain,
	// and protects the source's checkpoint chain. It says nothing whatsoever
	// about the target, and two different sources replicating into one
	// target -- or a sync and a promotion -- are exactly the collisions it
	// cannot see. This one is keyed by the TARGET domain and lives on the
	// target host, so every operation that writes that domain excludes every
	// other one, wherever it was started from.
	//
	// Held on the target by vmsync-bridge-helper under a lease when it is
	// there, and by a POSIX shell otherwise. The difference matters during a
	// disaster: a leased lock is released by the TARGET when this process stops
	// beating, so a promotion on that host is possible a lease later. Without
	// the helper the lock is released only when the SSH channel closes, and a
	// power loss or a partition closes nothing -- the lock, and every
	// `-promote` and `-restore` on that host, waits for TCP keepalive.
	lockLease := time.Duration(0)
	if cfg.RemoteLockLease != "" {
		d, err := time.ParseDuration(cfg.RemoteLockLease)
		switch {
		case err != nil:
			return fmt.Errorf("-remote-lock-lease %q is not a duration: %w", cfg.RemoteLockLease, err)
		case d < util.MinRemoteLockLease:
			// A lease shorter than the stalls a healthy driver legitimately has
			// -- a hypervisor pausing the guest, a long GC, a link retransmitting
			// -- would hand the lock to a promotion while this run is still
			// writing to the replica. That is worse than the two hours the lease
			// exists to avoid.
			return fmt.Errorf("-remote-lock-lease %q is %s, under the %s floor: a shorter lease releases the lock while a healthy driver is still writing to the replica", cfg.RemoteLockLease, d, util.MinRemoteLockLease)
		}
		lockLease = d
	}
	targetLockCtx, cancelTargetLock := context.WithTimeout(ctx, targetLockTimeout)
	targetLock, lockErr := util.AcquireRemoteRunLock(targetLockCtx, targetSSHClient, runLockDir, targetLockKey(cfg.TargetDomain),
		util.RemoteLockOptions{
			HelperPath: cfg.BridgeHelperPath,
			Lease:      lockLease,
			Identity: util.NewRunLockIdentity("sync", cfg.SourceDomain,
				util.ReplicaHost(cfg.TargetURI, cfg.LocalHostName)+":"+cfg.TargetDomain,
				cfg.ActionID, time.Now().Unix()),
		})
	cancelTargetLock()
	if lockErr != nil {
		// Wrapped, not swallowed: main() reads ErrLockHeld off this and
		// exits 0 without counting a failure, exactly as it already does for
		// the source-side lock -- which is what AcquireRemoteRunLock's own
		// doc comment says callers should do. Contention means another
		// vmsync is working on this target right now, which is a reason to
		// stand down and let it, not evidence that anything is broken.
		//
		// Treating it as a failure had a cost beyond a misleading exit code:
		// it counted toward -reinit-after-failures, so two agents syncing
		// different sources into one target host, or a cron run colliding
		// with a scheduled one, would climb that counter on a perfectly
		// healthy replica -- eventually forcing a full resync nobody asked
		// for, and blocking promotion on a non-zero failure_count in the
		// meantime.
		return fmt.Errorf("target %s on %s: %w", cfg.TargetDomain, util.HostFromURIOrLocal(cfg.TargetURI), lockErr)
	}
	defer targetLock.Close()

	// The displaced-set sweep's input, read HERE and not beside the sweep
	// itself, because the field means "a PREVIOUS full copy did not finish"
	// and this run arms it for its own copy further down -- the -reinit path
	// and the parentless one both call armReplicaIncomplete before the sweep
	// runs. Read beside the sweep, every rebuild saw the value it had just
	// written and stood the sweep down, so the one run that creates aside sets
	// and writes full-size bases was also the only run that could never
	// reclaim an old one. That is the ENOSPC sweepDisplacedSets sits early to
	// prevent.
	//
	// Here is also before -force-clean undefines the target domain, which the
	// read needs: taken afterwards it fails to look the domain up and the
	// sweep refuses with "the marker could not be read, and while it might be
	// set" -- against a domain this same run removed, so it cannot be.
	//
	// Inside the target-side run lock either way, which is the half of
	// sweepDisplacedSets' contract that matters for what it may delete.
	//
	// The error travels with the value: the sweep fails closed on it.
	incompleteFields, incompleteErr := libvirtsync.ReadDomainMetadataFields(tgtMgr, cfg.TargetDomain, libvirtsync.MetadataFieldReplicaIncomplete)
	replicaIncompleteAtStart := incompleteFields[libvirtsync.MetadataFieldReplicaIncomplete]

	// AN ORDINARY SYNC STOPS HERE AT A REPLICA WHOSE FULL COPY DID NOT END. See
	// incompleteReplicaRefusal for why this is the first thing asked of the
	// target, ahead of every check that would refuse the same replica for a
	// reason that is not the true one.
	//
	// Not for a rebuild: a rebuild is what repairs such a replica, and it reads
	// the record for itself, to keep the one that names what the first copy
	// displaced (see armReplicaIncomplete).
	//
	// A record that could not be read stops nothing here. A target domain that
	// does not exist yet reads that way, which is every first sync, and the
	// definition is read again where the chain is checked.
	if !cfg.Reinit {
		if err := incompleteReplicaRefusal(cfg.TargetDomain, replicaIncompleteAtStart); err != nil {
			return err
		}
	}

	// The replica's definition as it stands BEFORE this run rewrites it, which
	// is the only exact record of where each of its disk files is. Read only
	// when this run excludes a disk, because that is the only thing that needs
	// it: see asideExcludedReplicas for why a path derived from the source
	// today would be the wrong one.
	//
	// Here, beside the marker read above, for the same two reasons -- inside
	// the target run lock, and before -force-clean can undefine the domain. A
	// missing domain is not an error: a first-ever sync has no replica, so
	// there is no file of one to displace.
	targetXMLAtStart := ""
	if len(selection.excludedDevices()) > 0 {
		if tgtDom, lookupErr := tgtMgr.LookupDomain(cfg.TargetDomain); lookupErr == nil {
			if x, xmlErr := tgtDom.GetXMLDesc(libvirt.DOMAIN_XML_INACTIVE); xmlErr == nil {
				targetXMLAtStart = x
			} else {
				trace.Warning("could not read the replica's definition; a disk this run stops copying may be left as an unreported file on the target", "error", xmlErr)
			}
			tgtDom.Free()
		}
	}

	// Set by the lock gate before the commit, and read again before the define.
	var commitErrFromLock error
	if targetLock.Leased() {
		trace.Debug("holding the target-side run lock under a lease", "vm", cfg.TargetDomain,
			"host", util.HostFromURIOrLocal(cfg.TargetURI), "lease", targetLock.Lease().String())
	} else {
		// Loud, and every run, because the consequence lands on somebody else at
		// the worst possible moment: if this host dies mid-sync, the replica on
		// the target cannot be promoted until TCP keepalive expires the session
		// holding this lock.
		reason := "no vmsync-bridge-helper path is configured for this run"
		if err := targetLock.FellBackBecause(); err != nil {
			reason = err.Error()
		}
		msg, fields := unleasedLockWarning(cfg.TargetDomain,
			util.HostFromURIOrLocal(cfg.TargetURI), cfg.BridgeHelperPath, reason)
		trace.Warning(msg, fields...)
	}

	// HERE, and the position is the whole fault. The lock is held, whichever
	// kind it turned out to be, and the line above has already said which --
	// so a harness can read that, and then stop this process, with no race to
	// lose. Earlier and there would be no lock to hold; later and the run
	// would have started touching the replica, which this fault must not do.
	//
	// Blocks until signalled, with no timeout: see TestFaultStallAfterLock for
	// why a silent holder cannot be produced any other way, and why ending it
	// is the caller's job. Logged at WARNING so it is visible without -debug,
	// because a run that never returns needs to say why in its own log.
	if cfg.TestFault == libvirtsync.TestFaultStallAfterLock {
		trace.Warning("FAULT INJECTION: holding the target-side run lock and going silent, deliberately. This run will not return; the caller ends it with a signal",
			"vm", cfg.TargetDomain, "host", util.HostFromURIOrLocal(cfg.TargetURI),
			"leased", targetLock.Leased(), "test", cfg.TestFault)
		// Sleeps in short slices and watches the clock, rather than blocking
		// on a channel or waiting for a signal of its own.
		//
		// Two reasons, and the second is what the stage needs. A block on a Go
		// synchronization primitive risks the runtime's deadlock detector:
		// with every other goroutine parked on one too it panics, which would
		// end the process and release the lock -- the exact opposite of this
		// fault. A pending timer rules that out.
		//
		// And resuming has to be detectable. SIGSTOP freezes the process, so
		// the sleep in flight does not return until SIGCONT; an elapsed time
		// far longer than the slice asked for therefore means "something
		// stopped and restarted us", which is the only thing SIGCONT can
		// communicate -- the signal itself is not deliverable to a handler.
		// Waiting for a SIGUSR1 instead would read more plainly and does not
		// compile everywhere: syscall.SIGUSR1 is absent on Windows, where this
		// tree is developed and type-checked.
		//
		// On resume the run CONTINUES, deliberately. The whole second half of
		// the lock-lease stage is about what a driver does after it discovers
		// the lock went away while it was silent, and it cannot discover
		// anything if the fault keeps it parked. Never stopped, this loops for
		// ever, which is what holding the lock indefinitely means.
		const stallSlice = 500 * time.Millisecond
		// 20x the slice. Scheduling jitter does not reach ten seconds; a
		// SIGSTOP held while a lease expires does, by design -- the harness
		// waits out the whole lease before resuming.
		const stallResumed = 20 * stallSlice
		for {
			start := time.Now()
			time.Sleep(stallSlice)
			if time.Since(start) >= stallResumed {
				trace.Warning("FAULT INJECTION: resumed after being stopped for longer than the run lock's lease could survive; continuing, so this run now has to discover for itself whether it still holds the lock",
					"vm", cfg.TargetDomain, "stopped_for", time.Since(start).Round(time.Second).String())
				break
			}
		}
	}

	// Check the two clocks agree before anything depends on them.
	//
	// This run is about to write a timestamp on the target using THIS
	// host's clock, and later reads -- the metadata-vs-file-timestamp
	// consistency check, a promotion's data-loss window, the control
	// plane's freshness judgement -- compare it against times taken
	// elsewhere. Drift does not break any of that visibly; it makes every
	// one of those answers quietly wrong, which is worse. NTP is a
	// documented prerequisite, and this is what notices when it has stopped
	// being true.
	//
	// A warning, never a refusal: a sync with skewed clocks still copies
	// the right bytes, and refusing to replicate over a clock problem would
	// turn a monitoring issue into an outage.
	{
		skewCtx, cancelSkew := context.WithTimeout(ctx, 15*time.Second)
		skew, skewErr := util.RemoteClockSkew(skewCtx, targetSSHClient)
		cancelSkew()
		switch {
		case skewErr != nil:
			trace.Warning("could not compare this host's clock with the target's", "error", skewErr)
		case skew < -clockSkewWarnAt || skew > clockSkewWarnAt:
			trace.Warning("this host's clock disagrees with the target's; replication ages, failover data-loss windows and the target's out-of-band-modification check all compare timestamps written by the two, so they will be wrong until NTP is fixed",
				"target_host", util.HostFromURIOrLocal(cfg.TargetURI),
				"skew_seconds", int64(skew.Seconds()),
				"threshold_seconds", int64(clockSkewWarnAt.Seconds()))
		default:
			trace.Debug("clocks agree", "skew_seconds", int64(skew.Seconds()))
		}
	}

	defer cleanupTargetNBD("cleanup")
	defer cleanupSourceBridge("cleanup")

	// Every target-side port this run binds comes from here, one candidate at
	// a time, shared across the per-disk goroutines. Assigned in the block
	// just below; declared out here because copyAndStage and runVerify both
	// draw from it.
	var targetPortAlloc *portalloc.Allocator
	// The source side's counterpart, used only by the source bridge -- the
	// backup export itself is still chosen by probe-then-bind; see the block
	// below for why that is right rather than unfinished.
	var sourcePortAlloc *portalloc.Allocator

	// Resolve the two base ports now: both SSH clients are up, the disk
	// count is known, and nothing has bound anything yet. Every other port
	// this run uses is derived from these two by offset, so this is the
	// only place a choice is made.
	//
	// A fixed spec short-circuits without probing at all -- the operator
	// named a port, and second-guessing it here would only produce a worse
	// version of the bind error that follows.
	//
	// The TARGET side no longer makes a choice here at all: it builds an
	// allocator its exports draw from as they bind. Only the source still
	// resolves a base up front, and only until it moves over too.
	{
		bridging := bridgeCfg.Enabled()
		tgtNeed := targetPortsNeeded(len(qcowDisks), bridging, cfg.Verify != "")
		// Random, for the same reason the target's start offset is: an offset
		// derived from the domain name makes a vm permanently unlucky if it
		// lands where something else already sits.
		srcStart := rand.Uint32()

		srcSpec, err := portalloc.ParseSpec(cfg.SourceNBDPortSpec, portalloc.DefaultSourceAutoLow, portalloc.DefaultSourceAutoHigh)
		if err != nil {
			return fmt.Errorf("source-nbd-port: %w", err)
		}
		// The source export is still chosen by probe-then-bind, and that is a
		// decision rather than unfinished work.
		//
		// The probe's validity is a function of how long it is trusted. On the
		// target it was trusted for the whole run -- the verify exports bind
		// after the copy finishes -- so it was stale by the time it mattered.
		// Here the backup job starts seconds later, so the probe is
		// accurate, and the volumes are different too: the source takes one
		// port per RUN (the export) rather than four per disk, so four
		// concurrent syncs use four of a hundred.
		//
		// What the target's approach would cost here is what makes it a bad
		// trade: this port is bound by a libvirt BACKUP JOB on a production
		// domain, not by a qemu-nbd vmsync starts on a disposable replica, and
		// libvirt permits one asynchronous job per domain. Retrying it means
		// repeatedly beginning and aborting jobs against a live guest to
		// dodge a collision that the probe already prevents.
		//
		// Just one port: the bridge no longer sits at +1, so nothing here
		// needs to predict whether there will be a bridge at all. That
		// prediction was F8.
		srcUsed := map[int]bool{}
		if !srcSpec.IsFixed() {
			srcUsed, err = listeningPorts(ctx, sourceNeedsSSH, sourceSSHClient)
			if err != nil {
				return fmt.Errorf("list listening ports on the source host to choose -source-nbd-port: %w", err)
			}
		}
		cfg.SourceNBDPort, err = portalloc.SelectBase(srcUsed, srcSpec, 1, srcStart)
		if err != nil {
			return fmt.Errorf("source-nbd-port: %w", err)
		}

		// The source BRIDGE does draw from an allocator and bind, because it
		// is an ordinary helper process vmsync starts -- the same clean
		// failure semantics as the target bridges, with none of the backup
		// job's constraints. Sitting at export+1 instead would force the
		// export to reserve two ports whenever bridging is on.
		//
		// No coordination with the export port is needed: the bridge starts
		// after the export is already bound, so a candidate that happens to be
		// the export's simply fails to bind and the next is tried.
		sourcePortAlloc = portalloc.NewAllocator(srcSpec, rand.Uint32())

		// The TARGET side reserves nothing and probes nothing.
		//
		// Each of its exports takes a candidate from this allocator, tries to
		// BIND it, and moves to the next on failure -- so the bind is the
		// reservation and the kernel is the arbiter. That is the only version
		// of this that can be correct: the verify exports are bound after the
		// copy finishes, so under the old scheme they sat unbound for the
		// entire run and a second run probing in that window saw them free.
		//
		// One allocator shared by every disk's goroutine, because its job is
		// to stop two exports in the SAME run being handed one port. Two
		// different runs need no coordination at all -- one of the two binds
		// fails and takes another port.
		tgtSpec, err := portalloc.ParseSpec(cfg.TargetNBDPortSpec, portalloc.DefaultTargetAutoLow, portalloc.DefaultTargetAutoHigh)
		if err != nil {
			return fmt.Errorf("target-nbd-port: %w", err)
		}
		// A RANDOM starting offset, not the per-domain skew the source side
		// still uses.
		//
		// Not for collision probability -- a collision is handled, since the
		// next candidate is simply tried. It is because a DERIVED offset makes
		// a vm permanently unlucky: if this domain's hash lands where some
		// unrelated long-lived service sits, it starts there on every run for
		// the life of the deployment and pays the same wasted attempts each
		// time, with no run ever able to escape it. Random makes that a
		// one-off.
		//
		// Logged below, so a run stays reproducible from its own log despite
		// not being reproducible from its name.
		targetPortStart := rand.Uint32()
		targetPortAlloc = portalloc.NewAllocator(tgtSpec, targetPortStart)
		// Said up front rather than discovered on the last export, which
		// would be after the copy. Not a refusal: the count is what this run
		// WANTS, other things on the host may free ports before then, and a
		// range that turns out to be too small reports so per export with the
		// span in the message.
		if !tgtSpec.IsFixed() && targetPortAlloc.Span() < tgtNeed {
			trace.Warning("the target port range is smaller than this run wants, so an export will run out of candidates",
				"range", tgtSpec.String(), "range_ports", targetPortAlloc.Span(),
				"run_wants", tgtNeed, "disks", len(qcowDisks),
				"remedy", "widen -target-nbd-port")
		}

		trace.Info("resolved nbd port layout",
			"source_spec", srcSpec.String(), "source_export_port", cfg.SourceNBDPort,
			"target_spec", tgtSpec.String(), "target_ports_wanted", tgtNeed,
			"target_start_offset", targetPortStart,
			"target_allocation", "per-export bind from a random start, no reserved block -- each export logs the port it bound")
	}
	if err := nbdbridge.CheckRemote(ctx, targetSSHClient, bridgeCfg, targetSSHConfig.Address); err != nil {
		return err
	}
	// The bridged run's half of the supervision decision, now that the check
	// it rests on has passed. See logSupervisionDecision.
	if bridgeCfg.Enabled() {
		logSupervisionDecision()
	}

	// Moved here (was previously checked before targetSSHClient even
	// existed, so util.RemotePathExists always failed with "ssh client is
	// not connected" and this warning could never actually fire) -- this is
	// the earliest point in run() where a check against the target host can
	// succeed at all.
	nvram, err := libvirtsync.DetectNvram(srcXML)
	if err != nil {
		return err
	}
	if nvram != "" {
		x, err := util.RemotePathExists(ctx, targetSSHClient, nvram)
		if err != nil {
			// Advisory check only (see loader below too) -- inconclusive
			// isn't the same as "doesn't exist" and must not be reported as
			// such, but it also doesn't warrant failing the whole sync.
			trace.Warning("could not check whether nvram file exists on target host", "path", nvram, "error", err)
		} else if !x {
			trace.Warning("nvram setting detected in vm config", "path", nvram, "but files do not exist on target host")
		}
	}

	// A vTPM is announced here because vmsync does not replicate its state,
	// and the alternative to saying so is the operator finding out at
	// failover. Same reasoning as the varstore warning above, which exists
	// because a replica silently missing its boot entries and Secure Boot keys
	// is discovered at the worst possible moment -- except a vTPM had no
	// warning at all until now.
	//
	// Not fatal. A replica with a fresh TPM boots; what it cannot do is open
	// anything the guest sealed to the source's TPM. That is the operator's
	// call to make, and they can only make it if they are told.
	if tpm, hasTPM := libvirtsync.DetectTPM(srcXML); hasTPM {
		switch tpm.Backend {
		case "emulator":
			// The encrypted case is worse than it looks and is called out
			// separately: the key is a libvirt secret on the SOURCE host, so
			// even a hand-copied state directory is unreadable on the target
			// until the same secret is provisioned there.
			detail := "the replica's TPM will be a DIFFERENT, empty one, so anything the guest sealed to the source's TPM (BitLocker and other measured-boot secrets) will not open on the replica until it is re-enrolled there"
			if tpm.EncryptionSecret != "" {
				// A HARDER failure than the sentence above, and it is worth
				// saying separately because it is not about replication at
				// all: the <encryption secret='...'/> element survives into
				// the replica's own definition verbatim -- the rewrite patches
				// a parsed tree precisely so unmodelled content is not lost
				// (see warnIfXMLElementsDropped's comment, which names TPM as
				// an example) -- and libvirt resolves that uuid at START time,
				// not at define time. So on a target with no such secret the
				// replica does not boot with an empty TPM. It does not boot at
				// all, and the operator finds out at failover.
				//
				// The uuid is named because "provision the same secret" is
				// useless advice without saying which one.
				detail = "the replica carries its <encryption secret='" + tpm.EncryptionSecret +
					"'/> verbatim and libvirt resolves that at START time, so unless a secret with that exact uuid (usage type vtpm) already exists on the TARGET host, the replica will FAIL TO START -- not boot with an empty TPM. Provision it there out of band; vmsync does not and will not copy a secret between hosts. Separately, the source's TPM state is not replicated either, so sealed secrets need re-enrolling on the replica once it does start"
			}
			if tpm.SourceType == "file" {
				// Worth saying separately: the file-backed shape is the one
				// libvirt does NOT repair the ownership of on each start, and
				// the one virt-aa-helper generates no AppArmor rule for.
				detail += "; note this domain names its own state path (" + tpm.SourcePath +
					") rather than using libvirt's uuid-derived default, which is the shape that needs the swtpm user's ownership and its own apparmor rule getting right by hand"
			}
			trace.Warning("the source has an emulated vTPM whose state vmsync does NOT replicate -- "+detail+". See docs/design/TODO/vtpm-replication.md",
				"vm", cfg.SourceDomain, "model", tpm.Model, "version", tpm.Version,
				"encryption_secret", tpm.EncryptionSecret, "source_type", tpm.SourceType, "profile", tpm.Profile)
		case "passthrough":
			trace.Warning("the source passes through a HOST TPM device; a replica cannot inherit it, and the target host needs its own TPM for this domain to start there at all",
				"vm", cfg.SourceDomain, "model", tpm.Model)
		default:
			trace.Warning("the source has a TPM device vmsync does not replicate or understand; check the replica can start without it",
				"vm", cfg.SourceDomain, "model", tpm.Model, "backend", tpm.Backend)
		}
	}

	loader, lerr := libvirtsync.DetectLoader(srcXML)
	if lerr != nil {
		return lerr
	}
	if loader != "" {
		x, err := util.RemotePathExists(ctx, targetSSHClient, loader)
		if err != nil {
			trace.Warning("could not check whether loader file exists on target host", "path", loader, "error", err)
		} else if !x {
			trace.Warning("loader setting detected in vm config", "path", loader, "but files do not exist on target host")
		}
	}

	// replacedDiskOwners remembers what owned each target disk before a
	// -reinit displaced it, keyed by target path, so the freshly created
	// replacement can be given the same ownership back.
	//
	// Written in the reinit block below, which runs to completion before any
	// per-disk goroutine starts, and only read afterwards -- so no lock.
	replacedDiskOwners := map[string]util.DiskOwner{}

	// -test=stall-after-chain-drop and -test=stall-after-record hold a
	// rebuild, at places no other sync comes to. A sync that is none would run
	// to its end without the fault ever taking effect, and whoever asked for it
	// would read a run that was never held as one that was.
	if holdsARebuild(cfg.TestFault) && !cfg.Reinit {
		return fmt.Errorf("-test=%s needs a rebuild, and this run is none: the fault holds a rebuild still at a place no other sync comes to. Pass -reinit or -force-clean", cfg.TestFault)
	}

	if cfg.Reinit {
		trace.Warning("reinit requested: discarding checkpoint chain and existing target state", "domain", cfg.SourceDomain)

		// ONE stamp for the whole displaced set, fixed here rather than per
		// disk inside the loop below.
		//
		// Taken next to each `mv -n` instead, a multi-disk reinit that
		// crossed a second boundary would produce vda.vmsync-replaced-1758441600
		// and vdb.vmsync-replaced-1758441601 -- two suffixes, and no single
		// stamp naming the set. That makes the displaced copy unrecoverable by
		// any one instruction: an operator restoring it has to put back the
		// whole machine, not one disk from one moment and another from the
		// next, and the refusal below can only name one suffix. cmd/vmsync's
		// restore path already fixes one stamp for its own set, for the same
		// reason.
		//
		// Recorded even when the action is delete, since only the rename
		// branch uses it -- reinitAsideStamp below is what decides whether
		// anything is told about it.
		reinitStamp := strconv.FormatInt(time.Now().Unix(), 10)
		// Named to a later reader only when files really carry it. Telling an
		// operator to recover from .vmsync-replaced-<stamp> files that a
		// delete run never created would send them hunting for data that is
		// genuinely gone.
		reinitAsideStamp := ""
		if cfg.ReplacedDiskAction == replacedDiskRename {
			reinitAsideStamp = reinitStamp
		}

		// Refuse a running target BEFORE anything is armed, undefined or
		// discarded.
		//
		// First because it is the only step in this block that neither writes
		// nor destroys anything, and because it is the most ordinary reason a
		// reinit does not go through: somebody forgot to shut the replica down.
		// Refusing after any of the three steps below costs something that
		// cannot be taken back, and the check only READS, so there is nothing
		// to trade:
		//
		//   1. the source's checkpoint chain, dropped for a run that then
		//      refuses, forcing the next sync to copy the whole machine;
		//   2. replica_incomplete, armed on a target this run never touched,
		//      where it refuses promotion until some later sync clears it;
		//   3. with -force-clean, the target's definition. DomainExists uses
		//      LookupDomainByName, which still finds a RUNNING domain after its
		//      definition is gone -- so a guard placed after the undefine fires
		//      correctly and one step too late, leaving the replica running as
		//      a transient domain with no persistent definition at all.
		//
		// DomainExists (unlike a bare LookupDomain) distinguishes a genuine "no
		// such domain" from any other lookup failure (auth, a transient
		// connection hiccup, ...) -- treating those the same way would
		// silently skip this guard and fall straight through to replacing the
		// target's disk files, even when the domain in fact exists and is
		// running.
		exists, err := libvirtsync.DomainExists(tgtMgr.Conn, cfg.TargetDomain)
		if err != nil {
			return fmt.Errorf("reinit: check target domain existence: %w", err)
		}
		running := false
		if exists {
			tgtDom, err := tgtMgr.LookupDomain(cfg.TargetDomain)
			if err != nil {
				return fmt.Errorf("reinit: look up target domain %s: %w", cfg.TargetDomain, err)
			}
			running, err = libvirtsync.DomainActive(tgtDom)
			tgtDom.Free()
			if err != nil {
				return fmt.Errorf("reinit: check target domain state: %w", err)
			}
		}
		if err := refuseReinitIfTargetRunning(cfg.TargetDomain, exists, running); err != nil {
			return err
		}
		// Also before anything is displaced, and for every kind of reinit: the
		// file it is about to rename or delete must not be the source's own.
		var sourceRunner commandRunner = localRunner{}
		if sourceNeedsSSH {
			sourceRunner = sourceSSHClient
		}
		if err := refuseReinitOverSourceDisk(ctx, sourceRunner, targetSSHClient, cfg, sourceByDev, qcowDisks); err != nil {
			return err
		}
		// Asked again, because this is the last moment a job that started since
		// the first check costs nothing. After this the source's chain is
		// dropped and the replica is displaced, and a backup job libvirt
		// refuses leaves it incomplete.
		if err := libvirtsync.EnsureSourceIdle(srcDom, cfg.SourceDomain, markHost, qcowDisks); err != nil {
			return err
		}

		// What vmsync-named bitmaps the source's images carry BEFORE anything is
		// armed, undefined or dropped.
		//
		// A bitmap with no libvirt checkpoint behind it is an orphan, and the
		// next sync's chain would restart at a name it already holds -- qemu
		// then refuses with "Bitmap already exists: vmsync-cpt-000001" and
		// every later sync for the pair fails the same way.
		//
		// Taken before the drop rather than only after it so the set can be
		// compared against what libvirt knew, and so a run that cannot proceed
		// says so while the replica and the source's baseline are both still
		// intact. Failing to RUN the check is not evidence of anything, so it
		// warns and the run continues to the post-drop audit below.
		//
		// KNOWN LIMIT: on a RUNNING source this read sees the qcow2 bitmap
		// directory as it stood when qemu opened the image, so an orphan
		// created since -- which is exactly the one a failed run just made --
		// can be missing from it and the refusal below will not fire. It starts
		// being seen once the domain has been restarted. See
		// leftoverCheckpointBitmaps for the two hardware measurements that
		// bracket this. The !srcActive case below is unaffected, since a
		// stopped source has nothing unwritten. Closing the gap for a running
		// source needs qemu's own view of its bitmap list rather than the
		// file's; until then an orphan made during this qemu's life is caught
		// by the sync failing, not here.
		preDropBitmaps, preDropErr := leftoverCheckpointBitmaps(ctx, sourceNeedsSSH, sourceSSHClient, qcowDisks)
		if preDropErr != nil {
			trace.Warning("could not read the source's disks for vmsync checkpoint bitmaps before starting the rebuild; an orphaned bitmap would be caught after the chain drop instead, which is later than it needs to be",
				"vm", cfg.SourceDomain, "error", preDropErr)
		} else if len(preDropBitmaps) > 0 {
			known, knownErr := libvirtsync.ListManagedCheckpoints(srcDom)
			srcActive, activeErr := libvirtsync.DomainActive(srcDom)
			switch {
			case knownErr != nil || activeErr != nil:
				trace.Warning("could not tell whether the source's vmsync bitmaps are orphaned before starting the rebuild; the audit after the chain drop will catch it instead",
					"vm", cfg.SourceDomain, "checkpoints_error", knownErr, "state_error", activeErr)
			case len(orphanBitmaps(preDropBitmaps, checkpointNames(known))) == 0:
				// Every bitmap has a checkpoint behind it, so the drop below
				// removes all of them through qemu.
			case !srcActive:
				// The offline half of the drop reads the bitmaps out of the
				// images and removes them whether or not libvirt lists them, so
				// an orphan on a stopped source is cleared a few lines below.
			default:
				// Said early, not refused. This used to refuse here, because
				// nothing could clear an orphan from a running source and
				// stopping before anything was displaced was the kindest
				// answer available. The adopt-then-delete route after the drop
				// clears them now, so refusing would be turning away a run that
				// works -- and the orphans are named up front anyway, while the
				// replica and the source's baseline are both still intact, so a
				// run that does go wrong later says what it was dealing with.
				orphans := orphanBitmaps(preDropBitmaps, checkpointNames(known))
				trace.Info("the source carries checkpoint bitmaps that libvirt has no checkpoint for; the rebuild will clear them after dropping the chain",
					"vm", cfg.SourceDomain, "bitmaps", countBitmaps(orphans))
			}
		}

		// THE SOURCE FIRST, AND THE TARGET ONLY ONCE THE SOURCE IS DONE WITH.
		//
		// Dropping the chain and clearing the bitmaps it leaves behind are the
		// two steps of a rebuild that can refuse, fail or be stopped for
		// reasons of the SOURCE: a libvirt that does not answer, a bitmap that
		// cannot be cleared. Nothing on the target is touched before both have
		// ended. A rebuild that ends here has cost the pair its chain, which is
		// what a rebuild costs anyway, and has left the replica as it was: its
		// disks in place, its definition there also under -force-clean, and no
		// record on it that says otherwise. A record written before these two
		// steps would stay on a replica nothing has touched, call its disks
		// half-written, and refuse its promotion.
		//
		// Via dropCheckpointChain rather than DeleteAllManagedCheckpoints
		// directly, so this works on a SHUT-DOWN source too. Deleting a
		// checkpoint has qemu remove its bitmap, which only a running
		// qemu can do -- so a reinit of a stopped source would otherwise fail
		// here with libvirt's "cannot delete checkpoint for inactive domain",
		// and stopping the source, reinitialising and promoting is a
		// legitimate thing to want. The offline path removes the bitmaps with
		// qemu-img and then the metadata, always both.
		//
		// A checkpoint whose bitmap is missing does not stop this: its record
		// is dropped alone, and the sweep below clears the bitmap from any
		// disk that still carried it.
		if err := dropCheckpointChain(srcDom, cfg.SourceDomain, cfg.SourceURI, cleanVerb(cfg)); err != nil {
			return fmt.Errorf("reinit: delete existing checkpoints: %w", err)
		}

		// Did that actually clear the images, or only libvirt's opinion of
		// them?
		//
		// dropCheckpointChain has two halves and only one can see an ORPHANED
		// bitmap -- one sitting in the qcow2 with no checkpoint behind it. On a
		// shut-down source the offline half reads the bitmaps out of the image
		// and removes them, so it clears orphans as a side effect. On a RUNNING
		// source it asks libvirt for its checkpoints and deletes those, and an
		// orphan is by definition not on that list: nothing is deleted, the
		// reinit reports success, and the very next step fails with qemu's
		// "Bitmap already exists: vmsync-cpt-000001" -- the exact breakage
		// dropCheckpointsOffline's own comment was written about, reached from
		// the one direction it did not consider.
		//
		// So the images get the last word. Every vmsync-named bitmap still
		// present after a successful chain drop is an orphan by construction,
		// with no comparison against libvirt's list needed: the drop just
		// removed everything libvirt knew about.
		//
		// Refused rather than worked around. vmsync cannot remove a bitmap from
		// a running domain's image: qemu holds it open, so qemu-img cannot
		// write it.
		//
		// CLEARED, not refused, which is the whole point of a rebuild: -reinit
		// discards the chain, so it has no business leaving behind the one piece
		// of it that makes every later sync fail. The orphan is removed by
		// adopting it -- libvirt takes a REDEFINE of checkpoint metadata naming
		// an existing bitmap, and an ordinary delete of that checkpoint then has
		// qemu remove the bitmap through its own path. No qemu-img, no monitor
		// command behind libvirt's back, and no downtime. Verified against
		// libvirt on a running domain and on a paused one, which is the state
		// -reinit -start leaves a source in (contrib/bench stage 22).
		//
		// A shut-down source needs none of this: dropCheckpointsOffline removes
		// the bitmaps itself with qemu-img, orphaned or not, because it can.
		//
		// WHAT CANNOT BE CLEARED IS NOW REPORTED, NOT REFUSED, and the reason
		// this changed is written out because the code argued the other way
		// and was right to at the time.
		//
		// It said: "Letting the sync proceed on an orphan instead -- by
		// choosing a different checkpoint name, say -- would leave it to
		// collide again later, which is how a one-off becomes permanent." That
		// objection is correct and generation tokens do not answer it. A new
		// chain now picks a name that cannot collide, so the orphan stops
		// being an obstacle -- and an obstacle nobody trips over is exactly
		// what becomes permanent.
		//
		// What answers it is the report, which runs on EVERY sync and names
		// each dead generation and its age (attributeDeadBitmaps). The leak is
		// visible without anything having to fail over it, which is the trade
		// the refusal was standing in for. The two ship together: retiring
		// this refusal without that report would be precisely the deferral the
		// old comment warned about.
		//
		// A refusal here also cost something real. The bitmap it cannot clear
		// has nothing to do with the rebuild being asked for, so -reinit on a
		// source carrying one was refused for a reason that no longer applies
		// -- fail-closed with nothing behind it, on the one verb an operator
		// reaches for when a pair is already broken.
		census, err := bitmapCensusFor(ctx)
		leftover, leftoverProven, leftoverOnlyQemu := census.Union, census.Proven, census.OnlyQemu

		// A FAILED IMAGE READ NO LONGER ENDS THE MATTER, because the other
		// reader may have answered completely. It is still said: the two reads
		// fail for unrelated reasons, and an unreadable qcow2 is worth chasing
		// whether or not this particular run needed it.
		if err != nil && leftoverProven {
			trace.Warning("could not read the source's disks for leftover checkpoint bitmaps, but qemu's own list covered every disk, so this run is not working blind -- the unreadable image is still worth looking at",
				"vm", cfg.SourceDomain, "error", err)
		}

		switch {
		case err != nil && !leftoverProven:
			// Not fatal on its own: this is a check, and failing to RUN the
			// check is not evidence that anything is wrong. The sync proceeds
			// and, if there really is an orphan, fails a moment later with
			// qemu's own error -- which is where it stood before this existed.
			trace.Warning("could not check the source's disks for leftover checkpoint bitmaps after discarding the chain; if this sync fails with \"Bitmap already exists\", that is why",
				"vm", cfg.SourceDomain, "error", err)
		case len(leftover) == 0:
			// NOTHING FOUND IS NOT NOTHING THERE. The read above returns the
			// qcow2 bitmap directory as the FILE holds it, and qemu does not
			// write a bitmap into the file until it closes the image, so on a
			// running source an orphan made during this qemu's life cannot
			// appear in it -- see leftoverCheckpointBitmaps for the
			// measurements, and unprovenAbsenceReport for what that leaves an
			// operator to do about it.
			//
			// Said here rather than at the pre-drop read: before the drop an
			// empty set is ambiguous for a second reason as well, since
			// libvirt may legitimately still hold the checkpoints. After the
			// drop the only thing standing between this and a census is the
			// file's staleness, so this is where the caveat is precise enough
			// to act on.
			srcActive, activeErr := libvirtsync.DomainActive(srcDom)
			if report := unprovenAbsenceReport(cfg.SourceDomain, srcActive, activeErr, leftoverProven); report != "" {
				trace.Warning(report, "vm", cfg.SourceDomain)
			}
		default:
			srcActive, activeErr := libvirtsync.DomainActive(srcDom)
			switch {
			case activeErr != nil:
				trace.Warning("could not tell whether the source is running, so its leftover checkpoint bitmaps were left alone",
					"vm", cfg.SourceDomain, "error", activeErr)
				reportLeftoverBitmaps(cfg.SourceDomain, leftover)
			case !srcActive:
				// The offline drop above already removes bitmaps with qemu-img,
				// so anything still here survived that and is not something
				// another attempt at the same thing will fix. Said once, and
				// the rebuild continues: the names it will mint cannot collide
				// with these.
				reportLeftoverBitmaps(cfg.SourceDomain, leftover)
			default:
				trace.Info("the source still carries checkpoint bitmaps that no checkpoint accounts for; clearing them",
					"vm", cfg.SourceDomain, "bitmaps", countBitmaps(leftover))
				// One clock reading for the whole sweep: the value is only
				// there because REDEFINE demands the element, and nothing
				// validates it, so every adoption may share it.
				adoptedAt := time.Now().Unix()
				cleared, failedBitmaps, clearErr := clearOrphanBitmapsOnline(cfg.SourceDomain, leftover, qcowDisks,
					func(bitmap string, devs []string) error {
						return libvirtsync.ClearOrphanBitmap(srcDom, bitmap, adoptedAt, qcowDisks, devs)
					})
				if clearErr != nil {
					// A failure over a bitmap the image read also found
					// refuses, as it always has. One over a bitmap only qemu
					// reported is newly visible: before vmsync asked qemu the
					// rebuild succeeded over it and the orphan stayed, and
					// taking away the verb an operator reaches for when a pair
					// is already broken -- over a leak that was always there --
					// is the worse trade. The adoption is rolled back either
					// way, so the state is exactly as it was found.
					if clearFailureIsFatal(failedBitmaps, leftoverOnlyQemu) {
						return fmt.Errorf("refusing to rebuild %s: %w", cfg.SourceDomain, clearErr)
					}
					trace.Warning(newlyVisibleClearFailureReport(cfg.SourceDomain, failedBitmaps, clearErr),
						"vm", cfg.SourceDomain, "bitmaps", len(failedBitmaps))
				}
				trace.Info("cleared the source's orphaned checkpoint bitmaps", "vm", cfg.SourceDomain, "removed", cleared)

				// Re-read rather than trust the removals. What survives a
				// clearing that reported success is the interesting case: it
				// is not something another attempt at the same thing fixes,
				// and the removals said they worked.
				//
				// QEMU'S LIST ALONE HERE, not the union, and that is a fix
				// rather than a refinement. A bitmap qemu has just let go of
				// stays in the qcow2 directory until the image closes, so
				// reading the file after a successful clearing reports the
				// orphan it just removed as a survivor.
				afterCensus, _ := bitmapCensusFor(ctx)
				if !afterCensus.Proven {
					trace.Warning("could not ask qemu whether the source still holds the bitmaps just cleared, so this run cannot say whether any survived; the qcow2 directory is not an answer here, because a bitmap qemu has released stays in the file until the image closes",
						"vm", cfg.SourceDomain)
				} else {
					reportLeftoverBitmaps(cfg.SourceDomain, afterCensus.FromQemu)
				}
			}
		}

		// -test=stall-after-chain-drop: the rebuild stands still here, done with
		// the source and with nothing of the replica touched, until the run is
		// sent a stop signal. See TestFaultStallAfterChainDrop.
		//
		// Until the signal has arrived, and not until the run's commands are
		// cancelled: the cleanup of a stop signal cancels them last, with the
		// process about to leave, and a rebuild held until then would never
		// come to the question below. Let go when the signal arrives, it goes
		// on beside that cleanup, as a rebuild at work on the source does.
		if cfg.TestFault == libvirtsync.TestFaultStallAfterChainDrop {
			trace.Warning("TEST FAULT stall-after-chain-drop: the source's checkpoint chain is dropped and nothing of the replica has been touched. Holding the rebuild still until this run is sent a stop signal",
				"waiting_seconds", int(testStallAfterChainDrop.Seconds()))
			holdUntil(testStallAfterChainDrop, testStallSlice, func() bool {
				interruptedMu.Lock()
				defer interruptedMu.Unlock()
				return interrupted
			})
		}

		// FROM HERE UNTIL THE DISKS ARE SET ASIDE, THE CLEANUP OF A STOP SIGNAL
		// WAITS FOR THIS RUN, and a signal that came before does not let it
		// begin: see replicaDisplacement, also for where that wait ends. Asked
		// right before the record below, which is the first thing this block
		// does to the replica.
		if !displacing.begin() {
			return fmt.Errorf("%w: this rebuild was told to stop before it marked the replica, so nothing on the target has been deleted, renamed or undefined and the replica is exactly as it was. The source's checkpoint chain is dropped by now, so this pair still needs its rebuild: until -reinit is run again, or -reinit-after-failures reaches its count, an ordinary sync fails over the replica's disks that are in place", errStoppedBeforeRecording)
		}
		// For every way out of this block that is not its end: a rebuild that
		// fails in here sets nothing more aside, and a cleanup that waits for
		// it has to go on.
		defer displacing.end()

		// THEN arm, before anything below has displaced or deleted a single
		// thing on the target: before -force-clean removes the target
		// definition, before the restore-point sweep, and before any `mv`.
		//
		// From the first of those onwards the target no longer holds what its
		// own metadata claims, and until UpdateSyncMetadata records success
		// nothing else on that domain says so -- last_checkpoint,
		// last_sync_timestamp, replica_source and failure_count all still
		// describe the replica this run is replacing. A run that ends in that
		// window with no cleanup at all (a kill, a dropped link, a lost power
		// feed) therefore leaves a half-written image that -promote would
		// accept, reporting a normal data-loss window, while the complete copy
		// sits unused in the renamed-aside files.
		//
		// RETURNING here destroys nothing on the target, which is exactly the
		// point: the order makes an unarmed run impossible rather than merely
		// unlikely. The source's chain is dropped by now, so the pair needs a
		// rebuild either way, and a rebuild is what this run was asked for.
		// With -force-clean the value is written onto a domain that is about
		// to be undefined, so it does not survive -- and that is fine, since
		// a target with no domain at all is already refused by -promote with
		// "there is nothing here to promote".
		if err := armReplicaIncomplete(tgtMgr, cfg, reinitVerb(cfg), reinitAsideStamp); err != nil {
			return fmt.Errorf("reinit: %w -- refusing to go on, so NOTHING has been deleted, renamed or undefined on the target and this replica is exactly as it was. The source's checkpoint chain is already dropped, so this pair still needs its rebuild: until -reinit is run again, or -reinit-after-failures reaches its count, an ordinary sync fails over the replica's disks that are in place. Without this record an interrupted reinit leaves a half-written replica that -promote accepts as healthy", err)
		}

		// -test=stall-after-record: the rebuild stands still here, past its
		// record and with no disk moved, for longer than the cleanup of a stop
		// signal takes. A cleanup that does not wait for this rebuild cancels
		// during the hold. See TestFaultStallAfterRecord.
		if cfg.TestFault == libvirtsync.TestFaultStallAfterRecord {
			trace.Warning("TEST FAULT stall-after-record: this rebuild is past its record on the replica and has moved no disk. Holding it still",
				"waiting_seconds", int(testStallAfterRecord.Seconds()))
			holdUntil(testStallAfterRecord, testStallSlice, func() bool { return ctx.Err() != nil })
		}

		// -force-clean removes the target DEFINITION as well, before anything
		// else touches the target.
		//
		// A plain -reinit deliberately leaves it alone and lets DefineDomain
		// replace it at the end, so a failed sync still has the old definition
		// to fall back on. That is the right default and the wrong one for a
		// domain whose definition is itself the obstacle: a half-applied
		// redefine, a UUID collision, checkpoint metadata libvirt will not
		// undefine around, an NVRAM file confusing the plain Undefine path.
		// This is the flag for when the target is wedged, so the definition
		// goes too -- and if the sync then fails there is no target domain
		// left, which is the trade being asked for by name.
		if cfg.ForceClean {
			if err := forceCleanTargetDomain(tgtMgr, cfg); err != nil {
				return fmt.Errorf("force-clean: %w", err)
			}
			// The removed definition is the only record of these files, so
			// they are named now or never.
			if left := formerReplicaFiles(cfg, qcowDisks, definedOnTarget); len(left) > 0 {
				trace.Warning("-force-clean: the removed definition named disk files that are not where this replica's disks go, so this run does not replace them and they stay on the target. An external snapshot of the replica leaves its overlay this way",
					"vm", cfg.TargetDomain, "files", strings.Join(left, ", "))
			}
		}

		// Deliberately NOT undefining the target domain anywhere in this block.
		// A tgtDom.Undefine() right after the running check would leave the
		// target undefined for the entire disk-copy duration below -- often
		// the longest part of the whole run -- so any interruption during
		// that window (SIGINT/SIGTERM, a killed process, a network drop)
		// would leave the target permanently undefined until some later run
		// happened to complete a full sync all the way through. The target
		// domain's definition is left completely untouched by a plain
		// -reinit; DefineDomain (at the very end, only after the copy has
		// fully succeeded) is the only place that ever undefines/redefines
		// it, and it already does so with its own rollback-to-original-XML
		// safety net (see its own doc comment) -- undefining early here
		// would throw that rollback target away before it could ever be
		// used. It would also be the only plain Undefine() call in this
		// file, passing no DOMAIN_UNDEFINE_KEEP_NVRAM the way DefineDomain's
		// own undefine does, so -reinit against any UEFI/OVMF target domain
		// would likely fail outright at this step.

		// What happens to the existing target disks is the operator's call,
		// not vmsync's, because the two answers differ in what they risk.
		//
		// Deleting is right for an ordinary reinit, where the target holds a
		// stale replica nobody wants. It is emphatically NOT right after a
		// failover: the domain being reinitialised is then the old primary,
		// and its disks hold the only copy of everything written between the
		// last successful sync and the moment it went down -- precisely the
		// data the failover accepted losing.
		//
		// The default is therefore "rename", which changes what a bare
		// -reinit has historically done. Chosen deliberately: the two
		// mistakes are not symmetric. Defaulting to delete costs an
		// unrecoverable loss the one time it is wrong; defaulting to rename
		// costs disk space and a stale file to clean up, and says so loudly
		// in the log every time. Nothing reaps the aside files unless
		// -reclaim-leftovers-after says so: a decision, not a background job.
		if len(qcowDisks) > 0 {
			if err := sweepRestorePointsForReinit(ctx, cfg, targetSSHClient,
				replicaPath(cfg, qcowDisks[0])); err != nil {
				return err
			}
		}

		for _, d := range qcowDisks {
			reinitTargetPath := replicaPath(cfg, d)
			// The name this disk is set aside with, where it is. reinitStamp,
			// fixed once above this loop: everything this run sets aside lands
			// under the SAME suffix, so one name identifies the whole displaced
			// machine and the promotion refusal can tell an operator what to
			// put back.
			reinitAside := reinitTargetPath + replacedDiskSuffix + reinitStamp

			// The delta files beside this disk go the way the disk goes,
			// whichever checkpoint they were copied against. A copy that was
			// killed leaves one, and so does a commit that did not end. Before
			// the look at the disk itself, because a delta file can outlive
			// the disk it was made for. See displaceDeltaFiles.
			if err := displaceDeltaFiles(ctx, targetSSHClient, cfg.ReplacedDiskAction, reinitTargetPath, reinitAside); err != nil {
				return err
			}

			// Nothing to replace is an ordinary state, not a failure, and it
			// has to be checked rather than shrugged off by the command:
			// `rm -f` tolerates a missing file but `mv -n` does not, and
			// rename is the DEFAULT. So a -reinit against a target that does
			// not exist yet -- a first-ever run, one after a previous
			// -reinit with delete, or a multi-disk domain where only some
			// files are present -- failed outright on the move.
			exists, err := util.RemotePathExists(ctx, targetSSHClient, reinitTargetPath)
			if err != nil {
				return fmt.Errorf("reinit: check whether target disk %s exists: %w", reinitTargetPath, err)
			}
			if !exists {
				trace.Info("reinit: nothing to replace, the target disk does not exist yet", "path", reinitTargetPath)
				continue
			}

			// Remember what owns this file BEFORE it is moved out of the
			// way, because the replacement is created by qemu-img over SSH
			// and will belong to that SSH user -- root. Whatever owns it now
			// is, by construction, ownership that worked: this domain has
			// been synced before, and if it was ever started, libvirt opened
			// these files. Restoring it after the copy is what stops a
			// -reinit quietly converting a bootable replica into one qemu
			// cannot open.
			//
			// Recorded even when the mode is "off" or an explicit owner was
			// given, so the log can still say what changed.
			if out, err := targetSSHClient.Run(ctx, util.StatOwnerCommand(reinitTargetPath)); err == nil {
				if prev := util.ParseStatOwner(out); !prev.Empty() {
					replacedDiskOwners[reinitTargetPath] = prev
					trace.Debug("reinit: remembering the replaced disk's ownership",
						"path", reinitTargetPath, "owner", prev.Spec())
				}
			}

			var cmd string
			switch cfg.ReplacedDiskAction {
			case replacedDiskRename:
				// Suffix, not a different directory: a sibling path is on the
				// same filesystem, so the rename is atomic and cannot fail
				// part-way or silently copy gigabytes.
				trace.Warning("reinit: renaming target disk aside instead of deleting it",
					"path", reinitTargetPath, "renamed_to", reinitAside)
				// -n so an existing file at the destination is never
				// clobbered; the run fails instead of destroying a previous
				// set that was itself kept deliberately.
				cmd = "mv -n " + util.ShQuote(reinitTargetPath) + " " + util.ShQuote(reinitAside)
			default:
				trace.Info("reinit: removing target disk", "path", reinitTargetPath)
				cmd = "rm -f " + util.ShQuote(reinitTargetPath)
			}
			if out, err := targetSSHClient.Run(ctx, cmd); err != nil {
				return fmt.Errorf("reinit: %s target disk %s: %w: %s", cfg.ReplacedDiskAction, reinitTargetPath, err, out)
			}
		}
		// Every disk of the replica is out of the way, set aside or removed:
		// what the record says of the target is true from here on, and a
		// cleanup that waited for this goes on.
		displacing.end()
		trace.Info("reinit complete, proceeding with full sync")
	}

	// The chain, not the plain list: NextCheckpointName and
	// planCheckpointRecovery below take its end from this.
	existing, err := libvirtsync.ListManagedChain(srcDom)
	if err != nil {
		return err
	}

	// EVERY SYNC, and that is the change: the enumeration used to run only
	// around the chain-drop paths, which is where accumulation would not be
	// noticed, because a pair that never reinits never looks. A dead
	// generation's bitmaps cost space in the qcow2 for ever and nothing else
	// in vmsync mentions them -- virsh checkpoint-list cannot see them, and
	// before generation tokens there was nothing in a name to attribute them
	// by either.
	//
	// Reported, never cleared. Removing one needs the domain down or an
	// adoption through libvirt, and doing that unasked inside an ordinary sync
	// is not a trade this makes; -reinit clears them as part of a rebuild it
	// was told to do.
	//
	// NEVER FAILS THE RUN, for the reason the displaced-set sweep gives: a
	// check that cannot be run is not evidence that anything is wrong, and
	// this one reads a guest-writable image on a running source.
	if bitmaps, bmErr := leftoverCheckpointBitmaps(ctx, sourceNeedsSSH, sourceSSHClient, qcowDisks); bmErr != nil {
		trace.Warning("could not read the source's disks for dirty bitmaps, so this run cannot say whether a dead generation's bitmaps are accumulating there",
			"vm", cfg.SourceDomain, "error", bmErr)
	} else if report := attributeDeadBitmaps(orphanBitmaps(bitmaps, checkpointNames(existing)), time.Now()); report != "" {
		trace.Warning(report, "vm", cfg.SourceDomain)
	}

	checkpointMu.Lock()
	checkpointName, parent, err = libvirtsync.NextCheckpointName(existing)
	checkpointMu.Unlock()
	if err != nil {
		return err
	}

	// The SAME exposure the reinit block above arms against, reached without
	// -reinit: an empty parent means this run writes base images directly,
	// with no overlay to commit at the end, while the target domain keeps the
	// metadata of whatever it held before. Interrupted, it leaves a
	// half-written base under a description of the replica that preceded it,
	// and -promote reads that description and accepts.
	//
	// Not for a -reinit run, which armed the field in its own
	// block with verb=reinit AND the aside stamp. Overwriting it here would
	// replace the one record that names the .vmsync-replaced-<stamp> files
	// with one that names nothing -- turning a recoverable interruption into
	// an unrecoverable one, which is the opposite of the point.
	//
	var targetPath string
	if parent == "" {
		// Preflight for full sync: fail before sync operations if target disk path exists.
		for _, d := range qcowDisks {
			targetPath = replicaPath(cfg, d)
			trace.Info("Using target", "path", targetPath, "disk", d.TargetDev)
			// The directories were created, owned, by ensureTargetDiskDirs
			// before anything in this run wrote to the target. Creating them
			// here as well would be harmless but misleading: it would read as
			// though this were the place that settles their ownership, and by
			// the time control reaches this line it no longer can.
			exists, err := util.RemotePathExists(ctx, targetSSHClient, targetPath)
			if err != nil {
				// Unlike the advisory nvram/loader checks above, this one
				// gates a destructive action (full sync overwriting
				// whatever's already there) -- an inconclusive check must
				// fail the run, not silently proceed as if the path were
				// confirmed absent.
				return fmt.Errorf("check target disk existence for %s: %w", targetPath, err)
			}
			if exists {
				return fmt.Errorf("full sync requested but target disk already exists on target host: %s -- the source has no vmsync checkpoint to continue from, so this run would copy in full, and a full copy does not write over a disk that is there. That disk can be a whole replica: a rebuild that ended once it had dropped the source's checkpoints and before it replaced the replica leaves exactly this, and so do checkpoints removed on the source. Do not remove it by hand. Check -target-domain and -target-disk-path, then run -reinit, which sets that disk aside and copies in full; -reinit-after-failures does that by itself once its count is reached", targetPath)
			}
		}
	}

	// The SAME exposure the reinit block above arms against, reached without
	// -reinit: an empty parent means this run writes base images directly,
	// with no overlay to commit at the end, while the target domain keeps the
	// metadata of whatever it held before. Interrupted, it leaves a
	// half-written base under a description of the replica that preceded it,
	// and -promote reads that description and accepts.
	//
	// Not for a -reinit run, which armed the field in its own
	// block with verb=reinit AND the aside stamp. Overwriting it here would
	// replace the one record that names the .vmsync-replaced-<stamp> files
	// with one that names nothing -- turning a recoverable interruption into
	// an unrecoverable one, which is the opposite of the point.
	//
	// AFTER the preflight above, and that ordering is load-bearing in a way
	// the obvious one is not. Nothing in that preflight writes to the replica
	// -- it only refuses on a disk that already exists -- while the first byte
	// of this run reaches the replica at the
	// qemu-img create far below. Arming before it looked safer and was not:
	// the refusal it walks into leaves nothing to clear the field, and the
	// only thing that clears it is a SUCCESSFUL sync, so every later run
	// arms again and refuses again at the same line. A replica nothing ever
	// touched would have been left permanently unpromotable by a sync that
	// declined to run.
	if parent == "" && !cfg.Reinit {
		if err := armReplicaIncomplete(tgtMgr, cfg, libvirtsync.ReplicaIncompleteVerbFullSync, ""); err != nil {
			return fmt.Errorf("full sync: %w -- refusing to start, so nothing on the target has been written yet", err)
		}
	}

	// runTargetCommand only ever touches ctx/targetSSHClient, both already
	// fixed for the rest of run() by this point -- shared as-is by
	// copyAndStage and runVerify instead of being redefined in each.
	//
	// Defined ahead of the look at the target domain, because the first use
	// comes there: a commit that a previous run left unfinished is run again
	// before anything else is done to the replica.
	//
	// runTargetCommandWithin runs one command on the target.
	//
	// maxRuntime is how long it may take before the helper signals it, and ZERO
	// MEANS UNBOUNDED -- which is what most of these get, deliberately. See
	// targetCommandMaxRuntime for which commands are safe to abandon and why so
	// few of them are.
	//
	// Supervised when the target has a usable helper, which is decided once
	// per run (see superviseTargetCommands). The helper runs the command in
	// its own process group, reports every minute while it runs, and can
	// signal it -- none of which is possible from this side, because a
	// cancelled context here only stops this process LISTENING: the command
	// would keep running, and a qemu-nbd that unwedged an hour later would
	// bind a port this run has long since released.
	//
	// Unsupervised, the old path: no bound, no progress, and a wedged
	// target's storage parks the run. The capability line above says which
	// of the two happened, every run.
	runTargetCommandBounded := func(b targetCommandBounds, command, action string) error {
		trace.Debug(command)
		if !superviseTargetCommands {
			out, err := targetSSHClient.Run(ctx, command)
			if err != nil {
				return fmt.Errorf("%s: %w: %s", action, err, out)
			}
			return nil
		}
		out, err := runSupervisedTargetCommand(ctx, targetSSHClient, cfg.BridgeHelperPath, b, command, action)
		if err != nil {
			return fmt.Errorf("%s: %w: %s", action, err, out)
		}
		return nil
	}

	// runTargetCommandWithin keeps the wall-clock form for the commands that
	// cannot legitimately be slow: making a directory, probing for a binary.
	// A clock is the right bound there and the simplest one.
	runTargetCommandWithin := func(maxRuntime time.Duration, command, action string) error {
		return runTargetCommandBounded(targetCommandBounds{MaxRuntime: maxRuntime}, command, action)
	}

	// runTargetCommandUntilStalled is the bound for everything whose runtime
	// legitimately scales with the storage. It never asks how long the
	// command should take -- only whether it is still doing anything at all.
	//
	// watchArgv names a process that daemonises out of the helper's process
	// group and must be measured and signalled anyway; "" when none does.
	runTargetCommandUntilStalled := func(watchArgv, command, action string) error {
		return runTargetCommandBounded(targetCommandBounds{
			StallAfter: targetCommandStallAfter,
			WatchArgv:  watchArgv,
		}, command, action)
	}

	// runTargetCommandWarnOnStall measures a command exactly as the bound
	// above does and never signals it, for the ones that must run to
	// completion whatever happens. Being unkillable is not a reason to
	// watch a command less closely -- it is a reason to watch it and say
	// so, because the only remedy left is a person's.
	runTargetCommandWarnOnStall := func(command, action string) error {
		return runTargetCommandBounded(targetCommandBounds{
			StallAfter:    targetCommandStallAfter,
			StallWarnOnly: true,
		}, command, action)
	}

	// runTargetCommand is the default: supervised when it can be, and never
	// signalled. Everything that cannot prove it is safe to abandon uses
	// this, so the gain is the per-minute liveness line and the diagnosis it
	// carries, with no new way to leave a half-finished command behind.
	runTargetCommand := func(command, action string) error {
		return runTargetCommandWithin(0, command, action)
	}

	tgtDom, err := tgtMgr.LookupDomain(cfg.TargetDomain)
	var metadataEntryCheckpoint string
	var metadataEntryTimestamp string
	// The target's own record that a full copy into it did not end, as the
	// definition read below holds it. The run was already asked about it once,
	// from the read made under the run lock (replicaIncompleteAtStart). That
	// read can fail, and this one is what the chain check goes by.
	var metadataEntryReplicaIncomplete string
	// The checkpoint a previous run recorded that it was about to advance
	// to, but which the target never accepted. Empty on every healthy
	// replica; see MetadataFieldPendingCheckpoint.
	var metadataEntryPendingCheckpoint string
	if err != nil {
		if parent == "" {
			trace.Info("Domain does not exist on target system")
		} else {
			return fmt.Errorf("Incremental sync attempted but target domain does not exist: domain=%s", cfg.TargetDomain)
		}
	} else {
		if tgtState, err = libvirtsync.DomainActive(tgtDom); err != nil {
			tgtDom.Free()
			return err
		}
		if tgtState == true {
			tgtDom.Free()
			return fmt.Errorf("target domain %s is active require shutoff before sync", cfg.TargetDomain)
		}

		if cfg.Reinit {
			// -reinit already discarded the target's previous state
			// above (its trace.Warning says as much) and removed its
			// disk file -- the metadata/timestamp continuity check
			// below stats that same file and would now fail every
			// single -reinit run for a domain that predates it (the
			// file it's looking for is gone by design), not just flag a
			// real out-of-band change. Nothing here is skipped that
			// -reinit wasn't already meant to bypass; the domain
			// definition itself (unlike before) is simply left alone
			// until DefineDomain redefines it once the copy succeeds.
			tgtDom.Free()
		} else {
			trace.Info("Target domain exists, parse metadata info")

			// DOMAIN_XML_INACTIVE, because this document is read for
			// nothing but vmsync's metadata, and vmsync's metadata is
			// written to the PERSISTENT definition (AFFECT_CONFIG, see
			// SetDomainMetadataFields). Flags 0 returns the LIVE
			// definition of a running domain, which a config-only write
			// never reaches -- so on a target that happens to be running,
			// last_checkpoint would be read from a document no write ever
			// lands in, and every sync would see whatever it said when the
			// domain was started.
			tgtXML, err := tgtDom.GetXMLDesc(libvirt.DOMAIN_XML_INACTIVE)
			if err != nil {
				tgtDom.Free()
				return fmt.Errorf("read target domain xml: %w", err)
			}
			// tgtDom itself isn't touched again past this point -- only
			// tgtXML (the plain string already extracted from it) is
			// used below -- so free it here rather than holding the
			// target-side libvirt handle open for the rest of this
			// (potentially long-running) sync.
			tgtDom.Free()

			// A COMMIT THAT A PREVIOUS RUN LEFT UNFINISHED IS FINISHED FIRST,
			// before anything below reads what the replica says about itself.
			// See MetadataFieldReplicaCommitting and finishInterruptedCommit.
			//
			// Here, because every step that follows assumes disks that are
			// settled: the file times are compared with the times on record,
			// the pending checkpoint is taken off the source, and the copy
			// writes its delta files under the names that commit's own files
			// carry. While the record is set, none of that may happen.
			//
			// A value that cannot be read counts as no record, which leaves the
			// file-time check below to refuse a disk such a commit moved.
			//
			// The disks come from the REPLICA'S OWN DEFINITION, not from the
			// source's disks of today: a disk the record names is finished
			// even when this run no longer copies it.
			replicaCommitting, _ := libvirtsync.ParseMetadata(tgtXML, libvirtsync.MetadataFieldReplicaCommitting)
			if committing := commitRecordDisks(replicaCommitting); len(committing) > 0 {
				replicaDisks, err := disk.ParseQcowDisks(tgtXML)
				if err != nil {
					return fmt.Errorf("a previous run started committing into %s (%s) and did not record that the commit ended, and the disks of that replica could not be read from its definition: %w", cfg.TargetDomain, replicaCommitting, err)
				}
				bases := make(map[string]string, len(replicaDisks))
				for _, d := range replicaDisks {
					bases[d.TargetDev] = d.Source
				}
				lastCheckpoint, _ := libvirtsync.ParseMetadata(tgtXML, libvirtsync.MetadataFieldLastCheckpoint)
				writtenAt, _ := libvirtsync.ParseMetadata(tgtXML, libvirtsync.MetadataFieldReplicaWrittenAt)
				if err := finishInterruptedCommit(ctx, commitFinisher{
					runner: targetSSHClient,
					commit: func(c unfinishedCommit) error {
						return runTargetCommandWarnOnStall(commitCommand(c.base, c.delta), fmt.Sprintf("committing changes for %s", c.delta))
					},
					close: func(stamp string) error {
						return closeCommitRecord(tgtMgr, cfg.TargetDomain, stamp)
					},
				}, committing, bases, lastCheckpoint, writtenAt); err != nil {
					return err
				}

				// The finish took the record away and recorded when it wrote
				// those disks. Everything below goes by what the target says
				// NOW, so its definition is read again, through a fresh
				// lookup: the finish may have reconnected.
				finishedDom, err := tgtMgr.LookupDomain(cfg.TargetDomain)
				if err != nil {
					return fmt.Errorf("look up target domain %s again after finishing its interrupted commit: %w", cfg.TargetDomain, err)
				}
				tgtXML, err = finishedDom.GetXMLDesc(libvirt.DOMAIN_XML_INACTIVE)
				finishedDom.Free()
				if err != nil {
					return fmt.Errorf("read target domain xml again after finishing its interrupted commit: %w", err)
				}
			}

			// Two separate error variables -- not the shared err used
			// elsewhere in this function -- specifically because sharing one
			// would let the second ParseMetadata call overwrite the first
			// call's err before it was ever checked, silently discarding a
			// genuine parse failure on the checkpoint field whenever the
			// timestamp field happened to parse fine (or vice versa).
			var checkpointParseErr, timestampParseErr error
			metadataEntryCheckpoint, checkpointParseErr = libvirtsync.ParseMetadata(tgtXML, libvirtsync.MetadataFieldLastCheckpoint)
			metadataEntryTimestamp, timestampParseErr = libvirtsync.ParseMetadata(tgtXML, libvirtsync.MetadataFieldLastSync)
			// Absent on any replica written before this field existed, and
			// on every healthy one -- it is only set between recording the
			// intent to advance and the target accepting it. A parse failure
			// is therefore not worth failing the run over: treated as
			// absent, which is the pre-existing behaviour.
			metadataEntryPendingCheckpoint, _ = libvirtsync.ParseMetadata(tgtXML, libvirtsync.MetadataFieldPendingCheckpoint)
			// Treated as PRESENT on a parse failure, which is the opposite of
			// the pending-checkpoint field above and deliberate: pending is a
			// hint that costs a wasted full copy if it is wrong, this is the
			// interlock that stops a delta landing on a half-written image. A
			// value this build cannot read still means somebody wrote one.
			metadataEntryReplicaIncomplete, _ = libvirtsync.ParseMetadata(tgtXML, libvirtsync.MetadataFieldReplicaIncomplete)
			if metadataEntryPendingCheckpoint != "" {
				trace.Info("Target domain metadata", "pending_checkpoint", metadataEntryPendingCheckpoint)
			}
			if checkpointParseErr != nil || metadataEntryCheckpoint == "" {
				if err := unverifiableCheckpointMetadataError(cfg.TargetDomain, parent, checkpointParseErr, metadataEntryCheckpoint); err != nil {
					return err
				}
				trace.Warning("empty or unparsable target domain metadata entry, cannot verify checkpoint chain", "error", checkpointParseErr)
			} else {
				trace.Info("Target domain metadata", "checkpoint", metadataEntryCheckpoint)
			}
			if timestampParseErr != nil || metadataEntryTimestamp == "" {
				trace.Warning("empty or unparsable target domain metadata entry, cannot verify timestamp", "error", timestampParseErr)
			} else {
				trace.Info("Target domain metadata", "timestamp", metadataEntryTimestamp)
				// Per-disk record of when vmsync itself last wrote each
				// replica file, on the TARGET's own clock. Absent on a
				// replica written by an older vmsync, and absent per disk
				// for anything that build never stamped -- both fall back to
				// last_sync_timestamp, i.e. to exactly today's behaviour.
				writtenAtRaw, wErr := libvirtsync.ParseMetadata(tgtXML, libvirtsync.MetadataFieldReplicaWrittenAt)
				if wErr != nil {
					trace.Warning("could not read when this replica was last written; falling back to the last sync timestamp, which is a different clock and may refuse a healthy replica", "error", wErr)
				}
				writtenAt := util.ParseReplicaWrittenAt(writtenAtRaw)
				for _, d := range qcowDisks {
					targetPath = replicaPath(cfg, d)
					// Deliberately still one stat per disk, and still a hard
					// error: on an incremental sync a MISSING target file is
					// a real problem, and the tolerant batch form used for
					// writing the stamp would swallow it.
					out, err := targetSSHClient.Run(ctx, "stat -c '%Y' "+util.ShQuote(targetPath))
					if err != nil {
						// Tell "the replica's disk is gone" apart from "stat
						// could not run", by EXIT CODE and never by message.
						// coreutils translates its prose, so on a non-English
						// host the raw failure reads "impossible d'executer
						// statx ... Aucun fichier ou dossier de ce nom" and
						// reaches the operator as the entire explanation of a
						// failed sync -- no diagnosis, no remedy, and in a
						// language the rest of the log is not in. Observed on
						// a French host, 2026-10-06.
						//
						// RemotePathExists is a `test -e`, so it answers the
						// same question in any locale. A missing disk stays a
						// hard error -- see the comment above about why the
						// tolerant batch form is not used here -- this only
						// says what the error MEANS.
						//
						// The DIRECTORY is checked before the disk is declared
						// missing, and that order matters. `test -e` on the
						// disk also fails when a parent directory cannot be
						// SEARCHED, which is a different fault with a
						// different remedy -- and not a hypothetical one: on
						// NFS with root_squash, or any export where the SSH
						// user is not really root, a 0700 directory owned by
						// somebody else reads exactly like a deleted disk.
						// Prescribing -reinit for that would have the operator
						// rebuild a 9 GB replica to fix a chmod.
						if exists, exErr := util.RemotePathExists(ctx, targetSSHClient, targetPath); exErr == nil && !exists {
							targetDir := path.Dir(targetPath)
							if dirOK, dirErr := util.RemotePathExists(ctx, targetSSHClient, targetDir); dirErr == nil && !dirOK {
								return fmt.Errorf("incremental sync of %s: the directory holding this replica's disks (%s) cannot be reached as the SSH user this ran as, so %s could not be examined either. Nothing has been written. Check that directory's owner and mode on the target -- vmsync owns only the directories it creates itself, so one an operator or an earlier tool made is left exactly as it was found",
									cfg.TargetDomain, targetDir, targetPath)
							}
							return fmt.Errorf("incremental sync of %s: this replica's disk for %s is missing from the target (%s), yet the domain still records last_checkpoint=%q -- so this run was asked to extend a chain whose base image is gone. Nothing has been written. Rebuild with -reinit, or -force-clean if the target's definition is wedged too; an incremental sync cannot recreate a base image",
								cfg.TargetDomain, d.TargetDev, targetPath, metadataEntryCheckpoint)
						}
						return fmt.Errorf("%w: %s", err, out)
					}
					stamp, haveStamp := writtenAt[d.TargetDev]
					floor, fromWrittenAt := syncFloor(metadataEntryTimestamp, stamp, haveStamp)
					newer, aheadBy, cmpErr := targetFileNewerThanSync(out, floor, time.Duration(cfg.TimestampToleranceSec)*time.Second)
					if cmpErr != nil {
						return fmt.Errorf("comparing %s against the last sync timestamp: %w", targetPath, cmpErr)
					}
					if newer && fromWrittenAt {
						// Both sides came from the target's own clock, so
						// drift is ruled out and the tolerance would only
						// hide a real finding. Say so, rather than repeating
						// the cross-clock advice that no longer applies.
						return fmt.Errorf("target file %s has an mtime %s newer than the last sync timestamp recorded for this replica (replica_written_at %s=%d) -- BOTH of those come from the target host's own clock, so this is not clock drift: something wrote to this replica since vmsync last did. Find that writer; raising -timestamp-tolerance-sec would only hide it",
							targetPath, aheadBy, d.TargetDev, stamp)
					}
					if newer {
						// The skew is named, because the number is what tells
						// the two causes apart: a few seconds is two hosts'
						// clocks disagreeing, and hours is somebody having
						// written to the replica.
						return fmt.Errorf("target file %s has an mtime %s newer than the last sync timestamp, beyond the %ds tolerance -- either something wrote to the replica between syncs, or this host's clock and the target's disagree by that much (they are different clocks: the mtime is the target's, last_sync_timestamp is this host's). If it is clock drift, fix NTP or raise -timestamp-tolerance-sec above %d. This replica carries no per-disk replica_written_at for %s yet, so the comparison is still cross-clock; one successful sync records one and makes it exact",
							targetPath, aheadBy, cfg.TimestampToleranceSec, int64(aheadBy.Seconds()), d.TargetDev)
					}
				}
				trace.Info("Successfully verified target file timestamps")
			}
		}
	}

	// Undo a previous run that advanced the source's chain but never got the
	// target to accept it. Must come BEFORE the consistency check below,
	// which is what would otherwise refuse -- and before this run's own
	// checkpoint, since deleting the tip changes what the next one is called.
	if orphan, planErr := planCheckpointRecovery(metadataEntryPendingCheckpoint, metadataEntryCheckpoint, existing); planErr != nil {
		return planErr
	} else if orphan != "" {
		trace.Warning("a previous run advanced the source's checkpoint chain but never recorded it on the target; removing that checkpoint and recopying from the last one the target accepted",
			"orphaned_checkpoint", orphan, "last_accepted", metadataEntryCheckpoint)

		// NOT best-effort, unlike cleanupOrphanedCheckpoint's own use of
		// this call. That one runs on an already-failing run, where leaving
		// an orphan behind is a degradation worth logging and moving past.
		// This one runs at the START of a run that is about to advance the
		// chain again: proceeding with the orphan still present would stack
		// a second divergence on the first.
		//
		// The realistic failure is a source domain that is not running.
		// DeleteCheckpointIfExists is deliberately never metadata-only, so
		// the delete needs qemu to remove the dirty bitmap, and libvirt
		// refuses that on an inactive domain. There is no safe fallback --
		// dropping the metadata alone is precisely what leaves an orphaned
		// bitmap and makes every later sync fail with "Bitmap already
		// exists" -- so name the remedy instead of improvising one.
		if err := libvirtsync.DeleteCheckpointIfExists(srcDom, orphan); err != nil {
			return fmt.Errorf("cannot remove checkpoint %s, which the source holds but the target never accepted: %w -- deleting it removes its dirty bitmap, which qemu only does while the domain is RUNNING, so start %s and sync again, or use -force-clean to clear the chain and recopy in full. Do not delete the checkpoint metadata by hand: without its bitmap every later sync fails with \"Bitmap already exists\"",
				orphan, err, cfg.SourceDomain)
		}

		// Re-derive the chain: the tip just changed, so checkpointName and
		// parent computed above are both stale.
		existing, err = libvirtsync.ListManagedChain(srcDom)
		if err != nil {
			return fmt.Errorf("re-list source checkpoints after removing %s: %w", orphan, err)
		}
		checkpointMu.Lock()
		checkpointName, parent, err = libvirtsync.NextCheckpointName(existing)
		checkpointMu.Unlock()
		if err != nil {
			return fmt.Errorf("recompute checkpoint name after removing %s: %w", orphan, err)
		}
		trace.Info("checkpoint chain rewound to the last accepted checkpoint", "checkpoint", checkpointName, "parent", parent)

		// THE REWIND CAN MAKE THIS RUN PARENTLESS, and both guarantees a
		// parentless run rests on were settled far above, against the parent
		// this rewind has just discarded.
		//
		// Deleting the pending checkpoint empties the chain whenever it was
		// the only one, so NextCheckpointName above has just minted a new
		// generation and returned no parent. From here this run writes base
		// images DIRECTLY, with no overlay to commit -- which is both the
		// case the preflight refuses without -reinit and the case
		// armReplicaIncomplete arms for. Neither fired: both are guarded by
		// `parent == ""`, and parent was still set when they were evaluated.
		//
		// Which of the two applies depends on what the replica already is,
		// and replica_incomplete is the only thing that says:
		//
		//   - MARKED INCOMPLETE. A previous full copy into those disks did
		//     not finish, so they are not a replica anybody can use and
		//     copying over them is the repair. Proceed: the record that is
		//     there stays (armReplicaIncomplete keeps it), so an
		//     interruption of THIS copy is refused on as well.
		//   - NOT MARKED. The disks hold a replica that was complete as of
		//     some earlier checkpoint. Overwriting it is destructive and
		//     nobody asked for it, which is exactly what the preflight
		//     refuses. Refuse, and name the verb that does ask.
		//
		// Checked before arming, deliberately: arming and then refusing
		// would leave replica_incomplete on a target this run never touched,
		// which refuses every later incremental until some full copy clears
		// it -- worse than what it was protecting against.
		if parent == "" && !cfg.Reinit {
			// The scan is here and the DECISION is not: which replica may be
			// overwritten is the part worth testing, and run() cannot be
			// entered from a test. Same split as checkpointChainConsistent
			// and incompleteReplicaRefusal.
			present := ""
			for _, d := range qcowDisks {
				p := replicaPath(cfg, d)
				exists, exErr := util.RemotePathExists(ctx, targetSSHClient, p)
				if exErr != nil {
					// Same posture as the preflight above: this gates a
					// destructive action, so an inconclusive answer fails the
					// run rather than proceeding as if the path were absent.
					return fmt.Errorf("removing checkpoint %s left %s with no checkpoint chain, so this run would become a full copy; checking whether target disk %s already exists: %w", orphan, cfg.SourceDomain, p, exErr)
				}
				if exists {
					present = p
					break
				}
			}
			if err := rewoundOverwriteRefusal(cfg.SourceDomain, orphan, metadataEntryCheckpoint,
				metadataEntryReplicaIncomplete, present); err != nil {
				return err
			}
			if err := armReplicaIncomplete(tgtMgr, cfg, libvirtsync.ReplicaIncompleteVerbFullSync, ""); err != nil {
				return fmt.Errorf("rewinding %s's chain left this run parentless, so it is a full copy: %w -- refusing to start, so nothing on the target has been written yet", cfg.SourceDomain, err)
			}
		}
	}

	if parent == "" {
		trace.Info("created initial", "checkpoint", checkpointName)
	} else {
		// An incremental onto a replica marked incomplete is never valid, and
		// the chain check below cannot catch it. A run gets this far with the
		// record set only where the read at its start did not return it. See
		// the function.
		if err := incompleteReplicaRefusal(cfg.TargetDomain, metadataEntryReplicaIncomplete); err != nil {
			return err
		}
		if !checkpointChainConsistent(metadataEntryCheckpoint, parent) {
			return checkpointChainMismatch(cfg.TargetDomain, metadataEntryCheckpoint, parent)
		}
		if metadataEntryCheckpoint != "" {
			trace.Info("Successfully verified checkpoint chain")
		}
		trace.Info("creating incremental", "checkpoint", checkpointName, "parent", parent)
	}

	// Before this run's own checkpoint, because the comparison is with the
	// checkpoint the LAST sync made: see libvirtsync.SourceSnapshotOverlays.
	//
	// A WARNING, since this is the one moment vmsync can say it. The copy
	// below is correct, and it puts this run's bitmap in the snapshot's
	// overlay. libvirt carries it down when it merges the snapshot. A rollback
	// or a merge by qemu-img commit throws it away with the overlay, and every
	// sync after that fails until a -reinit. It is said once per snapshot: the
	// next run compares with the checkpoint made here, on that overlay.
	if overlays, err := libvirtsync.SourceSnapshotOverlays(srcDom); err != nil {
		trace.Warning("unable to tell whether the source domain runs on an external snapshot", "error", err)
	} else {
		metricsMu.Lock()
		externalSnapshotCount = len(overlays)
		metricsMu.Unlock()
		if len(overlays) > 0 {
			trace.Warning("this sync runs on top of an external snapshot taken since the last sync. It stays incremental if the snapshot is kept, or merged back by libvirt (virsh blockcommit, virsh snapshot-delete). If the snapshot is rolled back, or merged with qemu-img commit, the next sync will need a -reinit. -ignore-external-snapshot skips a run like this one",
				"vm", cfg.SourceDomain, "disks", libvirtsync.SnapshotOverlaysText(overlays))
		}
	}

	// Record the intent BEFORE advancing the source's chain, so the target
	// carries a note of what it is about to be asked to accept. See
	// MetadataFieldPendingCheckpoint for why the order is the mechanism: if
	// this write fails the run stops here, with the source's chain untouched
	// and nothing to reconcile.
	//
	// BEFORE THE FREEZE as well. These are calls to the target, over a link
	// the source host does not control, and the guest must not sit frozen
	// while they wait on it.
	//
	// Only for an incremental against an existing target, and on a -reinit the
	// target domain may not exist yet so there is nowhere to write. Same
	// existence test recordReplicaWrittenAt makes, and for the same reason.
	//
	// This used to also reason that a full sync needs no record because "if it
	// fails, the next run is another full sync regardless". That is true only
	// while checkpoint names do not repeat. After a chain drop they restart at
	// vmsync-cpt-000001 (CI-04), so a failed full sync can leave a source tip
	// whose name equals the target's recorded last_checkpoint from the
	// PREVIOUS generation, and the next run reads that as a consistent chain
	// and goes incremental onto a half-written image. What stops that is the
	// replica_incomplete refusal at the chain check above, not anything here:
	// a full sync arms that marker before it writes a byte, and only a
	// successful one clears it. Writing a pending_checkpoint for a full sync
	// as well would be a second belt, and is worth considering when CI-04's
	// identity work lands -- it is not what closes the hole today.
	if parent != "" {
		targetExists, existsErr := libvirtsync.DomainExists(tgtMgr.Conn, cfg.TargetDomain)
		if existsErr != nil {
			return fmt.Errorf("check whether target domain %s exists before advancing the source's chain: %w", cfg.TargetDomain, existsErr)
		}
		if targetExists {
			if err := libvirtsync.SetDomainMetadataFields(tgtMgr, cfg.TargetDomain, map[string]string{
				libvirtsync.MetadataFieldPendingCheckpoint: checkpointName,
			}); err != nil {
				return fmt.Errorf("record pending checkpoint %s on target %s before advancing the source's chain: %w -- refusing to advance, so the pair stays consistent", checkpointName, cfg.TargetDomain, err)
			}
		}
	}

	// Asked once more, as the last thing before the freeze. A backup job that
	// another tool started since the first check makes libvirt hold this run's
	// own start for thirty seconds before refusing it, and from the freeze on
	// such a wait is spent with the guest frozen. What is left is a job that
	// starts between this line and the start, a few milliseconds, and
	// -freeze-timeout bounds what that can cost the guest.
	//
	// An incremental only. A full copy has already marked the replica
	// incomplete, and was asked again right before it did: standing down now
	// would leave that mark with no failure to account for it. Its start is
	// bounded by -freeze-timeout all the same, and a start given up on is a
	// failure like any other.
	if parent != "" {
		if err := libvirtsync.EnsureSourceIdle(srcDom, cfg.SourceDomain, markHost, qcowDisks); err != nil {
			return err
		}
	}

	incrementalMode := parent != ""
	bitmapForRead := checkpointName
	if incrementalMode {
		// Read blocks changed since previous checkpoint.
		bitmapForRead = parent
		trace.Info("starting incremental pull backup", "parent_checkpoint", parent, "new_checkpoint", checkpointName)
	} else {
		trace.Info("starting full pull backup (no incremental bitmap)")
	}

	// A fresh state check, not the srcState captured before this point --
	// srcState comes from DomainActive (true for RUNNING and PAUSED alike),
	// so it goes stale the moment -verify suspends a running domain above.
	freezeState, _, err := srcDom.GetState()
	if err != nil {
		return fmt.Errorf("check source domain state before filesystem freeze: %w", err)
	}
	// Whether the SOURCE was already stopped at this instant, recorded on the
	// target further down. A stopped source cannot write after the checkpoint,
	// which makes the replica provably complete -- the only honest basis for a
	// promotion to report zero data loss, as opposed to trusting that whoever
	// typed -promote-mode=planned really did run a final sync.
	//
	// SHUTOFF specifically, not DomainActive's "not shut off": a PAUSED source
	// is not writing right now but can be resumed the moment this run ends, so
	// treating it as stopped would license a zero that a resume immediately
	// falsifies.
	//
	// Read from the state just asked for the freeze, and not asked again once
	// the guest is frozen: a frozen guest is not kept waiting for an answer
	// the run already has.
	sourceStoppedAtCheckpoint := freezeState == libvirt.DOMAIN_SHUTOFF

	// -freeze-timeout: how long the guest may stay frozen, counted from the
	// moment the freeze is asked for. See freezeStartThaw.
	freezeTimeout := time.Duration(cfg.FreezeTimeoutSec) * time.Second

	// freeze asks the guest agent to freeze the guest's filesystems, and stays
	// nil for a guest that is not running. FSFreeze needs the agent to service
	// the request, which requires the vCPUs to be scheduled -- attempting it
	// against a paused domain (whether paused by -verify just now, or already
	// paused before this run started) always fails, and isn't a real
	// degradation anyway: a paused domain's disk is already static, at least
	// as consistent as a successful freeze would have made it.
	//
	// It runs on a goroutine freezeStartThaw can give up on, and tells
	// srcFreeze of every step, which is what lets the freeze timeout and the
	// signal handler thaw a guest whose freeze is still being asked for.
	var freeze func() error
	if freezeState == libvirt.DOMAIN_RUNNING {
		freeze = func() error {
			// A thaw has been asked for already: a signal is stopping this
			// run. A guest frozen now would be frozen for nobody.
			if !srcFreeze.begin() {
				return errors.New("this run is being stopped, so the guest is not frozen and nothing is copied")
			}
			injectFreezeFault(cfg.TestFault, freezeTimeout)
			err := srcDom.FSFreeze(nil, 0)
			injectLateFreezeAnswer(cfg.TestFault, err == nil, lateFreezeAnswerAfter(freezeTimeout))
			injectLogStall(cfg.TestFault, err == nil, testLogStall)
			if srcFreeze.took(err == nil) {
				// Whoever wanted this guest thawed stopped waiting before the
				// freeze answered, so nobody else is going to thaw it.
				thawGuest("the freeze took after the run had stopped waiting for it")
			}
			if err != nil {
				// Warning rather than Error, and deliberately not retried:
				// unlike a failed thaw, this degrades the COPY, not the
				// running guest. The run goes on and produces a usable
				// crash-consistent checkpoint. Retrying would delay the
				// checkpoint on every run of every guest with no agent -- a
				// permanent condition, not a transient one -- to buy nothing.
				//
				// Say what it costs, though. "Filesystem freeze failed" alone
				// reads as a step that did not happen; what it means is that
				// everything this checkpoint captures is at the mercy of
				// whatever the guest had not flushed.
				trace.Warning("Filesystem freeze failed: this checkpoint is CRASH-CONSISTENT only, not application-consistent -- a database restored from it recovers as if the host had lost power", "error", err)
				setFreezeFailed()
				return nil
			}
			// A FREEZE THAT TOOK IS NOT LOGGED. The guest is frozen from here
			// until thawGuest has thawed it, and a log write can wait. thawGuest
			// says that the guest was frozen, once it is not.
			if !srcFreeze.holds() {
				return errors.New("the guest was thawed again before its backup job could start, so this run stops here and nothing is copied")
			}
			return nil
		}
	} else {
		trace.Info("VM is not in running state, skipping filesystem freeze")
	}

	// Both cleanups are deferred BEFORE the freeze and the start, so that
	// every way out from here runs them. What tells them whether there is
	// anything to remove is bkStart: the start says when it begins and when
	// libvirt has answered, and a cleanup asked for in between waits for that
	// answer. libvirt creates the checkpoint and the backup job (and opens its
	// NBD TCP export) inside that one call, so until it has answered there may
	// be nothing to find -- and a job that appears after a cleanup has looked
	// is stopped by nobody, blocking any other backup or checkpoint of this
	// domain until the next run finds it. A signal landing while the call is
	// out, and a start given up on at the freeze timeout, are the two ways a
	// cleanup comes to run that early.
	//
	// checkpointAdvanced is set here and not once the start has returned: a
	// start that is refused can still have left the checkpoint behind (see
	// libvirtsync.StartBackup), and a start given up on never returns to this
	// function at all.
	//
	// Neither cleanup can remove anything that is not this run's.
	// cleanupOrphanedCheckpoint deletes the checkpoint only if it exists, and
	// StopBackup only touches a job carrying this run's own mark.
	//
	// runErr is checked here, at the call site, rather than inside
	// cleanupOrphanedCheckpoint itself: runErr is only meaningful once
	// run() has actually returned (it's this function's own named return
	// value), which is exactly when this defer fires -- unlike the signal
	// handler's call to the same closure, which happens mid-flight, before
	// run() has returned at all, and unconditionally wants this checked
	// (being interrupted is inherently not a success). See
	// cleanupOrphanedCheckpoint's own doc comment for why this is now a
	// single shared closure instead of two independently-racing copies of
	// the same logic.
	checkpointMu.Lock()
	mark := libvirtsync.BackupMark{Host: markHost, Checkpoint: checkpointName}
	checkpointAdvanced = true
	checkpointMu.Unlock()
	defer func() {
		if runErr != nil {
			cleanupOrphanedCheckpoint("sync failed")
		}
	}()
	backupMu.Lock()
	backupMark = mark
	backupMu.Unlock()
	defer abortBackup("cleanup")

	// A GUEST THAT WAS NOT THAWED IS THIS RUN'S ERROR, whatever else the run
	// achieved. Registered before the thaw below so that it runs after it, when
	// what came of the last thaw is known, and after everything registered
	// further down, which has by then cleaned up after the run it saw.
	defer func() { runErr = withThawFailure(runErr, thaw.state()) }()

	// The last resort, and registered after the two cleanups above so that it
	// runs BEFORE them: they can take seconds each, and no guest waits frozen
	// on them. The thaw the guest normally gets is the one inside
	// freezeStartThaw; this one is for a return that did not come through it.
	defer thawSource("cleanup")

	// FROM THE FREEZE TO THE THAW, BOTH INSIDE freezeStartThaw, THE GUEST IS
	// FROZEN. Nothing that can wait belongs in freeze or in start: no call to
	// the target, no question to the source, no diagnosis of a failure. What
	// is there is the freeze, and the one libvirt call that makes the
	// checkpoint and starts the backup.
	//
	// checkpointAt is the instant the replica's contents will correspond to:
	// the backup job fixes what the copy reads, and the checkpoint begins, in
	// that one call. Recorded on the target further down so a later failover
	// can state its data-loss window honestly instead of measuring from the
	// end of the copy.
	//
	// advanced and checkpointAt are written by start and read below only once
	// start has returned. A start given up on at the freeze timeout may still
	// write them later, which is why the failure path reads neither.
	var checkpointAt time.Time
	advanced := false
	startErr := freezeStartThaw(freezeTimeout, freeze, srcFreeze.holds, func() error {
		// A cleanup has been asked for already: a signal is stopping this
		// run. A job started now would be stopped by nobody.
		if !bkStart.begin() {
			return fmt.Errorf("%w: this run's backup job is not started, so nothing is copied", errStoppedBeforeRecording)
		}
		var err error
		checkpointAt = time.Now()
		advanced, err = libvirtsync.StartBackup(srcDom, mark, parent, cfg.SourceNBDBind, cfg.SourceNBDPort, qcowDisks)
		// libvirt has answered: what it made can be found from here on, and a
		// cleanup that is waiting for this goes on. Said before the -test
		// fault below, which holds this function back and not libvirt.
		bkStart.answered()
		if err == nil {
			err = injectStartFault(cfg.TestFault, srcFreeze.holds(), freezeTimeout)
		}
		return err
	}, thawSource, callOnSrcDom)
	if startErr != nil {
		// Say what libvirt actually reported before giving up, because the
		// answer for a snapshot-blocked checkpoint cannot be trusted on every
		// host. IsCheckpointBlockedBySnapshot matches libvirt's ENGLISH prose,
		// and libvirtd formats its errors server-side in the DAEMON's
		// locale -- so on a non-English host it returns false for a
		// genuinely snapshot-blocked checkpoint and this run fails where
		// the same source would sync incrementally elsewhere. Its own doc
		// comment records that window; this is what makes it diagnosable.
		//
		// The virError code and domain are numeric, and the external
		// snapshot count comes from the disks' own chains rather than from
		// a message, so both survive translation. Together they are enough
		// to replace the prose test with a structured one -- which cannot
		// be written until one failure on such a host says which code
		// libvirt uses here. Logged on a path that is already failing, so
		// it costs a line in a run that was going to end anyway -- and
		// asked only now, with the guest thawed, and only of a libvirt that
		// answered: a start given up on has no libvirt error to report.
		if parent != "" {
			if lvErr, ok := checkpointLibvirtError(startErr); ok {
				overlays, snapErr := libvirtsync.SourceSnapshotOverlays(srcDom)
				trace.Warning("starting the backup with its checkpoint failed and was not recognised as snapshot-blocked; if this source carries an external snapshot, the recogniser's English-only text match is why -- report these numbers so it can key on them instead",
					"vm", cfg.SourceDomain, "virterror_code", int(lvErr.Code), "virterror_domain", int(lvErr.Domain),
					"external_snapshots", len(overlays), "snapshot_count_error", snapErr, "message", lvErr.Message)
			}
		}
		return startErr
	}
	if !advanced {
		// The backup runs against the parent and no checkpoint was made, so
		// nothing downstream may treat checkpointName as if it exists.
		checkpointMu.Lock()
		checkpointAdvanced = false
		checkpointMu.Unlock()
	}

	// -test=stall-after-backup-start: the run stands still here, with the
	// backup job running and the guest thawed, so that the source can be
	// looked at. See TestFaultStallAfterBackupStart.
	if cfg.TestFault == libvirtsync.TestFaultStallAfterBackupStart {
		trace.Warning("TEST FAULT stall-after-backup-start: the backup job has started and the guest is thawed. Holding the run still so that the source can be looked at",
			"waiting_seconds", int(testStallAfterBackupStart.Seconds()))
		select {
		case <-ctx.Done():
		case <-time.After(testStallAfterBackupStart):
		}
	}

	trace.Info("source nbd port in use", "side", "source", "kind", "nbd_export", "host", nbdHost, "port", cfg.SourceNBDPort)

	// Default to the direct, uncompressed path; overridden below when
	// --compress/--netbuffer are set and the source is reachable via SSH.
	effectiveSourceHost := nbdHost
	effectiveSourcePort := cfg.SourceNBDPort
	if bridgeCfg.Enabled() && sourceNeedsSSH {
		// The source has a single shared NBD export (no per-disk ports), so
		// its bridge port simply sits right next to it.
		// From the allocator, not export+1. The old offset is what made the
		// export reserve a second port it might not use.
		var stopCmd string
		sourceBridgePort, err := bindOnFreePort(
			"source nbd bridge",
			sourcePortAlloc,
			func(port int) error {
				// Per-side: this bridge runs on the SOURCE and dials the
				// export -source-nbd-bind placed there.
				srcBridgeCfg := bridgeCfg
				srcBridgeCfg.ConnectHost = util.ConnectHostFromBindSameHost(cfg.SourceNBDBind)
				if cfg.TestFault == libvirtsync.TestFaultRelayGap {
					srcBridgeCfg.IdleTimeout = testRelayLease
				}
				cmd, serr := nbdbridge.StartRemote(ctx, sourceSSHClient, "src-"+cfg.SourceDomain, port, cfg.SourceNBDPort, srcBridgeCfg)
				if serr != nil {
					return serr
				}
				stopCmd = cmd
				return nil
			},
			func(port int) {
				// StartRemote kills its own orphan; see the target bridges.
			},
		)
		if err != nil {
			return fmt.Errorf("start source nbd bridge: %w", err)
		}
		stopMu.Lock()
		sourceStopCommands = append(sourceStopCommands, stopCmd)
		stopMu.Unlock()
		trace.Info("source nbd port in use", "side", "source", "kind", "bridge_remote", "host", nbdHost, "port", sourceBridgePort)
		sourceBridgeDialAddr := fmt.Sprintf("%s:%d", nbdHost, sourceBridgePort)
		if cfg.UseSSH {
			sourceBridgeDialAddr = fmt.Sprintf("127.0.0.1:%d", sourceBridgePort)
		}
		localPort, counters, stopLocal, err := nbdbridge.StartLocal(ctx, sourceSSHClient, sourceBridgeDialAddr, bridgeCfg)
		if err != nil {
			return fmt.Errorf("start local nbd bridge relay for source: %w", err)
		}
		defer stopLocal()
		effectiveSourceHost = "127.0.0.1"
		effectiveSourcePort = localPort
		// Under metricsMu because writeMetricsTextfile reads this pointer,
		// and it can run from the signal handler's goroutine at any moment
		// -- including right now, mid-setup. Guarding only the read would
		// leave the race intact.
		metricsMu.Lock()
		sourceBridgeCounters = counters
		metricsMu.Unlock()
		trace.Info("source nbd port in use", "side", "source", "kind", "bridge_local", "host", "127.0.0.1", "port", localPort)

		// Keeps the relay just started on the source in use until this run is
		// over, -verify included: see relaykeepalive.go. Through the bridge
		// (effectiveSourceHost and port), because a connection made straight to
		// the export never reaches the relay. Deferred after stopLocal, so the
		// probing stops before the bridge it goes through does.
		stopRelayKeepalive := startRelayKeepalive(sourceRelayKeepalive, func() error {
			return nbdsync.WaitForTCPExport(effectiveSourceHost, effectiveSourcePort, mark.ExportName(qcowDisks[0].TargetDev), sourceRelayProbeTimeout)
		}, sourceRelayKeepaliveSaid)
		defer stopRelayKeepalive()
	}
	var wg sync.WaitGroup
	// Two phases now report into this, so a disk could in principle push
	// twice. It cannot as written -- phase two runs only when every disk
	// cleared phase one -- but the buffer is what stops reportWorkerErr
	// blocking forever if that ever stops being true, and widening it costs
	// a few words of memory.
	errCh := make(chan error, 2*len(qcowDisks)+1)

	// stagedOverlay is one disk's copied, checksummed delta waiting to be
	// committed into its base.
	//
	// The commits are deliberately held back until every disk has one.
	// Committing inside each disk's own worker would mean, with disks copying
	// concurrently, one could commit and another then fail -- leaving the
	// target holding vda at the new checkpoint and vdb at the old, a state no
	// promotion of that replica is safe from and nothing recorded as having
	// happened.
	//
	// Staging is free to hold: the overlay already IS where the copy landed
	// (qemu-img create -b <base>), so the base is untouched until the commit
	// runs. Waiting costs only the delay, not an extra copy.
	type stagedOverlay struct {
		dev     string // TargetDev, for messages
		base    string // the image being committed into
		overlay string // this run's delta
	}
	var stagedMu sync.Mutex
	var staged []stagedOverlay
	// arrivals counts the disks that have finished copying AND passed their
	// digest check -- the disks that are ready to stage. Only
	// -test=fail-last-disk reads it.
	var arrivals int
	// lastToStage reports whether the caller is the FINAL disk to become ready.
	// Exactly one caller ever sees true, and only once every disk has got
	// there.
	//
	// This is what "last disk" has to mean. Having the fault pick the last
	// disk in the DISK LIST -- a static order, while the disks copy
	// CONCURRENTLY -- would mean that on a domain whose last-listed disk has
	// the smallest delta, that disk finishes first and refuses while the
	// others are still copying. The run fails, nothing commits, and the test
	// records a pass for a barrier it never reached: there was nothing staged
	// to hold back.
	//
	// Counting arrivals instead makes the fault fire exactly where the barrier
	// lives -- every other disk staged, this one refusing -- which is the
	// scenario the barrier exists for: absent it, that is what leaves a target
	// with vda at the new checkpoint and vdb at the old.
	//
	// Under the mutex that already guards `staged`, because it is the same
	// question asked one moment earlier and a second lock would only be a
	// second thing to get wrong.
	lastToStage := func() bool {
		stagedMu.Lock()
		defer stagedMu.Unlock()
		arrivals++
		return arrivals == len(qcowDisks)
	}
	stage := func(s stagedOverlay) {
		stagedMu.Lock()
		defer stagedMu.Unlock()
		staged = append(staged, s)
	}
	reportWorkerErr := func(err error) {
		if err == nil {
			return
		}
		cancel()
		errCh <- err
	}
	// Created once, here, because every export below puts its socket or its
	// pidfile in it and none of them should each be doing this.
	//
	// 0700 and root-owned: the only things in here are a Unix socket that
	// exports this replica's blocks read-only and the pidfiles naming the
	// processes serving it. /tmp was world-writable, which meant anybody on
	// the target could have pre-created a pidfile path and had vmsync's own
	// cleanup kill a PID of their choosing.
	//
	// mkdir -p, so a second concurrent run against another domain on the same
	// target host does not race this one -- and so the directory surviving
	// from an earlier run costs nothing.
	// Budgeted: creating a directory under the runtime dir touches no
	// replica storage and either returns at once or is stuck on a target
	// whose filesystem has stopped answering -- and nothing is left behind
	// to clean up if it is abandoned.
	if err := runTargetCommandWithin(targetCommandMaxRuntime, "mkdir -p -m 0700 "+util.ShQuote(cfg.TargetRuntimeDir),
		fmt.Sprintf("create the target runtime directory %s", cfg.TargetRuntimeDir)); err != nil {
		return err
	}

	// Both corruption faults need qemu-io on the target, and need it BEFORE
	// the copy rather than after.
	//
	// Checked here -- the first point where a target command can be run at
	// all, and still a long way before anything is copied -- because that is
	// what makes the failure cheap. The injection itself reports a clear
	// error, but it fires after the copy has finished: half an hour on a
	// 50 GiB VM, spent to discover a missing package. Worse, the run then
	// fails for a reason that has nothing to do with what was being tested,
	// which is the most expensive kind of test result to read.
	//
	// qemu-img is not a stand-in: it has no verb that writes guest data at a
	// guest offset. Nor is dd -- see injectTestCorruption for why a
	// file-offset write into a qcow2 tests something else entirely.
	if cfg.TestFault == libvirtsync.TestFaultCorruptBeforeChecksum || cfg.TestFault == libvirtsync.TestFaultCorruptAfterCommit {
		// Budgeted: a pure probe, writing nothing.
		if err := runTargetCommandWithin(targetCommandMaxRuntime, "command -v qemu-io >/dev/null 2>&1", "checking for qemu-io on the target"); err != nil {
			return fmt.Errorf("-test=%s needs qemu-io on the target host to inject its fault, and it is not there: %w -- install it (qemu-utils on Debian/Ubuntu, qemu-kvm-tools or the qemu-img package on RHEL). Refused before the copy rather than after it",
				cfg.TestFault, err)
		}
		// The pre-checksum fault has nothing to catch it when the check is not
		// running, so it would corrupt the image and let the corruption
		// commit -- damage dressed up as a test. checksumEnabled is only known
		// after the helper has been probed, which is why this cannot be a
		// flag-parse-time check like the -verify one.
		if cfg.TestFault == libvirtsync.TestFaultCorruptBeforeChecksum && !checksumEnabled {
			return fmt.Errorf("-test=%s needs the pre-commit integrity check to be running, and this run has it off (see the checksum line earlier in this log): the fault would corrupt the image with nothing to catch it, and the corruption would be committed. Deploy a matching vmsync-bridge-helper on the target, and do not pass -no-checksum",
				libvirtsync.TestFaultCorruptBeforeChecksum)
		}
	}

	// A single-disk domain has no commit barrier to exercise: there is no
	// sibling that could have committed while this disk failed. The fault
	// would run, the disk would fail, and the run would look exactly like any
	// other failed sync -- a test that passes without testing anything, which
	// is the outcome this whole fault exists to rule out.
	if cfg.TestFault == libvirtsync.TestFaultFailLastDisk && len(qcowDisks) < 2 {
		return fmt.Errorf("-test=%s needs a domain with at least two qcow2 disks and %s has %d: the fault proves that one disk failing stops the OTHERS from committing, and with one disk there is nothing to stop. Point the run at a multi-disk domain",
			libvirtsync.TestFaultFailLastDisk, cfg.SourceDomain, len(qcowDisks))
	}

	// -test=relay-gap outwaits the idle lease of the relay on the source, and
	// that relay exists only for a source reached over ssh with a bridged
	// transfer. Without one the wait would pass for want of anything to end.
	if cfg.TestFault == libvirtsync.TestFaultRelayGap && !(bridgeCfg.Enabled() && sourceNeedsSSH) {
		return fmt.Errorf("-test=%s needs a relay on the source host and this run has none: the source has to be reached over ssh (a qemu+ssh -source-uri) with -compress or -netbuffer. Without one there is no idle lease to outwait, and the run would pass having tested nothing",
			libvirtsync.TestFaultRelayGap)
	}

	// -test=die-writing-base only means anything on a run that writes BASES.
	// An incremental copies into an overlay that is removed on every path out
	// that is not a commit, so killing it leaves the replica's base untouched
	// and its metadata describing it correctly -- a healthy replica, nothing
	// armed, nothing for the refusal to fire on. The harness asserting that
	// refusal would then fail for a reason that has nothing to do with
	// vmsync, which is the most expensive kind of test result to read.
	//
	// Here rather than at flag-parse time because whether this run is a full
	// copy is only known once the source's checkpoint chain has been read,
	// which is the same reason the checksum fault's own precondition cannot
	// be a flag check either. It is still a long way before anything is
	// copied, and nothing on the target has been touched yet.
	if cfg.TestFault == libvirtsync.TestFaultDieWritingBase && parent != "" {
		return fmt.Errorf("-test=%s needs a run that writes base images directly, and this one is an incremental against parent %s: its copy lands in an overlay that a failed run discards anyway, so killing it would leave the replica healthy and prove nothing. Pass -reinit (or -force-clean), or point the run at a target that has no replica yet",
			libvirtsync.TestFaultDieWritingBase, parent)
	}

	// askTargetDigests has vmsync-bridge-helper hash the given ranges off an
	// export on the target host, and returns the digests it reports.
	//
	// Shared by the two callers that need it -- the pre-commit integrity
	// check and the digest-based -verify -- because the interesting part is
	// identical for both and getting it subtly different in two places is
	// how one of them ends up misreporting version skew as corruption. What
	// differs between them is only which export and which ranges, so those
	// are the parameters.
	//
	// nbdAddr is where the export can be reached FROM THE TARGET HOST, never
	// a local bridge address: either a Unix socket path (the pre-commit
	// check, which needs no port at all) or 127.0.0.1:<target port> (the
	// verify export, which is on TCP because vmsync reads it too). The
	// helper reaching it locally is the whole reason this is cheap.
	askTargetDigests := func(ctx context.Context, dev string, nbdAddr string, exportName string, plan []blockdigest.Block) ([]blockdigest.Block, error) {
		header := blockdigest.DefaultHeader(blockdigest.MaxRangeLength(plan))
		var request bytes.Buffer
		if err := blockdigest.WriteRequest(&request, header, blockdigest.RangesFromBlocks(plan)); err != nil {
			return nil, fmt.Errorf("checksum: build request for %s: %w", dev, err)
		}

		// No bridge is involved: the exchange is a few bytes per megabyte
		// over this SSH command channel, so there is nothing for one to
		// compress.
		helperCmd := util.ShQuote(cfg.BridgeHelperPath) +
			" -checksum -nbd " + util.ShQuote(nbdAddr) +
			" -export " + util.ShQuote(exportName)

		start := time.Now()

		// Two separate things make this wait audible, because a silent one
		// cost a real diagnosis: a verify of a terabyte hashes on the target
		// for the better part of an hour, and all this used to log was the
		// question and -- if the run survived -- the answer.
		//
		// First, the helper's own per-minute progress, logged as each line
		// arrives (pkg/remotessh's lineWriter) rather than with the response.
		// Second, a heartbeat for when it says nothing at all: a helper that
		// is wedged, or one too old to report progress, otherwise leaves the
		// same silence as a dead one. It speaks only when the helper has gone
		// quiet for longer than the helper's own reporting period, so the two
		// together cost one line a minute rather than two -- see
		// targetDigestQuietGrace for why that slack is not optional.
		// The silence bound, shared with every other wait on this helper --
		// see helperWatch, which owns the rule and the derived context it
		// cancels.
		watch := watchHelperSilence(ctx, func(quiet, elapsed time.Duration) {
			trace.Info("checksum: still waiting for the target's digest", "disk", dev,
				"elapsed", elapsed.Round(time.Second).String(),
				"silent_for", quiet.Round(time.Second).String())
		})
		defer watch.stop()
		onLine := func(line string) {
			watch.heard(line)
			trace.Info("checksum: target: "+line, "disk", dev)
		}
		stdout, stderr, err := targetSSHClient.RunWithInputProgress(watch.ctx, helperCmd, request.Bytes(), onLine)
		if err != nil {
			// Read inside the error branch, never beside it: a response that
			// lands in the same instant as the cancellation returns no error,
			// and must be used rather than discarded as a stall.
			stalled, last, heard, quiet, elapsed := watch.verdict()
			if stalled {
				// vmsync's own witness, because there is no other: the
				// cancellation path in RunWithInputProgress returns neither
				// the stdout nor the stderr collected so far, so the helper's
				// last words exist only here.
				trace.Error("checksum: giving up on the target's digest", "disk", dev,
					"via", nbdAddr, "helper", cfg.BridgeHelperPath,
					"elapsed", elapsed.Round(time.Second).String(),
					"silent_for", quiet.Round(time.Second).String(),
					"bound", targetDigestStallBound.String(),
					"heard_anything", heard, "last_line", last)
				// No -no-checksum remedy here, deliberately: that one is for
				// a helper which was never deployed, and this helper answered
				// the version probe minutes ago. Recommending it would turn
				// an estate's default-on integrity check off to work around
				// one broken target.
				return nil, fmt.Errorf("checksum: the target stopped reporting on %s: nothing from %s for %s (bound %s, %s elapsed) -- the helper beats once per %s while it works, so silence this long means it or its output channel is gone; check the target host and that export",
					dev, cfg.BridgeHelperPath, quiet.Round(time.Second), targetDigestStallBound, elapsed.Round(time.Second), trace.ProgressInterval)
			}
			return nil, fmt.Errorf("checksum: run %s on the target for %s: %w%s -- pass -no-checksum to run without digest checks if the helper is not deployed there yet",
				cfg.BridgeHelperPath, dev, err, formatRemoteStderr(stderr))
		}

		respHeader, blocks, err := blockdigest.ReadResponse(strings.NewReader(stdout))
		if err != nil {
			return nil, fmt.Errorf("checksum: read the target's digests for %s: %w%s", dev, err, formatRemoteStderr(stderr))
		}
		if err := respHeader.Check(header); err != nil {
			return nil, fmt.Errorf("checksum: %s: %w", dev, err)
		}

		// The counterpart of nbdsync's "nbd digest complete", in the same
		// fields so the two can be read against each other.
		//
		// Without this only the SOURCE's hashing pass was timed, which made
		// the obvious question unanswerable: a digest verify runs both sides
		// at once (that is what took a real pair from 45s to 27s), so the
		// slower of the two IS the verify's cost -- and the log said what one
		// of them took and nothing about the other.
		//
		// Logged after the response is parsed and its header checked, so a
		// failed exchange cannot report a time for work that produced nothing
		// usable.
		//
		// `elapsed` is the ROUND TRIP, not just the hashing: it includes the
		// SSH command, the helper starting, and its NBD connect. Those are
		// milliseconds against a hashing pass measured in seconds, so the
		// comparison holds -- but a suspiciously slow target on a tiny delta
		// is more likely to be SSH than storage, and the field is named to
		// admit that rather than invite the wrong conclusion.
		//
		// `via` distinguishes the two callers without a parameter: a Unix
		// socket path is the pre-commit check, 127.0.0.1:<port> is the verify
		// pass. The pre-commit check had no completion timing at all before
		// this, since its source-side hashing happens inside the copy and
		// never had a line of its own.
		elapsed := time.Since(start)
		hashedBytes := blockdigest.TotalBytes(blocks)
		mibPerSec := 0.0
		if elapsed.Seconds() > 0 {
			mibPerSec = (float64(hashedBytes) / (1024.0 * 1024.0)) / elapsed.Seconds()
		}
		trace.Info("checksum: target digest complete", "disk", dev, "via", nbdAddr,
			"blocks", len(blocks), "bytes", hashedBytes, "algo", blockdigest.DefaultAlgo,
			"elapsed", elapsed.Round(time.Millisecond).String(),
			"mib_per_sec", fmt.Sprintf("%.2f", mibPerSec))
		return blocks, nil
	}

	// verifyWrittenDigests is the pre-commit integrity check: it compares
	// the digests the copy collected as it read the source against digests
	// the TARGET computes for itself, and returns an error if they differ.
	//
	// The asymmetry is what makes this affordable. The source digests were
	// free -- CopyExtentsTCP hashed bytes already sitting in its buffers, no
	// extra I/O. The target digests are computed on the target host by
	// vmsync-bridge-helper, so what crosses the network is one short line
	// per chunk rather than the chunk: about 41 KB for a 10 GiB disk, where
	// pulling the data back to hash it here would have roughly doubled a
	// full sync.
	//
	// Three outcomes, deliberately distinct, because they call for opposite
	// responses (the same distinction F3 drew for -verify):
	//
	//   - ErrFormatMismatch: vmsync and the helper are different versions,
	//     or the helper is not deployed. A deployment problem. It must never
	//     read as a corrupt replica, which is exactly what it would if the
	//     exchange were bare digests -- hence the header.
	//   - ErrPlanMismatch: the helper answered about different blocks than
	//     it was asked about. A bug or a truncated transfer, not evidence.
	//   - a non-empty mismatch list: the bytes on the target differ from the
	//     bytes sent. The only one that condemns the replica.
	verifyWrittenDigests := func(d disk.QcowDisk, imagePath string, incremental bool, sourceDigests []blockdigest.Block) (checkErr error) {
		// Fold this disk's conclusion into the run's. Anything that is not
		// a clean pass or a data mismatch means the check could not be
		// carried out -- a helper that would not run, version skew, a plan
		// disagreement -- which is a different fact from "the bytes differ"
		// and must not be reported as one.
		defer func() {
			outcome := metrics.CheckStatePassed
			switch {
			case checkErr == nil:
			case errors.Is(checkErr, errChecksumMismatch):
				outcome = metrics.CheckStateMismatch
			default:
				// Format skew, a plan disagreement, a helper that would not
				// run, an export that would not start: all "could not
				// check", none of them evidence about the data.
				outcome = metrics.CheckStateNotPerformed
			}
			metricsMu.Lock()
			checksumOutcome = mergeCheckState(checksumOutcome, outcome)
			if checkErr == nil {
				checksumBytes += blockdigest.TotalBytes(sourceDigests)
			}
			metricsMu.Unlock()
		}()

		if len(sourceDigests) == 0 {
			// Nothing was written, so there is nothing to check and no
			// reason to start an export. An incremental run that found no
			// dirty extents lands here routinely.
			trace.Info("checksum: nothing written, skipping the pre-commit check", "disk", d.TargetDev)
			return nil
		}

		// A UNIX SOCKET, not a TCP port, and that is the whole reason this
		// check costs no ports at all.
		//
		// This export exists solely to be read by vmsync-bridge-helper
		// running on this same host. It is never reached across the network,
		// so binding it to TCP would spend a port out of the run's
		// reservation -- growing every run's span by N whether or not the
		// check is even enabled -- and would additionally publish an export
		// full of guest data on the network for nobody's benefit. A socket
		// also sidesteps the release race that forced the verify export onto
		// its own block at +2N: sockets are named per disk and per domain, so
		// nothing can collide with a port that was just killed.
		//
		// Keyed by domain and device, like the pidfile, so two runs against
		// different VMs on one target host cannot collide.
		sockPath := path.Join(cfg.TargetRuntimeDir, fmt.Sprintf("vmsync-checksum-%s-%s.sock", cfg.TargetDomain, d.TargetDev))
		pidFile := path.Join(cfg.TargetRuntimeDir, fmt.Sprintf("vmsync-checksum-qemu-nbd-%s-%s.pid", cfg.TargetDomain, d.TargetDev))
		exportName := targetExportName(cfg.TargetDomain, d.TargetDev)

		// --cache=none is the point of re-exporting at all rather than
		// reading back through the still-open write export. Without it the
		// read is served from qemu's block-layer cache and the host page
		// cache, so it would confirm what qemu believes it wrote and prove
		// nothing about what reached storage -- and "corruption after the
		// write" is precisely the gap nothing else in vmsync covers.
		// O_DIRECT on a cold process is what makes the read come off the
		// device. Deliberately NOT set on the write export: paying O_DIRECT
		// on every byte copied, to benefit a check that reads back only the
		// delta, is the wrong trade.
		//
		// Stopping this export means killing the PID in its pidfile -- but
		// only after proving that PID is still OUR qemu-nbd. The socket path
		// carries the domain and the device, so an argv containing it
		// verbatim cannot belong to anything else; a PID the OS has since
		// recycled onto an unrelated process will not match and is left
		// alone. That check is what makes the command safe to replay, which
		// it has to be: the interrupt-cleanup path runs it after the inline
		// teardown already has, and it is now also run BEFORE the start.
		//
		// The files go afterwards either way. qemu-nbd unlinks its socket on
		// a clean exit but not on a kill -9, and a pidfile naming a process
		// that no longer exists is exactly what makes the next run's
		// reclaim a no-op.
		stopCmd := "p=$(cat " + util.ShQuote(pidFile) + " 2>/dev/null); " +
			"if [ -n \"$p\" ] && tr '\\0' '\\n' 2>/dev/null < \"/proc/$p/cmdline\" | grep -qxF " + util.ShQuote(sockPath) + "; then " +
			"kill -9 \"$p\" 2>/dev/null || true; " +
			"n=0; while kill -0 \"$p\" 2>/dev/null && [ \"$n\" -lt 20 ]; do n=$((n+1)); sleep 0.1; done; " +
			"fi; " +
			"rm -f " + util.ShQuote(pidFile) + " " + util.ShQuote(sockPath)

		// REGISTERED AND DEFERRED BEFORE THE START, not after.
		//
		// qemu-nbd --fork daemonizes, so the export can be running by the
		// time anything goes wrong with the ssh call that launched it -- a
		// dropped connection or a timeout returns an error while the daemon
		// is very much alive. Registering afterwards meant that export was
		// leaked with nothing, anywhere, knowing to stop it. It then held
		// this pidfile forever, and because the failure returns before
		// reaching the registration, EVERY later run leaked in the same
		// place and failed the same way: "Cannot lock pid file: Resource
		// temporarily unavailable", permanently, until somebody killed it by
		// hand on the target.
		//
		// Stopping an export that never started is harmless -- the pidfile
		// is absent, the guarded kill does nothing, and rm -f removes
		// nothing -- so there is no cost to arming it first.
		stopMu.Lock()
		targetStopCommands = append(targetStopCommands, stopCmd)
		stopMu.Unlock()
		defer func() {
			// context.Background(), never ctx: reportWorkerErr cancels ctx
			// before pushing an error, so on a failing run ctx is already
			// dead by the time this runs and the export would be left
			// holding the image open -- blocking the commit and, on a
			// -reinit, the rm of the disk file.
			if _, err := targetSSHClient.Run(context.Background(), stopCmd); err != nil {
				trace.Warning("checksum: could not stop the read-only checksum export", "disk", d.TargetDev, "error", err)
			}
		}()

		// Reclaim before starting -- and NOT via the pidfile, because the
		// pidfile is exactly what goes missing.
		//
		// Observed in the field: two qemu-nbd checksum exports for the same
		// disk, 27 minutes apart, both naming this same pidfile path, one
		// holding the base and one still holding an incremental run's
		// overlay. Two processes can only share one pidfile path if the file
		// was REMOVED while the first was still alive -- which is what the old
		// stop did whenever its `kill -9 $(cat pidfile)` found the file
		// missing or empty: the kill silently became a no-op, `|| true`
		// swallowed it, and `rm -f` then destroyed the only pointer to a
		// running process. A later run created a fresh pidfile and started
		// cleanly alongside it.
		//
		// So the reclaim sweeps by what cannot go missing: the socket path in
		// the process's own argv. It is keyed by domain and device, nothing
		// else on the host writes that name, and a leftover carrying it is
		// unambiguously vmsync's own abandoned export.
		//
		// /proc/<pid>/comm == qemu-nbd is checked FIRST, and it is what makes
		// the sweep safe rather than merely narrow: it excludes this very
		// pipeline. `grep -qxF <sockpath>` has that path in its own argv, so a
		// cmdline-only scan would match the grep and kill it mid-sweep.
		// Matching whole argv entries (-x) additionally means the enclosing
		// `sh -c '<the whole command>'` does not match, since its single
		// argument is the entire script rather than the bare path.
		//
		// Left running, these hold an unlinked image open: the overlay above
		// had been discarded, so its blocks were still charged to the
		// filesystem with no file to show for them.
		// It PRINTS what it kills, and that is not decoration.
		//
		// A reclaim that silently cleans up is a reclaim that hides the leak
		// it is compensating for: the bench would go green and an export
		// would keep being abandoned every run with nobody the wiser. The
		// image path is the useful part -- an orphan still holding
		// "<base>_<checkpoint>" is one whose overlay was already discarded,
		// so its blocks are charged to the filesystem with no file to show
		// for them, and that is a different and worse story than one holding
		// the base.
		reclaimCmd := "for d in /proc/[0-9]*; do " +
			"[ -r \"$d/comm\" ] || continue; " +
			"read -r c < \"$d/comm\" || continue; " +
			"[ \"$c\" = qemu-nbd ] || continue; " +
			"tr '\\0' '\\n' < \"$d/cmdline\" 2>/dev/null | grep -qxF " + util.ShQuote(sockPath) + " || continue; " +
			"img=$(tr '\\0' '\\n' < \"$d/cmdline\" 2>/dev/null | tail -1); " +
			"echo \"pid=${d#/proc/} image=$img\"; " +
			"kill -9 \"${d#/proc/}\" 2>/dev/null || true; " +
			"done; " +
			"rm -f " + util.ShQuote(pidFile) + " " + util.ShQuote(sockPath)

		// Run on its own rather than folded into the start, so its output can
		// be read. runTargetCommand discards stdout on success, and on
		// success is exactly when this has something to say.
		if reclaimed, err := targetSSHClient.Run(ctx, reclaimCmd); err != nil {
			// Not fatal: the start below will fail loudly and specifically
			// ("Cannot lock pid file") if a leftover really is in the way,
			// which is a better error than anything that could be reported
			// from here.
			trace.Warning("checksum: could not check the target for abandoned checksum exports before starting a new one",
				"disk", d.TargetDev, "error", err)
		} else if found := strings.TrimSpace(reclaimed); found != "" {
			trace.Warning("checksum: killed an ABANDONED checksum export left behind by an earlier run and took its place. The replication is unaffected, but an export leaking means an earlier run did not clean up after itself -- and one still holding a '_vmsync-cpt-' overlay is pinning a discarded file's blocks, so the space it occupies is not visible as a file",
				"disk", d.TargetDev, "reclaimed", strings.ReplaceAll(found, "\n", "; "))
		}

		startCmd := "qemu-nbd --fork --persistent --read-only --cache=none --format=qcow2 --socket " +
			util.ShQuote(sockPath) +
			" --export-name " +
			util.ShQuote(exportName) +
			" --pid-file " +
			util.ShQuote(pidFile) +
			" " +
			util.ShQuote(imagePath)
		// Budgeted, and alone among the export starts in being so: this
		// one is preceded by the argv-matched /proc reclaim just above and
		// backed by a stop command that matches on argv rather than on a
		// pidfile, so an abandoned start is found and killed by the next
		// attempt. The write and verify exports have neither yet.
		if err := runTargetCommandWithin(targetCommandMaxRuntime, startCmd, fmt.Sprintf("start read-only checksum export for %s", imagePath)); err != nil {
			return err
		}

		// Recorded in the same breath as the ports, because an operator
		// correlating this run against a host's sockets needs to know this one
		// occupies NO port: the check is a local read on the target, so it
		// speaks over a Unix socket and is structurally immune to the port
		// contention every other export is exposed to. Without the line its
		// absence from the port log reads as an omission.
		trace.Info("checksum: asking the target to hash what this run wrote",
			"disk", d.TargetDev, "image", imagePath, "socket", sockPath,
			"blocks", len(sourceDigests),
			"bytes", blockdigest.TotalBytes(sourceDigests), "algo", blockdigest.DefaultAlgo)
		targetBlocks, err := askTargetDigests(ctx, d.TargetDev, sockPath, exportName, sourceDigests)
		if err != nil {
			return err
		}

		mismatches, err := blockdigest.Compare(sourceDigests, targetBlocks)
		if err != nil {
			return fmt.Errorf("checksum: %s: %w", d.TargetDev, err)
		}
		if len(mismatches) > 0 {
			// What the operator can conclude differs by mode, so say which.
			// An incremental run's base is still intact and the overlay is
			// simply never committed. A full sync wrote the base directly,
			// so there is nothing to roll back -- the run fails, the replica
			// is not marked synced, and it needs another -reinit.
			remedy := "the replica's base image is untouched -- this run's overlay is removed instead of committed, so the replica still holds its last good contents"
			if !incremental {
				remedy = "this was a full sync writing the base directly, so there is no overlay to discard: the replica is NOT trustworthy and needs another -reinit"
			}
			trace.Error("checksum: the target's contents differ from what was sent",
				"disk", d.TargetDev, "image", imagePath,
				"detail", blockdigest.SummarizeMismatches(mismatches))
			return fmt.Errorf("checksum: %s: %w -- the bytes on the target do not match the bytes sent: %s (%s)",
				d.TargetDev, errChecksumMismatch, blockdigest.SummarizeMismatches(mismatches), remedy)
		}

		trace.Info("checksum: target contents match what was sent",
			"disk", d.TargetDev, "blocks", len(sourceDigests), "bytes", blockdigest.TotalBytes(sourceDigests))
		return nil
	}

	// recordDiskMetric appends one metrics.DiskMetric, exactly the
	// computation the per-disk deferred metrics block always did. Its own
	// closure rather than inline because it once had two callers: the
	// single-phase path and -verify's since-removed two-phase one. Kept
	// factored out -- it is the whole per-disk metric in one place, which is
	// where the source/target bridge attribution above wants to be read.
	recordDiskMetric := func(d disk.QcowDisk, diskSize, writtenBytes uint64, targetBridgeCounters *nbdbridge.ByteCounters, duration time.Duration) {
		if cfg.PrometheusTextfile == "" {
			return
		}
		// The TARGET leg only, deliberately rather than by omission.
		//
		// Adding sourceBridgeCounters here too would be wrong twice over.
		// The source bridge is created ONCE per run (one shared
		// libvirt backup export, one listener), so its counter is a run-wide
		// monotonic total -- adding it to every disk would make summing the
		// per-disk series multi-count it, once per disk. And a per-disk
		// delta cannot repair that either: both disk loops fan out one
		// goroutine per disk, so the windows overlap and each disk's delta
		// would absorb whatever the others pushed through the shared bridge
		// meanwhile.
		//
		// The target bridge has neither problem: it is created per disk
		// inside copyAndStage, so its counter measures exactly this disk.
		// The source leg is a run-level fact and is reported as one, on
		// RunMetric.
		compressedBytes := writtenBytes
		if targetBridgeCounters != nil {
			compressedBytes = targetBridgeCounters.SentSnapshot()
		}
		metricsMu.Lock()
		diskMetrics = append(diskMetrics, metrics.DiskMetric{
			SourceHost:                 nbdHost,
			TargetHost:                 targetNBDHost,
			VM:                         cfg.SourceDomain,
			Disk:                       d.TargetDev,
			DiskSizeBytes:              diskSize,
			TransferredBytes:           writtenBytes,
			CompressedTransferredBytes: compressedBytes,
			DurationSeconds:            duration.Seconds(),
		})
		metricsMu.Unlock()
	}

	// diskPhase1Result carries what runVerify needs from copyAndStage.
	//
	// A struct rather than closure capture because copyAndStage and runVerify
	// are separate closures: the two phases call one then the other and this
	// hands the result across. Passing the values explicitly is clearer than
	// widening what either closure captures, and it keeps the handover
	// readable if the two are ever driven from different goroutines again.
	type diskPhase1Result struct {
		diskStart  time.Time
		targetPath string
		diskSize   uint64
		// stagedDelta is true when this run created an image for this disk --
		// a fresh base on a full sync, or an overlay on an incremental.
		//
		// Which is the same thing as "the base is now the source's size".
		// Both are created at d.VirtualSize, and qemu-img commit grows a base
		// to its overlay's virtual size unconditionally (measured: an empty
		// 20G overlay over a 10G base leaves a 20G base). So after a run that
		// staged anything, the sizes MUST agree, and a size mismatch at
		// verify time is a real fault.
		//
		// False only on the one path that creates nothing: an incremental
		// with no dirty extents, which returns early without an overlay. The
		// base is then untouched, and if the operator has grown the source
		// since the last copy the sizes legitimately differ until the next
		// run with anything to copy. See where this is read in phase two.
		stagedDelta          bool
		writtenBytes         uint64
		targetBridgeCounters *nbdbridge.ByteCounters
	}

	// corruptReplicaForTest implements -test=corrupt-after-commit: it writes a
	// recognisable pattern over the start of the replica AFTER the copy has
	// been committed and confirmed, so the -verify that follows finds a real
	// difference against a source that really does differ from it.
	//
	// WHERE it writes is the whole design. Three placements were possible and
	// only this one does the job:
	//
	//   - Into the incremental's temporary overlay BEFORE the pre-commit digest
	//     check: that check catches it and aborts the run before the commit, so
	//     -verify never runs. A test of the digest check, not of verify.
	//   - Into the overlay after that check but before the commit: works, but
	//     the overlay exists ONLY on an incremental (see incrementalMode) --
	//     and the repair attempt this fault exists to drive is a FULL recopy,
	//     which has no overlay. The fault would silently stop firing at exactly
	//     the point it is needed.
	//   - Into the committed base, here. Uniform across full and incremental,
	//     independent of whether the digest check ran at all, and it models the
	//     one corruption class nothing upstream can see: storage that went bad
	//     after a write was confirmed.
	//
	// WHEN matters too, and less obviously. This runs inside a disk worker, so it
	// completes before wg.Wait() and therefore before
	// measureReplicaWrittenAt("post-copy") stamps replica_written_at. That
	// ordering is load-bearing: the write bumps the file's mtime, and if the
	// stamp were taken first, the NEXT run would refuse at the
	// out-of-band-modification guard instead of reaching its compare -- which
	// is a different refusal, at a different stage, and would be scored as
	// though the replica had been verified. contrib/bench/bench.sh's
	// tamper_target restores the mtime by hand for exactly this reason; in
	// process the ordering does it for free.
	//
	// After the restore point is taken, also deliberately: those copies stay
	// clean, which is both more realistic (rot happens after the snapshot) and
	// what makes them usable as the known-good candidates a faulty replica's
	// operator actually needs.
	// injectTestCorruption writes a recognisable pattern into a qcow2 on the
	// target, at a GUEST offset, and confirms it reached the device. Shared by
	// both corruption faults, which differ only in which image they hit and
	// when.
	//
	// qemu-io and not dd, and the difference is not stylistic: the replica is
	// always qcow2 (see the qemu-img create calls above), so a file-offset
	// write lands in the qcow2 HEADER or in whatever metadata happens to live
	// there, and the image stops opening at all. qemu-nbd would then fail to
	// export it, no comparison would run, and the outcome would be "could not
	// be performed" rather than the mismatch the fault exists to produce --
	// the opposite of the test. Reaching a given guest offset with dd would
	// mean parsing `qemu-img map` for its host offset first, and would still
	// have nowhere to write if that cluster were unallocated.
	injectTestCorruption := func(fault, what, imagePath string, off, length uint64) error {
		// Recognisable in a hexdump. An image region that already held nothing
		// but this byte would make the fault a no-op; that surfaces as a loud
		// test failure rather than a silent pass.
		const pattern = "0xa5"

		trace.Warning("-test="+fault+": deliberately corrupting "+what+". This run is EXPECTED to fail, and its result means nothing as a replication",
			"image", imagePath, "offset", off, "length", length, "pattern", pattern)

		// An explicit flush, not just the write. qemu-io's default cache mode
		// is writeback, so the write lands in the host page cache and reaches
		// the device whenever the kernel gets round to it -- while BOTH
		// read-back exports (the digest check's and runVerify's) deliberately
		// open with --cache=none and read through that cache to the device.
		// Without the flush, a fault sitting in dirty pages would be invisible
		// to the very check it exists to defeat, intermittently and depending
		// on host memory pressure. qemu-io does flush on close in practice; a
		// test whose whole value is determinism should not rest on "in
		// practice".
		writeCmd := fmt.Sprintf("qemu-io -f qcow2 -c %s -c flush %s",
			util.ShQuote(fmt.Sprintf("write -P %s %d %d", pattern, off, length)),
			util.ShQuote(imagePath))
		if err := runTargetCommand(writeCmd, fmt.Sprintf("injecting test corruption into %s", imagePath)); err != nil {
			return fmt.Errorf("-test=%s: %w -- the fault could not be injected, so this run would check an image nothing had corrupted and report a PASS that means nothing", fault, err)
		}
		// Read it back the way the check under test will: -t none, so this
		// confirms the pattern is on the DEVICE and not merely in the page
		// cache it just wrote through. A cached read-back would happily
		// confirm a fault the check then could not see.
		//
		// The read-back at all, because a qemu-io write that reports success
		// but lands elsewhere or gets swallowed would otherwise turn into "the
		// check missed a corruption" -- a false FAIL against vmsync for a
		// fault that was never applied. Same reasoning as tamper_target's.
		//
		// O_DIRECT needs an aligned request. Both call sites pass 4096 bytes
		// at an offset that is at least 4 KiB aligned; and if O_DIRECT did not
		// work on this target's filesystem, those read-back exports would
		// already be broken, so this depends on nothing new.
		readCmd := fmt.Sprintf("qemu-io -r -t none -f qcow2 -c %s %s",
			util.ShQuote(fmt.Sprintf("read -P %s %d %d", pattern, off, length)),
			util.ShQuote(imagePath))
		if err := runTargetCommand(readCmd, fmt.Sprintf("confirming test corruption reached the device in %s", imagePath)); err != nil {
			return fmt.Errorf("-test=%s: %w -- the injected pattern did not read back off the device, so the fault did not take and nothing below would be testing what it claims", fault, err)
		}
		return nil
	}

	// testCorruptLen is one 4 KiB sector, the smallest shape a real bad write
	// takes, and large enough for every check involved: both the pre-commit
	// digest check and -verify=fast/full digest in 1 MiB blocks, so a 4 KiB
	// difference changes the block's digest, and the byte comparators see it
	// directly.
	const testCorruptLen = 4096

	corruptReplicaForTest := func(d disk.QcowDisk, targetPath string) error {
		// Offset 0. Not arbitrary: in bounds for any disk vmsync can sync, and
		// the one region guaranteed to be ALLOCATED on a partitioned disk --
		// which matters because the compare skips ranges the source reports as
		// zero (see F11), so a fault written into a hole would be skipped and
		// read as "verify missed it".
		//
		// Unlike the pre-checksum fault, this one does NOT need to land in a
		// range this run wrote: -verify compares the whole image, not just
		// this run's delta.
		return injectTestCorruption(libvirtsync.TestFaultCorruptAfterCommit,
			"the replica AFTER the copy was committed and the digest check passed -- this replica's contents are now genuinely wrong, and this run's -verify is expected to fail",
			targetPath, 0, testCorruptLen)
	}

	// copyAndStage copies one disk and proves what it wrote, stopping short of
	// touching the base: on an incremental it leaves the delta in an overlay
	// for the barrier to commit, and it returns what runVerify and the
	// metrics need from that work.
	//
	// It deliberately does not commit -- see stagedOverlay and commitStaged
	// for why the commit belongs outside the per-disk worker.
	copyAndStage := func(d disk.QcowDisk) (res diskPhase1Result, err error) {
		res.diskStart = time.Now()

		trace.Info("reading disk via libvirt backup NBD tcp export", "disk", d.TargetDev, "export", mark.ExportName(d.TargetDev))

		// The SOURCE export gets a reachability probe too, which it never had.
		//
		// Both target-side probes existed in some form; this side had none at
		// all, so an unreachable source export surfaced from inside
		// ChangedExtentsTCP as whatever libnbd happened to say about a failed
		// connect, at a point that reads as "the extent query broke" rather
		// than "this host cannot reach the source". Same dial, same sentinel,
		// same exemption from the failure counter.
		//
		// The export NAME carries this run's mark and the disk, so this proves
		// not merely that something is listening but that THIS run's export of
		// THIS disk is being served, which is the same reason WaitForTCPExport
		// asks for a name rather than just dialling.
		if err := nbdsync.WaitForTCPExport(effectiveSourceHost, effectiveSourcePort, mark.ExportName(d.TargetDev), 10*time.Second); err != nil {
			return res, fmt.Errorf("source nbd export for %s is not reachable: %w", d.TargetDev, err)
		}

		var extents []nbdsync.Extent
		var dirty uint64
		extents, res.diskSize, dirty, err = nbdsync.ChangedExtentsTCP(ctx, effectiveSourceHost, effectiveSourcePort, mark.ExportName(d.TargetDev), bitmapForRead, incrementalMode)
		if err != nil {
			return res, err
		}

		// Computed unconditionally (not just on the dirty>0 path below): -verify
		// needs to compare the whole image even on a run with nothing to copy,
		// not just skip straight past it -- the point is catching drift
		// unrelated to this run's own delta.
		//
		// Avoid datarace in this goroutine by declaring targetPath as local var instead of a shared one
		targetPath := replicaPath(cfg, d)
		res.targetPath = targetPath

		// One expression decides both whether to skip and whether anything
		// was staged, so a future edit cannot change one without the other.
		skipCopy := dirty == 0 && incrementalMode
		res.stagedDelta = !skipCopy
		if skipCopy {
			// Only safe to skip entirely when a base already exists from an
			// earlier full sync -- for a full sync (parent == ""), this is
			// the only place the target file ever gets created at all. A
			// disk with zero allocated extents (a freshly attached, never
			// written-to data disk, or an unbooted template) would
			// otherwise be silently left without a target file entirely,
			// while the run still reports success.
			trace.Info("No changed extents selected, skipping copy", "disk", d.TargetDev, "elapsed", time.Since(res.diskStart).Round(time.Millisecond).String())
			return res, nil
		}

		createCmd := "qemu-img create -f qcow2 " + util.ShQuote(targetPath) + " -o cluster_size=" + fmt.Sprintf("%d", d.ClusterSize) + " " + fmt.Sprintf("%d", d.VirtualSize)
		var targetPathInc string
		if incrementalMode {
			targetPathInc = deltaFile(targetPath, bitmapForRead)
			trace.Info("Create temporary image", "disk", targetPathInc)
			createCmd = "qemu-img create -f qcow2 -F qcow2  -o cluster_size=" + fmt.Sprintf("%d", d.ClusterSize) + " " + util.ShQuote(targetPathInc) + " -b " + util.ShQuote(targetPath) + " " + fmt.Sprintf("%d", d.VirtualSize)
		}
		// The incremental overlay is this run's scratch space, and until it is
		// committed it is worth exactly nothing: every byte in it is also
		// still readable from the source. So remove it on any path out of
		// here that is NOT a successful commit -- a failed copy, a failed
		// export stop, a checksum mismatch, or a cancelled context.
		//
		// The commit itself does not happen here, so neither does the one
		// case exempt from this cleanup: a half-finished commit
		// leaves the base partly written, which makes the overlay the only
		// record of the delta rather than disposable scratch. That rule
		// lives in commitStaged, which is where the commit runs.
		//
		// What reaches this defer is only ever a disk that failed BEFORE the
		// base was touched, so the overlay really is worth nothing. A disk
		// that succeeds hands its overlay to the barrier instead, and the
		// barrier owns the deletion from then on.
		//
		// Registered BEFORE the create, not after, and that was the other
		// way round until the create was given a stall bound. The old
		// reasoning -- arm it after, because before the create there is
		// nothing to remove -- only held while the create could not be
		// interrupted. A create the helper signals part-way leaves a
		// partial qcow2 that nothing else will ever name, so the window
		// between starting the create and arming the cleanup is exactly
		// the window in which the file this defer exists to remove comes
		// into being. `rm -f` on a file that was never created is a no-op,
		// so arming early costs nothing.
		//
		// Before this existed, every failing incremental left a delta-sized
		// qcow2 behind on the target. Whether it was ever reclaimed came
		// down to whether the checkpoint chain had advanced: the name is
		// targetPath + "_" + bitmapForRead, so a retry against the same
		// parent checkpoint would recreate and overwrite it, but a retry
		// against a new one writes a different filename and orphans the old
		// file permanently. Persistent failures therefore accumulated them.
		//
		// context.Background(), never ctx: reportWorkerErr cancels ctx
		// before pushing an error, so on precisely the failing runs this
		// exists for, ctx is already dead by the time it runs.
		// Keyed on this function's own error now that the commit has moved
		// out of it, rather than on a commitAttempted flag.
		//
		// The two cases it distinguishes are unchanged in substance. A
		// failure here leaves the base untouched, so the overlay is worthless
		// and goes. A SUCCESS hands the overlay to the barrier below, which
		// owns it from that moment: it either commits it or discards it on
		// another disk's behalf, and either way this defer must not have
		// deleted the delta on the way out.
		if incrementalMode {
			defer func() {
				if err == nil {
					return
				}
				trace.Info("Removing uncommitted temporary image", "image", targetPathInc, "disk", d.TargetDev)
				if out, rmErr := targetSSHClient.Run(context.Background(), "rm -f "+util.ShQuote(targetPathInc)); rmErr != nil {
					trace.Warning("could not remove the uncommitted temporary image; it holds this run's delta and nothing else, so it is safe to delete by hand",
						"image", targetPathInc, "disk", d.TargetDev, "error", rmErr, "output", out)
				}
			}()
		}

		// Bounded by PROGRESS, not by a clock. Creating an overlay is
		// normally instant, but it is a write to the replica's storage and
		// so takes as long as that storage takes today -- a number this
		// side cannot know. The stall bound signals it only if it stops
		// doing anything at all, and the cleanup armed just above removes
		// whatever partial file that leaves.
		if err := runTargetCommandUntilStalled("", createCmd, fmt.Sprintf("create remote qcow2 %s", targetPathInc)); err != nil {
			return res, err
		}

		// Give the base image an owner qemu can actually open.
		//
		// Only the base, never the incremental overlay: the overlay exists
		// for the duration of this run, is written by qemu-nbd as the same
		// SSH user that created it, and is committed into the base and
		// deleted before the domain is ever started. The base is the file a
		// promoted domain boots from, and the only one whose ownership
		// outlives the run.
		//
		// Only on a FULL sync, too. An incremental leaves the base file in
		// place -- qemu-img commit writes into it without touching its
		// ownership -- so there is nothing to correct, and a chown there
		// would silently overrule ownership the storage layer or an
		// administrator had deliberately set.
		if !incrementalMode {
			if err := applyTargetDiskOwner(ctx, targetSSHClient, cfg, targetPath, replacedDiskOwners[targetPath]); err != nil {
				return res, err
			}
		}

		pidFile := path.Join(cfg.TargetRuntimeDir, fmt.Sprintf("vmsync-qemu-nbd-%s-%s.pid", cfg.TargetDomain, d.TargetDev))
		// --export-name so this export is addressable by identity rather
		// than only by port; see targetExportName.
		exportName := targetExportName(cfg.TargetDomain, d.TargetDev)
		if incrementalMode {
			targetPathInc = deltaFile(targetPath, bitmapForRead)
		}
		exportImage := targetPath
		if incrementalMode {
			exportImage = targetPathInc
		}
		// Built per attempt, because the port is now chosen by trying it. The
		// pidfile is deliberately NOT port-specific, so one stop command
		// serves every attempt and the successful one alike.
		buildStartExport := func(port int) string {
			cmd := "qemu-nbd --fork --persistent"
			if d.DiscardMode != "" {
				cmd = cmd + " --discard=" + d.DiscardMode
			}
			return cmd +
				" --format=qcow2 --bind " +
				util.ShQuote(cfg.TargetNBDBind) +
				" --port " +
				fmt.Sprintf("%d", port) +
				" --export-name " +
				util.ShQuote(exportName) +
				" --pid-file " +
				util.ShQuote(pidFile) +
				" " + util.ShQuote(exportImage)
		}
		// The same stop string the cleanup paths below register, needed here
		// too so a failed attempt cannot leave a qemu-nbd holding the image
		// open -- which would block the commit and, on a -reinit, the rm.
		// Proved before it signals: qemu-nbd is started with
		// --pid-file <pidFile>, and that path carries the domain and the
		// device, so a pid the OS recycled onto something else cannot match
		// both it and comm "qemu-nbd". The same pair of readings the checksum
		// export's stopCmd above and reclaimAbandonedExportCmd already take,
		// now from one builder instead of three spellings.
		killExportCmd := util.VerifiedKill{PidFile: pidFile, Comm: "qemu-nbd"}.Command()

		// Before the first attempt, never between them: an abandoned export
		// from an EARLIER run still holds this disk's image open and will
		// write this pidfile when its storage recovers. Run on its own so
		// its output can be read -- runTargetCommand discards stdout on
		// success, and on success is when this has something to say.
		if reclaimed, rerr := targetSSHClient.Run(ctx, reclaimAbandonedExportCmd(pidFile)); rerr != nil {
			trace.Warning("could not check the target for abandoned exports before starting a new one",
				"disk", d.TargetDev, "error", rerr)
		} else if found := strings.TrimSpace(reclaimed); found != "" {
			trace.Warning("killed an ABANDONED target export left behind by an earlier run and took its place. This run is unaffected, but an export outliving its run means one was never stopped -- and while it lived it held this disk's image open",
				"disk", d.TargetDev, "reclaimed", strings.ReplaceAll(found, "\n", "; "))
		}
		targetPort, err := bindOnFreePort(
			fmt.Sprintf("target qemu-nbd export for %s", targetPath),
			targetPortAlloc,
			func(port int) error {
				// Bounded by progress, and -watch-argv keyed on the
				// pidfile path rather than the export name: the verify
				// export later uses the SAME export name for the same
				// disk, and a pattern that matched both could signal an
				// export this call never started. The two pidfiles differ.
				//
				// qemu-nbd --fork calls setsid(), so the daemon is outside
				// the helper's process group and neither measured nor
				// signalled without this.
				return runTargetCommandUntilStalled(pidFile, buildStartExport(port),
					fmt.Sprintf("start target qemu-nbd for %s on port %d", targetPath, port))
			},
			func(port int) {
				// context.Background(), never ctx: a retry may be happening
				// while ctx is already being cancelled by a sibling disk's
				// failure, and this cleanup must still run.
				if out, cerr := targetSSHClient.Run(context.Background(), killExportCmd); cerr != nil {
					trace.Warning("could not clean up after a failed target export start", "disk", d.TargetDev, "port", port, "error", cerr, "output", out)
				}
			})
		if err != nil {
			return res, err
		}

		// || true baked in here (not just appended for the deferred/
		// signal-handler cleanup registration below) so the inline stop
		// call further down is equally tolerant -- kill -9 returning
		// non-zero for any reason (process already exited, a pidfile
		// race) must not abort copyAndStage right after a successful copy:
		// for incremental mode that would abandon the already-copied
		// delta sitting in the temp overlay, unmerged and uncleaned,
		// and report a fully successful transfer as a failure. Mirrors
		// stopVerifyCmd's own pattern in runVerify.
		//
		// The trailing rm -f matters beyond tidiness: this same command
		// string stays registered in targetStopCommands for the
		// interrupt-cleanup path even after the inline call below already
		// runs it normally, so it can be replayed a second time if a
		// signal lands later in this run. Without removing the pidfile,
		// that replay would `cat` the same now-stale file and could
		// SIGKILL whatever unrelated process the OS has since reused that
		// PID for -- kill -9 succeeds against any valid PID, recycled or
		// not, so || true can't catch or prevent that. Once the pidfile is
		// gone, a replay's $(cat ...) expands to nothing, kill -9 with no
		// PID argument targets nothing, and rm -f on an already-missing
		// file is a no-op -- the whole replay becomes harmless instead of
		// dangerous. Matches nbdbridge.BuildStopCommand's own identical
		// kill-then-remove pattern for the bridge helper's pidfile.
		// killExportCmd, built above the start so the retry loop could use it
		// too. One string, so the cleanup a failed attempt runs and the one
		// registered here cannot drift apart.
		stopCmd := killExportCmd
		stopMu.Lock()
		targetStopCommands = append(targetStopCommands, stopCmd)
		stopMu.Unlock()

		trace.Info("target nbd port in use", "side", "target", "kind", "nbd_export", "disk", d.TargetDev, "host", targetNBDHost, "port", targetPort)

		// Default to the direct, uncompressed path; overridden below when
		// --compress/--netbuffer are set (target SSH is always available).
		effectiveTargetHost := targetNBDHost
		effectiveTargetPort := targetPort
		if bridgeCfg.Enabled() {
			// From the allocator, like the export it fronts. targetPort+N
			// would assume the exports occupy a contiguous [T, T+N) so
			// their bridges can follow at [T+N, T+2N) -- which holds only
			// while a block is reserved, and each export binds its own port.
			var bridgeStopCmd string
			targetBridgePort, err := bindOnFreePort(
				fmt.Sprintf("target nbd bridge for %s", d.TargetDev),
				targetPortAlloc,
				func(port int) error {
					// On the TARGET, dialling what -target-nbd-bind placed.
					tgtBridgeCfg := bridgeCfg
					tgtBridgeCfg.ConnectHost = util.ConnectHostFromBindSameHost(cfg.TargetNBDBind)
					cmd, serr := nbdbridge.StartRemote(ctx, targetSSHClient, cfg.TargetDomain+"-"+d.TargetDev, port, targetPort, tgtBridgeCfg)
					if serr != nil {
						return serr
					}
					bridgeStopCmd = cmd
					return nil
				},
				func(port int) {
					// Nothing to do: StartRemote kills its own orphan on
					// failure (killOrphanedRemoteBridge), and its pidfile name
					// includes the bridge port, so one failed attempt cannot
					// interfere with the next one's.
				})
			if err != nil {
				return res, fmt.Errorf("start target nbd bridge for %s: %w", d.TargetDev, err)
			}
			stopMu.Lock()
			targetStopCommands = append(targetStopCommands, bridgeStopCmd)
			stopMu.Unlock()
			trace.Info("target nbd port in use", "side", "target", "kind", "bridge_remote", "disk", d.TargetDev, "host", targetNBDHost, "port", targetBridgePort)
			targetBridgeDialAddr := fmt.Sprintf("%s:%d", targetNBDHost, targetBridgePort)
			if cfg.UseSSH {
				targetBridgeDialAddr = fmt.Sprintf("127.0.0.1:%d", targetBridgePort)
			}
			localPort, counters, stopLocal, err := nbdbridge.StartLocal(ctx, targetSSHClient, targetBridgeDialAddr, bridgeCfg)
			if err != nil {
				return res, fmt.Errorf("start local nbd bridge relay for %s: %w", d.TargetDev, err)
			}
			defer stopLocal()
			effectiveTargetHost = "127.0.0.1"
			effectiveTargetPort = localPort
			res.targetBridgeCounters = counters
			trace.Info("target nbd port in use", "side", "target", "kind", "bridge_local", "disk", d.TargetDev, "host", "127.0.0.1", "port", localPort)
		}

		// Probed in EVERY mode, at the address this run will actually connect
		// to -- which is the fix for F9 and is not what either call site used
		// to do.
		//
		// This one was guarded behind `else`, so a bridged run got no
		// readiness check at all; runVerify's was unconditional against the
		// raw export, which with -use-ssh is an address this host cannot
		// reach, so it timed out on a perfectly healthy export. Both were
		// versions of the same mistake: probing a fixed address rather than
		// the one in use.
		//
		// effectiveTargetHost/Port is 127.0.0.1:<local bridge port> when
		// bridging and the target host otherwise, so the probe always speaks
		// plain NBD (the bridge's remote end speaks the compressed protocol
		// and would reject a plain handshake) and always tests the real path.
		// Through a bridge that means the handshake transits the whole chain,
		// which proves more than probing the export directly ever did: the
		// local helper, the link, the remote helper and the export behind it.
		//
		// A dial rather than asking the target host whether the port is
		// listening. The dial is the only one of the two that proves
		// REACHABILITY -- a firewall between the hosts, or a bind address that
		// does not cover this route, leaves the port listening and the copy
		// still unable to start.
		if err := nbdsync.WaitForTCPExport(effectiveTargetHost, effectiveTargetPort, exportName, 10*time.Second); err != nil {
			return res, fmt.Errorf("target nbd export for %s is not reachable: %w", d.TargetDev, err)
		}

		trace.Info("copy extents to remote target", "extents", len(extents), "path", targetPath, "disk_size", res.diskSize)
		var sourceDigests []blockdigest.Block
		res.writtenBytes, sourceDigests, err = nbdsync.CopyExtentsTCP(ctx, effectiveSourceHost, effectiveSourcePort, mark.ExportName(d.TargetDev), effectiveTargetHost, effectiveTargetPort, exportName, extents, cfg.IODepth, checksumEnabled)
		if err != nil {
			return res, err
		}

		// -test=die-writing-base, injected in exactly the window CI-02
		// happens in: this run's `mv` has displaced the good replica, a new
		// base has been created and has taken real bytes, the write export is
		// still open, and NOTHING has been digest-checked, committed or
		// recorded. The target domain's own metadata still describes the
		// replica that was renamed aside, so every evidence check -promote
		// makes reads healthy -- which is why an interrupted rebuild would
		// be promotable. See libvirtsync.TestFaultDieWritingBase for why
		// exiting earlier, right after the rename, would be a test that
		// passes without testing anything.
		//
		// os.Exit, so no defer runs: not the export stop, not the overlay
		// cleanup, not the outcome record, not the metadata write. That is
		// the point rather than a shortcut -- a SIGKILL, a power cut and
		// vmsync's own SIGTERM handler all leave exactly this behind, and a
		// fault that unwound tidily would be testing the recovery path
		// instead of the one there is no recovery from.
		//
		// Guarded on !incrementalMode as well as by the preflight refusal
		// above, because an incremental's copy goes into a disposable overlay
		// and killing the run there would leave a replica nothing is wrong
		// with. Guarded on written bytes too: a disk whose extents are
		// entirely unallocated has created a base and copied nothing into it,
		// and dying on THAT disk would reach the state where the other disks
		// are still missing -- which -promote already refuses on for an
		// entirely different reason. Passing over it lets a disk with a real
		// delta fire instead; if no disk on the domain has one the run simply
		// completes, and the harness's own "this run must have died" check is
		// what catches it.
		if cfg.TestFault == libvirtsync.TestFaultDieWritingBase && !incrementalMode && res.writtenBytes > 0 {
			trace.Warning("-test="+libvirtsync.TestFaultDieWritingBase+": killing this process NOW, with a new base written and nothing recorded. The replica on the target is half-written while its metadata still describes the copy this run replaced -- the interrupted-rebuild state replica_incomplete exists to refuse. This run is EXPECTED to die and means nothing as a replication",
				"disk", d.TargetDev, "path", targetPath, "written_bytes", res.writtenBytes)
			os.Exit(137)
		}

		if res.targetBridgeCounters != nil {
			logicalBytes := nbdbridge.SumLogicalDirtyBytes(extents)
			trace.Info("target nbd bridge compression", "disk", d.TargetDev, "savings", nbdbridge.FormatSavings(logicalBytes, res.targetBridgeCounters.SentSnapshot()))
		}
		if sourceBridgeCounters != nil {
			// ReceivedSnapshot, not Sent: on the source side the payload
			// arrives INBOUND (the disk data being read), while Sent carries
			// the NBD request stream. Comparing dirty bytes against Sent
			// would divide a disk's worth of data by a few MiB of requests
			// and report a compression ratio near 100%.
			//
			// Still logged per disk although the counter is run-wide and the
			// disks run concurrently, so on a multi-disk run this line is a
			// running total rather than this disk's share. That is tolerable
			// for a log line and is why the same number is NOT what the
			// per-disk metric reports; see recordDiskMetric.
			logicalBytes := nbdbridge.SumLogicalDirtyBytes(extents)
			trace.Info("source nbd bridge compression (run-wide, all disks)", "disk", d.TargetDev,
				"savings", nbdbridge.FormatSavings(logicalBytes, sourceBridgeCounters.ReceivedSnapshot()))
		}

		trace.Info("Stopping remote daemon", "device", d.TargetDev)
		if err := runTargetCommand(stopCmd, fmt.Sprintf("stop qemu-nbd for %s", targetPath)); err != nil {
			return res, err
		}

		// The pre-commit integrity check. Placed here, after the write
		// export is stopped and before the commit, because that is the one
		// window where both halves of what it needs are true: the bytes are
		// on the target's storage, and in incremental mode the replica's
		// BASE is still untouched -- so a mismatch costs an overlay rather
		// than a replica.
		//
		// The image checked is the overlay on an incremental run and the
		// base itself on a full one. A full sync has no overlay to discard,
		// so a mismatch there cannot be undone; the run still fails loudly,
		// which is the whole value -- the alternative is not knowing.
		if checksumEnabled {
			checkPath := targetPath
			if incrementalMode {
				checkPath = targetPathInc
			}
			// -test=corrupt-before-checksum, injected in exactly this window:
			// the write export is stopped, the bytes are on the target's
			// storage, and the digest check has not read them back yet. What
			// follows is expected to CATCH it.
			//
			// The offset comes from the digest plan rather than being fixed,
			// and that is the difference between a test and a no-op. The check
			// hashes only the ranges this run WROTE, so a fixed offset would
			// fall outside the plan on any small incremental: the corruption
			// would sail through unhashed, get committed, and the sub-test
			// would record a pass for a check that never looked at it. Taking
			// the first planned block's own offset guarantees the check reads
			// the bytes being corrupted.
			if cfg.TestFault == libvirtsync.TestFaultCorruptBeforeChecksum {
				if len(sourceDigests) == 0 {
					return res, fmt.Errorf("-test=%s: this run wrote nothing, so there is no hashed range to corrupt and the digest check would have nothing to catch -- dirty the guest, or use -reinit, so the run has a real delta",
						libvirtsync.TestFaultCorruptBeforeChecksum)
				}
				// A window that is BOTH inside a hashed range and aligned, so
				// the O_DIRECT read-back cannot fail on alignment and be
				// misread as "the write did not take". Plan offsets come from
				// qemu's block-status granularity and are cluster-aligned in
				// practice, but a 512-byte-cluster qcow2 can produce offsets
				// that are not, and this is not worth guessing about.
				corruptOff, corruptLen := sourceDigests[0].Offset, sourceDigests[0].Length
				for _, b := range sourceDigests {
					aligned := (b.Offset + testCorruptLen - 1) / testCorruptLen * testCorruptLen
					if aligned+testCorruptLen <= b.Offset+b.Length {
						corruptOff, corruptLen = aligned, testCorruptLen
						break
					}
				}
				// The fallback -- the whole of the first block -- keeps the
				// guarantee that matters (the corruption is inside a range the
				// check hashes) and gives up only the alignment, which is the
				// right way round: a misaligned read-back fails loudly, while
				// corrupting outside the plan would pass silently.
				what := "the fleecing overlay before the pre-commit digest check reads it back"
				if !incrementalMode {
					what = "the freshly written base before the pre-commit digest check reads it back (a full sync has no overlay)"
				}
				if err := injectTestCorruption(libvirtsync.TestFaultCorruptBeforeChecksum,
					what, checkPath, corruptOff, corruptLen); err != nil {
					return res, err
				}
			}
			if err := verifyWrittenDigests(d, checkPath, incrementalMode, sourceDigests); err != nil {
				return res, err
			}
		}

		// -test=fail-last-disk: refuse the last disk to become ready, with
		// everything about it correct. See TestFaultFailLastDisk and
		// lastToStage -- "last" is the last ARRIVAL, not the last entry in the
		// disk list, because the disks copy concurrently and the two are not
		// the same disk.
		//
		// lastToStage() has a side effect, so it is reached only when this
		// fault is the active one. Nothing else may make the arrival count
		// move.
		if cfg.TestFault == libvirtsync.TestFaultFailLastDisk && lastToStage() {
			trace.Warning("-test="+libvirtsync.TestFaultFailLastDisk+": failing this disk deliberately, after its copy and digest check both passed and after EVERY other disk has staged its delta. This run is EXPECTED to fail, and no disk should commit",
				"disk", d.TargetDev, "disks_already_staged", len(qcowDisks)-1)
			return res, fmt.Errorf("-test=%s: deliberate failure of disk %s, the last of %d to become ready", libvirtsync.TestFaultFailLastDisk, d.TargetDev, len(qcowDisks))
		}

		// Staged, not committed. The commit happens at the barrier below,
		// once EVERY disk has got this far -- see stagedOverlay.
		//
		// Nothing has touched the base at this point: the copy landed in the
		// overlay and the digest check read it back through that overlay, so
		// this disk is fully proven and fully reversible at the same time.
		// That is exactly the state worth holding until its siblings reach
		// it.
		if incrementalMode {
			stage(stagedOverlay{dev: d.TargetDev, base: targetPath, overlay: targetPathInc})
		}

		return res, nil
	}

	// runVerify compares one disk, in whichever mode -verify named.
	//
	// It opens a READ-ONLY export on the target's committed base and reads
	// the source through the primary backup job's export -- still open, and
	// frozen at the instant the copy read from. Both sides are therefore the
	// same point in time and must be byte-identical; the mode chooses only
	// how the comparison is performed and how a difference is reported. See
	// the verifyMode constants.
	runVerify := func(d disk.QcowDisk, res diskPhase1Result) (err error) {
		metricsMu.Lock()
		verificationAttempted = true
		metricsMu.Unlock()

		// The conclusion, folded across disks. isVerifyMismatch is the same
		// predicate F3 uses to decide what counts toward failure_count, so
		// the metric and the failure accounting can never disagree about
		// which kind of failure this was.
		defer func() {
			outcome := metrics.CheckStatePassed
			switch {
			case err == nil:
			case isVerifyMismatch(err):
				outcome = metrics.CheckStateMismatch
			default:
				outcome = metrics.CheckStateNotPerformed
			}
			metricsMu.Lock()
			verificationOutcome = mergeCheckState(verificationOutcome, outcome)
			metricsMu.Unlock()
		}()

		targetPath := res.targetPath

		// A port of its own from the allocator, which is what "distinct"
		// means here. It must not collide with the write or bridge ranges
		// whatever is enabled, and must not reuse the write export's port --
		// which has just been killed and may not have been released yet.
		// The allocator gives both properties: it never hands out a port
		// twice within a run, and a port another process still holds simply
		// fails to bind and is skipped.
		verifyPidFile := path.Join(cfg.TargetRuntimeDir, fmt.Sprintf("vmsync-verify-qemu-nbd-%s-%s.pid", cfg.TargetDomain, d.TargetDev))
		verifyExportName := targetExportName(cfg.TargetDomain, d.TargetDev)
		// Same rm -f-after-kill reasoning as stopCmd in copyAndStage above:
		// this string is also replayable from the interrupt-cleanup path
		// after the inline call further down already runs it normally, and
		// without removing the pidfile that replay could SIGKILL whatever
		// unrelated process the OS has since reused the old PID for.
		//
		// Built before the start rather than after, so the bind retry below
		// can clean up a failed attempt with the same string.
		stopVerifyCmd := util.VerifiedKill{PidFile: verifyPidFile, Comm: "qemu-nbd"}.Command()

		// Same reclaim as the write export's, for the same reason: a verify
		// export abandoned by an earlier run holds the replica open and
		// will claim this pidfile the moment its storage recovers.
		if reclaimed, rerr := targetSSHClient.Run(ctx, reclaimAbandonedExportCmd(verifyPidFile)); rerr != nil {
			trace.Warning("could not check the target for abandoned verify exports before starting a new one",
				"disk", d.TargetDev, "error", rerr)
		} else if found := strings.TrimSpace(reclaimed); found != "" {
			trace.Warning("killed an ABANDONED verify export left behind by an earlier run and took its place",
				"disk", d.TargetDev, "reclaimed", strings.ReplaceAll(found, "\n", "; "))
		}
		// --cache=none (O_DIRECT) for the same reason the pre-commit checksum
		// export sets it: without it this read is served from the host page
		// cache, which still holds the pages the sync just wrote. That would
		// make -verify confirm what qemu believes it wrote rather than what
		// is actually stored -- so a replica whose on-disk bytes had rotted
		// since the write would pass. A fresh qemu-nbd process has a cold
		// internal cache but the page cache is shared, so bypassing it is
		// the only way the bytes come off the device.
		buildStartVerify := func(port int) string {
			return "qemu-nbd --fork --persistent --read-only --cache=none --format=qcow2 --bind " +
				util.ShQuote(cfg.TargetNBDBind) +
				" --port " +
				fmt.Sprintf("%d", port) +
				" --export-name " +
				util.ShQuote(verifyExportName) +
				" --pid-file " +
				util.ShQuote(verifyPidFile) +
				" " +
				util.ShQuote(targetPath)
		}
		// This is the export the whole bind-instead-of-reserve change is for.
		// Every other port is taken during setup, seconds after the layout
		// would have been decided; this one is taken once the copy has
		// finished, so under the old scheme its reserved port sat unbound for
		// the entire run -- long enough for another run to probe, see it free,
		// and take it.
		verifyPort, err := bindOnFreePort(
			fmt.Sprintf("read-only verify export for %s", targetPath),
			targetPortAlloc,
			func(port int) error {
				// As for the write export: progress-bounded, and watched
				// by its own pidfile path because the daemon setsid()s out
				// of the helper's process group.
				return runTargetCommandUntilStalled(verifyPidFile, buildStartVerify(port),
					fmt.Sprintf("start read-only verify export for %s on port %d", targetPath, port))
			},
			func(port int) {
				if out, cerr := targetSSHClient.Run(context.Background(), stopVerifyCmd); cerr != nil {
					trace.Warning("could not clean up after a failed verify export start", "disk", d.TargetDev, "port", port, "error", cerr, "output", out)
				}
			})
		if err != nil {
			return err
		}
		stopMu.Lock()
		targetStopCommands = append(targetStopCommands, stopVerifyCmd)
		stopMu.Unlock()

		// Logged like every other port this run occupies, and it was the one
		// omission: the verify BRIDGE had a line, the export it fronts did
		// not. That made the least traceable port the one most worth tracing.
		// Every other port is bound during setup, within seconds of the
		// layout being decided; this one is bound after the copy finishes, so
		// it sits unclaimed for the whole run and is the likeliest to have
		// been taken by something else in the meantime.
		//
		// After WaitForTCPExport rather than after the start command, so the
		// line means "this port is serving" rather than "this port was asked
		// for".
		trace.Info("target nbd port in use", "side", "target", "kind", "verify_export",
			"disk", d.TargetDev, "host", targetNBDHost, "port", verifyPort, "export", verifyExportName)

		// Default to the direct, unbridged path against the read-only
		// export itself; overridden below when --compress/--netbuffer
		// are set, so a full-image verify compare -- which reads the
		// *entire* disk, not just the changed extents the regular copy
		// does -- gets the same throughput help over a slow/high-latency
		// link, instead of always being forced onto a raw, unbuffered
		// connection regardless of what the rest of the sync uses.
		verifyTargetHost := targetNBDHost
		verifyTargetPort := verifyPort
		var stopVerifyBridgeCmd string
		if bridgeCfg.Enabled() {
			// From the allocator, like everything else on this side. This was
			// a fourth contiguous block at [T+3N, +4N), chosen so it could not
			// collide with the other three whatever combination of
			// -compress/-netbuffer/-verify was active -- an arithmetic
			// guarantee that only held while a block was reserved.
			verifyBridgePort, err := bindOnFreePort(
				fmt.Sprintf("verify nbd bridge for %s", d.TargetDev),
				targetPortAlloc,
				func(port int) error {
					// The verify export, on the TARGET, same bind.
					verBridgeCfg := bridgeCfg
					verBridgeCfg.ConnectHost = util.ConnectHostFromBindSameHost(cfg.TargetNBDBind)
					cmd, serr := nbdbridge.StartRemote(ctx, targetSSHClient, "verify-"+cfg.TargetDomain+"-"+d.TargetDev, port, verifyPort, verBridgeCfg)
					if serr != nil {
						return serr
					}
					stopVerifyBridgeCmd = cmd
					return nil
				},
				func(port int) {
					// StartRemote cleans up its own orphan; see the copy
					// bridge's identical note in copyAndStage.
				})
			if err != nil {
				return fmt.Errorf("start verify nbd bridge for %s: %w", d.TargetDev, err)
			}
			stopMu.Lock()
			targetStopCommands = append(targetStopCommands, stopVerifyBridgeCmd)
			stopMu.Unlock()
			trace.Info("target nbd port in use", "side", "target", "kind", "verify_bridge_remote", "disk", d.TargetDev, "host", targetNBDHost, "port", verifyBridgePort)
			verifyBridgeDialAddr := fmt.Sprintf("%s:%d", targetNBDHost, verifyBridgePort)
			if cfg.UseSSH {
				verifyBridgeDialAddr = fmt.Sprintf("127.0.0.1:%d", verifyBridgePort)
			}
			localPort, _, stopLocal, err := nbdbridge.StartLocal(ctx, targetSSHClient, verifyBridgeDialAddr, bridgeCfg)
			if err != nil {
				return fmt.Errorf("start local verify nbd bridge relay for %s: %w", d.TargetDev, err)
			}
			defer stopLocal()
			verifyTargetHost = "127.0.0.1"
			verifyTargetPort = localPort
			trace.Info("target nbd port in use", "side", "target", "kind", "verify_bridge_local", "disk", d.TargetDev, "host", "127.0.0.1", "port", localPort)
		}

		// Probed HERE, after the bridge is up, rather than before it.
		//
		// That ordering is what F9 is about on this side. Probing
		// immediately after the export starts, against targetNBDHost:
		// verifyPort, uses an address that with -compress/-netbuffer plus
		// -use-ssh this host cannot reach at all, since the whole point of
		// -use-ssh is that only the SSH connection crosses between hosts: it
		// times out for ten seconds and fails the verify while the export is
		// healthy and reachable through the bridge not yet built.
		//
		// verifyTargetHost/Port is whatever the compare will really use,
		// so the probe follows the same path and speaks the same plain NBD.
		if err := nbdsync.WaitForTCPExport(verifyTargetHost, verifyTargetPort, verifyExportName, 10*time.Second); err != nil {
			return fmt.Errorf("verify: the read-only export for %s is not reachable: %w", d.TargetDev, err)
		}

		// The source side is read through its own already-open libvirt
		// backup NBD export (the same effectiveSourceHost/Port used for
		// the real copy above -- already itself routed through a bridge
		// when applicable), not d.RootSource as a local file --
		// d.RootSource is only a real local path when vmsync itself
		// runs on the source host, which isn't guaranteed (-source-uri
		// can be qemu+ssh://, with vmsync running on a separate
		// orchestrator host). Using the export instead means this needs
		// no assumption about which host any file actually lives on,
		// only the same source/target network reachability the disk
		// copy itself already requires. True for all three modes: each reads
		// this same still-open primary export.
		sourceNBDURL := fmt.Sprintf("nbd://%s:%d/%s", effectiveSourceHost, effectiveSourcePort, mark.ExportName(d.TargetDev))
		// The export NAME belongs in this URL, and leaving it out broke
		// -verify=qemu-img outright.
		//
		// The read-only verify export is started with --export-name (see
		// startVerifyCmd), so a client asking for the default, unnamed export
		// is refused by the NBD handshake. qemu-img compare then exits 2 --
		// "could not open image" -- in a couple of seconds, having compared
		// nothing.
		//
		// Every other comparator here takes verifyExportName as a parameter;
		// this is the only one that formats its own URL, which is exactly why
		// naming the exports (F10) missed it. What kept it hidden is that
		// vmsync_verification_state mirrors the run state rather than saying
		// WHY a verify run failed, so bench's tamper tests read "the run
		// failed" as "a mismatch was found" and scored a comparator that
		// could not connect as a pass. Only the clean-oracle sub-test, which
		// is the one that expects a CLEAN result, could catch it.
		nbdURL := fmt.Sprintf("nbd://%s:%d/%s", verifyTargetHost, verifyTargetPort, verifyExportName)

		// Every mode compares the target against the SAME source export the
		// copy read from -- the primary backup job, still running. That job
		// is a frozen point-in-time view, so both sides are source@T0 and
		// the two must be byte-identical. There is no drift to excuse and no
		// dirty-bitmap reconciliation anywhere in this function.
		//
		// Stopping the primary job and starting a SECOND one to read from
		// would compare source@T2 against target@T0, leaving the difference
		// to be excused with a bitmap. Every guest write during the copy
		// then shows up as a mismatch, on a busy guest a near-100%
		// false-positive rate, and such exoneration logic only papers over
		// the wrong comparison; with one job there is no need for it at all.
		//
		// Reading the frozen export is also why no verify mode needs to
		// suspend the source: see verifySuspends above, whose stated reason
		// (a running domain's disk is not static) is about the domain, while
		// every mode here reads the export rather than the domain's disk.
		trace.Info("verify: comparing source and target images", "disk", d.TargetDev,
			"source", sourceNBDURL, "target", targetPath, "mode", cfg.Verify)
		var compareErr error
		// Hoisted above the switch so the verdict below can report what the
		// pass cost. Only the digest comparator fills it in: the byte
		// comparators do their own planning internally and have no reason to
		// hand it back, so TotalBytes stays zero there and the verdict line
		// simply does not claim figures it does not have.
		var planStats nbdsync.PlanStats
		switch {
		case checksumEnabled && (verifyFull || verifyFast):
			// The digest path. vmsync hashes the source; the helper hashes
			// the same ranges on the target host; only digests cross the
			// wire. What that removes is the dominant cost of a verify: on
			// the common topology (vmsync on the source, so that read is
			// local) a byte compare's whole expense is pulling the target's
			// image over the network, and this replaces it with a few bytes
			// per megabyte.
			//
			// -verify=qemu-img is deliberately excluded. It is the
			// independent oracle -- a separate implementation reading every
			// byte -- and re-expressing it through vmsync's own digest code
			// would make it agree with vmsync by construction, which is
			// precisely the property that makes it worth having.
			//
			// fast and full converge here: the helper computes every digest
			// in one pass, so fast loses its stop-at-first-difference
			// early-out. That costs nothing on a healthy replica (there is
			// no difference to stop at, so it read everything anyway) and
			// only makes an already-failing verify slower. The two still
			// differ in what they report.
			// The plan first, on its own, because it is metadata only and
			// both sides need it before either can start. Settling it up
			// front is what lets the two hashing passes run AT THE SAME
			// TIME: a digest verify then costs max(source, target) instead
			// of their sum, which is what the byte comparator it replaces
			// always did by reading both sides in one pipeline.
			plan, st, perr := nbdsync.CompareChunkPlanTCP(ctx, effectiveSourceHost, effectiveSourcePort, mark.ExportName(d.TargetDev), verifyTargetHost, verifyTargetPort, verifyExportName)
			planStats = st
			// Recorded even when the plan failed, so a verify that could not
			// be planned reports zeros rather than silently inheriting the
			// previous run's numbers through a stale textfile.
			metricsMu.Lock()
			verifyPlanStats[d.TargetDev] = planStats
			metricsMu.Unlock()
			switch {
			case perr != nil:
				compareErr = fmt.Errorf("planning the comparison failed: %w", perr)
			case len(plan) == 0:
				// Every range read as zeros on both sides, so there is
				// nothing left that could differ. Not a skipped check: the
				// allocation maps already answered it.
				trace.Info("verify: nothing to hash -- every range reads as zeros on both sides", "disk", d.TargetDev)
			default:
				trace.Info("verify: hashing both sides in parallel",
					"disk", d.TargetDev, "blocks", len(plan),
					"bytes", blockdigest.TotalBytes(plan), "algo", blockdigest.DefaultAlgo)

				// Both passes touch only their own side -- vmsync reads the
				// source export, the helper reads the target's -- so they
				// cannot contend for the single client slot qemu-nbd allows
				// by default. CompareChunkPlanTCP's own target connection is
				// already closed by the time it returns, which is what makes
				// that true.
				var (
					wg            sync.WaitGroup
					sourceDigests []blockdigest.Block
					targetBlocks  []blockdigest.Block
					sourceErr     error
					targetErr     error
				)
				// One cancellation domain for the two legs, because they
				// exist only to feed one comparison: when either side can no
				// longer produce its half, the other is working for nothing
				// and wg.Wait() below is holding the run until it finishes
				// anyway. Without this, a target that stalls costs the bound
				// PLUS whatever a healthy source pass still had left, which
				// on a terabyte is most of an hour.
				hashCtx, abandonHash := context.WithCancel(ctx)
				defer abandonHash()
				wg.Add(2)
				go func() {
					defer wg.Done()
					sourceDigests, sourceErr = nbdsync.HashRangesTCP(hashCtx, effectiveSourceHost, effectiveSourcePort, mark.ExportName(d.TargetDev), plan, cfg.IODepth)
				}()
				go func() {
					defer wg.Done()
					// The EXISTING verify export at verifyPort -- the block
					// at +2N that -verify already reserves. The digest path
					// adds no port of its own: vmsync needs that export on
					// TCP anyway (it read base:allocation through it above,
					// possibly bridged from another host), and the helper
					// reaches the same export from the target's own side.
					//
					// NOT HARDCODED LOOPBACK, which is what this was.
					// qemu-nbd is started with --bind cfg.TargetNBDBind, so
					// an operator narrowing that to one interface leaves
					// nothing listening on 127.0.0.1 -- and the helper's
					// connection is then refused on every run. vmsync's own
					// leg of the same comparison already derives its
					// address from the bind (verifyTargetHost above), so
					// this was the one address in the digest path that did
					// not, and a verify is exactly half useless if only one
					// side can read.
					//
					// The port is still verifyPort even under a bridge: the
					// helper dials the target's qemu-nbd directly, not
					// vmsync's local bridge endpoint.
					helperDialAddr := net.JoinHostPort(util.ConnectHostFromBindSameHost(cfg.TargetNBDBind), strconv.Itoa(verifyPort))
					targetBlocks, targetErr = askTargetDigests(hashCtx, d.TargetDev, helperDialAddr, verifyExportName, plan)
					if targetErr != nil {
						// Safe to cut the source leg short: HashRangesTCP's
						// ctx case breaks to its drain rather than returning
						// from inside the loop, so buffers handed to
						// AioPread stay valid until libnbd is done with
						// them (pkg/nbdsync/nbd.go, "every exit path has to
						// reach the drain below").
						abandonHash()
					}
				}()
				wg.Wait()

				// Source error first, deliberately. If the source read
				// failed there is nothing to compare against, and reporting
				// the target's error instead would point at the replica for
				// a problem on the other side.
				//
				// Unless the source error IS the cancellation above: then it
				// is a consequence of the target's failure and naming it
				// first would send an operator to the healthy side.
				switch {
				case sourceErr != nil && !errors.Is(sourceErr, context.Canceled):
					compareErr = fmt.Errorf("hashing the source failed: %w", sourceErr)
				case targetErr != nil:
					// A format or plan problem, a stalled target, or a
					// helper that would not run. NOT wrapped in
					// ErrImagesDiffer: the comparison could not be
					// performed, which is a broken sync rather than a
					// finding about the data, and isVerifyMismatch must not
					// exempt it from failure_count.
					compareErr = targetErr
				case sourceErr != nil:
					compareErr = fmt.Errorf("hashing the source failed: %w", sourceErr)
				}
				if compareErr != nil {
					break
				}
				mismatches, cerr := blockdigest.Compare(sourceDigests, targetBlocks)
				switch {
				case cerr != nil:
					compareErr = cerr
				case len(mismatches) > 0:
					var diffBytes uint64
					for _, m := range mismatches {
						diffBytes += m.Length
					}
					if verifyFull {
						// full's remit is HOW broken, so name every block.
						for _, m := range mismatches {
							trace.Error("verify: block differs", "disk", d.TargetDev,
								"offset", m.Offset, "length", m.Length,
								"source_digest", fmt.Sprintf("%#x", m.Want),
								"target_digest", fmt.Sprintf("%#x", m.Got))
						}
					}
					// Wrapped with the same sentinel the byte comparators
					// use, so isVerifyMismatch treats all of them alike:
					// this is a finding about the data, not a failure to
					// look at it.
					compareErr = fmt.Errorf("%w: %d block(s) totalling %d bytes differ from the source snapshot this replica was copied from (%s) -- both sides are the same point in time, so this is a real difference and not concurrent guest activity",
						nbdsync.ErrImagesDiffer, len(mismatches), diffBytes, blockdigest.SummarizeMismatches(mismatches))
				}
			}
		case verifyFull:
			// Collect rather than abort on the first difference. Any
			// mismatch is real, so the useful question is no longer whether
			// the replica is broken but HOW broken. Costs a full scan on an
			// already-failing disk, which is exactly the trade this mode
			// exists to make -- fast is there for when it is not wanted.
			mismatches, cerr := nbdsync.CompareTCPCollect(ctx, effectiveSourceHost, effectiveSourcePort, mark.ExportName(d.TargetDev), verifyTargetHost, verifyTargetPort, verifyExportName, cfg.IODepth)
			switch {
			case cerr != nil:
				compareErr = fmt.Errorf("compare failed: %w", cerr)
			case len(mismatches) > 0:
				var diffBytes uint64
				for _, m := range mismatches {
					diffBytes += m.Length
				}
				// Wrapped with the same sentinel the other two comparators
				// use, so isVerifyMismatch treats all three alike: this is a
				// finding about the data, not a failure to look at it.
				compareErr = fmt.Errorf("%w: %d range(s) totalling %d bytes differ from the source snapshot this replica was copied from -- both sides are the same point in time, so this is a real difference and not concurrent guest activity",
					nbdsync.ErrImagesDiffer, len(mismatches), diffBytes)
			}
		case verifyFast:
			compareErr = nbdsync.CompareTCP(ctx, effectiveSourceHost, effectiveSourcePort, mark.ExportName(d.TargetDev), verifyTargetHost, verifyTargetPort, verifyExportName, cfg.IODepth)
		default:
			var said string
			said, compareErr = disk.CompareImages(sourceNBDURL, nbdURL)
			// Surfaced even when the verdict is a pass. qemu-img prints
			// "Warning: Image size mismatch!" beside "Images are identical."
			// when the two differ in size and the larger one's extra region
			// is all zeros -- a correct verdict about the data, and the only
			// notice an operator gets that a resize has not reached the
			// replica yet. It used to be discarded with the rest of the
			// output on success.
			if compareErr == nil && strings.Contains(said, "size mismatch") {
				trace.Warning("verify: the replica and the source are different sizes, and every byte the source holds is present in the replica -- so no data is missing, but the replica is still the size it was. Most likely the source was resized since the last copy",
					"disk", d.TargetDev, "qemu_img", said)
			} else if said != "" {
				trace.Debug("verify: qemu-img compare said", "disk", d.TargetDev, "output", said)
			}
		}

		// Best-effort: a read-only export (or its bridge) left behind
		// poses no write-lock or data-safety risk, and a stale one still
		// bound to this exact (deterministic) port would simply make the
		// next run's own start attempt fail loudly and obviously -- not
		// worth failing this disk's result over a cleanup hiccup on top
		// of an already-known compare outcome. Bridge stopped before the
		// export it wraps, matching dependency order.
		if stopVerifyBridgeCmd != "" {
			if out, err := targetSSHClient.Run(ctx, stopVerifyBridgeCmd); err != nil {
				trace.Warning("verify: failed to stop bridge helper", "disk", d.TargetDev, "error", err, "output", out)
			}
		}
		if out, err := targetSSHClient.Run(ctx, stopVerifyCmd); err != nil {
			trace.Warning("verify: failed to stop read-only export", "disk", d.TargetDev, "error", err, "output", out)
		}

		if compareErr != nil {
			// Keyed on the classifier that already drives the metric, so the
			// sentence and the number cannot disagree. Every failure here
			// used to be announced as "does not match", including the ones
			// where no comparison happened at all -- a target that stalled,
			// a plan that could not be built, a source read that failed --
			// while verification_state correctly recorded 2, "could not
			// check". An operator reading "disk vda does not match" reinits
			// a replica; one reading "could not be compared" looks at the
			// target host, which is where the fault actually is.
			verdict := "could not be compared"
			if isVerifyMismatch(compareErr) {
				verdict = "does not match"
			}
			return fmt.Errorf("verify: disk %s %s: %w", d.TargetDev, verdict, compareErr)
		}
		// The verdict carries what the pass cost, because this is the line
		// somebody greps when comparing two runs of the same VM: "bytes" on
		// the hashing line above says how much was read, but only alongside
		// skipped_bytes does it distinguish a sparse disk from an allocation
		// map that was never consulted. Those two have the same symptom -- a
		// verify that takes an hour -- and opposite fixes.
		matched := []any{"disk", d.TargetDev}
		if planStats.TotalBytes > 0 {
			matched = append(matched,
				"hashed_bytes", planStats.HashingBytes,
				"skipped_bytes", planStats.SkippedBytes,
				"skipped_pct", nbdsync.SkipPct(planStats.SkippedBytes, planStats.TotalBytes))
		}
		trace.Info("verify: images match", matched...)
		return nil
	}

	// The disk path is two phases with a commit barrier between them: every
	// disk copies and checksums into its own overlay, then -- only once all
	// of them have -- the deltas are committed and the restore points and
	// -verify run.
	//
	// The barrier is NOT one that stops the backup job and starts a second
	// one to serve a comparison against the wrong point in time. It never
	// touches the job: the export stays open and frozen at the instant the
	// copy read from, so -verify compares against exactly that. All this
	// barrier orders is when the base gets written.
	// Decided before any disk is copied, so a target that cannot deliver what
	// -retention promises fails the run here rather than after paying for a
	// full copy. Returns an inert value when retention is off or the interval
	// has not elapsed, so nothing below needs a conditional of its own.
	//
	// Declared ahead of the closures rather than beside the loop that uses
	// it, because the disk workers below capture it.
	// One loop, two consumers: the restore-point paths and the dev-to-path
	// pairing replica_written_at is keyed by. Deriving the path twice is how
	// a stamp ends up recorded against a file the preflight never stats.
	targetDiskPaths := make([]string, 0, len(qcowDisks))
	stamps := make([]stampDisk, 0, len(qcowDisks))
	for _, d := range qcowDisks {
		p := replicaPath(cfg, d)
		targetDiskPaths = append(targetDiskPaths, p)
		stamps = append(stamps, stampDisk{dev: d.TargetDev, path: p})
	}
	stampMu.Lock()
	stampDisks = stamps
	stampMu.Unlock()

	// A disk this run has stopped copying leaves its replica file behind, and
	// nothing downstream would ever name it: every per-disk step iterates the
	// disks being copied. Renamed aside here so it becomes an ordinary
	// displaced set, which the sweep below reports on this very run.
	//
	// BEFORE that sweep, deliberately, so the operator is told on the run that
	// made it rather than on the next one. The paths it displaced are added to
	// what the sweep is given -- and only to that: a displaced set is
	// attributed by the base name it sits beside, so without them the sweep
	// would list the directory, see the file and be unable to say whose it is.
	// They must NOT reach newRestorePoints below, which would start keeping
	// restore points for a disk this replica does not have.
	sweepDiskPaths := targetDiskPaths
	if excluded := selection.excludedDevices(); len(excluded) > 0 {
		replicaDir := ""
		if len(targetDiskPaths) > 0 {
			replicaDir = path.Dir(targetDiskPaths[0])
		}
		asideStamp := strconv.FormatInt(time.Now().Unix(), 10)
		displacedNow, err := asideExcludedReplicas(ctx, targetSSHClient, targetXMLAtStart, excluded, replicaDir, asideStamp)
		if err != nil {
			return err
		}
		// EVERY run, not only the one that makes the aside. The sweep
		// attributes a displaced set by a base name this replica owns, and
		// after the rename that base is in neither the definition nor the disk
		// list -- so a set reported once would then be listed and attributed
		// to nobody for ever, and never reaped.
		//
		// Appended to a COPY: targetDiskPaths itself is the set of disks this
		// replica HAS, and the restore-point store and the preflights read it.
		// A disk this replica does not have must not acquire restore points.
		sweepDiskPaths = append(append([]string{}, targetDiskPaths...), selection.candidateReplicaPaths(cfg.TargetDiskPath)...)
		sweepDiskPaths = append(sweepDiskPaths, displacedNow...)
	}

	// Displaced sets, reported on every run and reclaimed when an operator has
	// said how old is old enough.
	//
	// Here rather than beside the prune: the prune only runs when -retention is
	// on, and the disks a -reinit renames aside are created whether or not
	// anybody keeps restore points. This is also deliberately BEFORE the copy
	// below -- the harm is an ENOSPC on the DR host, and space reclaimed after
	// the copy that ran out of it is space reclaimed too late.
	// The marker was read at the top of the run lock, deliberately: see there.
	// It is a previous copy's unfinished state, never this run's own arm.
	displaced = sweepDisplacedSets(ctx, cfg, targetSSHClient, replicaIncompleteAtStart, incompleteErr, sweepDiskPaths, time.Now())

	rp, err := newRestorePoints(ctx, cfg.RetentionPolicy, targetSSHClient, targetDiskPaths, cfg.TargetDomain, checkpointName, checkpointAt)
	if err != nil {
		return err
	}
	// Published as soon as the decision is taken, not only after a point is
	// committed. A run that found one was due and then died copying disks must
	// report overdue -- reporting nothing would leave the previous run's
	// healthy-looking numbers standing in the textfile, which persists between
	// runs. rp.commit() replaces this with the taken outcome.
	setRestorePointStats(rp.snapshot())

	// Per-disk state that has to survive the barrier: phase two needs what
	// phase one measured, and the metric spans both.
	type diskRun struct {
		start time.Time
		res   diskPhase1Result
	}
	var runsMu sync.Mutex
	runs := make(map[string]*diskRun, len(qcowDisks))
	// Disks that completed phase one. Counted rather than inferred from
	// len(staged): a FULL sync writes the base directly and stages no overlay
	// at all, and so does an incremental disk with no dirty extents, so an
	// empty staging list is not the same question as "a disk failed".
	phase1Done := 0

	// recordDiskMetric already no-ops when -prometheus-textfile is unset, so
	// this does not repeat that check: one place decides, not two.
	recordDiskMetricFor := func(d disk.QcowDisk, r *diskRun) {
		recordDiskMetric(d, r.res.diskSize, r.res.writtenBytes, r.res.targetBridgeCounters, time.Since(r.start))
	}

	// stageDisk is phase one: copy this disk and prove what was written,
	// stopping short of touching the base.
	stageDisk := func(d disk.QcowDisk) (err error) {
		r := &diskRun{start: time.Now()}
		runsMu.Lock()
		runs[d.TargetDev] = r
		runsMu.Unlock()
		// On failure this disk never reaches phase two, so its metric has to
		// be written here or not at all. res's fields stay at their zero
		// value if the copy failed before setting them.
		defer func() {
			if err != nil {
				recordDiskMetricFor(d, r)
			}
		}()
		r.res, err = copyAndStage(d)
		if err != nil {
			return err
		}
		runsMu.Lock()
		phase1Done++
		runsMu.Unlock()
		return nil
	}

	// finishDisk is phase two: everything that needs this disk's delta to be
	// IN the base. It runs only after every disk's delta has been committed.
	finishDisk := func(d disk.QcowDisk) (err error) {
		runsMu.Lock()
		r := runs[d.TargetDev]
		runsMu.Unlock()
		if r == nil {
			// Unreachable: phase two runs only when every disk cleared phase
			// one, and phase one records this entry before doing anything
			// else. Guarded because the alternative is a nil dereference on a
			// worker goroutine, which panics the whole run rather than
			// failing one disk.
			return fmt.Errorf("internal: no phase-one record for disk %s", d.TargetDev)
		}
		defer func() { recordDiskMetricFor(d, r) }()

		// Before verify, not after: the reflink costs milliseconds whatever
		// the image size, while a compare can run for minutes, and a crash in
		// between would lose the restore point for no benefit. What verify
		// found is recorded on the sidecar instead.
		if err := rp.take(ctx, replicaPath(cfg, d)); err != nil {
			return err
		}
		if cfg.TestFault == libvirtsync.TestFaultCorruptAfterCommit {
			if err := corruptReplicaForTest(d, r.res.targetPath); err != nil {
				return err
			}
		}
		if cfg.Verify != "" {
			verr := runVerify(d, r.res)
			// A SIZE DIFFERENCE IS ONLY A FAULT WHEN THIS RUN STAGED
			// SOMETHING, and that decision belongs here rather than in the
			// comparator or in runVerify.
			//
			// The comparator states a fact (the exports are different
			// sizes). runVerify records what that means for the metric
			// (nothing was compared, so the outcome is "not performed" --
			// ErrSizeMismatch is deliberately not an ErrImagesDiffer, so it
			// never reads as a finding about the data). Only here is it known
			// whether the difference is explained.
			//
			// Unexplained -- this run created an image at the source's
			// current size and committed it -- means the base should match
			// and does not. Fail.
			//
			// Explained: an incremental with nothing to copy creates no
			// overlay, so nothing grew the base and an operator who resized
			// the source since the last copy leaves exactly this state. It
			// clears itself on the next run with any dirty extent at all,
			// because the overlay is created at the new size and the commit
			// grows the base to it. Failing the run over that would turn a
			// supported operation into a broken pair -- and the recovery for
			// a failed verify is a full re-copy of the replica.
			//
			// NOT silent: the warning says so, and the published verify
			// outcome stays "not performed" rather than becoming "passed",
			// because nothing was compared. An operator alerting on
			// verifications that did not happen still sees it.
			if sizeMismatchIsExplained(verr, r.res.stagedDelta) {
				trace.Warning("verify: the replica and the source are different sizes and this run had nothing to copy, so nothing grew the replica -- most likely the source was resized since the last copy. Not verified, and not failed: the next sync with any change will resize the replica and the verify after it will compare normally",
					"disk", d.TargetDev, "error", verr)
				return nil
			}
			return verr
		}
		trace.Info("disk sync complete", "disk", d.TargetDev, "elapsed", time.Since(r.start).Round(time.Millisecond).String())
		return nil
	}

	// commitStaged puts every staged delta into its base, or throws them all
	// away if any disk failed to produce one.
	//
	// This is the barrier. Committing per disk inside its own worker meant a
	// disk could commit while a sibling was still copying, and a failure on
	// that sibling then left the target mixed: one disk at the new
	// checkpoint, one at the old, and no record that it had happened. Holding
	// every commit until every disk has a checksummed delta makes the whole
	// domain's copy phase all-or-nothing.
	//
	// It is NOT atomic, and is not sold as such. If the second of three
	// commits fails -- the target filling up, an I/O error -- the base images
	// are mixed exactly as before. What changes is the size of that window:
	// from the whole transfer, which can be hours on a large delta, down to
	// the commits themselves, which are a cluster-map merge apiece.
	//
	// What that window leaves is on record, and repaired from the target
	// alone: the record goes on before the first commit, and the next sync
	// finishes a commit that did not end by committing the same deltas again.
	// That is why no delta is removed before the record is taken away. The
	// whole of it is in commitrecord.go.
	//
	// discardOverlays removes deltas whose bases are still untouched, which
	// makes them worth nothing: every byte in them is also still readable
	// from the source.
	//
	// context.Background(), never ctx: the callers run on paths where an
	// error has already cancelled ctx, which is precisely when this has to
	// work.
	discardOverlays := func(list []stagedOverlay) {
		for _, s := range list {
			trace.Info("Removing uncommitted temporary image", "image", s.overlay, "disk", s.dev)
			if out, err := targetSSHClient.Run(context.Background(), "rm -f "+util.ShQuote(s.overlay)); err != nil {
				trace.Warning("could not remove the uncommitted temporary image; it holds this run's delta and nothing else, so it is safe to delete by hand",
					"image", s.overlay, "disk", s.dev, "error", err, "output", out)
			}
		}
	}

	commitStaged := func(allDisksReady bool) error {
		stagedMu.Lock()
		defer stagedMu.Unlock()

		if !allDisksReady {
			// Some disk did not get here. Nothing is committed, and every
			// delta that was staged is discarded -- each base is still
			// untouched, so the overlays are worth nothing and the replica is
			// left wholly at its previous checkpoint rather than half at this
			// one.
			if len(staged) > 0 {
				trace.Warning("not committing: some disks did not produce a verified delta, so this run's copies are being discarded and the replica stays wholly at its previous checkpoint",
					"staged", len(staged), "disks", len(qcowDisks))
			}
			discardOverlays(staged)
			staged = nil
			return nil
		}
		if len(staged) == 0 {
			// An incremental that found nothing to copy: no delta, so no
			// commit and no record of one.
			return nil
		}

		// The record goes onto the target BEFORE the first commit, and that
		// order is the mechanism (see MetadataFieldReplicaCommitting). From
		// the first commit on, the bases are written by a process that
		// outlives this run, and the record is the only thing that tells the
		// next run so.
		//
		// If it cannot be written, nothing is committed. Every base is still
		// untouched here, so the deltas are discarded like those of a copy
		// that failed, and the replica stays wholly at its previous
		// checkpoint.
		devs := make([]string, 0, len(staged))
		for _, s := range staged {
			devs = append(devs, s.dev)
		}
		if err := writeCommitRecord(tgtMgr, cfg.TargetDomain, devs); err != nil {
			discardOverlays(staged)
			staged = nil
			return fmt.Errorf("could not record on the target that this run is about to commit, so nothing was committed and the replica stays wholly at its previous checkpoint: %w", err)
		}

		for _, s := range staged {
			trace.Info("Committing changes to base", "image", s.base, "disk", s.dev)
			// WATCHED, NEVER SIGNALLED. The commit is the one command that
			// must not be abandoned -- interrupted part-way, the base is
			// neither its old self nor its new one and no later run can
			// tell which parts were written. That has always ruled out a
			// bound; it never ruled out looking. With this, a commit
			// wedged on the replica's storage says "NO PROGRESS for 3
			// beats" instead of repeating "still alive" for an hour, and
			// the decision to intervene is a person's, made with the fact
			// in hand.
			if err := runTargetCommandWarnOnStall(commitCommand(s.base, s.overlay), fmt.Sprintf("committing changes for %s", s.overlay)); err != nil {
				// EVERY delta of this run stays where it is, and the record
				// with them.
				//
				// THIS disk's base is no longer known-untouched, so its delta
				// is what completes it. The disks before it are committed and
				// the disks after it were never attempted, and their deltas
				// stay all the same: the next sync finishes this commit by
				// committing every one of them again
				// (finishInterruptedCommit), which is what brings all the
				// disks to ONE point in time. With a delta missing it could
				// only refuse, and the replica would need a rebuild.
				//
				// They do not pile up. The overlay name carries the parent
				// checkpoint, and the parent only moves on when a sync ends
				// well, which is after that sync has committed and removed
				// them. The other thing that changes the parent is a rebuild,
				// and a rebuild removes them with the disks it replaces.
				return fmt.Errorf("%w -- every temporary image of this run has been LEFT IN PLACE deliberately: %s may be partly committed, and those files hold the whole of this run's delta. The next sync finishes this commit from them; leave them there until then", err, s.base)
			}
		}

		// Every commit has ended well. That goes on record BEFORE any delta
		// is removed: until the record is gone the deltas are what a later
		// run finishes this commit from, and a run that died between the two
		// would otherwise leave a record with nothing to finish it from.
		//
		// A failure here fails the run and loses nothing. The bases are
		// complete, and the next sync commits the same deltas again and
		// records it.
		if err := closeCommitRecord(tgtMgr, cfg.TargetDomain, measureReplicaWrittenAt("post-commit")); err != nil {
			return fmt.Errorf("every commit ended well, and that could not be recorded on the target: %w -- the temporary images stay beside the disks, and the next sync commits them again and records it", err)
		}
		for _, s := range staged {
			trace.Info("Removing temporary", "image", s.overlay)
			if err := runTargetCommand("rm -f "+util.ShQuote(s.overlay), fmt.Sprintf("removing target image %s", s.overlay)); err != nil {
				return err
			}
		}
		staged = nil
		return nil
	}

	// ONE path for every mode.
	//
	// No mode gets a second path that stops the primary backup job and
	// starts another to serve a domain-wide "compare window": that would
	// only support a comparison against the wrong point in time. The primary
	// export is still open and still frozen at the instant the copy read
	// from, so comparing against it needs no second job at all.
	//
	// The barrier below is not such a path. It leaves the backup job
	// alone and orders only when the BASE is written, which is a different
	// question from what -verify compares against.
	for _, d := range qcowDisks {
		d := d
		wg.Add(1)
		go func() {
			defer wg.Done()
			if err := stageDisk(d); err != nil {
				reportWorkerErr(err)
			}
		}()
	}
	trace.Info("waiting for all processes to finish")
	wg.Wait()

	// The barrier. Every disk has either staged a checksummed delta or
	// failed; commit all of them or none.
	//
	// Before the stamp below, and that ordering is load-bearing: the commit
	// is the last thing that writes a replica disk, and measureReplicaWrittenAt
	// records the mtime the next run's preflight compares against. Stamping
	// first would record a time older than the commit and make the next run
	// refuse, blaming an out-of-band writer that was this run.
	runsMu.Lock()
	allDisksReady := phase1Done == len(qcowDisks)
	runsMu.Unlock()

	// The lock gate, immediately before the commit, because the commit is the
	// last thing that writes a replica disk and the first thing that cannot be
	// taken back.
	//
	// Losing the lock does not mean the target is idle: a leased lock the target
	// released on silence may already have been taken by a `-promote` there, so
	// the replica's disks could be a running guest's by now. Committing into
	// them would corrupt whatever that guest has written. Recorded as a commit
	// failure rather than returned here, so the run still lands its replica
	// stamp and clears its NBD state below -- skipping those is what makes the
	// NEXT run refuse forever, blaming an out-of-band writer that was this one.
	if lost := targetLock.Lost(); lost != nil && commitErrFromLock == nil {
		commitErrFromLock = fmt.Errorf("refusing to commit to %s: %w", cfg.TargetDomain, lost)
		trace.Error("REFUSING to commit: this run can no longer prove it holds the target-side run lock, so the replica's disks may belong to a promoted guest by now",
			"vm", cfg.TargetDomain, "host", util.HostFromURIOrLocal(cfg.TargetURI), "error", lost)
	}
	commitErr := commitStaged(allDisksReady && commitErrFromLock == nil)
	if commitErr == nil {
		commitErr = commitErrFromLock
	}

	// Stamped HERE, the moment the replica disks stop changing, and stamped
	// again after phase two below.
	//
	// The later one is not enough on its own, and a real incident proved it.
	// The commit is what moves a base image's mtime; the next run's preflight
	// refuses a replica whose mtime is ahead of everything on record, and this
	// stamp is the record. Phase two sits between the two events -- and phase
	// two contains -verify, which on a terabyte disk is the longest step in a
	// run by a wide margin, tens of minutes against the seconds the commit
	// takes. A run interrupted anywhere in that window committed its data,
	// recorded nothing about having done so, and left every subsequent sync of
	// that domain refusing with "something wrote to the replica between syncs"
	// -- which was true, and the something was that run. The replica itself
	// was fine; only the bookkeeping was missing, and clearing it by hand
	// needed either a metadata edit or a tolerance wide enough to hide a real
	// finding.
	//
	// It is not a signal-handling problem, which is why catching more signals
	// does not close it: a SIGKILL, an OOM, a lost hypervisor or a power cut
	// during those tens of minutes all produce the same wedge, and no handler
	// runs for any of them. Stamping at the moment the mtime changes is the
	// only placement that covers them.
	//
	// WITHOUT cleanupTargetNBD, deliberately, unlike the stamp below. That
	// teardown is Once-guarded and the verify's own exports register into the
	// same list, so running it here would leave THEM unstopped on every error
	// path. It is not needed here either: on an incremental the target export
	// holds the overlay and only qemu-img commit touches the base, which has
	// exited by now; on a full sync the export holds the base but copyAndStage
	// stopped it inline before this point. The one case that escapes both --
	// a copy that failed before that inline stop -- is what the later stamp
	// still covers, cleanup and all.
	//
	// Unconditional, like the one below: a commit that failed partway, or one
	// refused because this run lost the target lock, is exactly when the next
	// run most needs to know a disk was touched.
	//
	// It never takes away the record commitStaged left before its first
	// commit. commitStaged does that itself, and only where every commit ended
	// well, with this same time: this write then finds nothing to change. A
	// commit that failed keeps its record, and so does one this run stopped
	// waiting for, since a stop signal cancels the wait and not the commit,
	// which goes on writing after this stamp. The next sync finishes it.
	recordReplicaWrittenAt("post-commit", tgtMgr, measureReplicaWrittenAt("post-commit"))

	// -test=relay-gap: the wait a large disk puts between its copy and its
	// verify, made here because every source connection of phase one is
	// closed by now and phase two opens the next ones. See TestFaultRelayGap.
	if cfg.TestFault == libvirtsync.TestFaultRelayGap && allDisksReady && commitErr == nil {
		trace.Warning("TEST FAULT relay-gap: waiting between the commit and -verify for longer than the idle lease the source relay was started with. Only the keepalive keeps that relay there for the verify",
			"relay_idle_lease_seconds", int(testRelayLease.Seconds()), "waiting_seconds", int(testRelayGap.Seconds()), "keepalive_every_seconds", int(sourceRelayKeepalive.Seconds()))
		waitOutRelayGap(ctx, testRelayGap)
	}

	// Phase two: everything that needs the delta to be in the base --
	// restore points and -verify. Skipped when a disk failed to copy or a
	// commit failed, because the base then holds something other than what
	// this run set out to produce, and verifying that would report on a
	// generation nobody asked about.
	if allDisksReady && commitErr == nil {
		for _, d := range qcowDisks {
			d := d
			wg.Add(1)
			go func() {
				defer wg.Done()
				if err := finishDisk(d); err != nil {
					reportWorkerErr(err)
				}
			}()
		}
		wg.Wait()
	}
	close(errCh)

	// Record what this run wrote to the replica -- BEFORE the drain below,
	// which returns on the first worker error.
	//
	// That ordering is the entire fix. last_sync_timestamp is written only
	// by UpdateSyncMetadata, far below and only on full success, so a run
	// that copied the disks and then failed -- a failed -verify, most often
	// -- left every replica disk with a fresh mtime and the recorded
	// timestamp untouched. The next run's preflight then saw a disk newer
	// than the last sync and refused, blaming an out-of-band writer that did
	// not exist, and refused again every run after that because each refusal
	// happens before the copy that would have moved the timestamp on.
	//
	// cleanupTargetNBD first, and not for tidiness: on a FULL sync qemu-nbd
	// exports the base file itself, and on a failed copy copyAndStage's own
	// inline stop was never reached, so a live daemon could still be
	// completing queued writes into the very file about to be stat'd. It is
	// idempotent (targetCleanupOnce), so the deferred call further up simply
	// becomes a no-op and this costs nothing. Nothing past this point
	// registers another target export or writes a replica disk -- rp.commit
	// renames a staging directory and writes a sidecar, DefineDomain touches
	// XML only -- so this is the last moment a replica disk can change.
	cleanupTargetNBD("stamp")
	replicaWrittenAt := measureReplicaWrittenAt("post-copy")
	recordReplicaWrittenAt("post-copy", tgtMgr, replicaWrittenAt)

	// Written here for the same reason recordReplicaWrittenAt is: the drain
	// below returns on the first worker error, and a verify mismatch IS one of
	// those errors. Recording after the drain would mean never recording it.
	//
	// Keyed on verificationOutcome rather than on the error about to escape,
	// because those are not the same question -- the folded outcome
	// distinguishes a compare that ran and found a difference from one that
	// could not run at all, which is exactly the distinction that must not be
	// persisted as a verdict about the data. Same predicate the metric uses,
	// so a run that reports vmsync_verification_state=1 is precisely a run
	// that leaves this record behind.
	//
	// A pre-commit checksum mismatch deliberately does NOT land here. It
	// aborts before the commit, so the base still holds the previous
	// generation: that replica is stale, not wrong, and condemning it would
	// refuse every future sync over something that was never damaged. The one
	// case where a checksum failure can leave the base half-written is a commit
	// that itself failed, and that path leaves the overlay in place on purpose
	// -- which evidenceProblems already distrusts.
	metricsMu.Lock()
	verifyMismatched := verificationOutcome == metrics.CheckStateMismatch
	metricsMu.Unlock()
	var verifyRecordErr error
	if verifyMismatched {
		verifyRecordErr = recordVerifyFailure()
	}

	for err := range errCh {
		if err != nil {
			if verifyRecordErr != nil {
				// Both facts in one message. The mismatch tells the operator
				// the replica is wrong; this tells them nothing will stop the
				// next sync from overwriting the evidence and moving on.
				return fmt.Errorf("%w -- AND the verification failure could not be recorded on the target (%v), so no future run will refuse to sync into this replica on account of it: treat it as untrustworthy until it has been verified again", err, verifyRecordErr)
			}
			return err
		}
	}
	// After the worker drain, not before it: a disk that failed to copy is
	// the more useful thing to report, and it is also the reason the commit
	// was skipped rather than attempted. Returned here rather than at the
	// barrier so the replica stamp above is still recorded -- a failed commit
	// has touched the base, which is precisely when the next run must not be
	// told an out-of-band writer did it.
	if commitErr != nil {
		return commitErr
	}
	if verifyRecordErr != nil {
		// Unreachable as written: verificationOutcome reaches Mismatch only via
		// runVerify's deferred fold, which runs on a path that also returns the
		// error, so the drain above has already returned. Kept because the
		// consequence of the invariant breaking is not a lost log line -- it is
		// falling through to the redefine below, which rebuilds the target's
		// definition from the SOURCE's XML and would erase the very finding
		// this run just failed to write.
		return fmt.Errorf("verification found this replica differing from its source, and the finding could not be recorded on the target: %w -- refusing to continue, because completing this run would redefine the target and discard the finding", verifyRecordErr)
	}

	// Every disk finished copying (and verifying, if requested) without
	// error at this point -- from here on, only post-copy bookkeeping
	// remains (target domain redefinition, parent-checkpoint cleanup), and a
	// failure in one of those steps must not be treated like a failed copy:
	// see cptFate.
	//
	// A stop signal's cleanup may have taken the checkpoint, to remove it
	// from the source, while the last steps above were running. The target
	// must then not be told of it: the run ends here, with the target still
	// naming the checkpoint before it, and the next sync copies from there
	// again.
	if !cptFate.keep() {
		return fmt.Errorf("%w: the cleanup of that signal removes checkpoint %s from the source, so nothing is recorded on %s and the next sync copies again from the checkpoint it already has",
			errStoppedBeforeRecording, checkpointName, cfg.TargetDomain)
	}

	// The parent checkpoint is NOT deleted here: that ordering is what turns
	// a failed redefine into a lost baseline.
	//
	// Deleting the parent before the target has accepted its successor leaves
	// a window where the source holds only the new checkpoint while the
	// target still records the old one. Anything failing in that window --
	// the redefine, the role re-read, the target host going away -- strands
	// the pair: the target asks for an incremental from a checkpoint the
	// source no longer has, and the only ways out are hand-editing the
	// target's metadata or a full resync.
	//
	// It would also defeat pending_checkpoint, which exists precisely to undo
	// a source advance the target never accepted. That recovery needs the
	// parent to still be there to fall back to, and deleting it here takes it
	// away first.
	//
	// So the cleanup belongs after the redefine succeeds -- see the prune
	// below DefineDomain. The failure it trades into is a leaked checkpoint,
	// which the prune collects on any later run.
	if incrementalMode && !checkpointAdvanced {
		trace.Info("checkpoint chain did not advance this run (external snapshot was blocking checkpoint creation); keeping existing checkpoint for next run", "checkpoint", parent)
	}

	// The checkpoint actually current on the source after this run: the
	// newly-created one, or -- when checkpoint creation was skipped because
	// an external snapshot blocked it -- the existing parent checkpoint that
	// this run synced against instead, which is still the live one since it
	// was deliberately not cleaned up above.
	effectiveCheckpoint := checkpointName
	if !checkpointAdvanced {
		effectiveCheckpoint = parent
	}

	// Published here because every disk has now copied, and verified if
	// -verify was asked for: reaching this line at all means the compare
	// passed, since a mismatch returns long before it. Until this rename the
	// set sits under a ".incomplete-" name and is self-evidently junk.
	verifyState := restorepoint.VerifyNotRun
	if cfg.Verify != "" {
		verifyState = restorepoint.VerifyPassed
	}
	rpErr := rp.commit(ctx, verifyState,
		util.ReplicaHost(cfg.SourceURI, cfg.LocalHostName)+":"+cfg.SourceDomain,
		checkpointAt, effectiveCheckpoint)
	// Before the error check: commit records what it published and what the
	// prune left behind, and a publish that succeeded followed by a prune that
	// did not is exactly the state worth reporting.
	setRestorePointStats(rp.snapshot())
	if rpErr != nil {
		return rpErr
	}
	// Re-read the target's role and re-check it here, immediately before the
	// redefine, rather than trusting the read at the top of run().
	//
	// That earlier check is a preflight: it answers "may this sync start".
	// This one answers "is it still permitted to land", and the two are not
	// the same question, because everything between them takes minutes to
	// hours. A domain promoted during that window still reads `target` at
	// the preflight, and DefineDomain below replaces the target's whole
	// persistent definition -- so without this check a failover performed
	// mid-sync is silently reverted at the end of it, by a run that reports
	// success, leaving a live promoted domain marked as an ordinary replica
	// for the next scheduled sync to overwrite.
	//
	// Deliberately fatal rather than a warning. Data has already been
	// written to the target's disks by this point and that cannot be undone
	// here, but refusing to redefine the domain leaves the promotion intact
	// and the operator's decision standing, which is the part that matters.
	currentTargetRole, roleErr := libvirtsync.ReadReplicationRole(tgtMgr, cfg.TargetDomain)
	if roleErr != nil {
		// One reconnect, then one retry, before giving up.
		//
		// This is the last libvirt call of a run that may have spent an hour
		// verifying a large disk, and a qemu+ssh connection idle that long
		// gets closed underneath us. Failing here is expensive out of all
		// proportion to the cause: every disk has copied, committed and
		// verified, and the only thing missing is the metadata write that
		// records it. Worse, the run then leaves the replica's disks newer
		// than its recorded timestamp, so the out-of-band-write check refuses
		// every subsequent sync until somebody intervenes.
		//
		// Reconnecting the Manager rather than reading the role through a
		// throwaway connection: DefineDomain below goes through the same
		// tgtMgr and would fail identically otherwise.
		trace.Warning("could not read the target's replication role on the primary connection; reconnecting and retrying once",
			"vm", cfg.TargetDomain, "error", roleErr)
		if reconnErr := tgtMgr.Reconnect(); reconnErr != nil {
			return fmt.Errorf("re-read target domain replication role before redefining it: %w (reconnecting to the target also failed: %v)", roleErr, reconnErr)
		}
		currentTargetRole, roleErr = libvirtsync.ReadReplicationRole(tgtMgr, cfg.TargetDomain)
		if roleErr != nil {
			return fmt.Errorf("re-read target domain replication role before redefining it, including after a reconnect: %w", roleErr)
		}
		trace.Info("reconnected to the target and read its replication role", "vm", cfg.TargetDomain, "role", currentTargetRole)
	}
	if err := libvirtsync.TargetRoleAllowsSync(currentTargetRole); err != nil {
		return fmt.Errorf("refusing to redefine %s: its replication role changed to %q while this sync was running: %w",
			cfg.TargetDomain, currentTargetRole, err)
	}
	if currentTargetRole != targetRole {
		// -force-clean undefined the target domain itself, so the role it
		// used to carry went with it and this reads "" -- a change this run
		// caused on purpose, not the concurrent failover the check is looking
		// for. Reported as what it is, rather than as a race that did not
		// happen. The redefine below then writes no role at all, which is
		// what a replica rebuilt from nothing should look like: the next sync
		// treats an absent role as permission to proceed.
		if cfg.ForceClean && currentTargetRole == "" {
			trace.Info("-force-clean removed the target domain, so its previous replication role is gone; it is being redefined without one",
				"vm", cfg.TargetDomain, "previous_role", targetRole)
		} else {
			trace.Warning("target replication role changed during this sync but still permits it",
				"vm", cfg.TargetDomain, "from", targetRole, "to", currentTargetRole)
		}
	}

	// The SOURCE's own autostart flag, recorded on the replica so a later
	// promotion can restore what the operator actually wanted rather than
	// guess. See MetadataFieldAutostartIntent: at promotion time the source is
	// usually gone, so this record is the only surviving evidence of it.
	//
	// Refreshed on EVERY sync, not just the first, so flipping the source's
	// autostart is reflected within one interval.
	//
	// A failure here never fails the run. The replica is correct either way --
	// this is a boot flag, not data -- and refusing a copy that has already
	// landed would trade a real replica for a cosmetic field. What it costs is
	// recorded honestly as "unknown", which a promotion treats as "do not
	// start", so the conservative direction is also the default.
	autostartIntent := libvirtsync.AutostartIntentUnknown
	var srcAutostart, srcAutostartKnown bool
	if timeoutErr := callWithTimeout("read source autostart flag", srcDomCallTimeout, func() error {
		srcAutostart, srcAutostartKnown = libvirtsync.ReadDomainAutostart(srcMgr, cfg.SourceDomain)
		return nil
	}); timeoutErr != nil {
		// Deliberately NOT reading srcAutostart/srcAutostartKnown on this
		// branch. callWithTimeout abandons its goroutine rather than killing
		// it (there is no way to kill one), so on a timeout that closure may
		// still be running and may still assign to those two variables --
		// reading them here would be a genuine data race. On the nil-error
		// branch below there is no race: callWithTimeout only returns nil once
		// fn() has delivered on its channel, and that receive establishes
		// happens-before for everything fn wrote.
		trace.Warning("could not read the source's autostart flag before recording the replica's metadata; its autostart intent is recorded as unknown, which means a promotion will NOT start this VM automatically",
			"vm", cfg.SourceDomain, "error", timeoutErr)
	} else {
		autostartIntent = libvirtsync.AutostartIntentFor(srcAutostart, srcAutostartKnown)
		if !srcAutostartKnown {
			trace.Warning("the source's autostart flag could not be read; the replica's autostart intent is recorded as unknown, so a promotion will NOT start this VM automatically",
				"vm", cfg.SourceDomain)
		}
	}

	trace.Info("Adding metadata information")
	var newXML string
	newXML, err = libvirtsync.UpdateSyncMetadata(srcXML, effectiveCheckpoint, util.ReplicaHost(cfg.SourceURI, cfg.LocalHostName), cfg.SourceDomain, currentTargetRole, checkpointAt.Unix(), sourceStoppedAtCheckpoint, replicaWrittenAt, autostartIntent, libvirtsync.DiskExclusions{Ignored: cfg.IgnoreDisk.Names(), Dropped: cfg.DropDisk.Names()})
	if err != nil {
		// UpdateSyncMetadata is a pure in-memory XML transformation -- no
		// network or libvirt call involved -- so a failure here is almost
		// certainly a real bug (e.g. srcXML failing to parse), not a
		// transient environmental hiccup. Silently falling back to the
		// unmodified srcXML would define the target with NO updated
		// checkpoint/timestamp/failure_count metadata at all, quietly
		// disabling the metadata-vs-file-timestamp consistency check
		// (see the read of these same fields further up) for every
		// future run -- exactly the "target file changed out-of-band
		// between syncs" detection this metadata exists for -- with only an
		// easy-to-miss warning log to ever reveal it happened. Data copying
		// already succeeded by this point (the checkpoint is already kept,
		// see cptFate), so failing here does not risk the checkpoint-delete-
		// on-failure cleanup discarding a valid checkpoint -- see its own
		// doc comment.
		return fmt.Errorf("update sync metadata (checkpoint=%s): %w", effectiveCheckpoint, err)
	}

	// Maps each disk's live Source path to the path its replica is named
	// after (replicaNamedAfter), so DefineDomain names the disk in the
	// target's domain XML the same way the data copy does. Otherwise the
	// definition and the replicated file disagree on the disk's name as soon
	// as the source sits on an external snapshot, or its disk file was
	// renamed under a replica that kept its own.
	rootSourceByLiveSource := make(map[string]string, len(qcowDisks))
	for _, d := range qcowDisks {
		rootSourceByLiveSource[d.Source] = replicaNamedAfter(d)
	}
	// The second lock gate. DefineDomain undefines the target and defines it
	// again from this run's XML, so it decides what the replica IS -- its role,
	// its checkpoint, its metadata. Doing that without the lock would overwrite
	// whatever took the lock in the meantime, and the thing most likely to have
	// taken it is a `-promote` on that host: the redefine would then hand a
	// promoted domain a replica's role and last_checkpoint, which reads as
	// healthy and is not.
	//
	// Returned rather than recorded, unlike the commit gate: nothing below this
	// point has to run for the replica to be consistent, and the stamp and NBD
	// cleanup the commit gate was careful to preserve have already happened.
	if lost := targetLock.Lost(); lost != nil {
		trace.Error("REFUSING to redefine the target domain: this run can no longer prove it holds the target-side run lock",
			"vm", cfg.TargetDomain, "host", util.HostFromURIOrLocal(cfg.TargetURI), "error", lost,
			"note", "the replica's disks are committed and stamped; its definition and metadata still describe the previous run, which is the state a later sync can complete from")
		return fmt.Errorf("refusing to redefine %s: %w", cfg.TargetDomain, lost)
	}

	defineDomainMu.Lock()
	defineDomainInFlight = true
	defineDomainMu.Unlock()
	defineErr := libvirtsync.DefineDomain(tgtMgr, cfg.TargetDomain, newXML, cfg.TargetDiskPath, rootSourceByLiveSource,
		libvirtsync.DiskExclusions{Ignored: cfg.IgnoreDisk.Names(), Dropped: cfg.DropDisk.Names()})
	defineDomainMu.Lock()
	defineDomainInFlight = false
	defineDomainMu.Unlock()
	if defineErr != nil {
		return defineErr
	}

	// A replica must not boot. Asserted here, on every successful sync,
	// unconditionally.
	//
	// Not routed through ApplyAutostartForRole, and that is the point: roles
	// are opt-in, so a perfectly ordinary replica often carries no
	// replication_role at all, and a role-driven rule would decline to manage
	// exactly the domains that most need managing. At THIS line the question
	// does not need asking -- a domain we have just committed a replica's
	// disks into and written a replica's metadata onto is a replica, whatever
	// its role field says.
	//
	// The case this exists for is an inversion, where a production source with
	// autostart set becomes a target and keeps it: the host reboots, libvirt
	// starts the replica, and a second copy of the VM is live with the
	// source's MAC and identity. vmsync's own refusal to write into a running
	// target protects the replica's disks; nothing protects what the booted
	// guest touches outside them.
	//
	// Non-fatal, like the checkpoint tidy-up below and for the same reason:
	// the replication itself has fully succeeded by this point, and failing a
	// run that produced a correct replica -- sending the next one to recopy an
	// hour of data -- would be a worse outcome than a boot flag that is still
	// wrong and is re-asserted every interval. It is a Warning rather than a
	// silent skip because a replica that autostarts is a real hazard and
	// nobody would go looking for it.
	if changed, err := libvirtsync.ApplyAutostartForRole(tgtMgr, cfg.TargetDomain, libvirtsync.RoleTarget, autostartIntent); err != nil {
		trace.Warning("could not turn OFF autostart on the replica; if this host reboots libvirt may start it, putting a second copy of this VM on the network with the source's identity -- clear it by hand with 'virsh autostart --disable'",
			"vm", cfg.TargetDomain, "error", err)
	} else if changed {
		trace.Info("turned off autostart on the replica; the source's own setting is recorded so a promotion can restore it",
			"vm", cfg.TargetDomain, "autostart_intent", autostartIntent, libvirtsync.DiskExclusions{Ignored: cfg.IgnoreDisk.Names(), Dropped: cfg.DropDisk.Names()})
	}

	// The UEFI varstore, for a domain that has one. See nvram.go: the disks
	// were the only thing being replicated, so a UEFI replica had none of the
	// source's boot entries and none of its enrolled Secure Boot keys.
	//
	// Here, after DefineDomain, for the same reason the autostart call above
	// is here: this runs only on a sync that actually succeeded, so a failed
	// run never leaves the replica with new firmware state beside old disks.
	//
	// Non-fatal, and the third thing in a row on this path to be so -- the
	// replica's disks are committed and correct by now, and failing a run that
	// produced a good replica because a 128 KiB boot-variable file could not
	// be copied would send the next run to recopy an hour of data to fix
	// nothing. It is a Warning rather than a silent skip because "your DR copy
	// will not boot" is not something to discover at failover.
	{
		var srcRunner commandRunner = localRunner{}
		if sourceNeedsSSH {
			srcRunner = sourceSSHClient
		}
		owner := targetDirOwner(ctx, targetSSHClient, cfg)
		writer := &remoteFileWriter{
			runner: targetSSHClient,
			input: func(ctx context.Context, command string, data []byte) error {
				_, stderr, err := targetSSHClient.RunWithInput(ctx, command, data)
				if err != nil {
					return fmt.Errorf("%w: %s", err, strings.TrimSpace(stderr))
				}
				return nil
			},
			owner: owner.Spec(),
		}
		if err := syncNvram(ctx, srcRunner, writer, srcXML, cfg.SourceDomain, cfg.TargetDomain); err != nil {
			trace.Warning("could not replicate the source's UEFI varstore; the replica keeps whatever varstore it already had, so its boot entries and any enrolled Secure Boot keys may not match the source. A promotion may boot to firmware rather than to the guest",
				"vm", cfg.TargetDomain, "error", err)
		}
	}

	// The target has now accepted effectiveCheckpoint, so and only so is the
	// source free to drop everything older -- the parent this run diffed
	// against, plus any leftovers from earlier runs that died before getting
	// this far.
	//
	// This is the deferred half of the ordering change above: the parent
	// survives until the replica is provably on the new checkpoint, and the
	// cost of that safety is a checkpoint left behind whenever a run fails
	// after copying. Collecting those here rather than in a separate tool
	// means a single later success cleans up every earlier failure, so they
	// cannot accumulate across runs.
	//
	// Non-fatal, deliberately. The replication itself has fully succeeded by
	// this point -- disks committed, target redefined, metadata written --
	// and refusing the run over tidy-up would report a failure that did not
	// happen, then leave the next run to redo an hour of copying. A leftover
	// checkpoint costs a bitmap and gets collected next time.
	if incrementalMode {
		if pruned, err := libvirtsync.PruneCheckpointsOlderThan(srcDom, effectiveCheckpoint); err != nil {
			trace.Warning("could not clean up checkpoints older than this run's baseline; they cost a dirty bitmap each and a later successful run will collect them",
				"baseline", effectiveCheckpoint, "removed", pruned, "error", err)
		} else if len(pruned) > 0 {
			trace.Info("sync successful, cleaning up checkpoints older than the new baseline",
				"baseline", effectiveCheckpoint, "removed", pruned)
		}
	}

	// Records this source<->target relationship on the SOURCE's own
	// definition (replica_targets, deduplicated) and strips any stale
	// target-role metadata (last_checkpoint/last_sync_timestamp/
	// failure_count) it might still be carrying from an earlier life as
	// somebody else's replication target -- e.g. after inverting
	// replication direction between a pair of domains. Deliberately
	// non-fatal: the actual replication above already fully succeeded by
	// this point, and this is discoverability bookkeeping on the source,
	// not something vmsync's own correctness checks ever read back --
	// unlike replica_source on the target (set via UpdateSyncMetadata
	// above), which shares this same non-fatal treatment for the same
	// reason.
	if err := libvirtsync.RecordReplicaTarget(srcMgr, cfg.SourceDomain, util.ReplicaHost(cfg.TargetURI, cfg.LocalHostName), cfg.TargetDomain, time.Now()); err != nil {
		trace.Warning("failed to record replica_targets metadata on source domain", "domain", cfg.SourceDomain, "error", err)
	}

	return nil
}

// registerFlags declares every command-line flag on fs.
//
// A parameter rather than the package-level flag.CommandLine so a test can
// register into a throwaway FlagSet and then inspect what it got. That is what
// makes TestFlagHelpIsOneLineAndGrouped possible, and that test is the only
// thing standing between -help and the state it was just rescued from: sixty
// flags whose help had grown to a thousand characters each, and no way to
// notice the next one doing the same.
//
// Returns the three optionalValueFlag values, which cannot be read until after
// Parse and so cannot live in cfg.
func registerFlags(fs *flag.FlagSet, cfg *syncConfig) (compressArg, fenceSourceArg, netBufferArg *optionalValueFlag) {
	// Every flag's help below is ONE LINE, deliberately.
	//
	// Carrying the reasoning here -- why a default is what it is, what breaks
	// if it is changed, which combinations are refused -- runs lines past a
	// thousand characters each and produces a -help nobody reads: the place
	// where a reader has the least context is the worst place to put the most
	// text, and the flags a hurried operator most needs to find end up buried
	// between essays about the ones they do not.
	//
	// That prose lives in docs/HOWTO.md, organised by task rather
	// than by flag. Nothing is dropped: where a line here needs a caveat
	// before it can be used safely, the line says "see HOWTO" and the caveat
	// is there under a matching heading.
	//
	// -help groups these by flagGroups, not by the order they are declared in.
	fs.StringVar(&cfg.SourceURI, "source-uri", "", "libvirt URI of the source (e.g. qemu+ssh://src/system)")
	fs.StringVar(&cfg.TargetURI, "target-uri", "", "libvirt URI of the target (e.g. qemu+ssh://dr/system)")
	fs.StringVar(&cfg.SourceDomain, "source-domain", "", "domain to replicate from")
	fs.StringVar(&cfg.TargetDomain, "target-domain", "", "domain to replicate into (defaults to -source-domain)")
	fs.StringVar(&cfg.LocalHostName, "local-host-name", "", "name to record for this machine when a URI names no host")

	fs.StringVar(&cfg.SSHUser, "ssh-user", "", "ssh user (defaults to the URI's user, then ~/.ssh/config, then root)")
	fs.StringVar(&cfg.SSHKey, "ssh-key", "", "private key path (defaults to ~/.ssh/config's IdentityFile)")
	fs.StringVar(&cfg.SSHPassword, "ssh-password", "", "ssh password; prefer a key")
	fs.IntVar(&cfg.SSHPort, "ssh-port", 0, "ssh port (0 = ~/.ssh/config's Port, then 22)")
	fs.StringVar(&cfg.KnownHosts, "ssh-known-hosts", "", "known_hosts path (defaults to ~/.ssh/known_hosts)")
	fs.BoolVar(&cfg.SSHInsecure, "ssh-insecure-host-key", false, "skip host key verification (not recommended)")
	fs.IntVar(&cfg.SSHTimeoutSec, "ssh-timeout-sec", 10, "ssh connect timeout, in seconds")

	fs.BoolVar(&cfg.Start, "start", false, "start a shut-off source in paused mode so it can be read")
	fs.BoolVar(&cfg.Reinit, "reinit", false, "discard the replica and do a full sync")
	fs.BoolVar(&cfg.ForceClean, "force-clean", false, "-reinit for a wedged target; also drops the domain and role interlock")
	fs.IntVar(&cfg.ReinitAfterFailures, "reinit-after-failures", 0, "force a full sync after N consecutive failures, or after a failed first sync (0 disables)")
	fs.BoolVar(&cfg.IgnoreExternalSnapshot, "ignore-external-snapshot", false, "skip the run entirely if the source has an external snapshot")
	fs.IntVar(&cfg.TimestampToleranceSec, "timestamp-tolerance-sec", 0, "seconds the replica's mtime may lead the recorded sync time (see HOWTO)")

	fs.StringVar(&cfg.TargetDiskPath, "target-disk-path", "", "directory for the replica's disks on the target")
	fs.StringVar(&cfg.TargetRuntimeDir, "target-runtime-dir", util.TargetRuntimeDir, "directory on the TARGET for the exports' sockets and pidfiles; never one it polyinstantiates -- see HOWTO")
	fs.StringVar(&cfg.ReplacedDiskAction, "replaced-disk-action", replacedDiskRename, fmt.Sprintf("what -reinit does with the disk it replaces: %s|%s", replacedDiskRename, replacedDiskDelete))
	cfg.IgnoreDisk, cfg.DropDisk = &diskSet{}, &diskSet{}
	fs.Var(cfg.IgnoreDisk, "ignore-disk", "disk(s) not to replicate, by target dev; kept in the replica's definition as declared")
	fs.Var(cfg.DropDisk, "drop-disk", "disk(s) not to replicate, by target dev; removed from the replica's definition")
	fs.StringVar(&cfg.TargetDiskOwner, "target-disk-owner", util.DiskOwnerAuto, fmt.Sprintf("owner for disks created on the target: %s|%s|user[:group]|:group", util.DiskOwnerAuto, util.DiskOwnerOff))

	fs.StringVar(&cfg.BridgeHelperPath, "bridge-helper-path", "/usr/bin/vmsync-bridge-helper", "path to vmsync-bridge-helper on the remote host")
	fs.BoolVar(&cfg.UseSSH, "use-ssh", false, "tunnel bridged traffic through the existing ssh connection; needs -compress or -netbuffer, and is refused without one")
	fs.IntVar(&cfg.IODepth, "io-depth", 8, "NBD read/write pairs kept in flight during the copy")

	fs.StringVar(&cfg.SourceNBDBind, "source-nbd-bind", "0.0.0.0", "bind address for the source's backup export")
	fs.StringVar(&cfg.SourceNBDPortSpec, "source-nbd-port", portalloc.DefaultSourceSpec, "port range for the source export; one port pins where it starts")
	fs.StringVar(&cfg.SourceNBDHost, "source-nbd-host", "", "host to reach the source export on (defaults from -source-uri)")
	fs.StringVar(&cfg.TargetNBDBind, "target-nbd-bind", "0.0.0.0", "bind address for the target's qemu-nbd exports")
	fs.StringVar(&cfg.TargetNBDPortSpec, "target-nbd-port", portalloc.DefaultTargetSpec, "port range for the target exports; one port pins where they start")
	fs.StringVar(&cfg.TargetNBDHost, "target-nbd-host", "", "host to reach the target exports on (defaults from -target-uri)")

	fs.StringVar(&cfg.Verify, "verify", "", "read the replica back and compare it with the source: fast|full|qemu-img")
	fs.BoolVar(&cfg.VerifyFailureReinit, "verify-failure-reinit", false, "on a verify mismatch, recopy once and verify again; needs -verify")
	fs.BoolVar(&cfg.NoChecksum, "no-checksum", false, "disable the pre-commit integrity check, which is ON by default")

	fs.StringVar(&cfg.Retention, "retention", "", "keep COUNT,INTERVAL point-in-time copies of the replica (e.g. 24,3h)")
	fs.StringVar(&cfg.ReclaimLeftoversAfter, "reclaim-leftovers-after", "", "remove disks a -reinit renamed aside, and restore leftovers, once older than this (e.g. 720h); unset only reports them")
	fs.StringVar(&cfg.CloneRestorePointTo, "clone-to", "", "directory on the target for -clone-restore-point's copies")
	fs.BoolVar(&cfg.ForceRestore, "force-restore", false, "carry out -restore-restore-point instead of only assessing it")
	fs.StringVar(&cfg.RestoredBy, "restored-by", "", "who asked for the rollback, recorded on the domain")

	fs.BoolVar(&cfg.Promote, "promote", false, "make the replica live; must run on the replica's own host")
	fs.BoolVar(&cfg.Invert, "invert", false, "reverse a pair's direction after a failover; run on the old source")
	fs.BoolVar(&cfg.ShutdownDomain, "shutdown-domain", false, "stop a domain and pause its replication (the planned-failover half)")
	fs.BoolVar(&cfg.FenceDomain, "fence-domain", false, "stop a domain because a peer was promoted over it; records role=fenced")
	fs.BoolVar(&cfg.ReadFence, "read-fence", false, "ask a peer whether its promotion fenced this host; prints JSON")
	fs.StringVar(&cfg.UpdateRole, "update-role", "", "set a domain's replication role and exit: "+strings.Join(libvirtsync.ValidRoles, "|"))
	fs.BoolVar(&cfg.ReleasePromotion, libvirtsync.FlagReleasePromotion, false, "declare that a copy which served live holds disposable data, and exit; refuses while it is running")
	fs.BoolVar(&cfg.BreakTargetLock, "break-target-lock", false, "clear a target-side run lock whose holder is gone, and exit; refuses unless it can prove that")
	fs.StringVar(&cfg.RemoteLockLease, "remote-lock-lease", "", "how long the target holds its run lock after this run stops heartbeating (default 90s); needs vmsync-bridge-helper there")
	fs.BoolVar(&cfg.ListRestorePoints, "list-restore-points", false, "list the restore points kept on the target and exit")
	fs.StringVar(&cfg.CloneRestorePoint, "clone-restore-point", "", "copy one restore point's disks to -clone-to and exit")
	fs.StringVar(&cfg.RestoreRestorePoint, "restore-restore-point", "", "put a restore point back over the replica; needs -force-restore")
	fs.StringVar(&cfg.ExplainDomain, "explain-domain", "", "print this host's record of one domain: its replica_incomplete marker and its recent actions")

	fs.StringVar(&cfg.PromoteMode, "promote-mode", string(failover.ModeForced), fmt.Sprintf("recorded with a promotion: %s|%s", failover.ModePlanned, failover.ModeForced))
	fs.StringVar(&cfg.PromotedBy, "promoted-by", "", "who performed the promotion, recorded for attribution")
	fs.BoolVar(&cfg.ForcePromote, "force-promote", false, "promote even when the target does not look like a usable replica")
	fs.IntVar(&cfg.ShutdownTimeoutSec, "shutdown-timeout-sec", 300, "seconds -shutdown-domain/-fence-domain waits for a clean guest shutdown")
	fs.IntVar(&cfg.FreezeTimeoutSec, "freeze-timeout", defaultFreezeTimeoutSec, "seconds the source guest may stay frozen; past it the guest is thawed and the run fails (see HOWTO)")

	fs.StringVar(&cfg.PrometheusTextfile, "prometheus-textfile", "", "write metrics to this path in Prometheus textfile-collector format")
	fs.StringVar(&cfg.ResultJSON, "result-json", "", "write this run's degradations to this path as JSON")
	fs.StringVar(&cfg.RunID, "run-id", "", "opaque id recorded in the run lock, for a supervising agent")
	fs.StringVar(&cfg.ActionID, "action-id", "", "correlation id for this action, joining its journal records to the domain's own markers (minted when absent)")
	fs.StringVar(&cfg.Journal, "journal", journalLevelActions, fmt.Sprintf("action journal beside the replica's disks: %s|%s", journalLevelActions, journalLevelOff))
	fs.BoolVar(&cfg.Debug, "debug", false, "enable debug logging")
	fs.BoolVar(&cfg.ShowVersion, "v", false, "print the version and exit")
	fs.BoolVar(&cfg.ShowVersion, "version", false, "print the version and exit")
	fs.StringVar(&cfg.TestFault, "test", "", "FOR TESTING ONLY: inject a deliberate fault; two CORRUPT DATA (see HOWTO)")

	compressArg = &optionalValueFlag{bareDefault: "s2"}
	fenceSourceArg = &optionalValueFlag{bareDefault: fenceSourceAuto}
	netBufferArg = &optionalValueFlag{bareDefault: "128k,1G"}
	fs.Var(compressArg, "compress", "compress NBD traffic: zstd|s2 (bare = s2); needs the bridge helper on the target")
	// No flag default, deliberately: one literal cannot be right for both
	// algorithms. "3" is a valid zstd level and an invalid s2 mode, "better"
	// is the reverse -- so whichever were declared, --help would print a
	// value the other algorithm refuses outright. Left empty, Go omits the
	// "(default ...)" clause altogether and the one-liner states both, which
	// is the only accurate thing to say before -compress is known.
	// streamrelay.ResolveLevel turns empty into the right one.
	fs.StringVar(&cfg.CompressLevel, "compress-level", "", "zstd 1-19 (default 3), or s2 default|better|best (default better)")
	fs.Var(netBufferArg, "netbuffer", "buffer bridge traffic, as <blocksize>,<buffersize> (bare = 128k,1G); needs the bridge helper on the target")
	fs.Var(fenceSourceArg, "fence-source", "with -promote: arm a fence on the displaced source (bare = from replica_source)")

	return compressArg, fenceSourceArg, netBufferArg
}
