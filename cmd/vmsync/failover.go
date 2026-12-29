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
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path"
	"path/filepath"
	"strconv"
	"strings"
	"time"

	"vmsync/pkg/disk"
	"vmsync/pkg/failover"
	"vmsync/pkg/libvirtsync"
	"vmsync/pkg/trace"
	"vmsync/pkg/util"

	"libvirt.org/go/libvirt"
)

// The failover modes run where the domain they act on lives, and refuse a
// remote URI.
//
// That is a deliberate restriction, not a missing feature. Promotion has to
// work when the primary site is unreachable, so it cannot depend on
// reaching anything; running it on the target host means it needs no
// network at all beyond the local libvirt socket. It also keeps the
// credential graph as it is: every SSH path this system provisions runs
// source->target, and a DR host holding credentials that can shut down
// production VMs is a much worse thing to own than a small restriction on
// where a command may be typed.
//
// A planned failover is therefore two local operations rather than one
// remote one: -shutdown-domain on the source's own host, then -promote on
// the target's. The control plane sequences them; each runs where it needs
// no credentials it does not already have.
// THE QUESTION IS "IS THIS MACHINE", NOT "IS THIS NOT SSH". They are
// different, and answering the second one here let every non-ssh remote
// transport through: qemu+tcp://, qemu+tls:// with or without its port,
// a bare qemu://host/ and qemu+ext:// all passed a gate whose entire
// purpose is that no network is involved. Five of libvirt's twelve
// transports, all of them a remote hypervisor.
//
// What that cost is not theoretical, because the verbs behind this gate go
// on to mix that remote libvirt with LOCAL state. runPromote takes
// util.AcquireRunLock on the host vmsync is running on, so a sync driving
// that replica holds its lock on the other machine and contends with
// nothing; disk-presence evidence is read from the wrong machine's files;
// and -invert, through dropCheckpointsOffline below, reads the REMOTE
// domain's disk paths out of its definition and then runs qemu-img
// bitmap --remove against those paths HERE. The collision is the PATH,
// not the domain name, which makes it likelier rather than less: a
// symmetric DR pair lays its images out the same way on both hosts.
//
// uriRunsCommandsLocally (restorepoints.go) is the predicate that already
// asked this correctly, and its own comment names this exact hazard --
// "qemu+tcp://otherhost/system is neither ssh nor local". It was one file
// away the whole time. requirelocaluri_test.go pins that the two keep
// agreeing, because a disagreement means one verb acting locally while
// another refuses to, on the same URI in the same incident.
//
// Conservative by construction: it recognises only an empty host, localhost
// and the loopback addresses, so qemu+tcp://<this machine's own name>/
// is refused too. That is the right direction for a gate -- the remedy is
// qemu:///system, which is what the error says.
func requireLocalURI(uri, flagName string) error {
	if uriRunsCommandsLocally(uri) {
		return nil
	}
	return fmt.Errorf("%s names %q, which is not this machine: %s must be a LOCAL libvirt URI (for example qemu:///system). This command acts on the host it runs on, so that it works when the other site is unreachable and needs no credentials to reach it -- pointed at a remote hypervisor it would read and lock the wrong machine's state",
		flagName, uri, flagName)
}

// promoteTargetState maps what was observed of a replica onto the input the
// decision in pkg/failover is made from.
//
// A function of its own, and pure, because this mapping is a safety boundary
// that nothing could otherwise test: reaching it inside runPromote needs a
// libvirt connection, a run lock and a real domain, so on any machine
// without those it simply is not exercised. A field quietly missing from the
// literal below therefore costs nothing at build time and disables a refusal
// at run time -- which is exactly what happened to the verify verdict, whose
// gate sat in pkg/failover being tested against hand-built inputs while no
// production promotion ever carried the field to it. Adding a field to
// failover.TargetState means adding it here, and the test beside this file
// is what says so out loud.
//
// disksPresent and overlayPresent are passed in rather than read here for
// the same reason: they come from the filesystem, and a pure function is
// worth more than the small saving of fetching them itself.
//
// CALLERS MUST ALREADY HOLD THIS TARGET'S RUN LOCK. SyncInFlight is reported
// false on the strength of that alone, so calling this without the lock
// manufactures the one piece of evidence AssessPromote refuses to let
// -force-promote override, and a replica being written right now would be
// assessed as quietly promotable. Inside runPromote the lock is taken a few
// lines above; anywhere else it has to be checked deliberately.
func promoteTargetState(st libvirtsync.FailoverState, disksPresent, overlayPresent bool) failover.TargetState {
	return failover.TargetState{
		Role:             st.Role,
		LastCheckpoint:   st.LastCheckpoint,
		LastSyncUnix:     st.LastSyncUnix,
		CheckpointAtUnix: st.CheckpointAtUnix,
		ReplicaSource:    st.ReplicaSource,
		FailureCount:     st.FailureCount,
		DisksPresent:     disksPresent,
		OverlayPresent:   overlayPresent,
		// The run lock the caller took on this target already proved no sync
		// is writing this domain: it could not have been acquired otherwise.
		SyncInFlight: false,
		Active:       st.Active,
		// Written by the sync that produced this replica: the source was
		// already stopped when its checkpoint was taken, so nothing was
		// written afterwards. This is what turns "planned failover" from a
		// claim into a measurement.
		SourceStoppedAtSync: st.SourceStoppedAtSync,
		// A -verify run compared this replica against its own source and
		// found them differing, and nothing has cleared the finding since.
		// Every other field here describes whether replication RAN; this one
		// describes what it produced, so leaving it out does not make the
		// promotion slightly less informed -- it removes the only check that
		// distinguishes a replica that may be stale from one already known
		// to be wrong.
		VerifyState:    st.VerifyState,
		VerifyFailedAt: st.VerifyFailedAt,
		// The record a full copy left when it started rewriting these disks
		// and never came back. Carried raw: pkg/failover decides what it
		// means, including what an unreadable one means.
		//
		// This is the field that closes the -reinit hole. Everything else in
		// this literal describes the replica the interrupted copy REPLACED
		// and reads perfectly healthy, so dropping this line does not make
		// the promotion slightly less informed -- it restores the exact
		// defect CI-02 named, in which -promote accepts a half-written disk
		// and reports a normal data-loss window.
		ReplicaIncomplete: st.ReplicaIncomplete,
		// The record an incremental sync left when it started committing into
		// these disks and nothing recorded that the commit ended. Without
		// this line a base that holds a mix of two points in time is promoted
		// as soon as the delta files beside it are gone, which are the only
		// other trace such a commit leaves.
		ReplicaCommitting: st.ReplicaCommitting,
		// Changes nothing about whether this promotion is allowed; it changes
		// what the plan SAYS about the window, which on a rolled-back replica
		// is the age of a copy somebody chose rather than replication lag.
		RestoredFrom: st.RestoredFrom,
	}
}

