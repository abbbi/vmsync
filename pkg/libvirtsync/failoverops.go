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
	"context"
	"fmt"
	"strconv"
	"strings"
	"time"

	"vmsync/pkg/failover"
	"vmsync/pkg/trace"

	"libvirt.org/go/libvirt"
)

// FailoverState is the observed state of a domain, as the decision rules in
// pkg/failover need it. Gathering it is all this package does; deciding
// what it means happens there, where it can be tested without libvirt.
type FailoverState struct {
	Exists           bool
	Role             string
	Active           bool
	LastCheckpoint   string
	LastSyncUnix     int64
	CheckpointAtUnix int64
	ReplicaSource    string
	ReplicaTargets   []string
	FailureCount     int
	HasCheckpoints   bool
	// SourceStoppedAtSync: the source was already shut off when this
	// replica's checkpoint was taken, so nothing was written after it.
	SourceStoppedAtSync bool
	// RestoredFrom is the restore point this replica's disks were rolled
	// back to, empty for a replica that was never restored.
	RestoredFrom string
	// VerifyState is the verdict a -verify run left behind when it found
	// this replica's contents differing from its source, and is empty for
	// every replica carrying no such finding -- which is nearly all of
	// them. See MetadataFieldVerifyState: presence IS the state, and
	// VerifyStateFailed is the only value ever written.
	//
	// It is read here because a promotion has to see it, and for a long
	// while it was not. pkg/failover's evidence check refuses a replica
	// carrying one, on the grounds that everything else it looks at means
	// the replica may be STALE while this one means it may be WRONG -- so a
	// field this package never fills in turns that refusal into dead code,
	// and a replica already proven not to match its source is promoted with
	// no warning and without anyone being asked to override anything.
	VerifyState string
	// VerifyFailedAt is when that finding was recorded, and is zero when the
	// timestamp is absent or unreadable.
	//
	// A zero here must never be read as "no failure": VerifyState alone
	// says that. A record written without a usable date still has to block
	// a promotion, rather than being waved through for want of a timestamp
	// -- the date only changes how the refusal is worded.
	VerifyFailedAt int64
	// ReplicaIncomplete is the record a full copy wrote before it started
	// destroying the replica that was here, RAW and unparsed. Empty on every
	// replica no interrupted copy left behind, which is nearly all of them.
	//
	// Deliberately carried as the string the domain holds rather than as a
	// parsed struct: reading it is a decision about what a promotion means,
	// and that decision lives in pkg/failover, where it can be tested without
	// libvirt. Parsing here would also force this package to decide what an
	// unreadable value means, and the answer -- "refuse anyway" -- is a
	// promotion rule, not a metadata one.
	//
	// It is the only field on the domain that contradicts the others. See
	// MetadataFieldReplicaIncomplete: after an interrupted full copy
	// last_checkpoint, last_sync_timestamp, replica_source and failure_count
	// are all still true about the replica that copy REPLACED, which is why
	// every other check reads clean.
	ReplicaIncomplete string
	// ReplicaCommitting is the record an incremental sync wrote before it
	// started committing its copy into the replica's disks, RAW. Empty unless
	// such a commit was never recorded as ended; see
	// MetadataFieldReplicaCommitting. Raw for the reason ReplicaIncomplete is.
	ReplicaCommitting string
	// Fence is the shutdown a promotion armed against its displaced source.
	// Zero on every domain that was never promoted, and on every promotion
	// that did not ask for one -- a drill, for instance.
	Fence failover.FenceToken
	// LastPromotedAt is the durable record that this domain has served live
	// at least once, RAW as written (see MetadataFieldLastPromotedAt), and
	// empty for every domain that never has.
	//
	// Raw rather than parsed, for the same reason ReplicaIncomplete is: the
	// PRESENCE of the field is the finding, and a value this build cannot
	// parse must still refuse the overwrite rather than be dropped into a
	// zero that reads as "never promoted". ServedLiveAllowsOverwrite does the
	// parsing, and only to word the refusal.
	//
	// Read here specifically because Role cannot answer the question. Every
	// route out of `promoted` rewrites the role -- so a copy that served for
	// a week and was then shut down is, to every other field in this struct,
	// indistinguishable from a replica that has never done anything.
	LastPromotedAt string
}

