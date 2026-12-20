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
	"sync"
	"time"

	"vmsync/pkg/trace"
)

// sourceRelayKeepalive is how often a run connects to the relay it started on
// the source host, and sourceRelayProbeTimeout how long one such connection may
// take.
//
// THE RELAY ENDS ITSELF when nothing has been connected to it for its idle
// lease (defaultRelayLease in cmd/vmsync-bridge-helper, fifteen minutes), so
// that a relay whose driver died does not listen for ever. A connection is the
// only sign of life it accepts. A run has one open during the copy, and needs
// the relay again for -verify after everything the target does in between:
// hashing what was written, committing it, taking the restore point. On a large
// disk that takes longer than the lease, the relay is gone by then, and the
// verify fails on a run that had done everything else.
//
// So the run keeps connecting. Each probe is a complete NBD handshake through
// the bridge, opened and closed again, and the relay's idle clock restarts when
// it closes.
//
// THE PAIRING RULE. This must stay far SHORTER than the relay's lease, so that
// several probes in a row can be lost to a network fault before the relay gives
// up. 45 seconds also stays under the minute after which some firewalls drop
// what they consider idle. The helper is told nothing about this: it keeps its
// lease, and a run that dies stops probing, which is what lets the relay end
// itself as it was built to.
const (
	sourceRelayKeepalive    = 45 * time.Second
	sourceRelayProbeTimeout = 5 * time.Second
)

// What -test=relay-gap puts in place of a large disk: the idle lease it starts
// the source relay with, and how long it then waits between the commit and the
// verify. See libvirtsync.TestFaultRelayGap.
//
// THE PAIRING, which a test pins. The wait has to outlast the lease by more than
// a third of it, because the relay looks at its lease every third and may
// notice that late. The lease has to be more than twice the keepalive period,
// so that one lost probe does not end a relay the keepalive is in fact
// keeping. And the keepalive is the shipped one, not a faster one, or the test
// would pass on a period that real runs do not have.
const (
	testRelayLease = 2 * time.Minute
	testRelayGap   = 170 * time.Second
)

// waitOutRelayGap waits for d, or until the run is cancelled.
func waitOutRelayGap(ctx context.Context, d time.Duration) {
	t := time.NewTimer(d)
	defer t.Stop()
	select {
	case <-ctx.Done():
	case <-t.C:
	}
}

// relayKeepaliveLoop probes on every tick until stop is closed.
//
// A probe that fails ends neither the run nor the loop. The relay may answer
// the next one, and if it is really gone, the step that needs it says so with
// its own error. said is told when a run of failures begins (with the error)
// and when it ends (with nil), so a relay that stays unreachable is one WARNING
// and not one a tick.
//
// The clock and the probe are arguments, so this is testable without a relay.
func relayKeepaliveLoop(stop <-chan struct{}, tick <-chan time.Time, probe func() error, said func(err error)) {
	failing := false
	for {
		select {
		case <-stop:
			return
		case _, open := <-tick:
			if !open {
				return
			}
		}
		// Stop again, because the select does not settle it: with a stop and a
		// tick both ready it picks one at random. A probe sent into a bridge
		// that is being taken down fails, and would report a fault on a run
		// that is ending cleanly.
		if keepaliveStopped(stop) {
			return
		}
		err := probe()
		// And a stop that arrived DURING the probe: its result says nothing
		// about a relay somebody is stopping.
		if keepaliveStopped(stop) {
			return
		}
		if (err != nil) != failing {
			failing = err != nil
			said(err)
		}
	}
}

// keepaliveStopped reports whether stop has been closed, without waiting for it.
func keepaliveStopped(stop <-chan struct{}) bool {
	select {
	case <-stop:
		return true
	default:
		return false
	}
}

// startRelayKeepalive runs relayKeepaliveLoop on a ticker until the returned
// function is called. That function waits for a probe in flight, so nothing is
// still connecting when the caller goes on to take the bridge down, and it may
// be called more than once.
func startRelayKeepalive(every time.Duration, probe func() error, said func(err error)) (stop func()) {
	stopCh := make(chan struct{})
	done := make(chan struct{})
	t := time.NewTicker(every)
	go func() {
		defer close(done)
		defer t.Stop()
		relayKeepaliveLoop(stopCh, t.C, probe, said)
	}()
	var once sync.Once
	return func() {
		once.Do(func() { close(stopCh) })
		<-done
	}
}

// sourceRelayKeepaliveSaid logs the two things worth knowing about the
// keepalive: that the relay stopped answering, and that it answers again.
func sourceRelayKeepaliveSaid(err error) {
	if err != nil {
		trace.Warning("the relay on the source host did not answer its keepalive. It ends itself when nothing connects to it for its idle lease, so if this lasts, the -verify at the end of this run will find it gone",
			"probed_every", sourceRelayKeepalive.String(), "error", err)
		return
	}
	trace.Info("the relay on the source host answers its keepalive again")
}