// runPromote makes a replica authoritative.
//
// The return is named so the action journal's outcome record can be written
// from a defer and therefore on EVERY path out, including the refusals. A verb
// that journalled its intent and only sometimes its outcome would manufacture
// the one finding the journal exists to report -- an intent with nothing after
// it, which is supposed to mean the process died mid-action.
func runPromote(ctx context.Context, cfg syncConfig) (runErr error) {
	if cfg.TargetURI == "" || cfg.TargetDomain == "" {
		return fmt.Errorf("-promote needs -target-uri and -target-domain naming the replica to promote")
	}
	if err := requireLocalURI(cfg.TargetURI, "-target-uri"); err != nil {
		return err
	}
	mode := failover.Mode(cfg.PromoteMode)
	switch mode {
	case failover.ModePlanned, failover.ModeForced:
	default:
		return fmt.Errorf("-promote-mode must be %q or %q, not %q", failover.ModePlanned, failover.ModeForced, cfg.PromoteMode)
	}

	// The same lock a sync takes on this target, taken locally because this
	// IS the target host. This is the positive interlock against promoting
	// a domain something is currently writing -- far better than inferring
	// it from leftover pid files, and it is why the sync path and this one
	// deliberately compute their lock path through the same helper.
	lock, err := util.AcquireRunLock(runLockDir, targetLockKey(cfg.TargetDomain))
	if err != nil {
		// Naming the holder, because "another vmsync is busy" is not something
		// an operator can act on during a disaster -- and the most likely holder
		// here is a session belonging to a driver that is already gone. The
		// description says which, and says when the lock can be cleared.
		if errors.Is(err, util.ErrLockHeld) {
			return fmt.Errorf("promote %s: the target-side run lock is held -- %s: %w",
				cfg.TargetDomain, util.DescribeLockHolder(runLockDir, targetLockKey(cfg.TargetDomain)), err)
		}
		return fmt.Errorf("promote %s: %w", cfg.TargetDomain, err)
	}
	defer lock.Close()

	// Stamp who holds it, for the reason this function has just demonstrated
	// twelve lines up: the refusal above answers "who has this lock?" with
	// DescribeLockHolder, and that answer comes from this stamp. Taking the
	// lock without writing one left a promote attributable to nobody -- so a
	// sync or a restore blocked by a promote in progress was told the holder
	// was unattributable, and a -break-target-lock run was left to hunt the
	// sshd session by hand.
	//
	// Worse than nothing, in fact: acquisition never truncates the file, so a
	// previous holder's stamp survives underneath this one. The blocked caller
	// is then shown a DEAD process's identity while a live promotion holds the
	// lock -- and, before DescribeLockHolder learned to probe the lock itself,
	// was told that lock was stale and safe to break.
	//
	// Best-effort, as everywhere else this is written: provenance, not
	// correctness, and refusing to promote during a disaster because a
	// diagnostic could not be written would be the wrong trade.
	if err := util.WriteRunLockIdentity(lock, util.NewRunLockIdentity("promote", cfg.SourceDomain,
		util.ReplicaHost(cfg.TargetURI, cfg.LocalHostName)+":"+cfg.TargetDomain,
		cfg.ActionID, time.Now().Unix())); err != nil {
		trace.Warning("could not record this promotion's identity in the target run lock; anything blocked by it will be told the holder is unattributable",
			"vm", cfg.TargetDomain, "error", err)
	}

	mgr, err := libvirtsync.Connect(cfg.TargetURI)
	if err != nil {
		return fmt.Errorf("connect to libvirt at %s: %w", cfg.TargetURI, err)
	}
	defer mgr.Close()

	st, err := libvirtsync.ReadFailoverState(mgr, cfg.TargetDomain)
	if err != nil {
		return err
	}
	if !st.Exists {
		return fmt.Errorf("no domain named %s on this host -- there is nothing here to promote", cfg.TargetDomain)
	}

	// Journalled from here, which is the earliest point the journal's location
	// is knowable: it lives beside this domain's disks, and the domain has
	// just been confirmed to exist. Deliberately BEFORE the assessment rather
	// than after it, so a promotion that is REFUSED is recorded too --
	// "somebody tried to promote this replica three times and was stopped each
	// time" is exactly the history an incident review needs, and it is
	// invisible everywhere else once the terminal is closed.
	journal := newLocalDomainRecorder(cfg, mgr, cfg.TargetURI, cfg.TargetDomain)
	journal.Intent(ctx, journalVerbPromote, map[string]string{
		"promote_mode": string(mode),
		"force":        strconv.FormatBool(cfg.ForcePromote),
		"start":        strconv.FormatBool(cfg.Start),
		"fence_source": cfg.FenceSource,
		"was_role":     st.Role,
	})
	defer func() { finishAction(ctx, journal, runErr, nil) }()

	disksPresent, overlayPresent, err := inspectReplicaDisks(mgr, cfg.TargetDomain)
	if err != nil {
		// Refusing rather than assuming the worst or the best: this feeds a
		// safety check, and a check fed by a guess is not a check.
		return fmt.Errorf("could not inspect %s's disk files, so its replica cannot be corroborated: %w", cfg.TargetDomain, err)
	}

	plan, err := failover.AssessPromote(promoteTargetState(st, disksPresent, overlayPresent), failover.PromoteOptions{
		Mode:    mode,
		Start:   cfg.Start,
		Force:   cfg.ForcePromote,
		NowUnix: time.Now().Unix(),
	})
	if err != nil {
		return fmt.Errorf("refusing to promote %s: %w", cfg.TargetDomain, err)
	}

	for _, n := range plan.Notes {
		trace.Warning("promote", "vm", cfg.TargetDomain, "note", n)
	}

	// Resolved before either branch, because arming is useful in both. The
	// recovery case is real and not rare: promote, then notice the source is
	// still serving, then re-run with -fence-source. That domain is already
	// promoted, so nothing below would write -- and the operator would be
	// left with no way to arm a fence short of demoting and promoting again.
	fenced, err := resolveFenceSource(cfg.FenceSource, plan.PromotedFrom, st.ReplicaSource)
	if err != nil {
		return fmt.Errorf("refusing to promote %s: %w", cfg.TargetDomain, err)
	}

	if plan.AlreadyPromoted {
		trace.Info("domain is already promoted; leaving its promotion record untouched", "vm", cfg.TargetDomain)
		if fenced != "" {
			// Only the fence fields. The promotion's own timestamp and
			// actor stay exactly as the original promotion left them --
			// that record describes when the failover happened, and a
			// later fence does not change that.
			updates, err := fenceUpdates(fenced, cfg.PromotedBy)
			if err != nil {
				return err
			}
			if err := libvirtsync.ApplyMetadata(mgr, cfg.TargetDomain, updates); err != nil {
				return fmt.Errorf("arm a fence on the already-promoted %s: %w", cfg.TargetDomain, err)
			}
			trace.Info("armed a fence against the displaced source on an already-promoted domain",
				"vm", cfg.TargetDomain, "fence_source", fenced)
		}
	} else if plan.WriteMetadata {
		// Metadata BEFORE the domain is started, always. If this process
		// dies between the two the domain is marked promoted but not
		// running -- visible, safe, and already protected by
		// TargetRoleAllowsSync. The other order would leave a RUNNING
		// domain still marked as an ordinary replica, which the next
		// scheduled sync would overwrite underneath a live workload.
		promotedAt := strconv.FormatInt(time.Now().Unix(), 10)
		updates := map[string]string{
			libvirtsync.MetadataFieldReplicationRole: libvirtsync.RolePromoted,
			libvirtsync.MetadataFieldPromotedAt:      promotedAt,
			libvirtsync.MetadataFieldPromotionMode:   string(mode),
			// The durable half of the promotion record, written in the SAME
			// call and from the SAME clock reading as promoted_at, so the two
			// can never disagree about when this copy took over.
			//
			// It is here, before the domain is started, rather than after a
			// successful start, for the reason the whole block is: a process
			// that dies between the two must leave a domain that is OVER-
			// protected, not under-protected. Written after the start, a
			// promotion interrupted at the wrong instant would leave a running
			// guest whose disks nothing recognises as having served -- which is
			// exactly the state one -force-clean discards. The cost of the
			// other direction is a drill that never booted leaving a trace
			// behind, and that costs one -release-promotion.
			libvirtsync.MetadataFieldLastPromotedAt: promotedAt,
		}
		if plan.PromotedFrom != "" {
			updates[libvirtsync.MetadataFieldPromotedFrom] = plan.PromotedFrom
		}
		if cfg.PromotedBy != "" {
			updates[libvirtsync.MetadataFieldPromotedBy] = cfg.PromotedBy
		}

		// Arming in the SAME write as the promotion record is the point.
		// Two writes could leave a domain promoted with no fence (the split
		// brain the operator asked to prevent) or -- worse -- a fence with
		// no promotion, which is a token authorising a shutdown that
		// nothing justifies. One metadata call makes both true or neither.
		if fenced != "" {
			armed, err := fenceUpdates(fenced, cfg.PromotedBy)
			if err != nil {
				return err
			}
			for k, v := range armed {
				updates[k] = v
			}
		}

		if err := libvirtsync.ApplyMetadata(mgr, cfg.TargetDomain, updates); err != nil {
			return fmt.Errorf("record the promotion on %s: %w", cfg.TargetDomain, err)
		}
		trace.Info("promoted", "vm", cfg.TargetDomain, "mode", mode,
			"from", plan.PromotedFrom, "by", cfg.PromotedBy, "data_loss", plan.DataLoss.String())
		if fenced != "" {
			trace.Info("armed a fence against the displaced source; it will shut itself down when its agent next checks, once and only once",
				"vm", cfg.TargetDomain, "fence_source", fenced)
		} else {
			trace.Info("no fence was armed, so the source is free to keep running; pass -fence-source to stop it",
				"vm", cfg.TargetDomain)
		}
	}

	// Autostart follows the role, and a promotion is the one transition where
	// it comes back ON. This domain is production now, so it gets what its
	// source had -- read from the record the last sync left here, because by
	// the time anybody promotes, the source is usually gone and this is the
	// only surviving evidence of what the operator wanted.
	//
	// After the metadata write above, never before: the safe failure on this
	// direction is "recorded as promoted but will not boot by itself", which
	// is visible and one command to fix. The other order risks a domain that
	// autostarts with nothing recording that it was ever promoted.
	//
	// Run unconditionally rather than inside the WriteMetadata branch, so a
	// re-run against an already-promoted domain converges instead of leaving
	// the flag at whatever a half-finished earlier attempt left.
	//
	// Not stripped afterwards, deliberately: -update-role=target is the
	// documented remedy for an unwanted promotion, and it turns autostart back
	// off. Keeping the record means a later re-promotion still knows what the
	// source wanted, instead of falling back to "unknown" and silently
	// refusing to start production a second time.
	promotedIntent, intentErr := libvirtsync.ReadDomainMetadataField(mgr, cfg.TargetDomain, libvirtsync.MetadataFieldAutostartIntent)
	if intentErr != nil {
		promotedIntent = libvirtsync.AutostartIntentUnknown
	}
	if changed, err := libvirtsync.ApplyAutostartForRole(mgr, cfg.TargetDomain, libvirtsync.RolePromoted, promotedIntent); err != nil {
		trace.Warning("the promotion is recorded but this domain's autostart flag could not be set; check it by hand, or it may not come back after a reboot of this host",
			"vm", cfg.TargetDomain, "autostart_intent", promotedIntent, "error", err)
	} else if changed {
		trace.Info("enabled autostart on the promoted domain, matching what its source was set to",
			"vm", cfg.TargetDomain)
	} else if promotedIntent != libvirtsync.AutostartIntentYes {
		// Said out loud rather than left silent. Not starting is the correct
		// answer here -- either the source genuinely was not set to autostart,
		// or nobody could tell -- but an operator who reboots this host during
		// a failover and finds production down deserves to have been told
		// which of those it was, at promotion time.
		reason := "its source was not set to autostart either"
		if promotedIntent != libvirtsync.AutostartIntentNo {
			reason = "the source's setting was never successfully read, so vmsync will not start it on a guess"
		}
		trace.Warning("this domain will NOT start automatically if the host reboots: "+reason+". Set it with 'virsh autostart' if that is wrong",
			"vm", cfg.TargetDomain, "autostart_intent", promotedIntent)
	}

	if plan.StartDomain {
		if err := libvirtsync.StartDomain(mgr, cfg.TargetDomain); err != nil {
			return fmt.Errorf("promotion of %s was recorded but the domain did not start: %w", cfg.TargetDomain, err)
		}
	} else if cfg.Start {
		trace.Info("domain is already running", "vm", cfg.TargetDomain)
	} else {
		trace.Warning("the promotion is recorded but the domain was NOT started; pass -start, or start it yourself", "vm", cfg.TargetDomain)
	}
	return nil
}

