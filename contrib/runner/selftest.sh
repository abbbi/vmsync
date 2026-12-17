#!/bin/bash
# selftest.sh -- the launcher, checked without a hypervisor.
#
# vmsync-parallel.sh drives real replication, so it cannot be RUN to test it.
# It is SOURCED instead: everything that acts lives in its main(), which it
# calls only when executed, so sourcing the real file defines every function
# and starts nothing. The cases below then drive those functions against
# temporary paths, as separate processes where that matters.
#
# Two questions are answered that way. Can two instances ever hold the lock at
# once? And does a parallel run say which VM each pid belongs to?
#
# WHY IT EXISTS. The lock used to be a directory made with mkdir, with the
# holder's pid written inside it, and the decision to break it came from reading
# that pid back -- so "no record" was indistinguishable from "holder gone", and
# any ps failure read as "stale". Either way the script removed a live holder's
# lock and ran alongside it, on a hypervisor whose port accounting assumes a
# single instance. It is an flock now, and these assertions are what keep it one.
#
# Usage: ./selftest.sh [path/to/vmsync-parallel.sh]
#        VMSYNC_SELFTEST_KEEP=1 leaves the work directory for inspection.
# Exits non-zero if anything fails.
#
# Needs flock and setsid for the locking cases, so it is a Linux check: on a
# host without them it runs the source-level rules, says the rest were skipped,
# and says a clean run there proves less.
set -u

HERE="$(cd "$(dirname "$0")" && pwd)"
SCRIPT="${1:-$HERE/vmsync-parallel.sh}"
[ -r "$SCRIPT" ] || { echo "cannot read $SCRIPT" >&2; exit 2; }

WORK="$(mktemp -d)"
# VMSYNC_SELFTEST_KEEP=1 leaves the work directory and says where it is. The
# harness this builds is a generated file, and a generated file that is deleted
# on exit is one you cannot read when a case fails for a reason that is in it.
if [ "${VMSYNC_SELFTEST_KEEP:-0}" = 1 ]; then
	echo "keeping $WORK"
else
	trap 'rm -rf "$WORK"' EXIT
fi
PASS=0
FAIL=0
SKIPPED=0

# The behavioural half needs the tools the lock itself needs. On a host without
# them -- a Windows workstation under Git Bash, for instance -- those cases
# cannot run, and reporting them as failures would be noise that hides a real
# one. The source-level rules at the end need neither and always run.
CAN_LOCK=yes
for tool in flock setsid; do
	command -v "$tool" > /dev/null 2>&1 || CAN_LOCK=no
done

check() {
	local what="$1" want="$2" got="$3"
	if [ "$got" = "$want" ]; then
		PASS=$((PASS + 1))
		printf '  ok    %s\n' "$what"
	else
		FAIL=$((FAIL + 1))
		printf '  FAIL  %s\n        want: %s\n        got:  %s\n' "$what" "$want" "$got"
	fi
}

# --- the real file, sourced -----------------------------------------------
#
# vmsync-parallel.sh keeps everything that acts inside main() and calls main
# only when executed, so sourcing it defines and initialises and runs nothing.
# Every function driven below is therefore the one that ships.
#
# It was not always done this way. The functions used to be cut out with
# `sed -n '/^name() {/,/^}/p'` and reassembled beside hand-written globals,
# which tests a file this repo does not ship. Three things were wrong with it,
# and two of them had already happened: the reconstruction diverged the moment
# a global was added to the script and not to the harness; `/^}/` finds the
# right closing brace only because exectasks' nested functions happen to be
# indented; and the list of functions to copy was maintained by hand, with a
# missing one reported as "this host cannot check that" rather than as a
# broken harness.
#
# REFUSED rather than attempted on a script with no guard. This harness is
# documented as something you can point at an older copy to see what it fails,
# and sourcing one of those would not test a launcher -- it would start a
# replication.
# Comments stripped before looking, because the paragraph above the guard in
# vmsync-parallel.sh explains the guard and therefore names BASH_SOURCE too: a
# detector that matched prose would report "sourceable" for a script whose
# guard had been replaced by `if true`, and then source it.
SOURCEABLE=yes
grep -vE '^[[:space:]]*#' "$SCRIPT" | grep -q 'BASH_SOURCE\[0\]' || SOURCEABLE=no

