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
	"bytes"
	"context"
	"fmt"
	"os/exec"
	"strconv"
	"syscall"
	"time"

	"vmsync/pkg/libvirtsync"
	"vmsync/pkg/trace"
	"vmsync/pkg/util"
)

// opTickInterval is how often the executor looks for work. Operations
// arrive by long poll, so this only bounds the gap between a config landing
// and being acted on.
const opTickInterval = 5 * time.Second

// operationsLoop executes one-shot operations from the config currently in
// force.
//
// Deliberately its own loop rather than part of the scheduler, and NOT
// disabled by -no-schedule. A DR-site target host is exactly the machine
// most likely to be installed reporting-only -- it has no schedule of its
// own, so nobody ever removes the flag -- and it is also the machine a
// failover must run on. Tying the two together would deliver a promotion to
// a visibly healthy agent that silently ignores it.
// One snapshot per cycle. An operation that started under one vmsync_path
// must finish under it -- runOperation takes the value, never the pointer.
func operationsLoop(ctx context.Context, lv *live, state *sharedState, ledger *operationLedger) {
	ticker := time.NewTicker(opTickInterval)
	defer ticker.Stop()

	for {
		// Whatever config is in force. Operations reach it only from a poll
		// in this process lifetime -- Store.LoadCache strips them, so a
		// restart cannot replay one off disk. See the reasoning there.
		//
		// The configuration and its provenance are read under ONE lock.
		// Taking them separately would let a poll land in between and pair
		// a pre-poll operation list with a post-poll "the UI has spoken",
		// which is precisely the combination that must never occur.
		cfg := *lv.get()
		cached, publishedKnown := state.snapshot()
		operationsPass(ctx, cfg, cached, publishedKnown, ledger)
		if ctx.Err() != nil {
			return
		}

		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
		}
	}
}

// operationsPass is one cycle of operationsLoop: execute everything
// currently published, then drop the records the UI has acknowledged.
//
// Its own function so the guard below can be tested without a clock.
//
// publishedKnown says whether cached.Config.Operations may be read as
// "everything the UI is publishing to this agent". It is FALSE until a full
// configuration document has arrived in this process, and that distinction
// is the whole point -- see the comment on the Forget call.
//
// Operations are executed one at a time, deliberately. These are failovers;
// two running concurrently on one host is not a throughput problem to solve
// but a situation nobody should be able to create by clicking twice. A long
// one blocking the loop is the correct behaviour.
func operationsPass(ctx context.Context, cfg agentConfig, cached CachedConfig, publishedKnown bool, ledger *operationLedger) {
	published := map[string]bool{}
	for _, op := range cached.Config.Operations {
		published[op.ID] = true
		runOperation(ctx, cfg, cached.Config, op, ledger)
		if ctx.Err() != nil {
			return
		}
	}

	// Anything the UI has stopped publishing has been acknowledged, so its
	// result no longer needs carrying.
	//
	// ONLY once this process has actually been told what is published.
	// Until then the empty list is an artefact of our own cache, not a
	// statement by the UI: Store.LoadCache decodes as a ScheduleDoc, which
	// has no Operations field, so a restarted agent's published set is
	// empty by construction. Forgetting on the strength of it deleted the
	// whole ledger on the first pass after every restart -- destroying the
	// record of operations that HAD run, so the console showed them pending
	// forever, and leaving the next poll that re-delivered one free to
	// execute it a second time.
	//
	// Not merely "the UI answered", either. A 304 is a successful exchange,
	// but the document it confirms is the one we hold -- and after a restart
	// that copy has no operations in it. Only a full document counts; see
	// sharedState.adoptFromUI.
	if !publishedKnown {
		return
	}
	ledger.Forget(published)
}