// fenceReport is what -read-fence prints: everything a displaced source
// needs to decide whether to stop itself, and nothing else.
//
// Deliberately the raw observation rather than a verdict. The decision needs
// one input this command cannot see -- whether this fence was acted on
// before, which lives in the agent's durable ledger -- so computing a verdict
// here would produce an authoritative-looking answer that is missing the
// condition preventing a token from firing twice.
type fenceReport struct {
	// Reachable distinguishes "the peer says there is no fence" from "the
	// peer could not be asked". The difference is the whole point: a
	// partition is EXACTLY when a promotion is most likely to have happened
	// and least likely to be visible, and treating silence as "no fence"
	// keeps this domain running, which is the safe direction. Treating it as
	// a fence would shut down a healthy primary every time a link flapped.
	Reachable bool   `json:"reachable"`
	Error     string `json:"error,omitempty"`

	TargetRef    string              `json:"target_ref"`
	TargetRole   string              `json:"target_role,omitempty"`
	TargetActive bool                `json:"target_active"`
	Fence        failover.FenceToken `json:"fence"`
}

// runReadFence reports the fence a peer's promotion armed, if any.
//
// The one failover mode that takes a REMOTE uri, and the only one that
// needs to: it asks the other site a question rather than acting on this
// one. It reads and prints; it changes nothing anywhere. The shutdown that
// may follow is a separate, deliberate step by the caller -- which is what
// lets the agent record its intent in the ledger between the two.
func runReadFence(cfg syncConfig) error {
	if cfg.TargetURI == "" || cfg.TargetDomain == "" {
		return fmt.Errorf("-read-fence needs -target-uri and -target-domain naming the PROMOTED peer to ask")
	}

	rep := fenceReport{
		// ReplicaHost, not HostFromURIOrLocal: this reference is an identity
		// written for another machine to read and compare, not an address to
		// dial. The two differ exactly where it matters -- a local uri
		// resolves to a loopback literal, which names every host and so
		// identifies none.
		TargetRef: libvirtsync.ReplicaEntry(util.ReplicaHost(cfg.TargetURI, cfg.LocalHostName), cfg.TargetDomain),
	}

	// An unreachable peer is a normal answer here, not an error: it is
	// reported as unreachable on stdout and the command still succeeds, so
	// the caller can tell the two apart without parsing an error string or
	// mapping an exit code. Exiting non-zero would make every network blip
	// look like a broken invocation.
	mgr, err := libvirtsync.Connect(cfg.TargetURI)
	if err != nil {
		rep.Error = err.Error()
		return printFenceReport(rep)
	}
	defer mgr.Close()

	st, err := libvirtsync.ReadFailoverState(mgr, cfg.TargetDomain)
	if err != nil {
		rep.Error = err.Error()
		return printFenceReport(rep)
	}
	rep.Reachable = true
	if !st.Exists {
		// Reached the host, and the domain is not there. Not an error and
		// emphatically not a fence: a peer with no such domain has promoted
		// nothing.
		return printFenceReport(rep)
	}
	rep.TargetRole = st.Role
	rep.TargetActive = st.Active
	rep.Fence = st.Fence
	return printFenceReport(rep)
}

