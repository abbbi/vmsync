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
	"fmt"
	"os"

	"vmsync/pkg/trace"
)

// forceExitSignal is the number of the stop signal that ends a sync at once,
// without the rest of its cleanup. The first one starts that cleanup (the
// signal handler in run()); the ones in between are counted, logged, and change
// nothing.
//
// They change nothing because the cleanup is what gives the source VM back: it
// thaws the guest, resumes a source suspended for -verify, and stops the backup
// job and the exports. It is bounded and ends the run by itself, so a signal
// that arrives while it runs has nothing to hurry. Nor is a second signal an
// operator losing patience: a supervisor sends two without meaning anything by
// the second. systemd signals every process of vmsync-agent's unit, and the
// agent signals each vmsync it started on top of that (cmd.Cancel in
// cmd/vmsync-agent's scheduler.go and opexec.go). A cleanup that ended at that
// second signal would leave the guest frozen.
//
// The last one is for an operator whose cleanup really does not end. Every line
// logged for a signal before it names it, so that nobody has to guess how many
// it takes.
const forceExitSignal = 5

// watchRepeatedStopSignals counts the stop signals that follow the first, which
// the signal handler has already taken from sigCh, and calls forceExit when
// number forceExitSignal arrives. It returns after that call, or when done is
// closed because the run is over.
//
// sigCh needs room for forceExitSignal signals: the runtime drops a signal that
// finds the channel full, and a dropped signal is not counted. Two signals that
// arrive at the same instant can still reach the process as one.
func watchRepeatedStopSignals(sigCh <-chan os.Signal, done <-chan struct{}, forceExit func()) {
	for number := 2; ; number++ {
		var sig os.Signal
		select {
		case sig = <-sigCh:
		case <-done:
			return
		}
		if number >= forceExitSignal {
			trace.Error(fmt.Sprintf("received stop signal number %d: exiting NOW without finishing the cleanup. A guest may be left frozen, a source VM paused, a backup job open on the source or an export running on the target; check them by hand", number),
				"signal", sig.String())
			forceExit()
			return
		}
		trace.Warning(fmt.Sprintf("received stop signal number %d while the cleanup is running: the cleanup goes on, and the run ends by itself when it is done. Stop signal number %d forces an immediate exit that skips the rest of the cleanup", number, forceExitSignal),
			"signal", sig.String())
	}
}