// runOperation executes one operation, exactly once, ever.
func runOperation(ctx context.Context, cfg agentConfig, uiCfg UIConfig, op Operation, ledger *operationLedger) {
	if _, seen := ledger.Seen(op.ID); seen {
		// Already acted on, in some state. Its stored result is re-reported
		// until the UI stops publishing it; nothing else to do.
		return
	}
	now := time.Now()

	// The operator's own veto, ahead of every other validation, and it
	// covers EVERY operation kind rather than the data-moving ones alone.
	// A control-plane instruction names a VM and nothing else, so this is
	// the only place that can tell whether that VM is one somebody set
	// aside -- the scan the other paths read from is bypassed entirely.
	//
	// Refused, never silently dropped, for the reason the Validate
	// refusal below gives: an operator watching a failover sit pending
	// against a healthy agent with nothing saying why is the worst
	// outcome available. The refusal names the field and the remedy.
	if excluded, why := excludedFromAction(cfg, op.VM); excluded {
		trace.Error("refusing an operation on an excluded domain", "id", op.ID, "kind", op.Kind, "vm", op.VM, "error", why)
		finishOperation(ledger, op, OperationResult{State: OpStateRefused, Error: why}, now)
		return
	}

	localPeers, err := localPeersFor(cfg, op.VM)
	if err != nil {
		finishOperation(ledger, op, OperationResult{State: OpStateRefused, Error: err.Error()}, now)
		return
	}
	if err := op.Validate(localPeers, now); err != nil {
		state := OpStateRefused
		if op.NotAfterUnix > 0 && now.Unix() > op.NotAfterUnix {
			state = OpStateExpired
		}
		// Refusals are RECORDED and reported, never silently dropped: an
		// operator watching a failover sit "pending" against a healthy agent
		// with nothing saying why is the worst outcome available here.
		trace.Error("refusing an operation", "id", op.ID, "kind", op.Kind, "vm", op.VM, "error", err)
		finishOperation(ledger, op, OperationResult{State: state, Error: err.Error()}, now)
		return
	}

	args, err := operationArgs(cfg, uiCfg, op)
	if err != nil {
		finishOperation(ledger, op, OperationResult{State: OpStateRefused, Error: err.Error()}, now)
		return
	}

	// Intent first, and durably, BEFORE anything is done to a domain. A
	// crash after this point leaves a `running` record that becomes
	// `unknown` on restart and is never retried -- which is the whole
	// contract. If even this write fails, nothing is executed: acting
	// without a durable record is what makes a failover replayable.
	if err := ledger.Begin(op, now); err != nil {
		trace.Error("not executing an operation because its intent could not be recorded", "id", op.ID, "error", err)
		return
	}

	trace.Info("executing operation", "id", op.ID, "kind", op.Kind, "vm", op.VM, "by", op.CreatedBy)
	trace.Debug("operation command", "id", op.ID, "binary", cfg.VmsyncPath, "args", args)

	cmd := exec.CommandContext(ctx, cfg.VmsyncPath, args...)
	cmd.Cancel = func() error { return cmd.Process.Signal(syscall.SIGTERM) }
	cmd.WaitDelay = 60 * time.Second
	var out bytes.Buffer
	cmd.Stdout, cmd.Stderr = &out, &out

	// Fail-closed, like a scheduled sync and unlike a fence. An operation that
	// cannot be recorded must not run, and it does not need the fence's
	// exemption: it has a clean retry story, since the UI keeps publishing it
	// until it sees a result.
	//
	// Abandon, not Finish. A result here would be terminal and would burn this
	// operation's id permanently -- and "the disk was full for a moment" is
	// the case that most deserves another go, which is exactly the reasoning
	// the ExitBusy path below already follows.
	runID := newRunID()
	if lerr := cfg.runLog.Append(runLogRecord{
		Event: runEventLaunch, RunID: runID, Origin: runOriginOperation,
		VM: op.VM, OperationID: op.ID,
		Binary: cfg.VmsyncPath, Args: redactArgs(args),
	}); lerr != nil {
		trace.Error("not executing an operation: its launch could not be recorded, and an unrecorded vmsync is a process nothing can account for",
			"id", op.ID, "kind", op.Kind, "vm", op.VM, "error", lerr)
		if aerr := ledger.Abandon(op.ID); aerr != nil {
			trace.Error("could not release the deferred operation's record; it will not be retried and must be reissued", "id", op.ID, "error", aerr)
		}
		return
	}

	runErr := cmd.Run()

	opCode := -1
	if cmd.ProcessState != nil {
		opCode = cmd.ProcessState.ExitCode()
	}
	opOutcome := "success"
	switch {
	case opCode == util.ExitBusy:
		opOutcome = "busy"
	case runErr != nil:
		opOutcome = "failure"
	}
	opExit := runLogRecord{
		Event: runEventExit, RunID: runID, VM: op.VM,
		ExitCode: &opCode, Outcome: opOutcome,
	}
	if cmd.Process != nil {
		opExit.PID = cmd.Process.Pid
	}
	if opOutcome != "success" {
		opExit.LogTail = tail(out.String(), logTailBytes)
	}
	if lerr := cfg.runLog.Append(opExit); lerr != nil {
		trace.Error("could not record how an operation ended; it will show as an open run until this is cleaned up",
			"id", op.ID, "run_id", runID, "error", lerr)
	}

	// Exit 75 (EX_TEMPFAIL) is vmsync saying it stood down without touching
	// anything, because another vmsync holds the lock for this domain --
	// almost always a scheduled sync for the same pair -- or because another
	// tool runs a job on the source.
	//
	// Not a result: recording one would burn this operation's id permanently,
	// and the reason it could not run clears up by itself when that sync
	// finishes. So the intent record is removed and the next tick tries
	// again, which is the same thing that happens when Begin itself fails.
	// The operation stays published by the UI throughout, so nothing is lost
	// if this agent restarts in between.
	//
	// Retrying is bounded, and by the right thing: the operation carries its
	// own NotAfterUnix, so if the sync blocking it outlasts that deadline the
	// next tick refuses it as expired and says so. A restore deferred past
	// its own expiry SHOULD stop rather than fire whenever the sync happens
	// to finish -- the same reasoning the deadline exists for.
	if cmd.ProcessState != nil && cmd.ProcessState.ExitCode() == util.ExitBusy {
		trace.Info("deferring an operation: another vmsync is working on this domain, or another tool runs a job on it, and nothing was changed",
			"id", op.ID, "kind", op.Kind, "vm", op.VM)
		if err := ledger.Abandon(op.ID); err != nil {
			// The record stays `running`, so this operation is now stuck:
			// Seen() will refuse to retry it and the UI keeps publishing it
			// until somebody cancels it. Loud, because the fix is manual.
			trace.Error("could not release a deferred operation's record; it will not be retried and must be reissued", "id", op.ID, "error", err)
		}
		return
	}

	res := OperationResult{
		State:         OpStateDone,
		StartedAtUnix: now.Unix(),
		ExitCode:      cmd.ProcessState.ExitCode(),
		LogTail:       tail(out.String(), logTailBytes),
	}
	if runErr != nil {
		res.State, res.Error = OpStateFailed, runErr.Error()
		trace.Error("operation failed", "id", op.ID, "kind", op.Kind, "vm", op.VM, "exit_code", res.ExitCode, "error", runErr)
		if t := tail(out.String(), logTailBytes); t != "" {
			trace.Error("operation output", "id", op.ID, "output", t)
		}
	} else {
		trace.Info("operation finished", "id", op.ID, "kind", op.Kind, "vm", op.VM)
	}
	finishOperation(ledger, op, res, time.Now())
}