func printFenceReport(rep fenceReport) error {
	out, err := json.Marshal(rep)
	if err != nil {
		return fmt.Errorf("encode the fence report: %w", err)
	}
	fmt.Println(string(out))
	return nil
}

// resolveFenceSource turns the -fence-source flag into the reference to
// write, or "" for no fence at all.
//
// candidates are the references worth using for bare -fence-source, best
// first: the promotion's own corroborated promoted_from, then the target's
// raw replica_source. Both come from the target's metadata; neither is
// invented here, because a fence naming the wrong host would shut down an
// uninvolved production VM.
func resolveFenceSource(flagValue string, candidates ...string) (string, error) {
	flagValue = strings.TrimSpace(flagValue)
	if flagValue == "" {
		return "", nil
	}
	if flagValue != fenceSourceAuto {
		// An explicit reference. Validated for shape only: whether the host
		// exists is not knowable from here, and the fence is addressed
		// anyway -- a source only ever acts on a token naming itself, so a
		// typo produces a fence nobody honours rather than a wrong shutdown.
		if _, _, ok := splitReplicaRef(flagValue); !ok {
			return "", fmt.Errorf("-fence-source %q is not a host:domain reference", flagValue)
		}
		return flagValue, nil
	}
	for _, c := range candidates {
		if c = strings.TrimSpace(c); c != "" {
			if _, _, ok := splitReplicaRef(c); ok {
				return c, nil
			}
		}
	}
	// Refusing rather than quietly promoting without a fence. The operator
	// asked for one; silently not arming it would leave them believing the
	// source had been dealt with when nothing will ever stop it.
	return "", fmt.Errorf(
		"-fence-source was asked to work out the source by itself, but this domain records no usable replica_source; name it explicitly, as -fence-source=host:domain")
}

// fenceUpdates builds the metadata a fence is made of.
func fenceUpdates(source, by string) (map[string]string, error) {
	id, err := failover.NewFenceID()
	if err != nil {
		return nil, fmt.Errorf("arm a fence: %w", err)
	}
	updates := map[string]string{
		libvirtsync.MetadataFieldFenceID:      id,
		libvirtsync.MetadataFieldFenceSource:  source,
		libvirtsync.MetadataFieldFenceArmedAt: strconv.FormatInt(time.Now().Unix(), 10),
	}
	if by != "" {
		updates[libvirtsync.MetadataFieldFenceArmedBy] = by
	}
	return updates, nil
}

// splitReplicaRef checks a "host:domain" reference has both halves.
func splitReplicaRef(ref string) (host, domain string, ok bool) {
	i := strings.LastIndex(ref, ":")
	if i <= 0 || i == len(ref)-1 {
		return "", "", false
	}
	return ref[:i], ref[i+1:], true
}

// inspectReplicaDisks reports whether every disk file the domain refers to
// exists, and whether an uncommitted incremental overlay was left behind.
//
// The overlay check is a glob for the "<disk>_<bitmap>" files the sync path
// writes and then commits: their presence means a copy was interrupted
// between writing and committing, so the disk beside them is mid-update.
func inspectReplicaDisks(mgr *libvirtsync.Manager, domainName string) (present bool, overlay bool, err error) {
	dom, err := mgr.LookupDomain(domainName)
	if err != nil {
		return false, false, err
	}
	defer dom.Free()

	domXML, err := dom.GetXMLDesc(0)
	if err != nil {
		return false, false, fmt.Errorf("read domain xml: %w", err)
	}
	disks, err := disk.ParseQcowDisks(domXML)
	if err != nil {
		return false, false, fmt.Errorf("parse disks: %w", err)
	}
	if len(disks) == 0 {
		return false, false, fmt.Errorf("the domain definition lists no qcow2 disks")
	}

	present = true
	for _, d := range disks {
		if _, statErr := os.Stat(d.Source); statErr != nil {
			trace.Warning("replica disk is missing", "vm", domainName, "path", d.Source, "error", statErr)
			present = false
			continue
		}
		matches, globErr := filepath.Glob(d.Source + "_*")
		if globErr == nil && len(matches) > 0 {
			trace.Warning("an uncommitted incremental overlay is present", "vm", domainName, "path", matches[0])
			overlay = true
		}
	}
	return present, overlay, nil
}

// runShutdownDomain stops a domain cleanly and marks its replication
// paused, on the host it runs on.
//
// The source half of a PLANNED failover: a person decided this, and paused
// says so. Separate from -promote so each half runs where its credentials
// already reach; see requireLocalURI.
func runShutdownDomain(ctx context.Context, cfg syncConfig) error {
	return shutdownAndMark(ctx, cfg, "-shutdown-domain", libvirtsync.RolePaused)
}

// runFenceDomain is the same shutdown carried out by an automatic FENCE, and
// it records RoleFenced instead.
//
// Its own mode rather than a modifier on -shutdown-domain, because a fence is
// its own operation -- a peer of -promote and -invert, not a variant of a
// planned shutdown. The two differ in the one thing only the caller can know:
// whether a person chose this. Everything they DO is identical, which is why
// they share shutdownAndMark rather than being told apart by a flag inside it;
// vmsync-agent's fence path calls this instead of reimplementing a second,
// subtly different shutdown.
func runFenceDomain(ctx context.Context, cfg syncConfig) error {
	return shutdownAndMark(ctx, cfg, "-fence-domain", libvirtsync.RoleFenced)
}

// shutdownAndMark stops a domain and records why its replication stopped.
//
// role is the whole difference between the two callers, and it is a parameter
// rather than a branch so that neither mode can drift from the other in
// anything else.
//
// The return is named so the journal's outcome record is written on every path
// out -- including the one where the shutdown failed and the role was recorded
// anyway, which is the outcome most worth having a record of.

// roleToRecord decides which replication role a shutdown actually writes, given
// what it was asked for and what the domain already carries.
//
// Pure, and its own function, because it is the one decision in shutdownAndMark
// that is not I/O -- and because getting it wrong is silent. It answers exactly
// one question: may a pause overwrite a fence?
//
// It may not. `fenced` and `paused` both mean "not replicating", but only
// `fenced` carries the claim that a PEER TOOK OVER and is serving this VM, and
// that claim is the witness a still-running fenced domain is recognised by --
// the agent's sweep, vmsync_agent_fenced_running, the console's alarm and
// inventory.Assess all key on it. None of them can infer it from `paused`,
// because a running domain whose replication was paused by hand is an ordinary
// state with one live copy.
//
// What made this necessary: the documented remedy for a fence that did not stop
// the guest is to shut the domain down, the console offers exactly that on
// exactly those rows, and shutdownAndMark writes the role whether or not the
// shutdown worked. Against the guest that was already ignoring ACPI, following
// the advice turned `fenced` into `paused` and every alarm went quiet while both
// copies stayed live -- the same fault one click later, under a role nothing
// watches.
//
// Only this one direction is blocked. An explicit -update-role is how an operator
// says a fence is resolved, and it does not come through here.
func roleToRecord(requested, current string) string {
	if requested == libvirtsync.RolePaused && current == libvirtsync.RoleFenced {
		return libvirtsync.RoleFenced
	}
	return requested
}