HARNESS="$WORK/harness.sh"
{
	printf '%s\n' ". \"$SCRIPT\""
	# AFTER the source, so these win over the shipped configuration. Nothing
	# below may touch /run, /var/log or a real replica.
	printf '%s\n' "LOCK_FILE=\"$WORK/lock\""
	printf '%s\n' "PID_FILE=\"$WORK/pid\""
	printf '%s\n' "LEGACY_LOCK_DIR=\"$WORK/legacy\""
	# The directory-based lock this replaced, for a run pointed at a pre-fix
	# script.
	printf '%s\n' "LOCK_DIR=\"$WORK/lockdir\""
	printf '%s\n' "LOG_FILE=\"$WORK/log\""
	printf '%s\n' "RUN_DIR=\"$WORK\""
	printf '%s\n' 'PROGRAM=selftest'
	printf '%s\n' 'DEBUG=false'
	# holder_note arrived with the lock fix, so a pre-fix script has none and
	# acquire_lock would die calling it.
	printf '%s\n' 'declare -F holder_note > /dev/null || holder_note() { :; }'
} > "$HARNESS"

echo "=== the launcher can be driven without running it ==="

# A CHECK rather than a bare skip, and the difference matters twice. Pointed at
# an older copy, a failure here is the harness doing its documented job --
# saying what that copy fails. Pointed at this one, a skip would have let
# somebody delete the guard and still see a green run with every behavioural
# case quietly stood down.
check "the launcher can be sourced without running" "yes" "$SOURCEABLE"

if [ "$SOURCEABLE" = no ]; then
	echo "        Every behavioural case below is skipped, because sourcing this"
	echo "        script would start a replication rather than test one."
	SKIPPED=1
	CAN_LOCK=no
else
	# Sourced once here purely to fail early and loudly: a function that is
	# gone should stop the harness rather than make every case that needs it
	# report SKIP.
	for fn in log log_quit acquire_lock release_lock describePids exectasks; do
		bash -c ". '$HARNESS' > /dev/null 2>&1; declare -F $fn > /dev/null" ||
			{ echo "MISSING after sourcing $SCRIPT: $fn"; exit 2; }
	done
fi

# Each instance is its own PROCESS, because an flock belongs to the open file
# description: a subshell that inherited an already-locked descriptor would
# share the lock rather than contend for it, and every assertion below would
# pass for the wrong reason.
instance() {
	local action="$1"
	bash -c ". '$HARNESS'; $action" 9>&-
}

reset() { rm -rf "$WORK/lock" "$WORK/pid" "$WORK/legacy" "$WORK/log" "$WORK/lockdir" "$WORK/held" "$WORK/held2" "$WORK/held3"; }

if [ "$CAN_LOCK" = no ]; then
	echo "=== two instances cannot both hold it ==="
	echo "  SKIP  this host has no flock and/or no setsid, so the locking cases cannot run here"
	echo "        (they are what the Linux hosts this script runs on exercise; the rules below still apply)"
	SKIPPED=1
fi

if [ "$CAN_LOCK" = yes ]; then
echo "=== two instances cannot both hold it ==="

reset
# A holder that keeps the lock for the length of the test.
instance 'acquire_lock; echo HELD > '"$WORK/held"'; sleep 30' &
holder=$!
for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
	[ -f "$WORK/held" ] && break
	sleep 0.1
done
check "the first instance acquires it" "yes" "$([ -f "$WORK/held" ] && echo yes || echo no)"

out="$(instance 'acquire_lock; echo TOOK_IT' 2>&1)"
rc=$?
check "the second instance backs off rather than running" "0" "$rc"
check "  and does not proceed" "no" "$(echo "$out" | grep -q TOOK_IT && echo yes || echo no)"
check "  and says somebody else is running" "yes" "$(echo "$out" | grep -qi "already running" && echo yes || echo no)"