// ReadFailoverState collects everything a promotion or an inversion needs
// to decide, in one XML read.
//
// A domain that does not exist is reported with Exists false rather than as
// an error: "there is nothing here to promote" is a decision the caller
// should make with a good message, not a libvirt lookup failure.
func ReadFailoverState(mgr *Manager, domainName string) (FailoverState, error) {
	var st FailoverState

	dom, err := mgr.Conn.LookupDomainByName(domainName)
	if err != nil {
		if lvErr, ok := err.(libvirt.Error); ok && lvErr.Code == libvirt.ERR_NO_DOMAIN {
			return st, nil
		}
		return st, fmt.Errorf("look up domain %s: %w", domainName, err)
	}
	defer dom.Free()
	st.Exists = true

	active, err := DomainActive(dom)
	if err != nil {
		return st, fmt.Errorf("read domain %s runtime state: %w", domainName, err)
	}
	st.Active = active

	// INACTIVE for the same reason every other metadata read here uses it:
	// the persistent definition is where vmsync's metadata lives, and the
	// live one would mix in runtime-only elements.
	domXML, err := dom.GetXMLDesc(libvirt.DOMAIN_XML_INACTIVE)
	if err != nil {
		return st, fmt.Errorf("read domain %s xml: %w", domainName, err)
	}

	// Everything this state takes from the metadata, decided by a function
	// that needs no libvirt at all, then the two observations above put back
	// on top of it: Exists is true by construction this far past the lookup,
	// and Active is already in hand. See failoverStateFromXML for why the
	// mapping lives on the other side of that seam.
	st = failoverStateFromXML(domXML)
	st.Exists = true
	st.Active = active

	// The real checkpoint objects, as opposed to the last_checkpoint string.
	// These are what a later sync would try to chain onto, and what blocks
	// an undefine, so an inversion has to know about them.
	cpts, err := ListManagedCheckpoints(dom)
	if err != nil {
		return st, fmt.Errorf("list checkpoints on domain %s: %w", domainName, err)
	}
	st.HasCheckpoints = len(cpts) > 0

	return st, nil
}