func shutdownAndMark(ctx context.Context, cfg syncConfig, mode, role string) (runErr error) {
	if cfg.TargetURI == "" || cfg.TargetDomain == "" {
		return fmt.Errorf("%s needs -target-uri and -target-domain naming the domain to stop", mode)
	}
	if err := requireLocalURI(cfg.TargetURI, "-target-uri"); err != nil {
		return err
	}

	mgr, err := libvirtsync.Connect(cfg.TargetURI)
	if err != nil {
		return fmt.Errorf("connect to libvirt at %s: %w", cfg.TargetURI, err)
	}
	defer mgr.Close()

	// Before the ACPI request goes out, because that is the point of no
	// return for a guest: from here on the domain may stop at any moment, and
	// a run interrupted between the shutdown and the role write leaves a
	// stopped domain with nothing recording why. The intent is the only thing
	// that then says a fence was in progress.
	verb := journalVerbShutdownDomain
	if role == libvirtsync.RoleFenced {
		verb = journalVerbFenceDomain
	}
	journal := newLocalDomainRecorder(cfg, mgr, cfg.TargetURI, cfg.TargetDomain)
	journal.Intent(ctx, verb, map[string]string{
		"flag":             mode,
		"role":             role,
		"shutdown_timeout": strconv.Itoa(cfg.ShutdownTimeoutSec),
	})
	// Carried out of the closure below rather than passed in, because the one
	// thing worth recording beyond success or failure is not known until the role
	// has been written: whether that write discarded an armed fence token. The
	// log says so too, but a log is a terminal and this is the only durable trace
	// that the token ever existed. See SetReplicationRole.
	var droppedFenceID string
	defer func() {
		var detail map[string]string
		if droppedFenceID != "" {
			detail = map[string]string{"dropped_fence_id": droppedFenceID}
		}
		finishAction(ctx, journal, runErr, detail)
	}()

	// The role is recorded even when the shutdown FAILS, and unconditionally
	// -- for a fence and for a planned failover alike.
	//
	// The old code returned on any shutdown error, which read as caution and
	// was the opposite. Every caller of this mode is asking for one thing:
	// stop this domain and suspend its replication. There is no reason to make
	// half of that conditional on the other half succeeding, in an operation
	// whose whole documented shape is convergence (see ShutdownDomain: "the
	// one thing a caller does after a partial failure is run it again").
	//
	// It matters most where it was skipped. When vmsync-agent fences, this
	// domain's peer has already been promoted and is serving; a shutdown that
	// then fails leaves a live split brain, and the replication role is the
	// only thing stopping a sync resuming into or out of it. The agent also
	// latches the fence as acted-on BEFORE launching this, so nothing retried
	// it -- the outcome was a live displaced source, no role recorded, and a
	// fence that would never fire again.
	//
	// A timeout is not "nothing happened", either. The ACPI request was
	// delivered and waited on; a guest that ignores it for the timeout may
	// still stop moments later, at which point a missing role would simply be
	// wrong. Recording it is the convergent answer in both directions.
	shutdownErr := libvirtsync.ShutdownDomain(ctx, mgr, cfg.TargetDomain, time.Duration(cfg.ShutdownTimeoutSec)*time.Second)
	if shutdownErr != nil {
		trace.Error("this domain could not be shut down -- recording its replication role anyway, because if this was a fence its peer is already serving and the role is the only thing stopping replication resuming into a split brain. STOP THIS DOMAIN BY HAND",
			"vm", cfg.TargetDomain, "error", shutdownErr)
	}

	// paused/fenced, never target: this domain has just stopped serving, but
	// nothing has yet decided it is expendable. Marking it a target here would
	// invite a sync to overwrite it before anyone made that call, and the
	// data it holds is the entire reason a planned failover is preferred
	// over a forced one. Inversion is where it becomes a target, deliberately.
	//
	// Which of the two is recorded is the caller's to say, and it is the only
	// thing that differs between them: paused means a person chose this and
	// will resume when ready, fenced means a peer took over and nobody here
	// chose anything.
	// A fence is never downgraded to a pause.
	//
	// `fenced` and `paused` both mean "not replicating", but only `fenced`
	// carries the claim that a PEER TOOK OVER and is serving this VM. That
	// claim is the witness a still-running fenced domain is recognised by --
	// the agent's sweep, the split-brain gauge, the console's warning and
	// inventory.Assess all key on it, and none of them can infer it from
	// `paused`, because a running domain whose replication was paused by hand
	// is an ordinary state with one live copy.
	//
	// Without this, the documented remedy for a failed fence destroyed the
	// evidence of it. The console offers "Shut down cleanly" on exactly these
	// rows (CanShutdown is AgentID plus Active), the agent runs it as
	// -shutdown-domain, and this function writes the role UNCONDITIONALLY --
	// the same property a failed fence relies on. So an operator following the
	// warning, against the guest that was ignoring ACPI in the first place,
	// turned `fenced` into `paused` and every alarm went quiet while both
	// copies stayed live. One click, and the fault reappeared under a role
	// nothing watches.
	//
	// Keeping the stronger record is safe in the other direction too: a
	// -shutdown-domain that DOES stop the guest leaves `fenced` standing, which
	// is true -- a peer is still serving it -- and the domain is no longer
	// running, so nothing alarms. -update-role is how an operator says the
	// fence is resolved, which is the one place that decision belongs.
	//
	// The restore path writes `paused` the same way (restorepoint.MetadataPlan)
	// and is deliberately left alone: a restore refuses a running domain
	// outright, so it cannot produce the live case this guards.
	// Read before deciding, and tolerate a read failure: not being able to see
	// the current role is not a reason to refuse the write, because the write is
	// the thing keeping replication out of a split brain.
	current, rerr := libvirtsync.ReadReplicationRole(mgr, cfg.TargetDomain)
	if rerr != nil {
		trace.Warning("could not read this domain's current replication role before recording the new one; recording it anyway, but a fence already on it cannot be preserved",
			"vm", cfg.TargetDomain, "requested_role", role, "error", rerr)
		current = ""
	}
	if kept := roleToRecord(role, current); kept != role {
		trace.Warning("keeping replication_role=fenced rather than recording paused: a fence already stopped this domain's replication because a peer took over, and that is a stronger statement than an administrative pause. Run -update-role once the failover is resolved",
			"vm", cfg.TargetDomain, "requested_role", role, "kept_role", kept)
		role = kept
	}

	previous, droppedFence, err := libvirtsync.SetReplicationRole(mgr, cfg.TargetDomain, role)
	// BEFORE the error check, not after, and that ordering is the whole reason
	// SetReplicationRole returns three values. It deliberately hands back
	// `previous` and the dropped token ALONGSIDE an error on the autostart
	// failure -- the one path where the metadata write has already happened, so
	// the token is gone and the journal is the only place that will ever say so.
	// Assigning below the error check threw it away on exactly that path.
	droppedFenceID = droppedFence
	if err != nil {
		// The refusal that protects a live copy is not a missing interlock, and
		// the generic message below says it is. Told "nothing is recorded to stop
		// replication resuming" mid-DR, an operator reaches for force.
		if errors.Is(err, libvirtsync.ErrDemotesLiveCopy) {
			return fmt.Errorf("domain %s could not be shut down (%v) and is therefore STILL RUNNING, so vmsync refused to record it as %s: %w -- it stays marked %s, which already refuses every sync, restore and clean over it, and its fence is intact. Stop the guest by hand and re-run this, rather than forcing anything",
				cfg.TargetDomain, shutdownErr, role, err, libvirtsync.RolePromoted)
		}
		if shutdownErr != nil {
			// Both halves failed. Report both: "the fence did not stop it" and
			// "nothing records that" are separate emergencies, and an operator
			// told only the second would not know the domain is still live.
			return fmt.Errorf("domain %s could not be shut down (%v) AND its replication role could not be set to %s: %w -- this domain may still be RUNNING while its peer is promoted, with nothing recorded to stop replication resuming",
				cfg.TargetDomain, shutdownErr, role, err)
		}
		return fmt.Errorf("domain %s was shut down but its replication role could not be set to %s: %w", cfg.TargetDomain, role, err)
	}
	if shutdownErr != nil {
		// The role is recorded, but the fence still failed at its actual job.
		return fmt.Errorf("domain %s was marked %s but could NOT be shut down: %w -- it may still be running while its peer serves; stop it by hand",
			cfg.TargetDomain, role, shutdownErr)
	}
	trace.Info("domain shut down and replication stopped", "vm", cfg.TargetDomain, "role", role, "previous_role", previous)
	return nil
}