# THE ORIGINAL DEFECT, both halves. An empty or absent pid file used to be
# indistinguishable from "the holder is gone" -- which is exactly the state
# between taking the lock and recording the pid, and the permanent state if
# that write ever failed.
: > "$WORK/pid"
out="$(instance 'acquire_lock; echo TOOK_IT' 2>&1)"
check "an EMPTY pid file does not authorise a takeover" "no" "$(echo "$out" | grep -q TOOK_IT && echo yes || echo no)"

rm -f "$WORK/pid"
out="$(instance 'acquire_lock; echo TOOK_IT' 2>&1)"
check "a MISSING pid file does not authorise a takeover" "no" "$(echo "$out" | grep -q TOOK_IT && echo yes || echo no)"

# And the lock file itself is still the holder's: nothing removed it.
check "the holder's lock file is untouched" "yes" "$([ -f "$WORK/lock" ] && echo yes || echo no)"

kill "$holder" 2>/dev/null
wait "$holder" 2>/dev/null

echo "=== and the lock is not permanent ==="

# The control: without this, "never acquire" would pass everything above.
reset
out="$(instance 'acquire_lock; echo TOOK_IT' 2>&1)"
check "a lock nobody holds is acquired" "yes" "$(echo "$out" | grep -q TOOK_IT && echo yes || echo no)"

# SIGKILL is the case a pid-file scheme exists to survive and an flock does not
# need to: the kernel drops it, so there is no stale lock and nothing to break.
#
# The whole PROCESS GROUP is killed, and the first version of this test did not
# do that -- it killed the shell only, and the `sleep` it had started kept the
# lock alive. That is not a test artefact to route around but the behaviour
# itself: `exec 9>>` leaves fd 9 open in every child the launcher spawns, so a
# launcher killed while its vmsync children are still running keeps the lock
# until they finish. That is the right answer -- the work the lock protects is
# still in flight -- and it is asserted separately below.
reset
setsid bash -c ". '$HARNESS'; acquire_lock; echo HELD > '$WORK/held2'; sleep 30" 9>&- &
victim=$!
for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
	[ -f "$WORK/held2" ] && break
	sleep 0.1
done
vpgid="$(ps -o pgid= -p "$victim" 2>/dev/null | tr -d ' ')"
[ -n "$vpgid" ] && kill -9 -- "-$vpgid" 2>/dev/null
wait "$victim" 2>/dev/null
sleep 0.2
out="$(instance 'acquire_lock; echo TOOK_IT' 2>&1)"
check "a SIGKILLed holder and its children leave an acquirable lock" "yes" "$(echo "$out" | grep -q TOOK_IT && echo yes || echo no)"

# The other half, asserted because it is a property and not an accident: while
# a child of the dead launcher is still running, the lock is still held.
reset
setsid bash -c ". '$HARNESS'; acquire_lock; echo HELD > '$WORK/held3'; sleep 30" 9>&- &
victim2=$!
for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
	[ -f "$WORK/held3" ] && break
	sleep 0.1
done
vpgid2="$(ps -o pgid= -p "$victim2" 2>/dev/null | tr -d ' ')"
kill -9 "$victim2" 2>/dev/null
wait "$victim2" 2>/dev/null
out="$(instance 'acquire_lock; echo TOOK_IT' 2>&1)"
check "a surviving child of a dead launcher still holds the lock" "no" "$(echo "$out" | grep -q TOOK_IT && echo yes || echo no)"
[ -n "$vpgid2" ] && kill -9 -- "-$vpgid2" 2>/dev/null

# Releasing must not unlink the lock: unlinking a lock file is its own hazard,
# and the next acquirer would get an inode nobody else can see.
reset
instance 'acquire_lock; release_lock' >/dev/null 2>&1
check "release leaves the lock file in place" "yes" "$([ -f "$WORK/lock" ] && echo yes || echo no)"
check "release removes the pid record" "no" "$([ -f "$WORK/pid" ] && echo yes || echo no)"