// failoverStateFromXML works out every part of a FailoverState that comes
// from a domain's vmsync metadata, and nothing that needs a connection.
//
// It is a separate function so that this mapping can be tested at all, and
// that is not tidiness: it is the direct remedy for how verify_state came to
// be consumed by the promotion gate and never populated here. Inline in
// ReadFailoverState, the only way to reach these lines was a live libvirt
// holding a real domain, so no test could cross the seam between the XML and
// the struct; the consuming package's tests set the fields by hand and
// passed, while in production a replica known not to match its source was
// promoted without a word. Any metadata-derived field added later belongs
// here for the same reason -- a field mapped anywhere else is a field
// nothing can check.
//
// Exists, Active and HasCheckpoints are deliberately NOT set. They are
// observations about the domain rather than about its metadata, and only a
// caller holding the libvirt handle can make them; returning a guess for
// them here would be a lie that looks exactly like a reading.
//
// Every parse error is swallowed into the zero value, matching the idiom the
// rest of this package reads metadata with: an absent field is the ordinary
// case -- most of these are written only by particular operations -- so it
// must not turn an otherwise good read into a failure. The value fails
// closed, not the whole read. What must NOT be swallowed is the presence of
// a field, which is why the verify verdict below is taken as written rather
// than being made conditional on its timestamp parsing.
func failoverStateFromXML(domXML string) FailoverState {
	var st FailoverState

	st.Role, _ = ParseMetadata(domXML, MetadataFieldReplicationRole)
	st.LastCheckpoint, _ = ParseMetadata(domXML, MetadataFieldLastCheckpoint)
	st.ReplicaSource, _ = ParseMetadata(domXML, MetadataFieldReplicaSource)
	st.LastSyncUnix = parseUnix(domXML, MetadataFieldLastSync)
	st.CheckpointAtUnix = parseUnix(domXML, MetadataFieldCheckpointAt)
	if v, err := ParseMetadata(domXML, MetadataFieldSourceStoppedAtSync); err == nil && v != "" {
		st.SourceStoppedAtSync = true
	}
	st.RestoredFrom, _ = ParseMetadata(domXML, MetadataFieldRestoredFrom)

	// Read exactly as written, with no value interpreted here. Presence is
	// the state (see MetadataFieldVerifyState), and deciding what a present
	// verdict means belongs to pkg/failover, where that decision can be
	// tested without libvirt. A build that mapped only the value it happens
	// to know -- "failed" -- would silently drop a verdict written by a
	// newer vmsync, which is the one direction this must not fail in.
	st.VerifyState, _ = ParseMetadata(domXML, MetadataFieldVerifyState)
	// Independently of the verdict, deliberately. A missing or unparsable
	// date leaves this zero and the verdict standing, so the promotion is
	// still refused and merely says the time was not recorded.
	st.VerifyFailedAt = parseUnix(domXML, MetadataFieldVerifyFailedAt)

	// Raw, exactly as written, and never conditioned on being readable. A
	// value this build cannot parse -- written by a newer vmsync, or a write
	// torn mid-splice -- still has to reach the promotion gate, because the
	// PRESENCE of the field is the finding and the parse only decides the
	// wording of the refusal. Dropping an unreadable one here would turn the
	// one signal that an interrupted full copy ever happened into silence,
	// which is the direction that promotes a half-written image.
	st.ReplicaIncomplete, _ = ParseMetadata(domXML, MetadataFieldReplicaIncomplete)
	// Raw as well: any value at all means a commit was started here and not
	// accounted for, whatever this build makes of the list.
	st.ReplicaCommitting, _ = ParseMetadata(domXML, MetadataFieldReplicaCommitting)

	// Raw and unconditioned, like ReplicaIncomplete above and for the same
	// reason: presence is the finding. A value written by a newer vmsync, or
	// one torn mid-splice, must still reach the overwrite gates -- dropping
	// it would turn "this copy served live" into silence on exactly the
	// domains where that silence overwrites the only copy of the data.
	st.LastPromotedAt, _ = ParseMetadata(domXML, MetadataFieldLastPromotedAt)

	st.Fence.ID, _ = ParseMetadata(domXML, MetadataFieldFenceID)
	st.Fence.Source, _ = ParseMetadata(domXML, MetadataFieldFenceSource)
	st.Fence.ArmedBy, _ = ParseMetadata(domXML, MetadataFieldFenceArmedBy)
	st.Fence.ArmedAt = parseUnix(domXML, MetadataFieldFenceArmedAt)

	if v, err := ParseMetadata(domXML, MetadataFieldFailureCount); err == nil && v != "" {
		if n, convErr := strconv.Atoi(v); convErr == nil {
			st.FailureCount = n
		}
	}
	if v, err := ParseMetadata(domXML, MetadataFieldReplicaTargets); err == nil && v != "" {
		for _, e := range strings.Split(v, ",") {
			if e = strings.TrimSpace(e); e != "" {
				st.ReplicaTargets = append(st.ReplicaTargets, e)
			}
		}
	}

	return st
}

func parseUnix(domXML, field string) int64 {
	v, err := ParseMetadata(domXML, field)
	if err != nil || v == "" {
		return 0
	}
	n, err := strconv.ParseInt(v, 10, 64)
	if err != nil {
		return 0
	}
	return n
}

// ApplyMetadata merges updates and drops removals on a domain's vmsync
// metadata.
//
// A thin name over SetDomainMetadataFields, kept because the failover paths
// read better for it. See metadata.go for why this no longer redefines the
// domain, and why refusing on a concurrent change beats retrying.
func ApplyMetadata(mgr *Manager, domainName string, updates map[string]string, removals ...string) error {
	return SetDomainMetadataFields(mgr, domainName, updates, removals...)
}