// runInvert reverses a pair's direction after a failover.
//
// Runs on the OLD SOURCE's host: that is the end which already has an SSH
// path to the other one, because that is the direction syncs run.
//
// The return is named so the journal's outcome is written on every path out,
// including the half-applied one -- an inversion that made the old source a
// target and then failed to make the promoted end a source is the state a
// re-run has to finish, and the record of it is beside the disks either way.
func runInvert(ctx context.Context, cfg syncConfig) (runErr error) {
	if cfg.SourceURI == "" || cfg.SourceDomain == "" || cfg.TargetURI == "" {
		return fmt.Errorf("-invert needs -source-uri/-source-domain naming the OLD source and -target-uri/-target-domain naming the promoted replica")
	}
	if cfg.TargetDomain == "" {
		cfg.TargetDomain = cfg.SourceDomain
	}

	srcMgr, err := libvirtsync.Connect(cfg.SourceURI)
	if err != nil {
		return fmt.Errorf("connect to the old source at %s: %w", cfg.SourceURI, err)
	}
	defer srcMgr.Close()
	tgtMgr, err := libvirtsync.Connect(cfg.TargetURI)
	if err != nil {
		return fmt.Errorf("connect to the promoted replica at %s: %w", cfg.TargetURI, err)
	}
	defer tgtMgr.Close()

	oldSrc, err := libvirtsync.ReadFailoverState(srcMgr, cfg.SourceDomain)
	if err != nil {
		return err
	}
	if !oldSrc.Exists {
		return fmt.Errorf("no domain named %s at %s", cfg.SourceDomain, cfg.SourceURI)
	}
	promoted, err := libvirtsync.ReadFailoverState(tgtMgr, cfg.TargetDomain)
	if err != nil {
		return err
	}
	if !promoted.Exists {
		return fmt.Errorf("no domain named %s at %s", cfg.TargetDomain, cfg.TargetURI)
	}

	srcHost := util.ReplicaHost(cfg.SourceURI, cfg.LocalHostName)
	tgtHost := util.ReplicaHost(cfg.TargetURI, cfg.LocalHostName)

	// Beside the OLD SOURCE's disks, which are the local ones: this verb runs
	// on that host, and its disks are the set this inversion turns into a
	// replica. The promoted end is on the other side of the network and may be
	// unreachable for anything but libvirt, so it is not where a record can be
	// relied on to land.
	//
	// Before the assessment, so a refused inversion is recorded too: the
	// refusals here are about the pair's state, and a history of them is how
	// somebody works out what that state has been doing.
	journal := newLocalDomainRecorder(cfg, srcMgr, cfg.SourceURI, cfg.SourceDomain)
	journal.Intent(ctx, journalVerbInvert, map[string]string{
		"old_source":    srcHost + ":" + cfg.SourceDomain,
		"promoted":      tgtHost + ":" + cfg.TargetDomain,
		"old_role":      oldSrc.Role,
		"promoted_role": promoted.Role,
	})
	// The armed token this inversion discards, recorded for the reason
	// SetReplicationRole records its own: a fence token's loss is invisible in
	// every other field and no role change restores it. AssessInvert's
	// NewSourceRemovals strips all four fence fields -- correctly, because after
	// an inversion the old source is properly recorded as a replica and there is
	// nothing left to fence -- but it was doing so in complete silence, which is
	// the literal counter-example to "never drop an armed token silently". The id
	// is already in hand from ReadFailoverState.
	var droppedFenceID string
	defer func() {
		var detail map[string]string
		if droppedFenceID != "" {
			detail = map[string]string{"dropped_fence_id": droppedFenceID}
		}
		finishAction(ctx, journal, runErr, detail)
	}()

	plan, err := failover.AssessInvert(failover.PairState{
		OldSource: failover.DomainEnd{
			Host: srcHost, Domain: cfg.SourceDomain, Role: oldSrc.Role, Active: oldSrc.Active,
			ReplicaSource: oldSrc.ReplicaSource, ReplicaTargets: oldSrc.ReplicaTargets,
			HasCheckpoints: oldSrc.HasCheckpoints, LastPromotedAt: oldSrc.LastPromotedAt,
		},
		Promoted: failover.DomainEnd{
			Host: tgtHost, Domain: cfg.TargetDomain, Role: promoted.Role, Active: promoted.Active,
			ReplicaSource: promoted.ReplicaSource, ReplicaTargets: promoted.ReplicaTargets,
			HasCheckpoints: promoted.HasCheckpoints, LastPromotedAt: promoted.LastPromotedAt,
		},
	})
	if err != nil {
		return fmt.Errorf("refusing to invert %s:%s <-> %s:%s: %w", srcHost, cfg.SourceDomain, tgtHost, cfg.TargetDomain, err)
	}
	if plan.AlreadyInverted {
		trace.Info("this pair is already inverted; nothing to do",
			"new_source", tgtHost+":"+cfg.TargetDomain, "new_target", srcHost+":"+cfg.SourceDomain)
		return nil
	}

	// The old source's real checkpoint objects go first. They describe a
	// chain running the other way, they would be chained onto by a later
	// fail-back, and they block the undefine that every sync into this
	// domain now ends with. Fatal if it fails: proceeding would leave a
	// pair that cannot complete a single sync.
	if plan.DropCheckpointsOnOldSource {
		dom, lookupErr := srcMgr.LookupDomain(cfg.SourceDomain)
		if lookupErr != nil {
			return lookupErr
		}
		err := dropCheckpointChain(dom, cfg.SourceDomain, cfg.SourceURI, "-invert")
		dom.Free()
		if err != nil {
			return fmt.Errorf("discard %s's stale checkpoint chain before inverting: %w", cfg.SourceDomain, err)
		}
		trace.Info("discarded the old source's checkpoint chain", "vm", cfg.SourceDomain)
	}

	// New target first, then new source. Both orderings are safe from a
	// stray sync -- TargetRoleAllowsSync refuses `promoted` and `source`
	// alike -- so the ordering is chosen for recoverability instead: this
	// end is the LOCAL one, so the write that is most likely to fail (the
	// remote one) happens second, leaving the promoted domain still reading
	// `promoted`, which is exactly the precondition a retry needs.
	// The old source is about to become a replica, and it is the one domain in
	// the estate most likely to be set to autostart -- it was production until
	// the failover. Capture that BEFORE anything turns it off, or the
	// operator's intention is destroyed by the very command that demotes it,
	// and a later promotion back would leave production not booting with
	// nothing left to say it should.
	//
	// Recording its OWN current flag as the intent is right, not a fudge. The
	// intent field means "what the source of this replica is set to", and
	// until the first sync in the new direction overwrites it from the new
	// source, this domain's own value is both the best evidence available and
	// exactly what an immediate invert-back should restore.
	//
	// Folded into the same ApplyMetadata as the rest of the demotion rather
	// than written separately: one call makes the whole role change true or
	// none of it, and a second write could leave a domain marked target while
	// still claiming its old intent.
	oldSourceAutostart, oldSourceAutostartKnown := libvirtsync.ReadDomainAutostart(srcMgr, cfg.SourceDomain)
	if plan.NewTargetUpdates == nil {
		plan.NewTargetUpdates = map[string]string{}
	}
	plan.NewTargetUpdates[libvirtsync.MetadataFieldAutostartIntent] =
		libvirtsync.AutostartIntentFor(oldSourceAutostart, oldSourceAutostartKnown)

	if err := libvirtsync.ApplyMetadata(srcMgr, cfg.SourceDomain, plan.NewTargetUpdates, plan.NewTargetRemovals...); err != nil {
		return fmt.Errorf("make %s a replication target: %w", cfg.SourceDomain, err)
	}

	// With the intent recorded, turn the flag itself off. A replica must not
	// boot, and this is the exact path that would leave one that does: the host
	// reboots, libvirt starts the demoted domain, and a second copy of the VM
	// is live with the same MAC and identity as the one that replaced it.
	//
	// After the metadata, so a failure here leaves a domain that is recorded
	// as a target and still autostarts -- visible in its own metadata, and
	// fixed by one virsh command or by the next successful sync, which
	// re-asserts this unconditionally. Non-fatal for that reason: the
	// inversion itself has succeeded, and refusing it now would leave the pair
	// half-flipped, which is worse than a boot flag that is re-asserted every
	// interval from here on.
	if changed, err := libvirtsync.ApplyAutostartForRole(srcMgr, cfg.SourceDomain, libvirtsync.RoleTarget, ""); err != nil {
		trace.Warning("the inversion is recorded but autostart could NOT be turned off on the new replica; if this host reboots libvirt may start it, putting a second copy of this VM on the network. Clear it by hand with 'virsh autostart --disable'",
			"vm", cfg.SourceDomain, "error", err)
	} else if changed {
		trace.Info("turned off autostart on the new replica; its previous setting is recorded so a later promotion restores it",
			"vm", cfg.SourceDomain, "autostart_intent", plan.NewTargetUpdates[libvirtsync.MetadataFieldAutostartIntent])
	}
	// Before the write, because after it the token is unreadable. Unlike
	// SetReplicationRole's case this loss needs no remedy printed: the inversion
	// is what made the fence unnecessary -- the old source is a recorded replica
	// now -- so this is an audit line, not a warning.
	if promoted.Fence.ID != "" {
		droppedFenceID = promoted.Fence.ID
		trace.Info("this inversion discards the fence token the promotion armed, which is correct: the old source is a recorded replication target now, so there is nothing left to fence. Recorded because no role change restores a token",
			"vm", cfg.TargetDomain, "fence_id", promoted.Fence.ID, "fence_named_source", promoted.Fence.Source)
	}
	if err := libvirtsync.ApplyMetadata(tgtMgr, cfg.TargetDomain, plan.NewSourceUpdates, plan.NewSourceRemovals...); err != nil {
		return fmt.Errorf("%s is now a replication target, but %s could not be made the new source -- re-run this to finish: %w",
			cfg.SourceDomain, cfg.TargetDomain, err)
	}

	trace.Info("replication direction inverted",
		"new_source", tgtHost+":"+cfg.TargetDomain, "new_target", srcHost+":"+cfg.SourceDomain)
	trace.Warning("the first sync in the new direction must be a full one: there is no checkpoint chain this way round, and the new target's disks diverged at the failover")
	warnAboutReversedDiskPaths(srcMgr, tgtMgr, cfg)
	return nil
}

