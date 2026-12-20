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

package nbdbridge

import (
	"fmt"
	"net"
	"path"
	"strconv"
	"strings"

	"vmsync/pkg/streamrelay"
	"vmsync/pkg/util"
)

// quoteArgs renders a command as individually shell-quoted tokens, so the
// remote shell's own word-splitting (and its $IFS setting, whatever that
// happens to be) can't corrupt an argument like "127.0.0.1:20200" into the
// wrong number of words.
func quoteArgs(args ...string) string {
	quoted := make([]string, len(args))
	for i, a := range args {
		quoted[i] = util.ShQuote(a)
	}
	return strings.Join(quoted, " ")
}

// BuildStartCommand returns a shell command that backgrounds cfg.HelperPath
// (vmsync-bridge-helper, deployed to the remote host by the user ahead of
// time -- see pkg/nbdbridge/tools.go's CheckRemote) listening on
// bridgePort and forwarding each accepted connection to the real NBD export
// on 127.0.0.1:realPort, and records its PID in pidFile.
//
// The listen address is 0.0.0.0:bridgePort by default, so the local relay
// can dial it directly over the network, or 127.0.0.1:bridgePort when
// cfg.UseSSH is set (reachable only through the caller's own SSH tunnel) --
// see Config.UseSSH's doc comment for the tradeoff.
//
// The CONNECT address is the real qemu-nbd on that same host: loopback,
// unless a narrowed -source-nbd-bind/-target-nbd-bind means it is not
// listening there. See Config.ConnectHost.
//
// No socat (or any other external tool) is involved: the helper does its own
// listening, accepting, compression, and buffering natively in one program.
func BuildStartCommand(cfg Config, bridgePort, realPort int, pidFile, logFile string) string {
	listenHost := "0.0.0.0"
	if cfg.UseSSH {
		listenHost = "127.0.0.1"
	}
	// Where the real qemu-nbd is, as seen from the far host. Loopback
	// unless -source-nbd-bind/-target-nbd-bind narrowed it, in which case
	// qemu-nbd is not on loopback at all; see Config.ConnectHost.
	connectHost := cfg.ConnectHost
	if connectHost == "" {
		connectHost = "127.0.0.1"
	}
	args := []string{
		cfg.HelperPath,
		"-listen", net.JoinHostPort(listenHost, strconv.Itoa(bridgePort)),
		// JoinHostPort, not Sprintf: an IPv6 bind has to arrive bracketed
		// or the helper cannot parse its own argument.
		"-connect", net.JoinHostPort(connectHost, strconv.Itoa(realPort)),
	}
	if cfg.Compress {
		algo := cfg.CompressAlgo
		if algo == "" {
			algo = "zstd"
		}
		// Via streamrelay rather than inline: vmsync's flag, the helper's flag
		// and this command all have to turn "unset" into the same concrete
		// level, and three copies of the rule is three chances for a relay to
		// run at a level nobody chose.
		level := streamrelay.ResolveLevel(streamrelay.Algo(algo), cfg.CompressLevel)
		// vmsync-bridge-helper's -compress is an "optional value" flag,
		// same shape as vmsync's own -compress (bare -compress defaults to
		// s2). Like any such flag, an explicit value MUST be given via
		// "-compress=value" -- never as a separate "-compress value"
		// argument pair: the flag package's bool-flag optimization that
		// lets it work bare also means a following space-separated
		// argument is never consumed as its value, silently becoming an
		// unrelated positional argument instead (which vmsync-bridge-helper
		// now rejects outright via its own flag.NArg() check -- getting
		// this wrong here would make every compressed sync fail).
		args = append(args, "-compress="+algo, "-compress-level", level)
	}
	if cfg.NetBufferEnabled() {
		// Same "=" requirement as -compress above, and for the same reason
		// (-netbuffer is also an optional-value flag on the helper side).
		args = append(args, "-netbuffer="+cfg.NetBufferBlock+","+cfg.NetBufferSize)
	}
	if cfg.IdleTimeout > 0 {
		args = append(args, "-idle-timeout", cfg.IdleTimeout.String())
	}
	// THE HELPER RECORDS ITS OWN PID, via -pidfile, and this command does
	// not. It used to end in `& echo $! > pidFile`, which looks equivalent
	// and is not: the redirection runs after the fork, in a shell that
	// belongs to the SSH session, while setsid has already carried the
	// helper out of that session. A driver that dies in between takes the
	// recording shell with it and leaves the helper running under no name --
	// invisible to BuildStopCommand, to killOrphanedRemoteBridge and to any
	// sweep, all of which begin by reading this file. One was found that way
	// on a production target, still listening two hours later.
	args = append(args, "-pidfile", pidFile)
	helperCmd := quoteArgs(args...)

	return fmt.Sprintf("setsid sh -c %s </dev/null >%s 2>&1 &",
		util.ShQuote(helperCmd), util.ShQuote(logFile))
}

// BuildStopCommand returns a shell command that kills the process group
// started by BuildStartCommand and removes its bookkeeping files. setsid
// makes the backgrounded shell its own process group leader (pid == pgid);
// since the shell execs the helper directly (a single simple command with
// only redirections, no pipeline), the helper ends up running as that same
// PID/PGID, so a negative-PID kill reaches it (and, defensively, anything
// else that might ever share its process group) directly.
func BuildStopCommand(pidFile, logFile, helperPath string) string {
	// Proved before it signals, and a GROUP kill: the helper is
	// setsid-detached and its own group leader, so its relay children have to
	// go with it. A kill aimed by the pidfile's number alone would signal the
	// group of whatever now answers to it, and the number goes stale for
	// reasons this package documents elsewhere -- the helper exits on its own
	// lease, and a kill -9 of it leaves the pidfile behind.
	//
	// helperPath is here for the comm half of that proof. The expected
	// executable name is the installed helper's, which the operator chooses,
	// so it cannot be a constant: a target running the helper from
	// /usr/bin/vmsync-helper has comm "vmsync-helper". VerifiedKill
	// truncates it the way the kernel does.
	return util.VerifiedKill{
		PidFile: pidFile,
		Comm:    path.Base(helperPath),
		Group:   true,
		Remove:  []string{logFile},
	}.Command()
}

// BuildReadinessCheckCommand returns a shell command that succeeds (exit 0)
// only when bridgePort is genuinely in LISTEN state under the PID recorded
// in pidFile -- see waitForRemoteListening's own doc comment
// (pkg/nbdbridge/remote.go) for the full reasoning behind checking this
// specific thing (not bare process liveness, not a real connect probe, not
// "anything" listening on the port). Extracted into its own pure function,
// alongside this file's other shell-command builders, specifically so this
// exact string -- easy to get subtly wrong given the nested quoting a nested
// $(cat ...) substitution requires -- has direct test coverage instead of
// being an untested, inline part of a polling loop that only a live SSH
// connection could ever exercise.
//
// The trailing comma in "pid=$(cat ...)," is deliberate, not decorative: ss's
// own output always follows a listening socket's pid with a comma before the
// next field (e.g. "pid=12345,fd=3"), so matching through the comma is what
// stops pid 123 from ever falsely matching a real pid of 1234 or 12345.
func BuildReadinessCheckCommand(bridgePort int, pidFile string) string {
	filter := fmt.Sprintf("( sport = :%d )", bridgePort)
	return "ss -Htlnp " + util.ShQuote(filter) + " | grep -q \"pid=$(cat " + util.ShQuote(pidFile) + "),\""
}