// ShutdownDomain asks a domain to shut down cleanly and waits for it,
// bounded by timeout.
//
// It never falls back to destroying the domain. A graceful shutdown that
// does not complete means the guest is not responding to ACPI -- a stuck
// service, a dialog waiting on someone, an OS mid-update -- and pulling its
// power is a decision with consequences inside that guest, so it belongs to
// a person rather than to a timeout expiring. The caller is told plainly
// what happened and can destroy it themselves.
//
// A domain that is already shut off satisfies this immediately. That makes
// the operation convergent, which matters because the one thing a caller
// does after a partial failure is run it again.
func ShutdownDomain(ctx context.Context, mgr *Manager, domainName string, timeout time.Duration) error {
	dom, err := mgr.LookupDomain(domainName)
	if err != nil {
		return err
	}
	defer dom.Free()

	state, _, err := dom.GetState()
	if err != nil {
		return fmt.Errorf("read domain %s state: %w", domainName, err)
	}
	if state == libvirt.DOMAIN_SHUTOFF {
		trace.Info("domain is already shut down", "vm", domainName)
		return nil
	}

	trace.Info("asking domain to shut down", "vm", domainName, "timeout", timeout)
	if err := dom.ShutdownFlags(libvirt.DOMAIN_SHUTDOWN_DEFAULT); err != nil {
		// Convergent here too, and this is a race that really happens rather
		// than a theoretical one: the domain can reach SHUTOFF between the
		// GetState above and this request -- a guest that was already
		// shutting down, or a peer's fence that got there first -- and libvirt
		// answers a shutdown request on a stopped domain with
		// ERR_OPERATION_INVALID. Reporting that as a failure contradicts the
		// state check ten lines up, which treats an already-stopped domain as
		// success precisely because this operation is meant to be repeatable.
		//
		// The state is re-read rather than the error code matched: what the
		// caller needs to know is whether the domain is down, and that is a
		// better question than which errno explained the refusal.
		if state, _, serr := dom.GetState(); serr == nil && state == libvirt.DOMAIN_SHUTOFF {
			trace.Info("domain stopped while the shutdown request was being made, which is the outcome that was wanted", "vm", domainName, "request_error", err)
			return nil
		}
		return fmt.Errorf("request shutdown of domain %s: %w", domainName, err)
	}

	deadline := time.Now().Add(timeout)
	for {
		state, _, err := dom.GetState()
		if err != nil {
			return fmt.Errorf("poll domain %s state during shutdown: %w", domainName, err)
		}
		if state == libvirt.DOMAIN_SHUTOFF {
			trace.Info("domain shut down cleanly", "vm", domainName)
			return nil
		}
		if time.Now().After(deadline) {
			return fmt.Errorf("domain %s did not shut down within %s and is still running -- it is not responding to a clean shutdown request; stop it yourself and retry, rather than having this destroy it", domainName, timeout)
		}
		select {
		case <-ctx.Done():
			return fmt.Errorf("waiting for domain %s to shut down: %w", domainName, ctx.Err())
		case <-time.After(2 * time.Second):
		}
	}
}

// StartDomain boots a domain, treating one that is already running as
// success.
//
// Convergence again, and here it is load-bearing rather than tidy: a
// promotion writes its metadata before starting the domain, so "promoted
// but not running" is a state a failed promotion legitimately leaves
// behind. Re-issuing the promotion has to be able to finish the job, and
// libvirt's own "domain is already running" error would turn the retry into
// a failure.
func StartDomain(mgr *Manager, domainName string) error {
	dom, err := mgr.LookupDomain(domainName)
	if err != nil {
		return err
	}
	defer dom.Free()

	active, err := DomainActive(dom)
	if err != nil {
		return fmt.Errorf("read domain %s runtime state: %w", domainName, err)
	}
	if active {
		trace.Info("domain is already running", "vm", domainName)
		return nil
	}
	if err := dom.Create(); err != nil {
		return fmt.Errorf("start domain %s: %w", domainName, err)
	}
	trace.Info("domain started", "vm", domainName)
	return nil
}