// warnAboutReversedDiskPaths tells the operator where the reversed sync has
// to put its disks, when that is not where the old direction put them.
//
// -target-disk-path describes where THIS pair's replicas went, so after an
// inversion it names the new SOURCE's own disks. Reused unchanged on the
// reversed sync it aims at the wrong directory on the wrong host: either
// failing because it does not exist there, or -- where it does -- writing
// the replica there and redefining the domain to match, silently orphaning
// the original disk.
//
// Only a warning, and it has to be. This command does not run the reversed
// sync and has no schedule to correct; the next invocation's flags are the
// operator's to type. (The control plane, which does own the schedule,
// re-aims it itself -- see moveScheduleEntryLocked.)
//
// Best-effort throughout: this runs after the inversion has already been
// applied, so nothing here may turn a completed inversion into a failure.
func warnAboutReversedDiskPaths(srcMgr, tgtMgr *libvirtsync.Manager, cfg syncConfig) {
	newTargetDir, ok := singleDiskDir(srcMgr, cfg.SourceDomain)
	if !ok {
		return
	}
	newSourceDir, ok := singleDiskDir(tgtMgr, cfg.TargetDomain)
	if !ok {
		return
	}
	if newTargetDir == newSourceDir {
		// Symmetric layout: leaving -target-disk-path unset already puts the
		// copy at the source's own path, which is the right place.
		return
	}
	trace.Warning("the two ends keep their disks in different directories, so the reversed sync needs a different -target-disk-path than the old direction used -- without it the copy lands somewhere the new target does not keep its disks, and redefining the domain to match would orphan the originals",
		"new_source_disks", newSourceDir, "new_target_disks", newTargetDir,
		"use", "-target-disk-path "+newTargetDir)
}

// singleDiskDir reports the one directory holding every qcow2 disk of a
// domain. False when there are none, or when they span several -- which
// -target-disk-path cannot express in either direction.
// cleanVerb names whichever flag the operator actually typed, for messages
// that tell them what to re-run rather than what vmsync calls it internally.
func cleanVerb(cfg syncConfig) string {
	if cfg.ForceClean {
		return "-force-clean"
	}
	return "-reinit"
}

// forceCleanTargetDomain removes the target domain definition, whatever state
// it is in, so a wedged one cannot block the sync that is about to replace it.
//
// Tolerant of almost everything by design -- a domain that is already gone, or
// was never defined, is a success here, because the postcondition this
// promises is "no target domain", not "a target domain was removed".
//
// The one thing it will NOT do is touch a RUNNING domain. -force-clean
// overrides the replication-role interlock because a promoted replica is still
// only data; it does not override this one, because undefining a domain and
// deleting the disks underneath a live guest corrupts what that guest is
// actively writing and cannot be undone by re-running anything.
func forceCleanTargetDomain(tgtMgr *libvirtsync.Manager, cfg syncConfig) error {
	dom, err := tgtMgr.LookupDomain(cfg.TargetDomain)
	if err != nil {
		// Almost certainly "no such domain", which is the desired end state.
		trace.Info("-force-clean: no target domain to remove", "vm", cfg.TargetDomain)
		return nil
	}
	defer dom.Free()

	active, err := libvirtsync.DomainActive(dom)
	if err != nil {
		return fmt.Errorf("determine whether %s is running: %w", cfg.TargetDomain, err)
	}
	if active {
		return fmt.Errorf("%s is RUNNING. -force-clean removes a target domain and replaces its disks, which underneath a live guest corrupts whatever it is writing -- shut it down first. This is the one refusal -force-clean does not override", cfg.TargetDomain)
	}

	// KEEP_NVRAM because the varstore belongs to the machine rather than to
	// this replica of it, and CHECKPOINTS_METADATA because libvirt refuses to
	// undefine an inactive domain carrying checkpoints without it -- which a
	// target acquires whenever it has previously been a SOURCE, i.e. exactly
	// the far end of an inverted pair. Same pair of flags, same reasons, as
	// DefineDomain's own undefine.
	//
	// SNAPSHOTS_METADATA and MANAGED_SAVE are this function's alone. libvirt
	// refuses to undefine an inactive domain that has snapshots or a managed
	// save image, and a sync refuses to redefine one (redefineRefusal). Both
	// belong to the replica this flag discards, so they go with it. Only the
	// snapshots' records go: an internal snapshot's data stays inside the
	// disk file the rebuild sets aside, and an external one's overlay stays
	// on the target, where run() names it (formerReplicaFiles).
	if err := dom.UndefineFlags(libvirt.DOMAIN_UNDEFINE_KEEP_NVRAM | libvirt.DOMAIN_UNDEFINE_CHECKPOINTS_METADATA |
		libvirt.DOMAIN_UNDEFINE_SNAPSHOTS_METADATA | libvirt.DOMAIN_UNDEFINE_MANAGED_SAVE); err != nil {
		return fmt.Errorf("undefine target domain %s: %w", cfg.TargetDomain, err)
	}
	trace.Warning("-force-clean: removed the target domain definition; the sync below will define it again from the source",
		"vm", cfg.TargetDomain)
	return nil
}