func finishOperation(ledger *operationLedger, op Operation, res OperationResult, now time.Time) {
	if err := ledger.Finish(op, res, now); err != nil {
		// The operation happened; only the record of it failed. Loud,
		// because the UI will keep publishing it and the agent will keep
		// re-executing until this is fixed.
		trace.Error("operation outcome could not be recorded; it may be executed again", "id", op.ID, "error", err)
	}
}

// scheduleEntryFor finds the schedule entry a reinit needs, by VM name.
//
// Case-sensitive, matching libvirt: a domain name is what it is, and matching
// loosely here would let a reinit resolve to a different pair's transport
// settings than the operator's schedule shows.
func scheduleEntryFor(schedule []ScheduleEntry, vm string) (ScheduleEntry, bool) {
	for _, e := range schedule {
		if e.VM == vm {
			return e, true
		}
	}
	return ScheduleEntry{}, false
}

// operationArgs builds the vmsync argv for an operation.
//
// The local URI throughout: -promote, -shutdown-domain and -restore-restore-point
// all act on the host they run on, so that a failover needs no credentials to
// reach the site that just failed. Two exceptions, both of which genuinely span
// both ends and both of which run on the SOURCE, which already has the SSH path
// because that is the direction syncs run: inversion, and reinit.
//
// The schedule is here only for reinit, which is the one kind that is a SYNC
// and therefore needs a whole transport configuration rather than a domain name.
//
// Every kind carries -action-id, set to the OPERATION's id. That is the id
// the control plane's operations.json is keyed by and the one this agent
// writes into its own run log as operation_id, so the journal record the
// engine leaves beside the disks joins back to both without anything having
// to correlate timestamps across two hosts' clocks. It matters most for the
// kinds that write a replica_incomplete marker -- reinit and force-clean --
// because that marker carries the same id, so a promotion refused months
// later on a host whose peer is gone still names the action that armed it.
func operationArgs(cfg agentConfig, uiCfg UIConfig, op Operation) ([]string, error) {
	// Resolved once, here, rather than per branch: a kind added later that
	// forgot it would produce a journal record nobody can trace, and the
	// omission would be invisible -- vmsync mints its own id and the run
	// looks entirely normal.
	//
	// Empty when the id will not survive the metadata grammar it ends up in;
	// see sanitizedActionID for why that is a refusal rather than an escape.
	actionID := sanitizedActionID(op.ID, "")
	withActionID := func(args []string) []string {
		if actionID == "" {
			return args
		}
		return append(args, "-action-id", actionID)
	}

	switch op.Kind {
	case OpPromote:
		args := []string{"-promote", "-target-uri", cfg.LibvirtURI, "-target-domain", op.VM}
		if op.Mode != "" {
			args = append(args, "-promote-mode", op.Mode)
		}
		if op.StartVM {
			args = append(args, "-start")
		}
		if op.Force {
			args = append(args, "-force-promote")
		}
		if op.ArmFence {
			// Bare, so vmsync resolves the source from the promoted
			// domain's own replica_source rather than from anything that
			// travelled over the network. The UI can ask for a fence; it
			// cannot choose who gets shut down.
			args = append(args, "-fence-source")
		}
		if op.CreatedBy != "" {
			args = append(args, "-promoted-by", op.CreatedBy)
		}
		return withActionID(args), nil

	case OpShutdown:
		args := []string{"-shutdown-domain", "-target-uri", cfg.LibvirtURI, "-target-domain", op.VM}
		if op.ShutdownTimeoutSec > 0 {
			args = append(args, "-shutdown-timeout-sec", strconv.Itoa(op.ShutdownTimeoutSec))
		}
		return withActionID(args), nil

	case OpInvert:
		if op.PeerHost == "" {
			return nil, fmt.Errorf("invert needs the promoted peer, and operation %s names none", op.ID)
		}
		peerVM := op.PeerVM
		if peerVM == "" {
			peerVM = op.VM
		}
		return withActionID([]string{
			"-invert",
			"-source-uri", cfg.LibvirtURI, "-source-domain", op.VM,
			"-target-uri", fmt.Sprintf(cfg.TargetURIPattern, op.PeerHost), "-target-domain", peerVM,
		}), nil

	case OpSetRole:
		if op.Mode == "" {
			return nil, fmt.Errorf("set-role needs a role, and operation %s names none", op.ID)
		}
		return withActionID([]string{"-update-role", op.Mode, "-target-uri", cfg.LibvirtURI, "-target-domain", op.VM}), nil

	case OpRestore:
		// The local URI, like promote and shutdown-domain: a restore acts on
		// the host it runs on, so it needs no credentials to reach anywhere.
		//
		// -target-disk-path is deliberately NOT passed. The engine derives
		// the directory from the target domain's own definition, which is
		// the same rule the sync used to place the restore points -- a
		// configured path agrees only when it happens to name the directory
		// the disks are really in. See restoreRootFor.
		//
		// -force-restore is mandatory here. Without it the run only prints
		// an assessment and changes nothing, which as an operation would be
		// a request that reports success having done nothing at all. The
		// assessment step is not lost: it moves to the UI, which must show
		// what the restore would do before anyone can issue this.
		args := []string{
			"-restore-restore-point", op.Tag,
			"-force-restore",
			"-target-uri", cfg.LibvirtURI,
			"-target-domain", op.VM,
		}
		if op.CreatedBy != "" {
			// Recorded on the domain, exactly as -promoted-by is. Without it
			// a rollback issued from a browser leaves the control plane's
			// audit log as the only record of who chose it -- and that log is
			// on the machine most likely to be unreachable when somebody asks.
			args = append(args, "-restored-by", op.CreatedBy)
		}
		return withActionID(args), nil

	case OpReinit, OpForceClean:
		// One-shot full resyncs, as their own operations rather than flags on
		// the schedule. On the schedule either would be desired state with
		// nobody to clear it, and every run would delete the target's disks
		// again -- forever. -force-clean would additionally undefine the
		// target domain on every cycle, so the argument is stronger still.
		//
		// Unlike every other kind here these are SYNCS, so they run on the
		// source and need that pair's whole transport configuration -- which
		// lives in the schedule, not on the operation. Built from the same
		// SyncRequest a scheduled run uses, so they differ from an ordinary
		// sync by exactly one flag and cannot drift from it.
		// RESOLVED, exactly as the scheduler resolves it.
		//
		// This read the published schedule raw, and the two divergences that
		// produced were not cosmetic. A VM covered only by a DEFAULT
		// template has no explicit entry at all, so it could not be
		// reinit'd or force-cleaned -- and the refusal blamed the
		// operator's schedule for something the agent resolves elsewhere.
		// Worse, an entry that EXISTS but inherits settings from its
		// template arrived here with those settings still unset, including
		// target_disk_path: with the shipped schedule.json.example a
		// console-issued full resync rebuilt the replica in a different
		// directory, orphaning the real replica and its whole
		// restore-point history, then reported success and rewrote the
		// target's metadata to describe the new file.
		//
		// Resolution itself is free; see the scan guard below for the one
		// case that is not.
		// The scan is needed for one thing only: deciding whether a DEFAULT
		// template covers a VM that has no entry of its own. An explicit
		// entry resolves from the templates alone, so the common case --
		// including every VM in the shipped schedule.json.example -- costs
		// no libvirt round trip at all.
		var syncable []string
		if operationNeedsSyncableScan(uiCfg, op.VM) {
			vms, _, scanErr := scanSyncableVMs(&cfg)
			if scanErr != nil {
				// Refused rather than resolved without it: carrying on
				// would silently skip the synthesised entries and
				// reintroduce the first divergence above, reporting the
				// operator's schedule as the problem.
				return nil, fmt.Errorf("%s operation %s: could not list this host's syncable domains, which a default template needs in order to resolve %s's settings: %w", op.Kind, op.ID, op.VM, scanErr)
			}
			syncable = vms
		}
		entry, ok := resolvedEntryForOperation(uiCfg, op.VM, syncable)
		if !ok {
			return nil, fmt.Errorf("%s operation %s names %s, which this agent has no schedule entry for, and no template covers it either -- it is a full resync and needs that pair's source, target and transport settings, which live on the schedule. Note it runs on the SOURCE's agent, unlike promote and restore which run on the target's", op.Kind, op.ID, op.VM)
		}
		// Validated, as the scheduled path validates before every run.
		//
		// Nothing checked this before, so the one path that builds a sync
		// from an operator's click was the one path that would run with an
		// out-of-range profile -- and it is the destructive one. The
		// scheduled path logs and defers; here there is a caller waiting
		// for an answer, so it is reported as a refusal instead.
		if err := entry.Validate(); err != nil {
			return nil, fmt.Errorf("%s operation %s: %s's resolved sync profile is not usable: %w", op.Kind, op.ID, op.VM, err)
		}
		plan, err := buildSyncRequest(cfg, entry)
		if err != nil {
			return nil, fmt.Errorf("%s operation %s: %w", op.Kind, op.ID, err)
		}
		return reinitArgs(plan, actionID, op.Kind == OpForceClean), nil
	}
	return nil, fmt.Errorf("operation %s has kind %q, which this agent does not understand", op.ID, op.Kind)
}