fi  # CAN_LOCK

echo "=== nothing decides from a record ==="

# Source-level, because the absence of a code path cannot be observed by
# running it. The pid file may be READ for a log line; it must not be fed to
# ps, and nothing may remove a lock.
# The WHOLE lock path, not just acquire_lock. The first version of this check
# looked at acquire_lock alone, and a mutation that fed the pid record to ps
# inside holder_note survived it -- benign there, since holder_note only decides
# whether to name the holder in a log line, but it is the fail-open pattern this
# fix removed and the next edit could promote it. The rule is that nothing in
# the lock path decides anything from a record.
body="$(for __fn in acquire_lock holder_note; do sed -n "/^${__fn}() {/,/^}/p" "$SCRIPT"; done)"
# Word-bounded, and the first version was not: it matched 'ps ' and fired on
# "stops two launchers" inside the function's own error message.
check "nothing in the lock path consults ps" "no" \
	"$(printf '%s\n' "$body" | grep -vE '^[[:space:]]*#' | grep -qE '(^|[^[:alnum:]_])ps([^[:alnum:]_]|$)' && echo yes || echo no)"
check "nothing in the lock path removes a lock" "no" \
	"$(printf '%s\n' "$body" | grep -vE '^\s*#' | grep -qE 'rm -rf|rmdir' && echo yes || echo no)"
check "the lock path asks flock" "yes" \
	"$(printf '%s\n' "$body" | grep -vE '^[[:space:]]*#' | grep -q 'flock' && echo yes || echo no)"
# Non-blocking. A blocking flock would turn "somebody else is running, exit"
# into "wait for them", and a launcher driven from cron would then pile up one
# waiting process per tick instead of standing down.
check "  and does not wait for the holder" "yes" \
	"$(printf '%s\n' "$body" | grep -vE '^[[:space:]]*#' | grep -qE 'flock[[:space:]]+-[a-z]*n' && echo yes || echo no)"
rel="$(sed -n '/^release_lock() {/,/^}/p' "$SCRIPT")"
check "release_lock never removes a lock" "no" \
	"$(printf '%s\n' "$rel" | grep -vE '^\s*#' | grep -qE 'rm -rf|rmdir' && echo yes || echo no)"

echo "=== pid logs name the VM they belong to ==="