// dropCheckpointChain removes every vmsync checkpoint from a domain, by
// whichever of the two mechanisms that domain's state actually permits.
//
// The distinction is not cosmetic. A checkpoint IS a persistent bitmap in the
// qcow2, and deleting one properly has qemu remove its bitmap --
// which only a live qemu can do. Against a shut-down domain libvirt simply
// refuses: "cannot delete checkpoint for inactive domain".
//
// Callers are -invert (the old source, always shut down) and -reinit /
// -force-clean (the source, usually running but not necessarily), which is
// why the choice is made here from the domain's state rather than assumed by
// each caller.
func dropCheckpointChain(dom *libvirt.Domain, domainName, uri, verb string) error {
	active, err := libvirtsync.DomainActive(dom)
	if err != nil {
		return fmt.Errorf("determine whether %s is running: %w", domainName, err)
	}
	if active {
		// Running: libvirt has qemu remove each bitmap as it deletes. A
		// checkpoint whose bitmap no longer exists is dropped by its record
		// alone, which can leave that bitmap on the other disks.
		return libvirtsync.DeleteAllManagedCheckpoints(dom)
	}
	return dropCheckpointsOffline(dom, domainName, uri, verb)
}

// dropCheckpointsOffline is dropCheckpointChain's shut-down half: it removes
// the domain's vmsync checkpoints -- both libvirt's record of them AND the
// bitmaps they are made of.
//
// It is two halves that MUST both happen. Doing only the metadata half leaves
// the images carrying bitmaps named after checkpoints libvirt no longer knows
// about, which checkpoint-list shows nothing about: nothing will ever use them
// and nothing removes them on its own, so they are space in the qcow2 for
// good.
//
// That used to be worse and the reason has changed, which is why the welding
// stays. It broke every sync for a pair once: the next chain restarted at
// vmsync-cpt-000001 and qemu refused with "Bitmap already exists". A chain now
// carries a generation token, so a later sync cannot collide with a leftover
// and nothing trips over one -- which makes a half-done drop quieter, not
// safer. The two halves stay welded together here rather than being offered
// separately to callers, because a caller that took only the metadata half
// would now leave a leak that only the per-sync report mentions.
//
// Bitmaps first, metadata second, deliberately. Interrupted after the bitmaps,
// libvirt still lists the checkpoints and a later delete tidies up -- visible
// and recoverable. Interrupted the other way round leaves the invisible
// breakage that has to be found with qemu-img.
func dropCheckpointsOffline(dom *libvirt.Domain, domainName, uri, verb string) error {
	// qemu-img runs HERE, on the files as this process sees them. That is
	// only true when the domain is on this host -- vmsync's SSH path goes to
	// the target, not the source, so there is no way to reach a remote
	// source's images. Refusing beats the alternative of dropping the
	// metadata and leaving the bitmaps, which is exactly the corruption this
	// function exists to avoid.
	if err := requireLocalURI(uri, "-source-uri"); err != nil {
		return fmt.Errorf("%s is shut down and has a checkpoint chain that must be discarded, and discarding it on a stopped domain means editing its disk images, which only works where they are: run %s on %s's own host with a local -source-uri (this is where -promote and -shutdown-domain already have to run). %w",
			domainName, verb, domainName, err)
	}

	// INACTIVE, matching every other metadata read: the domain is shut down
	// by definition here, so this is its persistent definition either way.
	domXML, err := dom.GetXMLDesc(libvirt.DOMAIN_XML_INACTIVE)
	if err != nil {
		return fmt.Errorf("read %s's definition: %w", domainName, err)
	}
	disks, err := disk.ParseQcowDisks(domXML)
	if err != nil {
		return fmt.Errorf("read %s's disks: %w", domainName, err)
	}

	// --- half one: the bitmaps ----------------------------------------------
	for _, d := range disks {
		// Source, the domain's currently ACTIVE file, not Path(): a checkpoint's
		// dirty bitmap is written into the image qemu has open, and Path()
		// resolves a backing chain down to its base. On a linked clone or a
		// source carrying an external snapshot the two are different files, and
		// reading the base there would scrub bitmaps out of a template other
		// domains share while leaving this domain's own untouched -- after which
		// the audit in cmd/vmsync still finds them, because it reads Source.
		// Path() is for naming files on the TARGET; see its own doc comment.
		path := d.Source
		if path == "" {
			continue
		}
		chain, err := disk.QemuImgInfoChainJSON(path)
		if err != nil {
			return fmt.Errorf("inspect %s for checkpoint bitmaps: %w", path, err)
		}
		// chain[0] is the image itself; a backing file's own bitmaps are not
		// this domain's checkpoints and are not ours to remove.
		for _, name := range disk.BitmapNames(chain[0]) {
			if !libvirtsync.IsManagedCheckpointName(name) {
				// Somebody else's bitmap on the same image. Left alone: this
				// function knows what vmsync's checkpoints are named and has
				// no business guessing about anything else.
				trace.Warning("leaving a dirty bitmap that vmsync did not create", "disk", path, "bitmap", name)
				continue
			}
			if err := disk.RemoveBitmap(path, name); err != nil {
				return err
			}
			trace.Info("removed a checkpoint bitmap from an offline image", "disk", path, "bitmap", name)
		}
	}

	// --- half two: libvirt's record ------------------------------------------
	return libvirtsync.DeleteAllManagedCheckpointsMetadataOnly(dom)
}

func singleDiskDir(mgr *libvirtsync.Manager, domain string) (string, bool) {
	dom, err := mgr.LookupDomain(domain)
	if err != nil {
		return "", false
	}
	defer dom.Free()
	domXML, err := dom.GetXMLDesc(0)
	if err != nil {
		return "", false
	}
	disks, err := disk.ParseQcowDisks(domXML)
	if err != nil || len(disks) == 0 {
		return "", false
	}
	dir := ""
	for _, d := range disks {
		// Path(), not RootSource: ParseQcowDisks leaves RootSource empty --
		// only the sync path fills it in, after resolving each chain with
		// qemu-img. Reading it here gave path.Dir("") = "." for every disk on
		// both ends, so the two always compared equal and this function's
		// caller silently decided there was nothing to warn about. The
		// warning had never fired for anyone.
		//
		// path, not filepath: these are paths on a libvirt host.
		this := path.Dir(d.Path())
		if dir == "" {
			dir = this
			continue
		}
		if dir != this {
			return "", false
		}
	}
	if dir == "" {
		return "", false
	}
	return dir, true
}