// reinitArgs finishes a reinit or force-clean once its plan has been built:
// it stamps the operation's correlation id and adds the one flag that
// separates these two from the ordinary sync they are otherwise identical to.
//
// This is the branch the marker comes from -- a reinit or force-clean is
// precisely the run that renames the good disks aside and writes new base
// images -- so the id stamped here is the one that ends up in
// replica_incomplete's action= field, and the one a promotion refused months
// later is followed back along to the control plane's operations.json. It is
// split out of the branch above because it is the whole libvirt-free half of
// it: buildSyncRequest needs a live libvirt holding the domain, so inline this
// assignment could only ever be reached on a real hypervisor, which is the
// same as saying nothing could check that it happens at all.
//
// Set on the plan rather than appended to the finished argv, so CommandArgs
// emits -action-id exactly once. buildSyncRequest mints no run id, so
// CommandArgs' own fallback finds nothing to use here -- and a later change
// that did set one must not produce a second -action-id whose value silently
// wins over this operation's. The plan is taken by value for the neighbouring
// reason: a caller's copy must not come back wearing one operation's id.
// resolvedEntryForOperation is the schedule entry a sync operation acts on,
// resolved against the templates exactly as the scheduler resolves it.
//
// Pure, and its own function, because operationArgs cannot be reached in a
// test -- buildSyncRequest below it opens a libvirt connection -- and this
// is the step that was wrong. The scheduler calls
// ResolveSchedule(schedule, templates, syncable) and this path read the
// published schedule raw, so an entry inheriting its profile from a
// template arrived with those fields unset.
//
// syncable is a parameter rather than scanned here for the same reason:
// the one input that needs libvirt is injected, so the resolution itself
// stays checkable.
func resolvedEntryForOperation(uiCfg UIConfig, vm string, syncable []string) (ScheduleEntry, bool) {
	return scheduleEntryFor(ResolveSchedule(uiCfg.Schedule, uiCfg.Templates, syncable), vm)
}