# BEHAVIOURAL, not source-level: exectasks runs what it is given, so it can be
# driven with three harmless commands and the log read for what an operator
# would see at 03:00 with a dozen replications in flight. Nothing here needs a
# hypervisor and nothing here replicates anything.
#
# Through the same $HARNESS as everything else, so PROCESS_STATE_CMD and every
# other global are the shipped values. An earlier version of this section built
# its own lib and set its own globals, and when PROCESS_STATE_CMD was added to
# the script the test went on running without it -- while claiming in a comment
# to be exercising what ships. That is why there is one harness now.
if [ "$SOURCEABLE" = yes ]; then
	# keepLogging must be non-zero or the running-pids line never fires: it
	# lives inside _ExecTasksTimeCheck's `keepLogging -ne 0` branch, and the
	# first version of this test passed 0 and then asserted on a line the
	# function had been told not to print.
	run_tasks() {
		bash -c '. "$0"; exectasks "$1" selftest false 0 0 0 0 false .05 1800 false false false 2 "" "" "" "0" "$2"' \
			"$HARNESS" "${1}" "${2:-}" 2>&1
	}

	out="$(run_tasks 'sleep 0.4;sleep 0.4;sleep 0.4' 'web01;db02;mail03')"
	check "a running pid is named with its description" "yes" \
		"$(printf '%s\n' "$out" | grep -qE 'pids \[[0-9]+\((web01|db02|mail03)\)' && echo yes || echo no)"
	check "the launch line names the description" "yes" \
		"$(printf '%s\n' "$out" | grep -q 'Running command for \[web01\]' && echo yes || echo no)"

	# The line an operator greps for. A bare pid here is useless by the time
	# anyone reads it: the process is gone and /proc with it.
	out="$(run_tasks 'sleep 0.2;false' 'web01;db02')"
	check "a failed pid is named with its description" "yes" \
		"$(printf '%s\n' "$out" | grep -qE 'finished monitoring pid \[[0-9]+\(db02\)\] with exitcode \[1\]' && echo yes || echo no)"

	# BACKWARDS COMPATIBILITY, and the reason the argument went at 19 rather
	# than into the middle: every other caller passes no list at all and must
	# see exactly what it saw before -- a bare number, with no empty
	# parentheses standing in for a description that does not exist.
	out="$(run_tasks 'sleep 0.4;sleep 0.4;sleep 0.4' '')"
	check "no description list leaves the pids bare" "no" \
		"$(printf '%s\n' "$out" | grep -qE 'pids? \[[0-9]+\(' && echo yes || echo no)"
	check "  and logs no empty parentheses" "no" \
		"$(printf '%s\n' "$out" | grep -q '()' && echo yes || echo no)"

	# A short list must fall back per item rather than shift every later
	# description onto the wrong pid, which is what an off-by-one here would
	# do: name one VM with another's pid, in the log an operator acts on.
	out="$(run_tasks 'sleep 0.3;sleep 0.3' 'web01')"
	check "a short description list names what it can" "yes" \
		"$(printf '%s\n' "$out" | grep -q 'Running command for \[web01\]' && echo yes || echo no)"
	check "  and does not invent a description for the rest" "no" \
		"$(printf '%s\n' "$out" | grep -q 'Running command for \[\]' && echo yes || echo no)"

	# THE OTHER MODE. The launcher only ever uses ParallelExec, but
	# WaitForTaskCompletion is code in this same function and reaches the
	# mapping by a different route: nothing is launched there, so a pid can
	# only be paired with its description where the pids are read. Untested,
	# that half would be written and never run.
	#
	# The sleeps are started INSIDE the subshell so they are real children of
	# the shell that waits on them -- started out here, every `wait` would
	# fail with "not a child of this shell" and the test would be measuring
	# that instead. DEBUG=true because in this mode the pid list is logged at
	# DEBUG level only.
	out="$(bash -c '. "$0"; DEBUG=true; sleep 0.5 & p1=$!; sleep 0.5 & p2=$!; exectasks "$p1;$p2" selftest false 0 0 0 0 false .05 1800 false false false 0 "" "" "" "0" "web01;db02"' \
		"$HARNESS" 2>&1)"
	check "a watched pid is named too (WaitForTaskCompletion)" "yes" \
		"$(printf '%s\n' "$out" | grep -qE 'pids \[[0-9]+\((web01|db02)\)' && echo yes || echo no)"
fi

echo "=== the launcher hands its descriptions over ==="

# Source-level, because the half above proves exectasks CAN name pids and not
# that replicate() gives it anything to name. That wiring is one argument in
# one call, and it was missing for as long as vm_list was: the list was built
# -- incorrectly -- and never passed to anything.
repl="$(sed -n '/^replicate() {/,/^}/p' "$SCRIPT")"
check "vm_list is not assigned to itself" "no" \
	"$(printf '%s\n' "$repl" | grep -vE '^[[:space:]]*#' | grep -qE 'vm_list="\$\{vm_list\}"[[:space:]]*$' && echo yes || echo no)"
check "the exectasks call passes vm_list" "yes" \
	"$(printf '%s\n' "$repl" | grep -qE 'exectasks .*"\$\{vm_list\}"' && echo yes || echo no)"

echo
if [ "$SKIPPED" -ne 0 ]; then
	printf '%d passed, %d failed -- the locking cases were SKIPPED on this host, so a clean run here does not mean the lock works\n' "$PASS" "$FAIL"
else
	printf '%d passed, %d failed\n' "$PASS" "$FAIL"
fi
[ "$FAIL" -eq 0 ]
