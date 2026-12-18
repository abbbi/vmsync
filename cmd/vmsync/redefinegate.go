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
	"errors"
	"fmt"

	"vmsync/pkg/libvirtsync"
)

// targetRedefineGate turns what libvirtsync.TargetAllowsRedefine found into
// what this run does about it.
//
// refusal is nil for a target that can be redefined, and the run goes on.
//
// A target that cannot be (a snapshot or a managed save image on it) stops the
// run here, before anything is copied, committed or set aside. A plain sync and
// a -reinit both end in DefineDomain, which refuses the same thing, so going on
// only moves the refusal to after the damage.
//
// -force-clean goes on, and the refusal comes back as a warning to log. It
// removes the target domain with everything attached to it
// (forceCleanTargetDomain), which is how this state is cleared by vmsync.
//
// Any other error means libvirt could not be asked, and stops the run as it is.
func targetRedefineGate(refusal error, forceClean bool) (warning string, err error) {
	switch {
	case refusal == nil:
		return "", nil
	case !errors.Is(refusal, libvirtsync.ErrTargetCannotBeRedefined):
		return "", refusal
	case forceClean:
		return refusal.Error(), nil
	}
	return "", fmt.Errorf("%w. Nothing has been copied or changed. -force-clean removes the target domain with its snapshots and managed save image and copies it again in full", refusal)
}