// operationNeedsSyncableScan reports whether resolving this VM's entry
// requires asking libvirt what is on this host.
//
// Only one case does: a VM with no entry of its own, where a DEFAULT
// template might cover it, which is a question only the host's domain list
// can answer. An explicit entry resolves from the templates alone -- which
// includes every VM in the shipped schedule.json.example -- so the common
// case costs no round trip.
func operationNeedsSyncableScan(uiCfg UIConfig, vm string) bool {
	if _, explicit := scheduleEntryFor(uiCfg.Schedule, vm); explicit {
		return false
	}
	_, hasDefault := uiCfg.Templates[DefaultTemplateName]
	return hasDefault
}

func reinitArgs(plan syncPlan, actionID string, forceClean bool) []string {
	flag := "-reinit"
	if forceClean {
		flag = "-force-clean"
	}
	plan.ActionID = actionID
	return append(plan.CommandArgs(), flag)
}

// localPeersFor reads the replication peers a domain records about ITSELF.
//
// This is the trust boundary. The UI's PeerHost/PeerVM are a claim to be
// checked against this, never an endpoint to use: everywhere else in the
// agent the far end comes from local libvirt metadata, on the reasoning
// that a name read from local state is not attacker-controlled while one
// arriving over the network is a parameter needing validation. Operations
// are the one channel that can stop a production VM, so they are the last
// place to relax it.
//
// A domain that does not exist is an error rather than an empty list: "no
// such VM here" and "a VM with no replication relationship" are different
// refusals, and an operator chasing a failover that did nothing needs to be
// told which one happened.
func localPeersFor(cfg agentConfig, vm string) ([]string, error) {
	mgr, err := libvirtsync.Connect(cfg.LibvirtURI)
	if err != nil {
		return nil, fmt.Errorf("connect to %s: %w", cfg.LibvirtURI, err)
	}
	defer mgr.Close()

	st, err := libvirtsync.ReadFailoverState(mgr, vm)
	if err != nil {
		return nil, err
	}
	if !st.Exists {
		return nil, fmt.Errorf("no domain named %s on this host", vm)
	}

	peers := make([]string, 0, len(st.ReplicaTargets)+1)
	peers = append(peers, st.ReplicaTargets...)
	if st.ReplicaSource != "" {
		peers = append(peers, st.ReplicaSource)
	}
	return peers, nil
}
